#!/usr/bin/env bash
# ==============================================================================
# Disaster Recovery / Restore Script — Network IT Support Ticketing (Proxmox VE)
# ISO/IEC 27001:2022 A.8.13 & A.5.30 (ICT Readiness for Business Continuity)
#
# Penggunaan: ./scripts/restore.sh <path-folder-backup>
# Contoh    : ./scripts/restore.sh ./backups/20261124_020000
# ==============================================================================
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Penggunaan: $0 <path-folder-backup>"
  exit 1
fi

BACKUP_DIR="$1"
if [[ ! -d "${BACKUP_DIR}" ]]; then
  echo "Error: folder backup tidak ditemukan: ${BACKUP_DIR}"
  exit 1
fi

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

# 1. Verifikasi integritas checksum SHA256
if [[ -f "${BACKUP_DIR}/SHA256SUMS" ]]; then
  echo "[1/4] Memverifikasi checksum integritas SHA256..."
  (cd "${BACKUP_DIR}" && sha256sum -c SHA256SUMS)
else
  echo "Peringatan: SHA256SUMS tidak ditemukan di ${BACKUP_DIR}, melewati cek integritas."
fi

echo "PERINGATAN: Proses restore akan menimpa database ${NETOPS_DB_NAME}, ${POSTGRES_DB}, dan media evidence."
read -r -p "Ketik 'RESTORE' untuk melanjutkan: " CONFIRM
if [[ "${CONFIRM}" != "RESTORE" ]]; then
  echo "Restore dibatalkan."
  exit 0
fi

# 2. Hentikan n8n & admin-panel sementara agar tidak ada koneksi aktif ke DB
echo "[2/4] Menghentikan n8n & admin-panel sementara..."
docker compose -f "${PROJECT_DIR}/docker-compose.yml" stop n8n admin-panel

# 3. Restore kedua database PostgreSQL
echo "[3/4] Melakukan restore PostgreSQL (${NETOPS_DB_NAME} & ${POSTGRES_DB})..."
docker exec -i netops-ticketing-postgres pg_restore -U "${POSTGRES_USER}" -d "${NETOPS_DB_NAME}" --clean --if-exists --no-owner \
  < "${BACKUP_DIR}/${NETOPS_DB_NAME}.dump"
docker exec -i netops-ticketing-postgres pg_restore -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --clean --if-exists --no-owner \
  < "${BACKUP_DIR}/${POSTGRES_DB}.dump"

# 4. Start kembali layanan & restore arsip evidence jika ada
echo "[4/4] Menyalakan layanan & memulihkan cache evidence..."
docker compose -f "${PROJECT_DIR}/docker-compose.yml" start n8n admin-panel
if [[ -f "${BACKUP_DIR}/evidence_data.tar.gz" ]]; then
  sleep 2
  docker exec -i netops-ticketing-admin tar -xzf - -C /app < "${BACKUP_DIR}/evidence_data.tar.gz"
fi

echo "[$(date -Iseconds)] Restore selesai. Jalankan pengecekan /healthz pada admin-panel & n8n."
