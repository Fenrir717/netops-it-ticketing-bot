-- ==============================================================================
-- Migration 11: ITIL 4 Operational Enhancements
--   #2 Pending User (SLA Pause + Free PIC Slot + Auto-Resume on Reply)
--   #5 Internal Knowledge Base Search (fn_search_kb for PIC /cari)
--   #6 Repeat Incident Detection (>= 3 tickets by same reporter in 7 days)
-- ISO/IEC 27001:2022 A.5.24 - A.5.28 & A.8.15
-- ==============================================================================

-- 1. Tambah status PENDING_USER ke CHECK constraint & Partial Unique Index pelanggan
ALTER TABLE tickets DROP CONSTRAINT IF EXISTS tickets_status_check;
ALTER TABLE tickets
    ADD CONSTRAINT tickets_status_check
    CHECK (status IN ('OPEN', 'ESCALATED', 'ASSIGNED', 'PENDING_USER', 'RESOLVED', 'CLOSED'));

ALTER TABLE tickets
    ADD COLUMN IF NOT EXISTS pending_since      TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS idle_reminded_at   TIMESTAMPTZ;

DROP INDEX IF EXISTS uq_tickets_one_active_per_customer;
CREATE UNIQUE INDEX uq_tickets_one_active_per_customer
    ON tickets (customer_chat_id)
    WHERE status IN ('OPEN', 'ESCALATED', 'ASSIGNED', 'PENDING_USER');

-- 2. Perbarui fn_create_ticket: sertakan deteksi Repeat Incident (7 hari terakhir)
--    Signature return dipertahankan 100% kompatibel; audit_logs & kolom tambahan dicek workflow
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
    v_ticket_id    VARCHAR(32);
    v_existing_id  VARCHAR(32);
    v_site_name    VARCHAR(100);
    v_sla          TIMESTAMPTZ;
    v_recent_count INTEGER := 0;
BEGIN
    SELECT ticket_id INTO v_existing_id
    FROM tickets
    WHERE customer_chat_id = p_customer_chat_id
      AND status IN ('OPEN', 'ESCALATED', 'ASSIGNED', 'PENDING_USER')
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
          AND status IN ('OPEN', 'ESCALATED', 'ASSIGNED', 'PENDING_USER')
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

    -- Hitung repeat incident pelapor dalam 7 hari terakhir
    SELECT COUNT(*) INTO v_recent_count
    FROM tickets
    WHERE customer_chat_id = p_customer_chat_id
      AND created_at >= NOW() - INTERVAL '7 days';

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_customer_chat_id, 'CUSTOMER', 'TICKET_CREATED', v_ticket_id,
        jsonb_build_object('site_code', p_site_code, 'category', p_category, 'tickets_7d', v_recent_count)
    );

    IF v_recent_count >= 3 THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_customer_chat_id, 'SYSTEM', 'REPEAT_INCIDENT_DETECTED', v_ticket_id,
            jsonb_build_object('customer_name', p_customer_name, 'count_7d', v_recent_count, 'category', p_category)
        );
    END IF;

    RETURN QUERY SELECT v_ticket_id, v_site_name, v_sla;
END;
$$ LANGUAGE plpgsql;

-- 3. Fungsi #2: PIC menandai tiket aktif menjadi PENDING_USER (membebaskan slot PIC)
CREATE OR REPLACE FUNCTION fn_set_ticket_pending(
    p_pic_tg_id BIGINT,
    p_ticket_id VARCHAR DEFAULT NULL
)
RETURNS TABLE (
    result_code          VARCHAR,
    message              TEXT,
    out_ticket_id        VARCHAR,
    out_customer_chat_id BIGINT,
    out_customer_name    VARCHAR,
    out_pic_name         VARCHAR,
    out_group_chat_id    BIGINT,
    out_group_message_id BIGINT,
    out_description      TEXT
) AS $$
DECLARE
    v_pic    RECORD;
    v_ticket RECORD;
    v_grp    BIGINT;
