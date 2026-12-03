-- ==============================================================================
-- Migration 02: Engineer Self-Registration (/daftar + Lead Approval) & Admin UI
-- ISO/IEC 27001:2022:
--   - A.5.15 / A.5.18 : Maker-Checker Onboarding Approval & RBAC
--   - A.6.5           : Soft-delete Offboarding (is_active = FALSE)
--   - A.8.15          : Immutable Append-Only Audit Logs for all admin actions
-- ==============================================================================

CREATE TABLE IF NOT EXISTS engineer_requests (
    request_id        SERIAL PRIMARY KEY,
    telegram_user_id  BIGINT NOT NULL,
    telegram_username VARCHAR(64),
    full_name         VARCHAR(120) NOT NULL,
    site_code         VARCHAR(16) NOT NULL REFERENCES sites(site_code),
    status            VARCHAR(16) NOT NULL DEFAULT 'PENDING'
                      CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED')),
    assigned_role     VARCHAR(16),
    reviewed_by       VARCHAR(120),
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    reviewed_at       TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_eng_req_status ON engineer_requests(status, created_at DESC);

-- Fungsi 3: Pengajuan Pendaftaran Engineer (/daftar) -> kirim ke LEAD aktif
CREATE OR REPLACE FUNCTION fn_request_engineer_registration(
    p_tg_id      BIGINT,
    p_username   VARCHAR,
    p_full_name  VARCHAR,
    p_site_code  VARCHAR
)
RETURNS TABLE (
    result_code     VARCHAR,
    message         TEXT,
    out_request_id  INTEGER,
    out_site_name   VARCHAR,
    out_lead_tg_id  BIGINT
) AS $$
DECLARE
    v_site_name  VARCHAR(100);
    v_req_id     INTEGER;
    v_lead_tg_id BIGINT;
BEGIN
    IF EXISTS (SELECT 1 FROM engineers WHERE telegram_user_id = p_tg_id AND is_active = TRUE) THEN
        RETURN QUERY SELECT
            'ALREADY_ENGINEER'::VARCHAR,
            'Akun Telegram Anda sudah terdaftar sebagai Network Engineer aktif.'::TEXT,
            NULL::INTEGER, NULL::VARCHAR, NULL::BIGINT;
        RETURN;
    END IF;

    IF EXISTS (SELECT 1 FROM engineer_requests WHERE telegram_user_id = p_tg_id AND status = 'PENDING') THEN
        RETURN QUERY SELECT
            'ALREADY_PENDING'::VARCHAR,
            'Pengajuan pendaftaran Anda sedang menunggu persetujuan Lead NetOps.'::TEXT,
            NULL::INTEGER, NULL::VARCHAR, NULL::BIGINT;
        RETURN;
    END IF;

    SELECT site_name INTO v_site_name FROM sites WHERE site_code = p_site_code AND is_active = TRUE;
    IF v_site_name IS NULL THEN
        RETURN QUERY SELECT 'INVALID_SITE'::VARCHAR, 'Lokasi kantor tidak valid.'::TEXT, NULL::INTEGER, NULL::VARCHAR, NULL::BIGINT;
        RETURN;
    END IF;

    INSERT INTO engineer_requests (telegram_user_id, telegram_username, full_name, site_code, status)
    VALUES (p_tg_id, COALESCE(NULLIF(p_username, ''), 'no_username'), p_full_name, p_site_code, 'PENDING')
    RETURNING request_id INTO v_req_id;

    INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
    VALUES (
        p_tg_id, 'APPLICANT', 'ENGINEER_REG_REQUESTED',
        jsonb_build_object('request_id', v_req_id, 'site_code', p_site_code, 'username', p_username)
    );

    -- Ambil Lead aktif pertama (atau semua Lead via query terpisah)
    SELECT telegram_user_id INTO v_lead_tg_id
    FROM engineers
    WHERE role = 'LEAD' AND is_active = TRUE
    ORDER BY id ASC
    LIMIT 1;

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        'Pengajuan berhasil dikirim ke Lead NetOps untuk persetujuan.'::TEXT,
        v_req_id, v_site_name, v_lead_tg_id;
END;
$$ LANGUAGE plpgsql;

-- Fungsi 4: Atomic Approval / Reject oleh Lead (Maker-Checker)
CREATE OR REPLACE FUNCTION fn_review_engineer_request(
    p_request_id      INTEGER,
    p_reviewer_tg_id  BIGINT,
    p_decision        VARCHAR, -- 'APPROVE' atau 'REJECT'
    p_role            VARCHAR DEFAULT 'L1'
)
RETURNS TABLE (
    result_code        VARCHAR,
    message            TEXT,
    out_applicant_id   BIGINT,
    out_applicant_name VARCHAR,
    out_applicant_user VARCHAR,
    out_site_code      VARCHAR,
    out_site_name      VARCHAR,
    out_assigned_role  VARCHAR,
    out_reviewer_name  VARCHAR
) AS $$
DECLARE
    v_lead RECORD;
    v_req  RECORD;
    v_site VARCHAR(100);
BEGIN
    SELECT * INTO v_lead
    FROM engineers
    WHERE telegram_user_id = p_reviewer_tg_id AND role = 'LEAD' AND is_active = TRUE;

    IF NOT FOUND THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
        VALUES (p_reviewer_tg_id, 'UNKNOWN', 'ENGINEER_APPROVAL_DENIED', jsonb_build_object('request_id', p_request_id));

        RETURN QUERY SELECT
            'UNAUTHORIZED'::VARCHAR, 'Hanya Lead NetOps aktif yang berhak menyetujui pendaftaran.'::TEXT,
            NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR;
        RETURN;
    END IF;

    UPDATE engineer_requests
    SET status = CASE WHEN p_decision = 'APPROVE' THEN 'APPROVED' ELSE 'REJECTED' END,
        assigned_role = CASE WHEN p_decision = 'APPROVE' THEN p_role ELSE NULL END,
        reviewed_by = v_lead.full_name || ' (@' || v_lead.telegram_username || ')',
        reviewed_at = NOW()
    WHERE request_id = p_request_id
      AND status = 'PENDING'
    RETURNING * INTO v_req;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'ALREADY_REVIEWED'::VARCHAR, 'Permintaan ini sudah diproses sebelumnya.'::TEXT,
            NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, v_lead.full_name;
        RETURN;
    END IF;

    SELECT site_name INTO v_site FROM sites WHERE site_code = v_req.site_code;

    IF p_decision = 'APPROVE' THEN
        INSERT INTO engineers (telegram_user_id, telegram_username, full_name, site_code, role, is_active)
        VALUES (v_req.telegram_user_id, COALESCE(v_req.telegram_username, 'engineer'), v_req.full_name, v_req.site_code, p_role, TRUE)
        ON CONFLICT (telegram_user_id) DO UPDATE
        SET telegram_username = EXCLUDED.telegram_username,
            full_name = EXCLUDED.full_name,
            site_code = EXCLUDED.site_code,
            role = EXCLUDED.role,
            is_active = TRUE,
            updated_at = NOW();

        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
        VALUES (
            p_reviewer_tg_id, 'LEAD', 'ENGINEER_APPROVED',
            jsonb_build_object('request_id', p_request_id, 'new_engineer_tg_id', v_req.telegram_user_id, 'site_code', v_req.site_code, 'role', p_role)
        );
    ELSE
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
        VALUES (
            p_reviewer_tg_id, 'LEAD', 'ENGINEER_REJECTED',
            jsonb_build_object('request_id', p_request_id, 'applicant_tg_id', v_req.telegram_user_id, 'site_code', v_req.site_code)
        );
    END IF;

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        CASE WHEN p_decision = 'APPROVE' THEN 'Engineer disetujui & langsung aktif.' ELSE 'Pengajuan pendaftaran ditolak.' END::TEXT,
        v_req.telegram_user_id, v_req.full_name, v_req.telegram_username, v_req.site_code, v_site, p_role, v_lead.full_name;
END;
$$ LANGUAGE plpgsql;

-- Grants untuk bot n8n & Internal Admin Panel (tetap append-only pada audit_logs!)
GRANT SELECT, INSERT, UPDATE ON engineer_requests TO netops_bot;
GRANT USAGE, SELECT ON SEQUENCE engineer_requests_request_id_seq TO netops_bot;
GRANT INSERT, UPDATE ON engineers TO netops_bot;
GRANT UPDATE ON sites TO netops_bot;
GRANT USAGE, SELECT ON SEQUENCE engineers_id_seq TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_request_engineer_registration(BIGINT, VARCHAR, VARCHAR, VARCHAR) TO netops_bot;
GRANT EXECUTE ON FUNCTION fn_review_engineer_request(INTEGER, BIGINT, VARCHAR, VARCHAR) TO netops_bot;
