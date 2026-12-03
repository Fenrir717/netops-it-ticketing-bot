#!/usr/bin/env bash
# ==============================================================================
# Auto-Generator .env Produksi Proxmox (ISO/IEC 27001:2022 A.5.17)
# Membuat .env dengan secret acak kuat (openssl rand -hex) dan chmod 600.
# Jalankan di VM Proxmox: bash scripts/init-prod-env.sh
# ==============================================================================
set -euo pipefail

if [ -f ".env" ]; then
    echo "[SKIP] File .env sudah ada. Hapus atau backup terlebih dahulu jika ingin generate ulang."
    exit 1
fi

if ! command -v openssl >/dev/null 2>&1; then
    echo "[ERROR] openssl tidak ditemukan. Install terlebih dahulu: sudo apt install -y openssl"
    exit 1
fi

PG_PASS=$(openssl rand -hex 20)
BOT_DB_PASS=$(openssl rand -hex 20)
N8N_KEY=$(openssl rand -hex 32)
ADMIN_PASS=$(openssl rand -hex 16)

cp .env.example .env
sed -i "s|CHANGE_ME_STRONG_ADMIN_PASSWORD|${PG_PASS}|g" .env
sed -i "s|CHANGE_ME_STRONG_BOT_PASSWORD|${BOT_DB_PASS}|g" .env
sed -i "s|CHANGE_ME_64_HEX_CHARACTERS_ENCRYPTION_KEY|${N8N_KEY}|g" .env
sed -i "s|CHANGE_ME_ADMIN_PANEL_PASSWORD|${ADMIN_PASS}|g" .env

chmod 600 .env

echo "=================================================================="
echo "[OK] File .env produksi berhasil dibuat dengan permission 600."
echo ""
echo "Credential Admin Console (simpan di Password Vault kantor):"
echo "  Username : admin"
echo "  Password : ${ADMIN_PASS}"
echo ""
echo "Langkah selanjutnya:"
echo "  1. Edit .env dan isi TELEGRAM_BOT_TOKEN & TELEGRAM_ENGINEER_GROUP_ID"
echo "  2. Backup N8N_ENCRYPTION_KEY dari .env ke Password Vault perusahaan"
echo "  3. Jalankan: docker compose up -d --build"
echo "=================================================================="
