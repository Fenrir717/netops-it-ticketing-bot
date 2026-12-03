-- ==============================================================================
-- Contoh Seed Data Network Engineer untuk 3 Lokasi Kantor NetOps
-- Cara cek telegram_user_id kamu: chat ke @userinfobot di Telegram.
-- Jalankan perintah ini setelah container postgres menyala:
--   docker exec -i netops-ticketing-postgres psql -U n8n_admin -d netops_ticketing < db/seed-dev-engineers.sql
-- ==============================================================================

-- Ganti angka telegram_user_id, username (tanpa @), dan nama sesuai akun uji coba kamu!
INSERT INTO engineers (telegram_user_id, telegram_username, full_name, site_code, role, is_active) VALUES
    (111111111, 'pic_area_1',      'PIC Area 1', 'GENERAL', 'PIC', TRUE),
    (222222222, 'pic_area_2',      'PIC Area 2', 'GENERAL', 'PIC', TRUE),
    (444444444, 'lead_netsupport', 'Lead Network IT Support', 'GENERAL', 'LEAD', TRUE)
ON CONFLICT (telegram_user_id) DO UPDATE
SET telegram_username = EXCLUDED.telegram_username,
    full_name = EXCLUDED.full_name,
    site_code = EXCLUDED.site_code,
    role = EXCLUDED.role,
    is_active = EXCLUDED.is_active,
    updated_at = NOW();