BEGIN
    SELECT * INTO v_pic FROM engineers WHERE telegram_user_id = p_pic_tg_id AND is_active = TRUE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'UNAUTHORIZED'::VARCHAR, 'Perintah /pending hanya untuk PIC aktif.'::TEXT,
            NULL::VARCHAR, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::BIGINT, NULL::BIGINT, NULL::TEXT;
        RETURN;
    END IF;

    IF COALESCE(p_ticket_id, '') <> '' THEN
        SELECT * INTO v_ticket FROM tickets
        WHERE ticket_id = p_ticket_id AND status = 'ASSIGNED'
          AND (assigned_engineer_id = v_pic.id OR v_pic.role = 'LEAD');
    ELSE
        SELECT * INTO v_ticket FROM tickets
        WHERE assigned_engineer_id = v_pic.id AND status = 'ASSIGNED'
        ORDER BY claimed_at DESC LIMIT 1;
    END IF;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'NO_ACTIVE_TICKET'::VARCHAR, 'Tidak ada tiket aktif (ASSIGNED) yang sedang Anda tangani.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, v_pic.full_name, NULL::BIGINT, NULL::BIGINT, NULL::TEXT;
        RETURN;
    END IF;

    UPDATE tickets
    SET status = 'PENDING_USER',
        pending_since = NOW()
    WHERE ticket_id = v_ticket.ticket_id AND status = 'ASSIGNED';

    SELECT value::BIGINT INTO v_grp FROM bot_config WHERE key = 'engineer_group_id';

    INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
    VALUES (
        v_ticket.ticket_id, 'SYSTEM', p_pic_tg_id, v_pic.full_name, 'TEXT',
        'Status diubah ke PENDING_USER oleh PIC ' || v_pic.full_name || ' (menunggu respons pelapor — slot PIC dibebaskan).'
    );

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_pic_tg_id, v_pic.role, 'TICKET_PENDING_USER', v_ticket.ticket_id,
        jsonb_build_object('pic_name', v_pic.full_name)
    );

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        ('Tiket #' || v_ticket.ticket_id || ' ditandai PENDING_USER. Slot Anda kini bebas untuk mengambil tiket lain.')::TEXT,
        v_ticket.ticket_id,
        v_ticket.customer_chat_id,
        v_ticket.customer_name,
        v_pic.full_name,
        v_grp,
        v_ticket.group_message_id,
        v_ticket.description;
END;
$$ LANGUAGE plpgsql;

-- 4. Perbarui fn_route_private_message: dukung Auto-Resume ketika pelapor membalas tiket PENDING_USER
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
    v_sess     RECORD;
    v_ticket   RECORD;
    v_msg_id   BIGINT;
    v_type     VARCHAR(16);
    v_clean    TEXT;
    v_pic_busy BOOLEAN;
