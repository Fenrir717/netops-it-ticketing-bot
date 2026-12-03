-- ==============================================================================
-- Migration 06: User Ticket Status Tracking (/status) & Cooldown Follow-Up
-- ==============================================================================

-- 1. Ambil 3 tiket terakhir milik pelapor (termasuk info PIC & tiket aktif terbaru)
CREATE OR REPLACE FUNCTION fn_get_user_tickets(p_customer_chat_id BIGINT)
RETURNS TABLE (
    ticket_id      VARCHAR,
    status         VARCHAR,
    category       VARCHAR,
    description    TEXT,
    pic_name       VARCHAR,
    pic_username   VARCHAR,
    created_wib    TEXT
) AS $$
BEGIN
    RETURN QUERY
    SELECT
        t.ticket_id,
        t.status,
        t.category,
        t.description,
        e.full_name,
        e.telegram_username,
        TO_CHAR(t.created_at AT TIME ZONE 'Asia/Jakarta', 'DD Mon HH24:MI') || ' WIB'
    FROM tickets t
    LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
    WHERE t.customer_chat_id = p_customer_chat_id
    ORDER BY t.created_at DESC
    LIMIT 3;
END;
$$ LANGUAGE plpgsql;

-- 2. Follow Up ke PIC / Group PIC dengan cooldown anti-spam 5 menit (A.8.6 & A.8.15)
CREATE OR REPLACE FUNCTION fn_followup_ticket(
    p_ticket_id        VARCHAR,
    p_customer_chat_id BIGINT
)
RETURNS TABLE (
    result_code        VARCHAR,
    message            TEXT,
    out_ticket_id      VARCHAR,
    out_status         VARCHAR,
    out_group_chat_id  BIGINT,
    out_pic_tg_id      BIGINT,
    out_pic_name       VARCHAR,
    out_pic_username   VARCHAR,
    out_customer_name  VARCHAR,
    out_customer_user  VARCHAR,
    out_description    TEXT
) AS $$
DECLARE
    v_ticket    RECORD;
    v_pic_tg_id BIGINT := NULL;
    v_pic_name  VARCHAR(120) := NULL;
    v_pic_user  VARCHAR(64) := NULL;
    v_grp       BIGINT;
    v_recent    BOOLEAN;
BEGIN
    SELECT * INTO v_ticket
    FROM tickets
    WHERE ticket_id = p_ticket_id
      AND customer_chat_id = p_customer_chat_id;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'NOT_FOUND'::VARCHAR, 'Tiket tidak ditemukan.'::TEXT,
            p_ticket_id, NULL::VARCHAR, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT;
        RETURN;
    END IF;

    IF v_ticket.status = 'CLOSED' THEN
        RETURN QUERY SELECT 'ALREADY_CLOSED'::VARCHAR, 'Tiket ini sudah selesai (CLOSED).'::TEXT,
            p_ticket_id, v_ticket.status, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT;
        RETURN;
    END IF;

    SELECT EXISTS (
        SELECT 1 FROM audit_logs
        WHERE action = 'TICKET_FOLLOWUP'
          AND ticket_id = p_ticket_id
          AND occurred_at > NOW() - INTERVAL '5 minutes'
    ) INTO v_recent;

    IF v_recent THEN
        RETURN QUERY SELECT 'COOLDOWN'::VARCHAR, 'Pengingat follow up baru saja dikirim. Mohon tunggu 5 menit sebelum mengirim ulang.'::TEXT,
            p_ticket_id, v_ticket.status, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT;
        RETURN;
    END IF;

    SELECT value::BIGINT INTO v_grp FROM bot_config WHERE key = 'engineer_group_id';

    IF v_ticket.assigned_engineer_id IS NOT NULL THEN
        SELECT telegram_user_id, full_name, telegram_username
        INTO v_pic_tg_id, v_pic_name, v_pic_user
        FROM engineers
        WHERE id = v_ticket.assigned_engineer_id;
    END IF;

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_customer_chat_id, 'CUSTOMER', 'TICKET_FOLLOWUP', p_ticket_id,
        jsonb_build_object('ticket_status', v_ticket.status, 'pic_tg_id', v_pic_tg_id)
    );

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        CASE WHEN v_ticket.status = 'ASSIGNED'
             THEN 'Pengingat follow up telah dikirim ke PIC yang menangani tiket Anda.'
             ELSE 'Pengingat follow up telah dikirim ke Group Tim PIC.'
        END::TEXT,
        v_ticket.ticket_id,
        v_ticket.status,
        v_grp,
        v_pic_tg_id,
        v_pic_name,
        v_pic_user,
        v_ticket.customer_name,
        v_ticket.customer_username,
        v_ticket.description;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_get_user_tickets(BIGINT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_followup_ticket(VARCHAR, BIGINT) TO netops_bot;
