-- ==============================================================================
-- Migration 05: Simplify RBAC Roles to 2 Roles Only ('PIC' and 'LEAD')
-- ==============================================================================

ALTER TABLE engineers DROP CONSTRAINT IF EXISTS engineers_role_check;

UPDATE engineers SET role = 'PIC' WHERE role IN ('L1', 'L2');
UPDATE engineer_requests SET assigned_role = 'PIC' WHERE assigned_role IN ('L1', 'L2');

ALTER TABLE engineers ADD CONSTRAINT engineers_role_check CHECK (role IN ('PIC', 'LEAD'));

-- Perbarui default p_role pada fn_review_engineer_request menjadi 'PIC'
CREATE OR REPLACE FUNCTION fn_review_engineer_request(
    p_request_id      INTEGER,
    p_reviewer_tg_id  BIGINT,
    p_decision        VARCHAR,
    p_role            VARCHAR DEFAULT 'PIC'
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
    v_role VARCHAR(16);
BEGIN
    v_role := CASE WHEN UPPER(COALESCE(p_role, 'PIC')) = 'LEAD' THEN 'LEAD' ELSE 'PIC' END;

    SELECT * INTO v_lead
    FROM engineers
    WHERE telegram_user_id = p_reviewer_tg_id AND role = 'LEAD' AND is_active = TRUE;

    IF NOT FOUND THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
        VALUES (p_reviewer_tg_id, 'UNKNOWN', 'ENGINEER_APPROVAL_DENIED', jsonb_build_object('request_id', p_request_id));

        RETURN QUERY SELECT
            'UNAUTHORIZED'::VARCHAR, 'Hanya Lead aktif yang berhak menyetujui pendaftaran PIC.'::TEXT,
            NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR, NULL::VARCHAR;
        RETURN;
    END IF;

    UPDATE engineer_requests
    SET status = CASE WHEN p_decision = 'APPROVE' THEN 'APPROVED' ELSE 'REJECTED' END,
        assigned_role = CASE WHEN p_decision = 'APPROVE' THEN v_role ELSE NULL END,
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
        VALUES (v_req.telegram_user_id, COALESCE(v_req.telegram_username, 'pic'), v_req.full_name, v_req.site_code, v_role, TRUE)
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
            jsonb_build_object('request_id', p_request_id, 'new_pic_tg_id', v_req.telegram_user_id, 'role', v_role)
        );
    ELSE
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
        VALUES (
            p_reviewer_tg_id, 'LEAD', 'ENGINEER_REJECTED',
            jsonb_build_object('request_id', p_request_id, 'applicant_tg_id', v_req.telegram_user_id)
        );
    END IF;

    RETURN QUERY SELECT
        'SUCCESS'::VARCHAR,
        CASE WHEN p_decision = 'APPROVE' THEN 'PIC disetujui & langsung aktif.' ELSE 'Pengajuan pendaftaran ditolak.' END::TEXT,
        v_req.telegram_user_id, v_req.full_name, v_req.telegram_username, v_req.site_code, v_site, v_role, v_lead.full_name;
END;
$$ LANGUAGE plpgsql;
