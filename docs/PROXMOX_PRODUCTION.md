# Panduan Deployment & Hardening Proxmox VE (Produksi — Zero-Webhook / ISO 27001)

Dokumen ini merupakan panduan lengkap memindahkan stack **Enterprise Network IT Support** dari lingkungan pengembangan (Docker Desktop lokal) ke **Proxmox VE Produksi** menggunakan arsitektur **3 Container · Zero-Webhook Long Polling**.

Keunggulan utama arsitektur ini untuk infrastruktur on-premise Proxmox:
* **Zero Inbound Port:** Tidak perlu membuka port masuk apa pun di Firewall kantor / DMZ.
* **Tanpa IP Publik, Domain, SSL Publik, Nginx, maupun `cloudflared`.**
* Cukup 1 aturan *outbound HTTPS (`TCP 443`)* ke `api.telegram.org`.

---

## 1. Spesifikasi & Topologi VM di Proxmox VE

### Rekomendasi Provisioning VM (KVM VM, Bukan LXC)
Sesuai prinsip isolasi kernel **ISO/IEC 27001 A.8.22**, jalankan Docker di dalam **VM KVM** penuh, bukan LXC Container yang berbagi kernel host Proxmox.

| Parameter | Spesifikasi Minimal | Spesifikasi Rekomendasi Produksi |
| :--- | :--- | :--- |
| **OS Guest** | Ubuntu Server 24.04 LTS / Debian 12 | Ubuntu Server 24.04 LTS (Minimal Install) |
| **vCPU** | 2 vCPU | 4 vCPU |
| **RAM** | 2 GB | 4 GB |
| **Disk (VirtIO SCSI)** | 30 GB (SSD/Thin) | 50 GB (dengan enkripsi storage/LUKS jika tersedia) |
| **QEMU Guest Agent** | Aktif (`qemu-guest-agent`) | Aktif (untuk backup *fs-freeze* konsisten di PBS) |

### Topologi Jaringan (Zero Inbound Port)

```text
                      [Telegram API Servers]
                       (https://api.telegram.org)
                                 ▲
                    Hanya Outbound HTTPS :443
                  (0 Port Inbound dari Internet!)
                                 │
┌────────────────────────────────┴─────────────────────────────────────┐
│ PROXMOX VE — VM App Internal (VLAN Internal / Tanpa IP Publik)       │
│ Ubuntu Server 24.04 + Docker Compose (3 Container)                   │
│                                                                      │
│  • netops-ticketing-admin    (127.0.0.1:3000 + Built-in Long Poller)     │
│        │ (Internal Docker Bridge)                                    │
│        ▼                                                             │
│  • netops-ticketing-n8n      (127.0.0.1:5678 -> Workflow Engine)         │
│        │ (Internal Docker Bridge)                                    │
│        ▼                                                             │
│  • netops-ticketing-postgres (127.0.0.1:5432 -> DB & Append-Only Audit)  │
└────────────────────────────────┬─────────────────────────────────────┘
                                 ▲
        Akses SSH (:22), UI n8n (:5678), & Admin Console (:3000)
               HANYA via VPN Kantor / VLAN Management / Bastion
```

---

## 2. Langkah Deployment di VM Proxmox

### Langkah 1 — Persiapan OS & Docker di VM Ubuntu
```bash
sudo apt update && sudo apt upgrade -y
sudo apt install -y ca-certificates curl gnupg qemu-guest-agent ufw

curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker $USER
newgrp docker
```

### Langkah 2 — Clone Repositori & Generate Secret Produksi Baru (`A.5.17`)
> **PENTING:** Jangan menyalin file `.env` dari laptop dev lokal ke server produksi! Seluruh kredensial dan bot token wajib dibuat baru untuk produksi.

```bash
git clone https://github.com/Fenrir717/netops-it-ticketing-bot.git
cd netops-it-ticketing-bot

# Generate otomatis seluruh secret acak kuat (openssl rand -hex) + chmod 600 .env
bash scripts/init-prod-env.sh
```

Script di atas otomatis mengisi `N8N_ENCRYPTION_KEY` (64 hex), `POSTGRES_PASSWORD`, `NETOPS_DB_PASSWORD`, dan `ADMIN_PANEL_PASSWORD` secara acak kuat. Anda cukup mengedit `.env` untuk mengisi 2 nilai terakhir:
* `TELEGRAM_BOT_TOKEN`: gunakan token dari **Bot Telegram Resmi Korporat** (dibuat oleh akun resmi IT/Lead NetOps).
* `TELEGRAM_ENGINEER_GROUP_ID`: ID Group Telegram resmi tim Network Engineer (jadikan bot sebagai Admin).
*(Jangan lupa simpan backup `N8N_ENCRYPTION_KEY` dan `ADMIN_PANEL_PASSWORD` di Password Vault kantor).*

