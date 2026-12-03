-- ==============================================================================
-- Migration 03: Simplified Chat Flow (Auto-Close + Rating & Feedback)
-- ==============================================================================

-- 1. Tambah site default GENERAL untuk tiket yang tidak menyebut lokasi spesifik
INSERT INTO sites (site_code, site_name, city, address) VALUES
    ('GENERAL', 'Umum / Auto', 'Semua Lokasi', 'Deteksi otomatis dari pesan pelapor')
ON CONFLICT (site_code) DO NOTHING;

-- 2. Tambah kolom rating (1-5) dan feedback opsional pada tabel tickets
ALTER TABLE tickets
    ADD COLUMN IF NOT EXISTS rating SMALLINT CHECK (rating BETWEEN 1 AND 5),
    ADD COLUMN IF NOT EXISTS feedback TEXT;

-- 3. Perbarui fn_claim_ticket: tetap RBAC aktif + Atomic Lock, izinkan claim tiket GENERAL oleh semua engineer aktif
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
    v_eng    RECORD;
    v_ticket RECORD;
    v_site   VARCHAR(100);
BEGIN
    -- 1. Cek RBAC Engineer Aktif (A.5.15 / A.5.18)
    SELECT * INTO v_eng
    FROM engineers
    WHERE telegram_user_id = p_engineer_tg_id
      AND is_active = TRUE;

    IF NOT FOUND THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (p_engineer_tg_id, 'UNKNOWN', 'CLAIM_DENIED_UNAUTHORIZED', p_ticket_id, '{}'::jsonb);

        RETURN QUERY SELECT
            'UNAUTHORIZED'::VARCHAR, 'Akses ditolak: Anda tidak terdaftar sebagai Network Engineer aktif.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR;
        RETURN;
    END IF;

    -- 2. Cek keberadaan tiket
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

    -- 3. ATOMIC LOCKING: Hanya sukses jika status masih OPEN atau ESCALATED
    UPDATE tickets
    SET status = 'ASSIGNED',
        assigned_engineer_id = v_eng.id,
        claimed_at = NOW()
    WHERE ticket_id = p_ticket_id
      AND status IN ('OPEN', 'ESCALATED')
    RETURNING * INTO v_ticket;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'ALREADY_CLAIMED'::VARCHAR, 'Tiket ini sudah diambil oleh engineer lain atau sudah selesai.'::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, v_eng.full_name, v_eng.telegram_username;
        RETURN;
    END IF;

    SELECT site_name INTO v_site FROM sites WHERE site_code = v_ticket.site_code;

    -- 4. Catat Immutable Audit Log
    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (
        p_engineer_tg_id, v_eng.role, 'TICKET_CLAIMED', p_ticket_id,
        jsonb_build_object('engineer_name', v_eng.full_name, 'engineer_site', v_eng.site_code)
    );

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR, 'Tiket berhasil diambil.'::TEXT,
        v_ticket.ticket_id, v_ticket.customer_chat_id, v_ticket.customer_username, v_ticket.customer_name,
        v_ticket.site_code, v_site, v_ticket.category, v_ticket.description,
        v_ticket.group_message_id, v_eng.full_name, v_eng.telegram_username;
END;
$$ LANGUAGE plpgsql;

-- 4. Fungsi Rating Pelapor (1-5 bintang) + Catat Audit Log
CREATE OR REPLACE FUNCTION fn_rate_ticket(
    p_ticket_id         VARCHAR,
    p_customer_chat_id  BIGINT,
    p_rating            SMALLINT
)
RETURNS TABLE (
    result_code   VARCHAR,
    out_ticket_id VARCHAR,
    out_rating    SMALLINT
) AS $$
DECLARE
    v_updated VARCHAR(32);
BEGIN
    UPDATE tickets
    SET rating = p_rating
    WHERE ticket_id = p_ticket_id
      AND customer_chat_id = p_customer_chat_id
      AND status = 'CLOSED'
    RETURNING ticket_id INTO v_updated;

    IF v_updated IS NULL THEN
        RETURN QUERY SELECT 'NOT_FOUND'::VARCHAR, p_ticket_id, p_rating;
        RETURN;
    END IF;

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
    VALUES (p_customer_chat_id, 'CUSTOMER', 'TICKET_RATED', v_updated, jsonb_build_object('rating', p_rating));

    RETURN QUERY SELECT 'SUCCESS'::VARCHAR, v_updated, p_rating;
END;
$$ LANGUAGE plpgsql;

GRANT EXECUTE ON FUNCTION fn_rate_ticket(VARCHAR, BIGINT, SMALLINT) TO netops_bot;
