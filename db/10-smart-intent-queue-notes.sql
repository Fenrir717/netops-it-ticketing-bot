-- ==============================================================================
-- Migration 10: Smart Waiting-Queue Pre-Chat Notes & Customer Self-Cancel (OPEN)
-- ISO/IEC 27001:2022 A.5.24 (Incident Handling) & A.8.15 (Audit Trail)
-- ==============================================================================

-- 1. Perbarui fn_route_private_message:
--    Saat WAITING_QUEUE (tiket masih OPEN/ESCALATED), otomatis simpan pesan tambahan
--    (foto/dokumen atau teks detail >= 12 karakter bukan sapaan/tanya lama/batal)
--    ke ticket_messages agar langsung terbaca oleh PIC & tampil di Web Console.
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
    v_clean  TEXT;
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
        -- Simpan catatan/lampiran tambahan ke ticket_messages bila berupa media atau detail substantif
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

-- 2. Fungsi Self-Cancel tiket oleh Pelapor saat status masih OPEN / ESCALATED
CREATE OR REPLACE FUNCTION fn_cancel_open_ticket(
    p_ticket_id        VARCHAR,
    p_customer_chat_id BIGINT
)
RETURNS TABLE (
    result_code          VARCHAR,
    message              TEXT,
    out_ticket_id        VARCHAR,
    out_group_chat_id    BIGINT,
    out_group_message_id BIGINT,
    out_customer_name    VARCHAR,
    out_description      TEXT
) AS $$
DECLARE
    v_ticket RECORD;
    v_grp    BIGINT;
BEGIN
    SELECT * INTO v_ticket
    FROM tickets
    WHERE ticket_id = p_ticket_id
      AND customer_chat_id = p_customer_chat_id;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'NOT_FOUND'::VARCHAR, 'Tiket tidak ditemukan.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::TEXT;
        RETURN;
    END IF;

    IF v_ticket.status = 'ASSIGNED' THEN
        RETURN QUERY SELECT 'ALREADY_ASSIGNED'::VARCHAR, 'Tiket sudah ditangani PIC. Silakan konfirmasi langsung melalui chat ini.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::BIGINT, v_ticket.customer_name, v_ticket.description;
        RETURN;
    END IF;

    IF v_ticket.status IN ('RESOLVED', 'CLOSED') THEN
        RETURN QUERY SELECT 'ALREADY_CLOSED'::VARCHAR, 'Tiket ini sudah ditutup sebelumnya.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::BIGINT, v_ticket.customer_name, v_ticket.description;
        RETURN;
    END IF;

    UPDATE tickets
    SET status            = 'CLOSED',
        resolved_at       = NOW(),
        closed_at         = NOW(),
        report_issue      = description,
        report_root_cause = 'Dibatalkan pelapor saat antrean',
        report_resolve    = 'Kendala teratasi mandiri sebelum ditangani PIC',
        report_result     = 'Ditutup atas permintaan pelapor'
    WHERE ticket_id = p_ticket_id
      AND customer_chat_id = p_customer_chat_id
      AND status IN ('OPEN', 'ESCALATED')
    RETURNING * INTO v_ticket;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'RACE_CHANGED'::VARCHAR, 'Status tiket baru saja berubah.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::TEXT;
        RETURN;
    END IF;

    SELECT value::BIGINT INTO v_grp FROM bot_config WHERE key = 'engineer_group_id';

    INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
    VALUES (
        v_ticket.ticket_id, 'SYSTEM', p_customer_chat_id, v_ticket.customer_name, 'TEXT',
        'Tiket dibatalkan oleh pelapor saat masih dalam antrean (kendala sudah teratasi).'
    );

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_customer_chat_id, 'CUSTOMER', 'TICKET_CANCELLED_BY_CUSTOMER', v_ticket.ticket_id,
        jsonb_build_object('reason', 'self_resolved_in_queue')
    );

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        'Tiket berhasil dibatalkan dan ditutup.'::TEXT,
        v_ticket.ticket_id,
        v_grp,
        v_ticket.group_message_id,
        v_ticket.customer_name,
        v_ticket.description;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_route_private_message(BIGINT, VARCHAR, VARCHAR, TEXT, TEXT, VARCHAR) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_cancel_open_ticket(VARCHAR, BIGINT) TO netops_bot;
