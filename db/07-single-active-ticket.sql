-- ==============================================================================
-- Migration 07: Batas Maksimal 1 Tiket Aktif per Pelapor (Anti-Spam)
-- Pelapor tidak dapat membuat tiket baru selama masih memiliki tiket berstatus
-- OPEN, ESCALATED, atau ASSIGNED.
-- ==============================================================================

CREATE OR REPLACE FUNCTION fn_create_ticket(
    p_customer_chat_id  BIGINT,
    p_customer_username VARCHAR,
    p_customer_name     VARCHAR,
    p_site_code         VARCHAR,
    p_category          VARCHAR,
    p_description       TEXT,
    p_sla_minutes       INTEGER DEFAULT 10
)
RETURNS TABLE (
    out_ticket_id        VARCHAR,
    out_site_name        VARCHAR,
    out_sla_deadline     TIMESTAMPTZ
) AS $$
DECLARE
    v_ticket_id   VARCHAR(32);
    v_existing_id VARCHAR(32);
    v_site_name   VARCHAR(100);
    v_sla         TIMESTAMPTZ;
BEGIN
    -- Batas ketat: maksimal 1 tiket aktif (OPEN / ESCALATED / ASSIGNED) per pelapor
    SELECT ticket_id INTO v_existing_id
    FROM tickets
    WHERE customer_chat_id = p_customer_chat_id
      AND status IN ('OPEN', 'ESCALATED', 'ASSIGNED')
    ORDER BY created_at DESC
    LIMIT 1;

    IF v_existing_id IS NOT NULL THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_customer_chat_id, 'CUSTOMER', 'TICKET_CREATE_BLOCKED_LIMIT', v_existing_id,
            jsonb_build_object('reason', 'max_1_active_ticket')
        );
        RETURN QUERY SELECT ('EXISTS|' || v_existing_id)::VARCHAR, 'ACTIVE_LIMIT'::VARCHAR, NOW();
        RETURN;
    END IF;

    SELECT site_name INTO v_site_name
    FROM sites
    WHERE site_code = p_site_code AND is_active = TRUE;

    IF v_site_name IS NULL THEN
        SELECT site_name INTO v_site_name FROM sites WHERE site_code = 'GENERAL';
        p_site_code := 'GENERAL';
    END IF;

    v_ticket_id := 'NET-' || TO_CHAR(NOW() AT TIME ZONE 'Asia/Jakarta', 'YYYYMMDD') || '-' ||
                   LPAD(NEXTVAL('ticket_daily_seq')::TEXT, 4, '0');
    v_sla := NOW() + MAKE_INTERVAL(mins => p_sla_minutes);

    INSERT INTO tickets (
        ticket_id, customer_chat_id, customer_username, customer_name,
        site_code, category, description, status, sla_deadline
    ) VALUES (
        v_ticket_id, p_customer_chat_id, p_customer_username, p_customer_name,
        p_site_code, p_category, p_description, 'OPEN', v_sla
    );

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_customer_chat_id, 'CUSTOMER', 'TICKET_CREATED', v_ticket_id,
        jsonb_build_object('site_code', p_site_code, 'category', p_category)
    );

    RETURN QUERY SELECT v_ticket_id, v_site_name, v_sla;
END;
$$ LANGUAGE plpgsql;
