-- ==============================================================================
-- Migration 08: Strict 1-to-1 2-Way Relay Chat via Bot + Transcript Persistence
-- ISO/IEC 27001:2022 A.5.34 (Privacy) & A.8.15 (Audit Trail / Logging)
--
-- Fitur:
--   1. Tabel ticket_messages (simpan transcript TEXT / PHOTO / DOCUMENT)
--   2. Strict 1 PIC = 1 Tiket Aktif pada fn_claim_ticket
--   3. fn_route_private_message: routing atomik PIC Report / Feedback / Relay Chat
--   4. fn_start_pic_report & fn_start_pic_report_by_cmd: dukung /selesai dari DM
-- ==============================================================================

CREATE TABLE IF NOT EXISTS ticket_messages (
    id                 BIGSERIAL PRIMARY KEY,
    ticket_id          VARCHAR(32) NOT NULL REFERENCES tickets(ticket_id) ON DELETE CASCADE,
    sender_role        VARCHAR(16) NOT NULL CHECK (sender_role IN ('CUSTOMER', 'PIC', 'SYSTEM')),
    sender_telegram_id BIGINT,
    sender_name        VARCHAR(120),
    message_type       VARCHAR(16) NOT NULL DEFAULT 'TEXT' CHECK (message_type IN ('TEXT', 'PHOTO', 'DOCUMENT')),
    content            TEXT,
    file_id            TEXT,
    file_name          VARCHAR(255),
    created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_ticket_messages_ticket
    ON ticket_messages (ticket_id, created_at ASC);

GRANT SELECT, INSERT ON TABLE ticket_messages TO netops_bot;
GRANT USAGE, SELECT ON SEQUENCE ticket_messages_id_seq TO netops_bot;

-- 1. Perbarui fn_claim_ticket: Strict 1 PIC = 1 Tiket Aktif + catat SYSTEM message awal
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
    -- 1. Cek RBAC PIC Aktif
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

    -- 2. Strict 1 PIC = 1 Tiket Aktif (anti salah kirim relay chat)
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

    -- 3. Cek keberadaan tiket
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

    -- 4. ATOMIC LOCKING: Hanya sukses jika status masih OPEN atau ESCALATED
    UPDATE tickets
    SET status = 'ASSIGNED',
        assigned_engineer_id = v_eng.id,
        claimed_at = NOW()
    WHERE ticket_id = p_ticket_id
      AND status IN ('OPEN', 'ESCALATED')
    RETURNING * INTO v_ticket;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'ALREADY_CLAIMED'::VARCHAR, 'Tiket ini sudah diambil oleh PIC lain atau sudah selesai.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, v_eng.full_name, v_eng.telegram_username;
        RETURN;
    END IF;

    SELECT site_name INTO v_site FROM sites WHERE site_code = v_ticket.site_code;

    -- Bersihkan sesi idle/feedback lama milik PIC & Pelapor agar relay berjalan mulus
    UPDATE user_sessions
    SET step = 'IDLE', payload = '{}'::jsonb, updated_at = NOW()
    WHERE chat_id IN (p_engineer_tg_id, v_ticket.customer_chat_id)
      AND step NOT LIKE 'PIC_%';

    -- Catat pembukaan sesi relay di transcript
    INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
    VALUES (
        v_ticket.ticket_id, 'SYSTEM', p_engineer_tg_id, v_eng.full_name, 'TEXT',
        'Tiket diambil oleh PIC ' || v_eng.full_name || ' — Sesi Relay Chat 2 arah dimulai.'
    );

    -- Catat Immutable Audit Log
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

-- 2. Perbarui fn_start_pic_report: selalu resolve group_chat_id & group_message_id dari DB
--    sehingga bisa dipicu dari tombol di DM Bot, command /selesai, maupun tombol di Group!
CREATE OR REPLACE FUNCTION fn_start_pic_report(
    p_ticket_id        VARCHAR,
    p_pic_tg_id        BIGINT,
    p_group_chat_id    BIGINT DEFAULT NULL,
    p_group_message_id BIGINT DEFAULT NULL
)
RETURNS TABLE (
    result_code   VARCHAR,
    message       TEXT,
    out_ticket_id VARCHAR,
    out_pic_name  VARCHAR
) AS $$
DECLARE
    v_pic       RECORD;
    v_ticket    RECORD;
    v_grp_id    BIGINT;
    v_grp_msgid BIGINT;
BEGIN
    SELECT * INTO v_pic
    FROM engineers
    WHERE telegram_user_id = p_pic_tg_id AND is_active = TRUE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'UNAUTHORIZED'::VARCHAR, 'Akses ditolak: Anda tidak terdaftar sebagai PIC aktif.'::TEXT, p_ticket_id, NULL::VARCHAR;
        RETURN;
    END IF;

    SELECT * INTO v_ticket
    FROM tickets
    WHERE ticket_id = p_ticket_id AND status = 'ASSIGNED';

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'NOT_ASSIGNED'::VARCHAR, 'Tiket ini tidak dalam status ASSIGNED atau sudah ditutup.'::TEXT, p_ticket_id, v_pic.full_name;
        RETURN;
    END IF;

    IF v_ticket.assigned_engineer_id <> v_pic.id AND v_pic.role <> 'LEAD' THEN
        RETURN QUERY SELECT 'NOT_OWNER'::VARCHAR, 'Hanya PIC yang mengambil tiket ini (atau Lead) yang dapat menyelesaikannya.'::TEXT, p_ticket_id, v_pic.full_name;
        RETURN;
    END IF;

    SELECT value::BIGINT INTO v_grp_id FROM bot_config WHERE key = 'engineer_group_id';
    v_grp_id := COALESCE(v_grp_id, p_group_chat_id);
    v_grp_msgid := COALESCE(v_ticket.group_message_id, p_group_message_id);

    INSERT INTO user_sessions (chat_id, step, payload, updated_at)
    VALUES (
        p_pic_tg_id,
        'PIC_ISSUE',
        jsonb_build_object(
            'ticket_id', p_ticket_id,
            'group_chat_id', v_grp_id,
            'group_message_id', v_grp_msgid
        ),
        NOW()
    )
    ON CONFLICT (chat_id) DO UPDATE
    SET step = 'PIC_ISSUE',
        payload = EXCLUDED.payload,
        updated_at = NOW();

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        'Cek DM Bot untuk melengkapi Laporan Penyelesaian (5 langkah wajib). Jika DM belum muncul, buka chat Bot lalu klik /start dulu.'::TEXT,
        p_ticket_id,
        v_pic.full_name;
END;
$$ LANGUAGE plpgsql;

-- 3. Helper command /selesai dari DM Bot: otomatis cari tiket ASSIGNED aktif milik PIC
CREATE OR REPLACE FUNCTION fn_start_pic_report_by_cmd(p_pic_tg_id BIGINT)
RETURNS TABLE (
    result_code   VARCHAR,
    message       TEXT,
    out_ticket_id VARCHAR,
    out_pic_name  VARCHAR
) AS $$
DECLARE
    v_pic    RECORD;
    v_ticket RECORD;
BEGIN
    SELECT * INTO v_pic
    FROM engineers
    WHERE telegram_user_id = p_pic_tg_id AND is_active = TRUE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'UNAUTHORIZED'::VARCHAR, 'Perintah /selesai hanya untuk PIC yang sedang menangani tiket aktif.'::TEXT, NULL::VARCHAR, NULL::VARCHAR;
        RETURN;
    END IF;

    SELECT * INTO v_ticket
    FROM tickets
    WHERE assigned_engineer_id = v_pic.id
      AND status = 'ASSIGNED'
    ORDER BY claimed_at DESC
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN QUERY SELECT 'NO_ACTIVE_TICKET'::VARCHAR, 'Anda saat ini tidak memiliki tiket aktif (ASSIGNED) untuk diselesaikan.'::TEXT, NULL::VARCHAR, v_pic.full_name;
        RETURN;
    END IF;

    RETURN QUERY SELECT * FROM fn_start_pic_report(v_ticket.ticket_id, p_pic_tg_id, NULL, NULL);
END;
$$ LANGUAGE plpgsql;

-- 4. Trigger otomatis: saat tiket ASSIGNED berubah jadi CLOSED, catat penutupan sesi relay ke transcript
CREATE OR REPLACE FUNCTION fn_trg_log_relay_closed()
RETURNS TRIGGER AS $$
BEGIN
    IF OLD.status = 'ASSIGNED' AND NEW.status = 'CLOSED' THEN
        INSERT INTO ticket_messages (ticket_id, sender_role, sender_telegram_id, sender_name, message_type, content)
        VALUES (
            NEW.ticket_id, 'SYSTEM', NULL, 'System', 'TEXT',
            'Sesi Relay Chat berakhir — Laporan RCA telah disimpan dan tiket resmi ditutup (CLOSED).'
        );
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_tickets_log_relay_closed ON tickets;
CREATE TRIGGER trg_tickets_log_relay_closed
AFTER UPDATE OF status ON tickets
FOR EACH ROW
EXECUTE FUNCTION fn_trg_log_relay_closed();

-- 5. Fungsi Inti Routing Private Message (PIC Report / Feedback / 2-Way Relay / New Ticket)
CREATE OR REPLACE FUNCTION fn_route_private_message(
    p_chat_id    BIGINT,
    p_from_name  VARCHAR,
    p_msg_type   VARCHAR,
    p_text       TEXT,
    p_file_id    TEXT,
    p_file_name  VARCHAR
)
RETURNS TABLE (
    route_mode         VARCHAR, -- 'PIC_REPORT', 'FEEDBACK', 'RELAY', 'NEW_OR_GREETING'
    out_ticket_id      VARCHAR,
    out_sender_role    VARCHAR, -- 'PIC' atau 'CUSTOMER'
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

    -- Prioritas 1 & 2: Sesi khusus di user_sessions (PIC_ISSUE..PIC_EVIDENCE atau WAIT_FEEDBACK)
    SELECT * INTO v_sess FROM user_sessions WHERE chat_id = p_chat_id;
    IF FOUND THEN
        IF v_sess.step LIKE 'PIC_%' THEN
            RETURN QUERY SELECT 'PIC_REPORT'::VARCHAR, (v_sess.payload->>'ticket_id')::VARCHAR,
                'PIC'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
            RETURN;
        END IF;
        IF v_sess.step = 'WAIT_FEEDBACK' THEN
            RETURN QUERY SELECT 'FEEDBACK'::VARCHAR, (v_sess.payload->>'ticket_id')::VARCHAR,
                'CUSTOMER'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
            RETURN;
        END IF;
    END IF;

    -- Prioritas 3A: Cek apakah pengirim adalah PIC pada tiket ASSIGNED aktif (Strict 1 PIC = 1 Tiket)
    SELECT t.ticket_id, t.customer_chat_id, e.full_name AS pic_name, e.telegram_user_id AS pic_tg_id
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

    -- Prioritas 3B: Cek apakah pengirim adalah Pelapor pada tiket ASSIGNED aktif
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

    -- Prioritas 4: Tidak dalam sesi khusus / relay -> sapaan atau buat tiket baru
    RETURN QUERY SELECT 'NEW_OR_GREETING'::VARCHAR, NULL::VARCHAR,
        'CUSTOMER'::VARCHAR, p_from_name, NULL::BIGINT, FALSE, NULL::BIGINT;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_claim_ticket(VARCHAR, BIGINT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_start_pic_report(VARCHAR, BIGINT, BIGINT, BIGINT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_start_pic_report_by_cmd(BIGINT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_route_private_message(BIGINT, VARCHAR, VARCHAR, TEXT, TEXT, VARCHAR) TO netops_bot;
