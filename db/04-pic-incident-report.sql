-- ==============================================================================
-- Migration 04: PIC Mandatory 5-Step Incident Report (Issue, Root Cause,
--               Resolve, Result, Evidence) before Ticket Auto-Close
-- ISO/IEC 27001:2022 A.5.24 - A.5.28 (Incident Documentation & Post-Mortem)
-- ==============================================================================

ALTER TABLE tickets
    ADD COLUMN IF NOT EXISTS report_issue      TEXT,
    ADD COLUMN IF NOT EXISTS report_root_cause TEXT,
    ADD COLUMN IF NOT EXISTS report_resolve    TEXT,
    ADD COLUMN IF NOT EXISTS report_result     TEXT,
    ADD COLUMN IF NOT EXISTS evidence_file_id  TEXT,
    ADD COLUMN IF NOT EXISTS evidence_caption  TEXT;

-- Fungsi: Mulai sesi pengisian Laporan Penyelesaian (dipanggil saat PIC klik Tandai Selesai di Group)
CREATE OR REPLACE FUNCTION fn_start_pic_report(
    p_ticket_id        VARCHAR,
    p_pic_tg_id        BIGINT,
    p_group_chat_id    BIGINT,
    p_group_message_id BIGINT
)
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

    INSERT INTO user_sessions (chat_id, step, payload, updated_at)
    VALUES (
        p_pic_tg_id,
        'PIC_ISSUE',
        jsonb_build_object(
            'ticket_id', p_ticket_id,
            'group_chat_id', p_group_chat_id,
            'group_message_id', p_group_message_id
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

-- Fungsi: Proses tiap langkah (1/5 Issue -> 2/5 Root Cause -> 3/5 Resolve -> 4/5 Result -> 5/5 Evidence -> Auto-Close)
CREATE OR REPLACE FUNCTION fn_advance_pic_report(
    p_chat_id       BIGINT,
    p_text          TEXT,
    p_photo_file_id TEXT
)
RETURNS TABLE (
    next_action          VARCHAR, -- 'ASK_NEXT', 'INVALID', 'COMPLETED'
    reply_text           TEXT,
    out_ticket_id        VARCHAR,
    out_group_chat_id    BIGINT,
    out_group_message_id BIGINT,
    out_customer_chat_id BIGINT,
    out_pic_name         VARCHAR,
    out_pic_username     VARCHAR,
    out_issue            TEXT,
    out_root_cause       TEXT,
    out_resolve          TEXT,
    out_result           TEXT
) AS $$
DECLARE
    v_sess   RECORD;
    v_pay    JSONB;
    v_tid    VARCHAR(32);
    v_pic    RECORD;
    v_ticket RECORD;
    v_clean  TEXT;
BEGIN
    SELECT * INTO v_sess FROM user_sessions WHERE chat_id = p_chat_id;
    IF NOT FOUND OR v_sess.step NOT LIKE 'PIC_%' THEN
        RETURN QUERY SELECT 'INVALID'::VARCHAR, 'Tidak ada sesi laporan aktif.'::TEXT,
            NULL::VARCHAR, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR,
            NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    v_pay   := v_sess.payload;
    v_tid   := v_pay->>'ticket_id';
    v_clean := TRIM(COALESCE(p_text, ''));

    -- Step 1: ISSUE
    IF v_sess.step = 'PIC_ISSUE' THEN
        IF LENGTH(v_clean) < 5 THEN
            RETURN QUERY SELECT 'INVALID'::VARCHAR, '⚠️ Mohon tulis ringkasan <b>Issue</b> yang jelas (minimal 5 karakter).'::TEXT,
                v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
            RETURN;
        END IF;
        UPDATE user_sessions
        SET step = 'PIC_ROOT_CAUSE', payload = v_pay || jsonb_build_object('issue', v_clean), updated_at = NOW()
        WHERE chat_id = p_chat_id;

        RETURN QUERY SELECT 'ASK_NEXT'::VARCHAR,
            ('🔍 <b>[2/5] Root Cause</b> — Tiket #' || v_tid || E'\nJelaskan akar penyebab gangguan jaringan yang ditemukan:')::TEXT,
            v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    -- Step 2: ROOT CAUSE
    IF v_sess.step = 'PIC_ROOT_CAUSE' THEN
        IF LENGTH(v_clean) < 5 THEN
            RETURN QUERY SELECT 'INVALID'::VARCHAR, '⚠️ Mohon tulis <b>Root Cause</b> yang jelas (minimal 5 karakter).'::TEXT,
                v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
            RETURN;
        END IF;
        UPDATE user_sessions
        SET step = 'PIC_RESOLVE', payload = v_pay || jsonb_build_object('root_cause', v_clean), updated_at = NOW()
        WHERE chat_id = p_chat_id;

        RETURN QUERY SELECT 'ASK_NEXT'::VARCHAR,
            ('🛠️ <b>[3/5] Resolve</b> — Tiket #' || v_tid || E'\nJelaskan langkah perbaikan / tindakan yang dilakukan:')::TEXT,
            v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    -- Step 3: RESOLVE
    IF v_sess.step = 'PIC_RESOLVE' THEN
        IF LENGTH(v_clean) < 5 THEN
            RETURN QUERY SELECT 'INVALID'::VARCHAR, '⚠️ Mohon tulis langkah <b>Resolve</b> yang jelas (minimal 5 karakter).'::TEXT,
                v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
            RETURN;
        END IF;
        UPDATE user_sessions
        SET step = 'PIC_RESULT', payload = v_pay || jsonb_build_object('resolve', v_clean), updated_at = NOW()
        WHERE chat_id = p_chat_id;

        RETURN QUERY SELECT 'ASK_NEXT'::VARCHAR,
            ('✅ <b>[4/5] Result</b> — Tiket #' || v_tid || E'\nJelaskan hasil akhir setelah perbaikan dilakukan:')::TEXT,
            v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    -- Step 4: RESULT
    IF v_sess.step = 'PIC_RESULT' THEN
        IF LENGTH(v_clean) < 5 THEN
            RETURN QUERY SELECT 'INVALID'::VARCHAR, '⚠️ Mohon tulis <b>Result</b> akhir yang jelas (minimal 5 karakter).'::TEXT,
                v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
            RETURN;
        END IF;
        UPDATE user_sessions
        SET step = 'PIC_EVIDENCE', payload = v_pay || jsonb_build_object('result', v_clean), updated_at = NOW()
        WHERE chat_id = p_chat_id;

        RETURN QUERY SELECT 'ASK_NEXT'::VARCHAR,
            ('📸 <b>[5/5] Evidence</b> — Tiket #' || v_tid || E'\nKirim <b>foto / screenshot bukti</b> perbaikan (monitoring, ping, dashboard, dll).\n<i>(Wajib kirim foto bukti, atau ketik <code>skip</code> jika memang tidak memungkinkan melampirkan gambar)</i>')::TEXT,
            v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
        RETURN;
    END IF;

    -- Step 5: EVIDENCE -> FINALIZE & AUTO-CLOSE
    IF v_sess.step = 'PIC_EVIDENCE' THEN
        IF COALESCE(p_photo_file_id, '') = '' AND LOWER(v_clean) NOT IN ('skip', '-', 'tidak ada') THEN
            RETURN QUERY SELECT 'INVALID'::VARCHAR,
                '📸 Mohon lampirkan <b>foto / screenshot Evidence</b> untuk menyelesaikan tiket (atau ketik <code>skip</code> jika tidak ada lampiran).'::TEXT,
                v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
            RETURN;
        END IF;

        SELECT * INTO v_pic FROM engineers WHERE telegram_user_id = p_chat_id AND is_active = TRUE;

        UPDATE tickets
        SET status            = 'CLOSED',
            resolved_at       = NOW(),
            closed_at         = NOW(),
            report_issue      = v_pay->>'issue',
            report_root_cause = v_pay->>'root_cause',
            report_resolve    = v_pay->>'resolve',
            report_result     = v_pay->>'result',
            evidence_file_id  = NULLIF(COALESCE(p_photo_file_id, ''), ''),
            evidence_caption  = NULLIF(v_clean, '')
        WHERE ticket_id = v_tid
          AND status = 'ASSIGNED'
        RETURNING * INTO v_ticket;

        UPDATE user_sessions SET step = 'IDLE', payload = '{}'::jsonb, updated_at = NOW() WHERE chat_id = p_chat_id;

        IF NOT FOUND THEN
            RETURN QUERY SELECT 'INVALID'::VARCHAR, 'Tiket ini sudah ditutup sebelumnya.'::TEXT,
                v_tid, NULL::BIGINT, NULL::BIGINT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::TEXT, NULL::TEXT, NULL::TEXT, NULL::TEXT;
            RETURN;
        END IF;

        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_chat_id,
            COALESCE(v_pic.role, 'PIC'),
            'TICKET_CLOSED_WITH_REPORT',
            v_tid,
            jsonb_build_object('has_evidence', (COALESCE(p_photo_file_id, '') <> ''), 'pic_name', COALESCE(v_pic.full_name, 'PIC'))
        );

        RETURN QUERY SELECT
            'COMPLETED'::VARCHAR,
            ('✅ Laporan penyelesaian tiket <b>#' || v_tid || E'</b> berhasil disimpan!\nStatus tiket otomatis ditutup (<b>CLOSED</b>) dan permintaan rating tim telah dikirim ke pelapor.')::TEXT,
            v_tid,
            (v_pay->>'group_chat_id')::BIGINT,
            (v_pay->>'group_message_id')::BIGINT,
            v_ticket.customer_chat_id,
            COALESCE(v_pic.full_name, 'PIC')::VARCHAR,
            COALESCE(v_pic.telegram_username, '')::VARCHAR,
            v_ticket.report_issue,
            v_ticket.report_root_cause,
            v_ticket.report_resolve,
            v_ticket.report_result;
        RETURN;
    END IF;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_start_pic_report(VARCHAR, BIGINT, BIGINT, BIGINT) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_advance_pic_report(BIGINT, TEXT, TEXT) TO netops_bot;
