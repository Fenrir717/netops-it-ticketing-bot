-- ==============================================================================
-- Migration 09: High-Concurrency Hardening, Scale Indexes, WAITING_QUEUE &
--               Auto-Expire Stale WAIT_FEEDBACK Sessions
-- ISO/IEC 27001:2022 A.8.6 (Capacity Management) & A.8.15 (Logging Performance)
-- ==============================================================================

-- 1. Partial Unique Indexes (Engine-level enforcement untuk Strict 1-to-1 anti Race Condition)
CREATE UNIQUE INDEX IF NOT EXISTS uq_tickets_one_active_per_customer
    ON tickets (customer_chat_id)
    WHERE status IN ('OPEN', 'ESCALATED', 'ASSIGNED');

CREATE UNIQUE INDEX IF NOT EXISTS uq_tickets_one_active_per_pic
    ON tickets (assigned_engineer_id)
    WHERE status = 'ASSIGNED' AND assigned_engineer_id IS NOT NULL;

-- 2. Scale Indexes untuk ribuan tiket, puluhan ribu pesan relay, dan SIEM audit log
CREATE INDEX IF NOT EXISTS idx_tickets_assigned_status
    ON tickets (assigned_engineer_id, status);

CREATE INDEX IF NOT EXISTS idx_tickets_created_desc
    ON tickets (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_ticket_messages_created
    ON ticket_messages (created_at);

CREATE INDEX IF NOT EXISTS idx_ticket_messages_pic_stats
    ON ticket_messages (sender_telegram_id, sender_role, created_at);

CREATE INDEX IF NOT EXISTS idx_audit_logs_occurred_desc
    ON audit_logs (occurred_at DESC);

CREATE INDEX IF NOT EXISTS idx_audit_logs_role_occurred
    ON audit_logs (actor_role, occurred_at DESC);

-- 3. Perbarui fn_create_ticket: tangkap unique_violation bila pelapor double-send bersamaan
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

    BEGIN
        INSERT INTO tickets (
            ticket_id, customer_chat_id, customer_username, customer_name,
            site_code, category, description, status, sla_deadline
        ) VALUES (
            v_ticket_id, p_customer_chat_id, p_customer_username, p_customer_name,
            p_site_code, p_category, p_description, 'OPEN', v_sla
        );
    EXCEPTION WHEN unique_violation THEN
        SELECT ticket_id INTO v_existing_id
        FROM tickets
        WHERE customer_chat_id = p_customer_chat_id
          AND status IN ('OPEN', 'ESCALATED', 'ASSIGNED')
        ORDER BY created_at DESC
        LIMIT 1;

        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_customer_chat_id, 'CUSTOMER', 'TICKET_CREATE_BLOCKED_LIMIT', COALESCE(v_existing_id, v_ticket_id),
            jsonb_build_object('reason', 'concurrent_double_submit')
        );
        RETURN QUERY SELECT ('EXISTS|' || COALESCE(v_existing_id, v_ticket_id))::VARCHAR, 'ACTIVE_LIMIT'::VARCHAR, NOW();
        RETURN;
    END;

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_customer_chat_id, 'CUSTOMER', 'TICKET_CREATED', v_ticket_id,
        jsonb_build_object('site_code', p_site_code, 'category', p_category)
    );

    RETURN QUERY SELECT v_ticket_id, v_site_name, v_sla;
END;
$$ LANGUAGE plpgsql;