### Langkah 3 — Jalankan Stack Produksi
```bash
docker compose up -d --build
docker compose ps
```
Verifikasi 3 container berstatus `Up` / `healthy`:
* `netops-ticketing-postgres`
* `netops-ticketing-n8n`
* `netops-ticketing-admin`

Cek log Long Poller:
```bash
docker logs netops-ticketing-admin --tail 20
```
Pastikan muncul: `Telegram Long Poller aktif -> target internal: http://n8n:5678/webhook/netops-ticketing-internal-hook`.

---

## 3. Akses Internal UI n8n (`:5678`) & Admin Console (`:3000`)

Seluruh port terikat ketat ke `127.0.0.1` sehingga tidak terekspos ke jaringan mana pun. Tim NetOps dapat mengaksesnya lewat 2 cara aman:
1. **SSH Port Forwarding (Zero Extra Config — Paling Aman):**
   ```bash
   ssh -L 3000:127.0.0.1:3000 -L 5678:127.0.0.1:5678 user@<IP-VM-PROXMOX>
   ```
   Buka `http://127.0.0.1:3000` (Admin Console) dan `http://127.0.0.1:5678` (n8n Editor) dari laptop di VPN kantor.
2. **Internal Reverse Proxy + HTTPS + SSO/MFA:**
   Jika diinginkan akses langsung via browser di VPN kantor, pasang reverse proxy internal di VLAN Management menuju `127.0.0.1:3000` dan `127.0.0.1:5678` (ubah `N8N_SECURE_COOKIE="true"` jika memakai HTTPS).

---

## 4. Hardening Proxmox Firewall, Backup, & Integrasi SIEM

### Proxmox Firewall (Level VM — `A.8.20`)
Aktifkan Firewall pada NIC VM (`Firewall = Yes`) dengan kebijakan default:
* **`Input Policy: DROP`** — Hanya izinkan `ALLOW TCP 22` dari IP Bastion Host / VLAN Management (SSH key-only, `PermitRootLogin no`, `PasswordAuthentication no`). **0 port publik dibuka.**
* **`Output Policy: ACCEPT`** (atau batasi ketat ke `api.telegram.org:443` + DNS internal + repo apt/Docker saat maintenance).

### Backup Terenkripsi & Konsisten (`A.8.13`)
1. **Proxmox Backup Server (PBS):** Jadwalkan backup VM harian (mode `Snapshot` dengan QEMU Guest Agent aktif + *client-side encryption*).
2. **Application-Consistent PostgreSQL Dump (Cron Harian):**
   ```bash
   0 2 * * * docker exec netops-ticketing-postgres pg_dump -U n8n_admin -Fc netops_ticketing > /var/backups/netops_$(date +\%F).dump
   0 3 * * * find /var/backups -name "netops_*.dump" -mtime +30 -delete
   ```
3. **Backup `N8N_ENCRYPTION_KEY`:** Simpan salinan terenkripsi di Password Vault perusahaan.

### Integrasi Log ke SIEM Blue Team / SOC (`A.8.15`)
* Pasang agen SIEM kantor (misal **Wazuh Agent / Filebeat**) di VM Ubuntu untuk meneruskan `/var/log/auth.log` dan log Docker (`netops-ticketing-admin`, `netops-ticketing-n8n`).
* Tabel `audit_logs` di `netops_ticketing` bersifat *append-only* (`netops_bot` hanya memiliki `INSERT`/`SELECT`) dan siap ditarik oleh role **Read-Only** khusus SIEM.

---

## 5. Checklist Pengujian Keamanan Pra-Go-Live (UAT & Review Blue Team)

- [ ] **Zero Inbound Port:** Pastikan tidak ada port publik terbuka ke VM Proxmox dan `getWebhookInfo` Telegram menunjukkan `url: ""` (murni Long Polling).
- [ ] **Atomic Locking (Race Condition):** 2 PIC klik **`Ambil Tiket (PIC)`** bersamaan -> hanya 1 yang sukses, yang kedua ditolak.
- [ ] **RBAC Unauthorized:** Akun non-PIC klik **`Ambil Tiket (PIC)`** -> ditolak popup + tercatat `CLAIM_DENIED_UNAUTHORIZED` di `audit_logs`.
- [ ] **Mandatory RCA Report:** PIC klik **`Selesaikan Tiket`** -> tiket tidak boleh langsung close sebelum 5 langkah (Issue, Root Cause, Resolve, Result, Evidence) selesai diisi di DM Bot.
- [ ] **Immutable Audit Log:** Jalankan `DELETE FROM audit_logs;` menggunakan user `netops_bot` -> wajib ditolak `ERROR: permission denied for table audit_logs`.
- [ ] **Admin Panel Auth & Export:** Akses `http://127.0.0.1:3000/api/overview` tanpa kredensial -> wajib `401 Unauthorized`; uji unduh `.xlsx` & `.csv` rapi di Excel.
- [ ] **SOP Kredensial:** Pastikan bio bot Telegram & pesan sambutan mencantumkan larangan mengirim password/kredensial rahasia melalui chat.
