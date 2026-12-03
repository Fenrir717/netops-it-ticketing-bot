# ==============================================================================
# Helper: Sinkronisasi Workflow 01 (Long Polling Mode) ke n8n Lokal
# Jalankan SEKALI besok setelah Docker Desktop menyala & `docker compose up -d --build --remove-orphans`
# ==============================================================================
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

Write-Host "[1/4] Menyalin workflow Long Polling ke container..."
docker cp "$root\workflows\01_netops_ticketing_main.json" netops-ticketing-admin:/tmp/wf01.json

Write-Host "[2/4] Menyuntikkan credential n8n & membuat SQL sinkronisasi UTF-8..."
@'
import json
with open('/tmp/wf01.json', 'r', encoding='utf-8') as f:
    wf = json.load(f)
tg_cred = {'telegramApi': {'id': 'FW7tCU6Mok6YIFQ2', 'name': 'Telegram account'}}
pg_cred = {'postgres': {'id': 'oJ4VryRkP5F7ljl1', 'name': 'Postgres account'}}
for n in wf['nodes']:
    t = n.get('type')
    if t in ('n8n-nodes-base.telegram', 'n8n-nodes-base.telegramTrigger'):
        n['credentials'] = tg_cred
    elif t == 'n8n-nodes-base.postgres':
        n['credentials'] = pg_cred
nodes_s = json.dumps(wf['nodes'], ensure_ascii=False)
conns_s = json.dumps(wf['connections'], ensure_ascii=False)
tag = 'wfjson99'
sql = (
    f"UPDATE workflow_entity SET nodes = ${tag}${nodes_s}${tag}$::json, "
    f"connections = ${tag}${conns_s}${tag}$::json, \"updatedAt\" = NOW() "
    f"WHERE id = 'H57WgRLIDMhTaFoo';\n"
    f"UPDATE workflow_history wh SET nodes = we.nodes, connections = we.connections, "
    f"\"updatedAt\" = NOW() FROM workflow_entity we "
    f"WHERE wh.\"workflowId\" = we.id AND wh.\"versionId\" = we.\"activeVersionId\" "
    f"AND we.id = 'H57WgRLIDMhTaFoo';\n"
)
with open('/tmp/sync_wf01.sql', 'w', encoding='utf-8') as out:
    out.write(sql)
'@ | docker exec -i netops-ticketing-admin python3 -

docker exec netops-ticketing-admin cat /tmp/sync_wf01.sql | docker exec -i netops-ticketing-postgres psql -U n8n_admin -d n8n_meta
docker exec -u root netops-ticketing-admin rm -f /tmp/wf01.json /tmp/sync_wf01.sql

Write-Host "[3/4] Mem-publish ulang workflow agar endpoint internal /webhook/netops-ticketing-internal-hook teregistrasi..."
docker exec -u node netops-ticketing-n8n n8n unpublish:workflow --id=H57WgRLIDMhTaFoo | Out-Null
docker exec -u node netops-ticketing-n8n n8n publish:workflow --id=H57WgRLIDMhTaFoo | Out-Null
docker restart netops-ticketing-n8n netops-ticketing-admin | Out-Null

Write-Host "[4/4] Menunggu service siap..."
Start-Sleep -Seconds 8
docker exec netops-ticketing-admin python3 -c "import urllib.request; print('ADMIN_HEALTHZ:', urllib.request.urlopen('http://127.0.0.1:3000/healthz').status); print('N8N_HEALTHZ:', urllib.request.urlopen('http://n8n:5678/healthz').status)"
docker logs netops-ticketing-admin --tail 10
Write-Host "SELESAI! Mode Zero-Webhook Long Polling aktif. Silakan tes /start di Telegram!"