-- 4. Perbarui fn_claim_ticket: tangkap unique_violation bila PIC klik 2 tombol claim serentak
CREATE OR REPLACE FUNCTION fn_claim_ticket(
    p_ticket_id       VARCHAR,
    p_engineer_tg_id  BIGINT
)
RETURNS TABLE (
    result_code          VARCHAR,
    message              TEXT,
    out_ticket_id        VARCHAR,
    out_customer_chat_id BIGINT,
    out_customer_user    VARCHAR,
    out_customer_name    VARCHAR,
    out_site_code        VARCHAR,
    out_site_name        VARCHAR,
    out_category         VARCHAR,
    out_description      TEXT,
    out_group_msg_id     BIGINT,
    out_eng_name         VARCHAR,
    out_eng_username     VARCHAR
) AS $$
DECLARE
    v_eng               RECORD;
    v_ticket            RECORD;
    v_site              VARCHAR(100);
    v_pic_active_ticket VARCHAR(32);
BEGIN
    SELECT * INTO v_eng
    FROM engineers
    WHERE telegram_user_id = p_engineer_tg_id
      AND is_active = TRUE;

    IF NOT FOUND THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (p_engineer_tg_id, 'UNKNOWN', 'CLAIM_DENIED_UNAUTHORIZED', p_ticket_id, '{}'::jsonb);

        RETURN QUERY SELECT
            'UNAUTHORIZED'::VARCHAR, 'Akses ditolak: Anda tidak terdaftar sebagai PIC aktif.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR;
        RETURN;
    END IF;

    SELECT t.ticket_id INTO v_pic_active_ticket
    FROM tickets t
    WHERE t.assigned_engineer_id = v_eng.id
      AND t.status = 'ASSIGNED'
    ORDER BY t.claimed_at DESC
    LIMIT 1;

    IF v_pic_active_ticket IS NOT NULL THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_engineer_tg_id, v_eng.role, 'CLAIM_DENIED_PIC_BUSY', p_ticket_id,
            jsonb_build_object('active_ticket_id', v_pic_active_ticket)
        );

        RETURN QUERY SELECT
            'PIC_BUSY'::VARCHAR,
            ('Anda masih menangani tiket aktif #' || v_pic_active_ticket || '. Selesaikan tiket tersebut terlebih dahulu sebelum mengambil tiket baru.')::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, v_eng.full_name, v_eng.telegram_username;
        RETURN;
    END IF;

    SELECT t.*, s.site_name INTO v_ticket
    FROM tickets t
    JOIN sites s ON s.site_code = t.site_code
    WHERE t.ticket_id = p_ticket_id;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::VARCHAR, 'Tiket tidak ditemukan.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR;
        RETURN;
    END IF;

    BEGIN
        UPDATE tickets
        SET status = 'ASSIGNED',
            assigned_engineer_id = v_eng.id,
            claimed_at = NOW()
        WHERE ticket_id = p_ticket_id
          AND status IN ('OPEN', 'ESCALATED')
        RETURNING * INTO v_ticket;
    EXCEPTION WHEN unique_violation THEN
        SELECT t.ticket_id INTO v_pic_active_ticket
        FROM tickets t
        WHERE t.assigned_engineer_id = v_eng.id
          AND t.status = 'ASSIGNED'
        LIMIT 1;

        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_engineer_tg_id, v_eng.role, 'CLAIM_DENIED_PIC_BUSY', p_ticket_id,
            jsonb_build_object('active_ticket_id', v_pic_active_ticket, 'reason', 'concurrent_double_claim')
        );

        RETURN QUERY SELECT
            'PIC_BUSY'::VARCHAR,
            ('Anda baru saja mengambil tiket #' || COALESCE(v_pic_active_ticket, '') || '. Selesaikan tiket tersebut terlebih dahulu.')::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, v_eng.full_name, v_eng.telegram_username;
        RETURN;
    END;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'ALREADY_CLAIMED'::VARCHAR, 'Tiket ini sudah diambil oleh PIC lain atau sudah selesai.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, v_eng.full_name, v_eng.telegram_username;
        RETURN;
    END IF;

    SELECT site_name INTO v_site FROM sites WHERE site_code = v_ticket.site_code;

    UPDATE user_sessions
    SET step = 'IDLE', payload = '{}'::jsonb, updated_at = NOW()
    WHERE chat_id IN (p_engineer_tg_id, v_ticket.customer_chat_id)
      AND step NOT LIKE 'PIC_%';

    INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
    VALUES (
        v_ticket.ticket_id, 'SYSTEM', p_engineer_tg_id, v_eng.full_name, 'TEXT',
        'Tiket diambil oleh PIC ' || v_eng.full_name || ' — Sesi Relay Chat 2 arah dimulai.'
    );

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_engineer_tg_id, v_eng.role, 'TICKET_CLAIMED', p_ticket_id,
        jsonb_build_object('engineer_name', v_eng.full_name, 'engineer_site', v_eng.site_code, 'relay_mode', true)
    );

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR, 'Tiket berhasil diambil! Cek DM Bot untuk mulai Relay Chat dengan pelapor.'::TEXT,
        v_ticket.ticket_id, v_ticket.customer_chat_id, v_ticket.customer_username, v_ticket.customer_name,
        v_ticket.site_code, v_site, v_ticket.category, v_ticket.description,
        v_ticket.group_message_id, v_eng.full_name, v_eng.telegram_username;
