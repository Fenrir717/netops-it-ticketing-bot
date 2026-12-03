# Network IT Support — Ticketing & Escalation Bot (n8n + Telegram + PostgreSQL)

Sistem *2-way escalation ticketing* berbasis **n8n + Telegram Long Polling + PostgreSQL + Operations Console** yang dirancang untuk tim **Network IT Support (PIC)** dengan standar keamanan informasi **ISO/IEC 27001:2022**.

Dirancang **sederhana untuk pelapor, ketat dokumentasi bagi PIC, dan *Zero Inbound Port***:
* **Hanya 3 container Docker** (`postgres`, `n8n`, `admin-panel`).
* **Tanpa Webhook Publik, tanpa Nginx/DMZ, tanpa Domain, tanpa IP Publik, tanpa `cloudflared`!**
* Cukup koneksi keluar (*outbound HTTPS*) ke `api.telegram.org` — berjalan **1:1 identik** di **Docker Desktop lokal** maupun **VM Proxmox VE Produksi**.

---

## Ringkasan Alur Utama

```text
[Pelapor] ──(Chat bebas: "Halo" / langsung keluhan)──▶ [Telegram API]
                                                             ▲
                                                   Outbound Long Polling
                                                 (0 Inbound Port · Real-time)
                                                             │
                                                [admin-panel / Built-in Poller]
                                                             │ (Internal Docker Bridge)
                                                             ▼
                                                [n8n Workflow Engine (Internal)]
                                                             │
                              Sapaan singkat -> Balas ramah | Keluhan -> Instant #NET-YYYYMMDD-XXXX
                                                             │
                                                             ▼
                                                  [Group Chat Tim PIC]
                                                             │
                                       PIC klik [ ✅ Ambil Tiket (PIC) ]
                                     (Atomic Locking + RBAC di PostgreSQL)
                                                             │
                              ┌──────────────────────────────┴──────────────────────────────┐
                              ▼                                                             ▼
                  [Pelapor]                                               [Group Card ASSIGNED & DM PIC]
                  Info Nama & @username PIC                               Info Pelapor + tombol 1-klik
                  ("Mohon tunggu dihubungi")                              [ 💬 Direct Chat Pelapor ]
                                                                                            │
                                                                                            ▼
                                                                          PIC Direct Chat ke Pelapor
                                                                                            │
                                                                                            ▼
                                                                    PIC klik [ ✔️ Selesaikan Tiket ]
                                                                                            │
                                                            PIC WAJIB isi 5 Langkah Laporan RCA di DM Bot:
                                                          1. Issue -> 2. Root Cause -> 3. Resolve -> 4. Result -> 5. Evidence Foto
                                                                                            │
                                                                                            ▼
                                                  Tiket AUTO-CLOSED + Pelapor diminta Rating Tim (⭐ 1–5) & Feedback
```

---

## Arsitektur 3 Container Ringan (Zero Inbound Port)

| Container | Image / Stack | Port Binding | Fungsi & Keamanan |
| :--- | :--- | :--- | :--- |
| `netops-ticketing-postgres` | `postgres:16-alpine` | `127.0.0.1:5432` | Menyimpan DB internal n8n (`n8n_meta`) & DB terpisah aplikasi (`netops_ticketing`) dengan role least-privilege `netops_bot` (`audit_logs` bersifat *append-only*). |
| `netops-ticketing-n8n` | `n8nio/n8n:latest` | `127.0.0.1:5678` | Mesin orkestrasi workflow (Main Ticketing + 5-Step PIC Report + SLA Escalation Cron 5 menit). UI Editor terisolasi di loopback/VPN internal, telemetry nonaktif, enkripsi credential aktif. |
| `netops-ticketing-admin` | Python 3.12 + FastAPI (~45 MB RAM) | `127.0.0.1:3000` | **2-in-1:** Operations Console dengan halaman login, sidebar, KPI, daftar tiket, viewer Laporan RCA + Foto Evidence (Print/PDF), Export Excel (`.xlsx`) & CSV (`.csv`), Manajemen PIC + Approval `/daftar`, Immutable Audit Log **+ Outbound Telegram Long Poller** (`poller.py`). |

---

## Struktur Repositori

