-- ==============================================================================
-- Enterprise Network Support Ticketing Schema (PostgreSQL 16)
-- Standar Kepatuhan: ISO/IEC 27001:2022
--   - A.5.15 / A.5.18 : RBAC Engineer berbasis Telegram User ID & Lokasi Site
--   - A.5.34          : Data Minimization & Retensi PII
--   - A.8.15          : Immutable / Append-Only Audit Logs
-- ==============================================================================

-- 1. Konfigurasi Non-Rahasia Bot (agar n8n tetap memblokir akses $env di node — ISO 27001 A.5.17)
CREATE TABLE IF NOT EXISTS bot_config (
    key   VARCHAR(64) PRIMARY KEY,
    value TEXT NOT NULL
);

INSERT INTO bot_config (key, value) VALUES
    ('engineer_group_id', '-1000000000000'),
    ('sla_claim_minutes', '10')
ON CONFLICT (key) DO NOTHING;

-- 2. Master Lokasi Kantor NetOps (Dinamis - bisa ditambah/ubah tanpa ubah workflow n8n)
CREATE TABLE IF NOT EXISTS sites (
    site_code        VARCHAR(16) PRIMARY KEY,
    site_name        VARCHAR(100) NOT NULL,
    city             VARCHAR(64) NOT NULL,
    address          TEXT,
    telegram_topic_id BIGINT, -- Opsional: isi jika Group Engineer mengaktifkan Forum Topics per site
    is_active        BOOLEAN NOT NULL DEFAULT TRUE,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Seed 3 Lokasi Kantor NetOps
INSERT INTO sites (site_code, site_name, city, address) VALUES
    ('YOG-PQ', 'HQ Office (Imogiri)', 'Yogyakarta / Bantul', 'Jl. Imogiri Barat No. 4, Salakan, Bangunharjo, Sewon, Bantul, DIY 55188'),
    ('YOG-CH', 'NetOps CH (Sleman)', 'Sleman, Yogyakarta', 'Kantor NetOps CH, Kabupaten Sleman, DIY'),
    ('JKT-HQ', 'NetOps HQ (Jakarta)', 'Jakarta Selatan', 'Cibis Nine Tower 9 Lt. 8, Jl. Raya Cilandak KKO No. 2, Jakarta Selatan 12560')
ON CONFLICT (site_code) DO NOTHING;

-- 2. RBAC Whitelist Network Engineer (A.5.15 & A.6.5 Offboarding)
CREATE TABLE IF NOT EXISTS engineers (
    id                 SERIAL PRIMARY KEY,
    telegram_user_id   BIGINT UNIQUE NOT NULL,
    telegram_username  VARCHAR(64) NOT NULL,
    full_name          VARCHAR(120) NOT NULL,
    site_code          VARCHAR(16) NOT NULL REFERENCES sites(site_code),
    role               VARCHAR(16) NOT NULL CHECK (role IN ('L1', 'L2', 'LEAD')),
    is_active          BOOLEAN NOT NULL DEFAULT TRUE,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_engineers_site_active ON engineers(site_code, is_active);

-- 3. Tabel Tiket Utama
CREATE SEQUENCE IF NOT EXISTS ticket_daily_seq START 1;

CREATE TABLE IF NOT EXISTS tickets (
    ticket_id             VARCHAR(32) PRIMARY KEY,
    customer_chat_id      BIGINT NOT NULL,
    customer_username     VARCHAR(64),
    customer_name         VARCHAR(120) NOT NULL,
    site_code             VARCHAR(16) NOT NULL REFERENCES sites(site_code),
    category              VARCHAR(64) NOT NULL,
    description           TEXT NOT NULL,
    status                VARCHAR(20) NOT NULL DEFAULT 'OPEN'
                          CHECK (status IN ('OPEN', 'ASSIGNED', 'RESOLVED', 'CLOSED', 'ESCALATED')),
    assigned_engineer_id  INTEGER REFERENCES engineers(id),
    group_message_id      BIGINT,
    sla_deadline          TIMESTAMPTZ NOT NULL,
    rca_summary           TEXT,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    claimed_at            TIMESTAMPTZ,
    resolved_at           TIMESTAMPTZ,
    closed_at             TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_tickets_status_sla ON tickets(status, sla_deadline);
CREATE INDEX IF NOT EXISTS idx_tickets_site ON tickets(site_code, status);
CREATE INDEX IF NOT EXISTS idx_tickets_customer ON tickets(customer_chat_id, status);

-- 4. State Machine Sesi Chat Telegram (Multi-step Form Intake)
CREATE TABLE IF NOT EXISTS user_sessions (
    chat_id     BIGINT PRIMARY KEY,
    step        VARCHAR(32) NOT NULL DEFAULT 'IDLE',
    payload     JSONB NOT NULL DEFAULT '{}'::jsonb,
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 5. Immutable / Append-Only Audit Trail (ISO 27001 A.8.15)
CREATE TABLE IF NOT EXISTS audit_logs (
    log_id             BIGSERIAL PRIMARY KEY,
    occurred_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actor_telegram_id  BIGINT NOT NULL,
    actor_role         VARCHAR(32) NOT NULL,
    action             VARCHAR(64) NOT NULL,
    ticket_id          VARCHAR(32),
    metadata           JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_ticket ON audit_logs(ticket_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_audit_logs_action ON audit_logs(action, occurred_at);

-- ==============================================================================
-- Atomic Stored Functions (Anti Race-Condition & Single-Transaction Audit)
-- ==============================================================================

-- Fungsi 1: Buat Tiket Baru + Catat Audit Log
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
    v_ticket_id  VARCHAR(32);
    v_site_name  VARCHAR(100);
    v_sla        TIMESTAMPTZ;
    v_open_count INTEGER;
BEGIN
    -- Rate limit: maksimal 3 tiket OPEN per user untuk mencegah spam/DoS (A.8.6)
    SELECT COUNT(*) INTO v_open_count
    FROM tickets
    WHERE customer_chat_id = p_customer_chat_id
      AND status IN ('OPEN', 'ESCALATED');

    IF v_open_count >= 3 THEN
        RAISE EXCEPTION 'RATE_LIMIT_EXCEEDED: Anda masih memiliki 3 tiket aktif yang menunggu penanganan.';
    END IF;

    SELECT site_name INTO v_site_name
    FROM sites
    WHERE site_code = p_site_code AND is_active = TRUE;

    IF v_site_name IS NULL THEN
        RAISE EXCEPTION 'INVALID_SITE: Kode lokasi % tidak valid atau nonaktif.', p_site_code;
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

-- Fungsi 2: Atomic Claim Tiket oleh Engineer (RBAC + Cek Lokasi + Anti Double-Claim)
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

    -- 2. Cek keberadaan tiket & kecocokan lokasi (L2/LEAD boleh cross-site cover)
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

    IF v_eng.site_code <> v_ticket.site_code AND v_eng.role NOT IN ('L2', 'LEAD') THEN
        INSERT INTO audit_logs (actor_telegram_id, actor_role, action, ticket_id, metadata)
        VALUES (
            p_engineer_tg_id, v_eng.role, 'CLAIM_DENIED_WRONG_SITE', p_ticket_id,
            jsonb_build_object('engineer_site', v_eng.site_code, 'ticket_site', v_ticket.site_code)
        );

        RETURN QUERY SELECT
            'WRONG_SITE'::VARCHAR,
            ('Tiket ini khusus area ' || v_ticket.site_name || '. Anda terdaftar di site ' || v_eng.site_code || '.')::TEXT,
            p_ticket_id, NULL::BIGINT, NULL::VARCHAR, NULL::VARCHAR, v_ticket.site_code, v_ticket.site_name,
            NULL::VARCHAR, NULL::TEXT, NULL::BIGINT, v_eng.full_name, v_eng.telegram_username;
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

-- ==============================================================================
-- LEAST-PRIVILEGE GRANTS (ISO/IEC 27001 A.5.15 & A.8.15 Immutable Audit Log)
-- ==============================================================================
REVOKE ALL ON DATABASE netops_ticketing FROM PUBLIC;
GRANT CONNECT ON DATABASE netops_ticketing TO :netops_user;
GRANT USAGE ON SCHEMA public TO :netops_user;

-- Hak baca master data
GRANT SELECT ON bot_config, sites, engineers TO :netops_user;

-- Hak operasional tiket & sesi
GRANT SELECT, INSERT, UPDATE ON tickets, user_sessions TO :netops_user;
GRANT USAGE, SELECT ON SEQUENCE ticket_daily_seq TO :netops_user;

-- STRICT APPEND-ONLY pada audit_logs (DILARANG UPDATE / DELETE / TRUNCATE!)
REVOKE ALL ON audit_logs FROM :netops_user;
GRANT INSERT, SELECT ON audit_logs TO :netops_user;
GRANT USAGE, SELECT ON SEQUENCE audit_logs_log_id_seq TO :netops_user;

-- Hak eksekusi stored functions
GRANT EXECUTE ON FUNCTION fn_create_ticket(BIGINT, VARCHAR, VARCHAR, VARCHAR, VARCHAR, TEXT, INTEGER) TO :netops_user;
GRANT EXECUTE ON FUNCTION fn_claim_ticket(VARCHAR, BIGINT) TO :netops_user;
