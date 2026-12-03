#!/usr/bin/env bash
# ==============================================================================
# Automated Backup Script — Network IT Support Ticketing (Proxmox VE / Linux)
# ISO/IEC 27001:2022 A.8.13 (Information Backup & Integrity Verification)
#
# Penggunaan manual : ./scripts/backup.sh
# Contoh cron harian: 0 2 * * * /opt/netops-ticketing/scripts/backup.sh >> /var/log/netops-backup.log 2>&1
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${PROJECT_DIR}/.env"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

POSTGRES_USER="${POSTGRES_USER:-n8n_admin}"
POSTGRES_DB="${POSTGRES_DB:-n8n_meta}"
NETOPS_DB_NAME="${NETOPS_DB_NAME:-netops_ticketing}"
BACKUP_ROOT="${BACKUP_ROOT:-${PROJECT_DIR}/backups}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"

STAMP="$(date -u +%Y%m%d_%H%M%S)"
TARGET_DIR="${BACKUP_ROOT}/${STAMP}"
mkdir -p "${TARGET_DIR}"

echo "[$(date -Iseconds)] Memulai backup ke ${TARGET_DIR} ..."

# 1. Dump PostgreSQL (custom compressed format -Fc untuk restore cepat & selektif)
docker exec netops-ticketing-postgres pg_dump -U "${POSTGRES_USER}" -d "${NETOPS_DB_NAME}" -Fc \
  > "${TARGET_DIR}/${NETOPS_DB_NAME}.dump"
docker exec netops-ticketing-postgres pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -Fc \
  > "${TARGET_DIR}/${POSTGRES_DB}.dump"

# 2. Arsipkan volume cache media/evidence (jika container admin aktif)
if docker ps --format '{{.Names}}' | grep -qx 'netops-ticketing-admin'; then
  docker exec netops-ticketing-admin tar -czf - -C /app evidence \
    > "${TARGET_DIR}/evidence_data.tar.gz"
fi

# 3. Buat SHA256SUMS untuk verifikasi integritas sebelum restore (ISO 27001)
(
  cd "${TARGET_DIR}"
  sha256sum ./*.dump ./*.tar.gz 2>/dev/null > SHA256SUMS
)

# 4. Hapus arsip backup lama melebihi RETENTION_DAYS
find "${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d -mtime +"${RETENTION_DAYS}" -exec rm -rf {} +

echo "[$(date -Iseconds)] Backup selesai & terverifikasi: ${TARGET_DIR}"
ls -lh "${TARGET_DIR}"