```text
netops-it-ticketing-bot/
├── docker-compose.yml                        # Orkestrasi 3 container (Local Dev & Proxmox Prod)
├── .env.example                              # Template konfigurasi & secret (JANGAN commit .env!)
├── .gitignore                                # Memastikan .env, key, & volume tidak pernah masuk Git
├── admin-panel/                              # Operations Console + Outbound Telegram Long Poller
│   ├── Dockerfile                            # Non-root container (appuser)
│   ├── requirements.txt                      # fastapi, uvicorn, psycopg, openpyxl
│   ├── app.py                                # REST API, Basic Auth, Evidence Proxy, Export .xlsx & .csv
│   ├── poller.py                             # Outbound Telegram Long Polling (Zero Inbound Port)
│   └── static/index.html                     # Modern Sidebar UI (air-gap ready, Light/Dark mode)
├── db/
│   ├── 01-init-db.sh                         # Bootstrap otomatis DB terpisah & least-privilege role
│   ├── schema.sql                            # Tabel inti + fn_create_ticket & fn_claim_ticket
│   ├── 02-onboarding-and-admin.sql           # Tabel engineer_requests + Maker-Checker /daftar
│   ├── 03-simple-flow-and-rating.sql         # Site GENERAL + Rating Tim (1-5) & Feedback
│   ├── 04-pic-incident-report.sql            # Wajib 5 langkah RCA (Issue, Root Cause, Resolve, Result, Evidence)
│   └── seed-dev-engineers.sql                # Contoh seed data PIC untuk uji coba
├── scripts/
│   ├── init-prod-env.sh                      # Auto-generator .env produksi (openssl rand + chmod 600)
│   └── sync-workflow.ps1                     # Helper sinkronisasi workflow lokal
├── workflows/
│   ├── 01_netops_ticketing_main.json   # Workflow utama (Chat bebas, Atomic Claim, 5-Step RCA, Auto-Close, Rating Tim, /daftar)
│   └── 02_netops_sla_escalation.json   # Cron 5 menit untuk SLA Escalation alert
└── docs/
    ├── USER_GUIDE.md                         # Panduan lengkap Pelapor, PIC, & Operations Console
    └── PROXMOX_PRODUCTION.md                 # Panduan deployment & hardening Proxmox VE Produksi
```

---

## Quick Start (Lokal & Proxmox)

### 1. Siapkan Environment `.env`
Di Linux / VM Proxmox (otomatis generate secret kuat + `chmod 600`):
```bash
bash scripts/init-prod-env.sh
```
Atau salin manual di Windows: `cp .env.example .env`, lalu isi `TELEGRAM_BOT_TOKEN` & `TELEGRAM_ENGINEER_GROUP_ID`.

### 2. Jalankan 3 Container (Tanpa Nginx, Tanpa Tunnel!)
```bash
docker compose up -d --build --remove-orphans
```

### 3. Setup n8n & Import Workflow (Sekali di Awal)
1. Buka **http://127.0.0.1:5678** -> buat **2 Credential**:
   * **Telegram API:** isi `Access Token` dari `@BotFather`.
   * **Postgres:** Host `postgres`, Port `5432`, Database `netops_ticketing`, User `netops_bot`, Password `NETOPS_DB_PASSWORD`, SSL `Disable`.
2. Import `workflows/01_netops_ticketing_main.json` & `workflows/02_netops_sla_escalation.json`, pasang credential, klik **Save** & **Publish / Active**.

### 4. Buka Operations Console & Tambahkan Lead Pertama
* Buka **http://127.0.0.1:3000** (login menggunakan `ADMIN_PANEL_USER` & `ADMIN_PANEL_PASSWORD`).
* Masuk menu **Tim PIC** -> klik **`+ Tambah PIC`** untuk menambahkan Lead pertama (PIC lain selanjutnya tinggal chat **`/daftar`** di Telegram).

---

## Pemetaan Kepatuhan ISO/IEC 27001:2022

| Kontrol | Deskripsi | Implementasi di Proyek Ini |
| :--- | :--- | :--- |
| **A.5.15 & A.5.18** | Access Control & Access Rights | RBAC 2 role (`PIC`, `LEAD`) berbasis `telegram_user_id`; onboarding *Maker-Checker* (`/daftar` -> Approval Lead). |
| **A.5.17** | Authentication Information | Zero hardcoded secret di Git; auto-generator `init-prod-env.sh` (`chmod 600`); `N8N_ENCRYPTION_KEY`; timing-safe Basic Auth di Console. |
| **A.5.24 – A.5.28** | Incident Management & Post-Mortem | Wajib laporan insiden 5 langkah bagi PIC (**Issue, Root Cause, Resolve, Result, Evidence Foto**) sebelum tiket ditutup + SLA timer 5 menit + Export `.xlsx`/`.csv`. |
| **A.5.34** | Privacy & Data Minimization | Saat `OPEN`, kontak pelapor disembunyikan di grup; baru tampil saat `ASSIGNED`; disclaimer larangan kirim password/kredensial rahasia di chat. |
| **A.6.5** | Offboarding / Revocation | Nonaktifkan PIC 1 klik (`is_active = FALSE`) tanpa menghapus histori tiket & laporan RCA. |
| **A.8.8 & A.8.28** | Hardening & Secure Coding | Non-root container, zero external CDN (*air-gap ready*), parameterized SQL, dan proteksi **CSV/Excel Formula Injection**. |
| **A.8.15** | Immutable Logging | Role `netops_bot` hanya diberi hak `INSERT` & `SELECT` pada `audit_logs` (dilarang `UPDATE`/`DELETE`), siap ditarik SIEM Blue Team/SOC. |
| **A.8.20** | Network Security | **Zero Inbound Port** (100% Outbound Long Polling); semua service hanya terikat di `127.0.0.1` / jaringan internal Docker. |

---

## Dokumentasi Lengkap
* **[Panduan Penggunaan Lengkap (Pelapor, PIC, & Operations Console)](docs/USER_GUIDE.md)**
* **[Panduan Deployment & Hardening Proxmox VE Produksi](docs/PROXMOX_PRODUCTION.md)**
