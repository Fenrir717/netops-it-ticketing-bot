#!/bin/sh
set -e

echo "[ISO 27001 Init] Membuat database ${NETOPS_DB_NAME} dan least-privilege role ${NETOPS_DB_USER}..."

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${NETOPS_DB_USER}') THEN
            CREATE ROLE ${NETOPS_DB_USER} LOGIN PASSWORD '${NETOPS_DB_PASSWORD}';
        END IF;
    END
    \$\$;

    SELECT 'CREATE DATABASE ${NETOPS_DB_NAME}'
    WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${NETOPS_DB_NAME}')\gexec
EOSQL

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -v netops_user="${NETOPS_DB_USER}" \
    -f /docker-entrypoint-initdb.d/schema.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/02-onboarding-and-admin.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/03-simple-flow-and-rating.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/04-pic-incident-report.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/05-simplify-roles-pic-lead.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/06-status-and-followup.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/07-single-active-ticket.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/08-relay-chat.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/09-scale-concurrency-hardening.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/10-smart-intent-queue-notes.sql.tmpl

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
    -f /docker-entrypoint-initdb.d/11-itil-pending-kb-repeat.sql.tmpl

# Sinkronkan TELEGRAM_ENGINEER_GROUP_ID & SLA_CLAIM_MINUTES dari .env ke tabel bot_config saat init awal
if [ -n "${TELEGRAM_ENGINEER_GROUP_ID}" ]; then
    psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
        -c "UPDATE bot_config SET value = '${TELEGRAM_ENGINEER_GROUP_ID}' WHERE key = 'engineer_group_id';"
fi
if [ -n "${SLA_CLAIM_MINUTES}" ]; then
    psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$NETOPS_DB_NAME" \
        -c "UPDATE bot_config SET value = '${SLA_CLAIM_MINUTES}' WHERE key = 'sla_claim_minutes';"
fi

echo "[ISO 27001 Init] Inisialisasi schema, onboarding, & append-only audit_logs selesai."