BEGIN
    v_type := CASE UPPER(COALESCE(p_msg_type, 'TEXT'))
        WHEN 'PHOTO' THEN 'PHOTO'
        WHEN 'DOCUMENT' THEN 'DOCUMENT'
        ELSE 'TEXT'
    END;
    v_clean := TRIM(COALESCE(p_text, ''));

    -- Prioritas 1 & 2: Sesi khusus di user_sessions
    SELECT * INTO v_sess FROM user_sessions WHERE chat_id = p_chat_id;
    IF FOUND THEN
        IF v_sess.step LIKE 'PIC_%' THEN
            RETURN QUERY SELECT 'PIC_REPORT'::VARCHAR, (v_sess.payload->>'ticket_id')::VARCHAR,
                'PIC'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
            RETURN;
        END IF;

        IF v_sess.step = 'WAIT_FEEDBACK' THEN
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
        UPDATE tickets SET idle_reminded_at = NULL WHERE ticket_id = v_ticket.ticket_id;

        INSERT INTO ticket_messages (
            ticket_id, sender_role, sender_telegram_id, sender_name,
            message_type, content, file_id, file_name
        ) VALUES (
            v_ticket.ticket_id, 'PIC', p_chat_id, COALESCE(v_ticket.pic_name, p_from_name),
            v_type, NULLIF(v_clean, ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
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
        UPDATE tickets SET idle_reminded_at = NULL WHERE ticket_id = v_ticket.ticket_id;

        INSERT INTO ticket_messages (
            ticket_id, sender_role, sender_telegram_id, sender_name,
            message_type, content, file_id, file_name
        ) VALUES (
            v_ticket.ticket_id, 'CUSTOMER', p_chat_id, COALESCE(v_ticket.customer_name, p_from_name),
            v_type, NULLIF(v_clean, ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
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

    -- Prioritas 3B-2: Pelapor kembali membalas pada tiket PENDING_USER -> Auto-Resume!
    SELECT t.ticket_id, t.customer_name, t.assigned_engineer_id, e.telegram_user_id AS pic_tg_id, e.full_name AS pic_name
    INTO v_ticket
    FROM tickets t
    LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
    WHERE t.customer_chat_id = p_chat_id
      AND t.status = 'PENDING_USER'
    ORDER BY t.pending_since DESC
    LIMIT 1;

    IF FOUND THEN
        SELECT EXISTS (
            SELECT 1 FROM tickets
            WHERE assigned_engineer_id = v_ticket.assigned_engineer_id
              AND status = 'ASSIGNED'
        ) INTO v_pic_busy;

        IF v_ticket.assigned_engineer_id IS NOT NULL AND NOT v_pic_busy THEN
            -- PIC lama sedang kosong -> langsung resume ASSIGNED + relay!
            UPDATE tickets
            SET status = 'ASSIGNED', pending_since = NULL, idle_reminded_at = NULL
            WHERE ticket_id = v_ticket.ticket_id AND status = 'PENDING_USER';

            INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
            VALUES (v_ticket.ticket_id, 'SYSTEM', p_chat_id, v_ticket.customer_name, 'TEXT',
                    'Pelapor kembali merespons — sesi Relay Chat dilanjutkan bersama PIC ' || COALESCE(v_ticket.pic_name, 'PIC') || '.');

            INSERT INTO ticket_messages (
                ticket_id, sender_role, sender_telegram_id, sender_name,
                message_type, content, file_id, file_name
            ) VALUES (
                v_ticket.ticket_id, 'CUSTOMER', p_chat_id, COALESCE(v_ticket.customer_name, p_from_name),
                v_type, NULLIF(v_clean, ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
            ) RETURNING id INTO v_msg_id;

            INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
            VALUES (p_chat_id, 'CUSTOMER', 'TICKET_RESUMED_FROM_PENDING', v_ticket.ticket_id, jsonb_build_object('resumed_to_pic', v_ticket.pic_name));

            RETURN QUERY SELECT
                'RELAY'::VARCHAR,
                v_ticket.ticket_id,
                'CUSTOMER'::VARCHAR,
                COALESCE(v_ticket.customer_name, p_from_name)::VARCHAR,
                v_ticket.pic_tg_id,
                FALSE,
                v_msg_id;
            RETURN;
        ELSE
            -- PIC lama sedang tangani tiket lain -> kembalikan ke antrean OPEN + simpan pesan pelapor
            UPDATE tickets
            SET status = 'OPEN', assigned_engineer_id = NULL, pending_since = NULL, idle_reminded_at = NULL
            WHERE ticket_id = v_ticket.ticket_id AND status = 'PENDING_USER';

            INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
            VALUES (v_ticket.ticket_id, 'SYSTEM', p_chat_id, v_ticket.customer_name, 'TEXT',
                    'Pelapor kembali merespons — tiket dikembalikan ke antrean OPEN untuk ditangani PIC yang tersedia.');

            INSERT INTO ticket_messages (
                ticket_id, sender_role, sender_telegram_id, sender_name,
                message_type, content, file_id, file_name
            ) VALUES (
                v_ticket.ticket_id, 'CUSTOMER', p_chat_id, COALESCE(v_ticket.customer_name, p_from_name),
                v_type, NULLIF(v_clean, ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
            ) RETURNING id INTO v_msg_id;

            INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
            VALUES (p_chat_id, 'CUSTOMER', 'TICKET_RESUMED_FROM_PENDING', v_ticket.ticket_id, jsonb_build_object('requeued_open', true));

            RETURN QUERY SELECT
                'WAITING_QUEUE'::VARCHAR,
                v_ticket.ticket_id,
                'CUSTOMER'::VARCHAR,
                COALESCE(v_ticket.customer_name, p_from_name)::VARCHAR,
                NULL::BIGINT,
                FALSE,
                v_msg_id;
            RETURN;
        END IF;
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
        v_msg_id := NULL;
        IF v_type IN ('PHOTO', 'DOCUMENT') OR (
            LENGTH(v_clean) >= 12
            AND v_clean !~* '(sudah\s+(bisa|normal|aman|konek|connect|jalan|beres)|udah\s+(bisa|normal|aman|konek|connect|jalan|beres)|gak\s+jadi|ga\s+jadi|tidak\s+jadi|batal|cancel)'
            AND v_clean !~* '^(halo+|hai+|p+|min|admin|lama|kapan|berapa\s+menit|belum\s+diambil|cepet|cepat|urgent|buruan)[!?. ]*$'
        ) THEN
            INSERT INTO ticket_messages (
                ticket_id, sender_role, sender_telegram_id, sender_name,
                message_type, content, file_id, file_name
            ) VALUES (
                v_ticket.ticket_id, 'CUSTOMER', p_chat_id, COALESCE(v_ticket.customer_name, p_from_name),
                v_type, NULLIF(v_clean, ''), NULLIF(COALESCE(p_file_id, ''), ''), NULLIF(COALESCE(p_file_name, ''), '')
            ) RETURNING id INTO v_msg_id;
        END IF;

        RETURN QUERY SELECT
            'WAITING_QUEUE'::VARCHAR,
            v_ticket.ticket_id,
            'CUSTOMER'::VARCHAR,
            COALESCE(v_ticket.customer_name, p_from_name)::VARCHAR,
            NULL::BIGINT,
            FALSE,
            v_msg_id;
        RETURN;
    END IF;

    -- Prioritas 4: Sapaan baru atau buat tiket baru
    RETURN QUERY SELECT 'NEW_OR_GREETING'::VARCHAR, NULL::VARCHAR,
        'CUSTOMER'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
END;
$$ LANGUAGE plpgsql;

-- 5. Fungsi #5: Pencarian Knowledge Base Solusi RCA Lama (khusus PIC / Lead via /cari <kata>)
CREATE OR REPLACE FUNCTION fn_search_kb(
    p_pic_tg_id BIGINT,
    p_query     TEXT
)
RETURNS TABLE (
    result_code VARCHAR,
    ticket_id   VARCHAR,
    category    VARCHAR,
    issue       TEXT,
    root_cause  TEXT,
    resolve     TEXT,
    closed_wib  TEXT
) AS $$
DECLARE
    v_is_pic BOOLEAN;
    v_q      TEXT;
BEGIN
    SELECT EXISTS (
        SELECT 1 FROM engineers WHERE telegram_user_id = p_pic_tg_id AND is_active = TRUE
    ) INTO v_is_pic;

    IF NOT v_is_pic THEN
        RETURN QUERY SELECT 'UNAUTHORIZED'::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    v_q := '%' || TRIM(COALESCE(p_query, '')) || '%';

    RETURN QUERY
    SELECT
        'FOUND'::VARCHAR,
        t.ticket_id,
        t.category,
        t.report_issue,
        t.report_root_cause,
        t.report_resolve,
        TO_CHAR(COALESCE(t.closed_at, t.created_at) AT TIME ZONE 'Asia/Jakarta', 'DD Mon YYYY')
    FROM tickets t
    WHERE t.status = 'CLOSED'
      AND t.report_issue IS NOT NULL
      AND COALESCE(t.report_root_cause, '') NOT ILIKE 'Dibatalkan pelapor%'
      AND (
          t.category ILIKE v_q
          OR t.report_issue ILIKE v_q
          OR COALESCE(t.report_root_cause, '') ILIKE v_q
          OR COALESCE(t.report_resolve, '') ILIKE v_q
      )
    ORDER BY t.closed_at DESC NULLS LAST
    LIMIT 3;
END;
$$ LANGUAGE plpgsql;

-- 6. Fungsi #2b: Cari tiket ASSIGNED yang pelapornya idle >= 30 menit setelah balasan terakhir PIC
CREATE OR REPLACE FUNCTION fn_find_idle_customers(p_idle_minutes INTEGER DEFAULT 30)
RETURNS TABLE (
    out_ticket_id        VARCHAR,
    out_customer_chat_id BIGINT,
    out_customer_name    VARCHAR,
    out_pic_name         VARCHAR
) AS $$
BEGIN
    RETURN QUERY
    WITH last_msg AS (
        SELECT DISTINCT ON (ticket_id)
            ticket_id, sender_role, created_at
        FROM ticket_messages
        WHERE sender_role IN ('PIC', 'CUSTOMER')
        ORDER BY ticket_id, created_at DESC, id DESC
    ),
    targets AS (
        UPDATE tickets t
        SET idle_reminded_at = NOW()
        FROM last_msg lm
        WHERE t.ticket_id = lm.ticket_id
          AND t.status = 'ASSIGNED'
          AND t.idle_reminded_at IS NULL
          AND lm.sender_role = 'PIC'
          AND lm.created_at < NOW() - MAKE_INTERVAL(mins => p_idle_minutes)
        RETURNING t.ticket_id, t.customer_chat_id, t.customer_name, t.assigned_engineer_id
    )
    SELECT
        tg.ticket_id,
        tg.customer_chat_id,
        tg.customer_name,
        COALESCE(e.full_name, 'PIC')::VARCHAR
    FROM targets tg
    LEFT JOIN engineers e ON e.id = tg.assigned_engineer_id;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_create_ticket(BIGINT, VARCHAR, VARCHAR, VARCHAR, VARCHAR, TEXT, INTEGER) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_set_ticket_pending(BIGINT, VARCHAR) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_route_private_message(BIGINT, VARCHAR, VARCHAR, TEXT, TEXT, VARCHAR) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_search_kb(BIGINT, TEXT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_find_idle_customers(INTEGER) TO netops_bot;