END;
$$ LANGUAGE plpgsql;

-- 5. Perbarui fn_route_private_message:
--    - Auto-expire WAIT_FEEDBACK > 24 jam agar keluhan baru besok hari tidak nyasar ke feedback lama
--    - Tambah route_mode = 'WAITING_QUEUE' bila pelapor sudah punya tiket OPEN/ESCALATED
CREATE OR REPLACE FUNCTION fn_route_private_message(
    p_chat_id    BIGINT,
    p_from_name  VARCHAR,
    p_msg_type   VARCHAR,
    p_text       TEXT,
    p_file_id    TEXT,
    p_file_name  VARCHAR
)
RETURNS TABLE (
    route_mode         VARCHAR, -- 'PIC_REPORT', 'FEEDBACK', 'RELAY', 'WAITING_QUEUE', 'NEW_OR_GREETING'
    out_ticket_id      VARCHAR,
    out_sender_role    VARCHAR,
    out_sender_name    VARCHAR,
    out_target_chat_id BIGINT,
    out_is_self_test   BOOLEAN,
    out_msg_id         BIGINT
) AS $$
DECLARE
    v_sess   RECORD;
    v_ticket RECORD;
    v_msg_id BIGINT;
    v_type   VARCHAR(16);
BEGIN
    v_type := CASE UPPER(COALESCE(p_msg_type, 'TEXT'))
        WHEN 'PHOTO' THEN 'PHOTO'
        WHEN 'DOCUMENT' THEN 'DOCUMENT'
        ELSE 'TEXT'
    END;

    -- Prioritas 1 & 2: Sesi khusus di user_sessions
    SELECT * INTO v_sess FROM user_sessions WHERE chat_id = p_chat_id;
    IF FOUND THEN
        IF v_sess.step LIKE 'PIC_%' THEN
            RETURN QUERY SELECT 'PIC_REPORT'::VARCHAR, (v_sess.payload->>'ticket_id')::VARCHAR,
                'PIC'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
            RETURN;
        END IF;

        IF v_sess.step = 'WAIT_FEEDBACK' THEN
            -- Auto-expire sesi WAIT_FEEDBACK setelah 24 jam
            IF v_sess.updated_at < NOW() - INTERVAL '24 hours' THEN
                UPDATE user_sessions SET step = 'IDLE', payload = '{}'::jsonb, updated_at = NOW()
                WHERE chat_id = p_chat_id;
            ELSE
                RETURN QUERY SELECT 'FEEDBACK'::VARCHAR, (v_sess.payload->>'ticket_id')::VARCHAR,
                    'CUSTOMER'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
                RETURN;
            END IF;
        END IF;
    END IF;

    -- Prioritas 3A: Pengirim adalah PIC pada tiket ASSIGNED aktif
    SELECT t.ticket_id, t.customer_chat_id, e.full_name AS pic_name
    INTO v_ticket
    FROM tickets t
    JOIN engineers e ON e.id = t.assigned_engineer_id
    WHERE e.telegram_user_id = p_chat_id
      AND e.is_active = TRUE
      AND t.status = 'ASSIGNED'
    ORDER BY t.claimed_at DESC
    LIMIT 1;

    IF FOUND THEN
        INSERT INTO ticket_messages (
            ticket_id, sender_role, sender_telegram_id, sender_name,
            message_type, content, file_id, file_name
        ) VALUES (
            v_ticket.ticket_id, 'PIC', p_chat_id, COALESCE(v_ticket.pic_name, p_from_name),
            v_type, NULLIF(TRIM(COALESCE(p_text, '')), ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
        ) RETURNING id INTO v_msg_id;

        RETURN QUERY SELECT
            'RELAY'::VARCHAR,
            v_ticket.ticket_id,
            'PIC'::VARCHAR,
            COALESCE(v_ticket.pic_name, p_from_name)::VARCHAR,
            v_ticket.customer_chat_id,
            (v_ticket.customer_chat_id = p_chat_id),
            v_msg_id;
        RETURN;
    END IF;

    -- Prioritas 3B: Pengirim adalah Pelapor pada tiket ASSIGNED aktif
    SELECT t.ticket_id, t.customer_name, e.telegram_user_id AS pic_tg_id
    INTO v_ticket
    FROM tickets t
    JOIN engineers e ON e.id = t.assigned_engineer_id
    WHERE t.customer_chat_id = p_chat_id
      AND t.status = 'ASSIGNED'
    ORDER BY t.claimed_at DESC
    LIMIT 1;

    IF FOUND THEN
        INSERT INTO ticket_messages (
            ticket_id, sender_role, sender_telegram_id, sender_name,
            message_type, content, file_id, file_name
        ) VALUES (
            v_ticket.ticket_id, 'CUSTOMER', p_chat_id, COALESCE(v_ticket.customer_name, p_from_name),
            v_type, NULLIF(TRIM(COALESCE(p_text, '')), ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
        ) RETURNING id INTO v_msg_id;

        RETURN QUERY SELECT
            'RELAY'::VARCHAR,
            v_ticket.ticket_id,
            'CUSTOMER'::VARCHAR,
            COALESCE(v_ticket.customer_name, p_from_name)::VARCHAR,
            v_ticket.pic_tg_id,
            FALSE,
            v_msg_id;
        RETURN;
    END IF;

    -- Prioritas 3C: Pelapor sudah memiliki tiket dalam antrean (OPEN / ESCALATED)
    SELECT t.ticket_id, t.customer_name
    INTO v_ticket
    FROM tickets t
    WHERE t.customer_chat_id = p_chat_id
      AND t.status IN ('OPEN', 'ESCALATED')
    ORDER BY t.created_at DESC
    LIMIT 1;

    IF FOUND THEN
        RETURN QUERY SELECT
            'WAITING_QUEUE'::VARCHAR,
            v_ticket.ticket_id,
            'CUSTOMER'::VARCHAR,
            COALESCE(v_ticket.customer_name, p_from_name)::VARCHAR,
            NULL::BIGINT,
            FALSE,
            NULL::BIGINT;
        RETURN;
    END IF;

    -- Prioritas 4: Sapaan baru atau buat tiket baru
    RETURN QUERY SELECT 'NEW_OR_GREETING'::VARCHAR, NULL::VARCHAR,
        'CUSTOMER'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_create_ticket(BIGINT, VARCHAR, VARCHAR, VARCHAR, VARCHAR, TEXT, INTEGER) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_claim_ticket(VARCHAR, BIGINT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_route_private_message(BIGINT, VARCHAR, VARCHAR, TEXT, TEXT, VARCHAR) TO netops_bot;
