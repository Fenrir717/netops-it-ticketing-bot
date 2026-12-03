# Panduan Penggunaan Lengkap — Network IT Support

Dokumen ini menjelaskan cara penggunaan harian untuk **Pelapor (User)**, **PIC (Person In Charge)**, dan **Lead / Admin (Operations Console)**.

---

## 1. Panduan untuk Pelapor (User / Karyawan)

### Melaporkan Kendala Jaringan (Super Simpel — Tanpa Banyak Tombol!)
1. Buka chat pribadi ke bot Telegram **Network IT Support**:
   * Jika menyapa (`Halo`, `Hai`, `Permisi`, atau `/start`), bot langsung membalas ramah dan mempersilakan Anda mengetik keluhan.
   * Anda juga bisa **langsung mengetik keluhan dalam 1 pesan** (contoh: *"WiFi ruang meeting lantai 2 tidak bisa akses internet sejak jam 10"*).
   > **Aturan Keamanan (ISO 27001):** Dilarang mengirimkan password, PIN, SSH key, token VPN, atau kredensial rahasia melalui chat Telegram.
2. Bot langsung mencatat tiket **`#NET-YYYYMMDD-XXXX`** dan meneruskannya ke Group Tim PIC.
   *(Proteksi anti-spam: maksimal **1 tiket aktif** per pelapor; tiket baru dapat dibuat setelah tiket sebelumnya selesai/CLOSED).*

### Cek Status Tiket & Follow Up ke PIC (`/status`)
1. Kapan saja ketik **`/status`** (atau ketik `"cek status"`, `"status tiket"`, atau pilih dari tombol **Menu** di kiri bawah chat) untuk melihat 3 tiket terbaru beserta statusnya (`OPEN`, `ASSIGNED` + Nama PIC, atau `CLOSED`).
2. Jika tiket masih aktif dan belum ada DM masuk dari PIC:
   * **Tiket `OPEN` / `ESCALATED`:** Muncul tombol **`[ 🔔 Follow Up ke Tim PIC ]`** untuk mengirim notifikasi pengingat ke Group Tim PIC.
   * **Tiket `ASSIGNED`:** Muncul tombol **`[ 🔔 Follow Up PIC ]`** (mengirim notifikasi ke **DM PIC** sekaligus mention di **Group Tim PIC**) dan tombol **`[ 💬 Hubungi PIC ]`** untuk langsung chat PIC terkait.
   * Dilengkapi *cooldown* anti-spam **5 menit** per tiket dan tercatat di `audit_logs` (`TICKET_FOLLOWUP`).

### Penanganan, Auto-Close, & Rating Pelayanan Tim
1. Begitu seorang PIC mengambil tiket Anda, bot mengirim pesan **Update Tiket** berisi **Nama PIC** dan **`@username` Telegram**. Mohon tunggu — PIC akan langsung menghubungi Anda lewat *direct chat* Telegram.
2. Setelah kendala beres dan PIC menyelesaikan laporan insiden, **tiket otomatis ditutup (`CLOSED`)** — Anda tidak perlu klik tombol konfirmasi tutup lagi.
3. Bot akan mengirimkan 1 baris tombol bintang **`[ ⭐ 1 ] [ ⭐ 2 ] [ ⭐ 3 ] [ ⭐ 4 ] [ ⭐ 5 ]`** untuk menilai **pelayanan tim Network IT Support secara keseluruhan** (opsional). Setelah klik bintang, Anda juga dapat mengetik masukan/feedback singkat (opsional).

---

## 2. Panduan untuk PIC (Person In Charge)

### Mendaftar sebagai PIC Baru (`/daftar` — Maker-Checker)
1. Chat pribadi ke bot dan ketik **`/daftar`** -> pilih area penempatan.
2. Pengajuan otomatis terkirim ke DM **Lead** (dan muncul di Operations Console).
3. Begitu Lead klik **Approve**, Anda langsung aktif sebagai PIC.

### Mengambil & Menangani Tiket di Group PIC
1. Tiket baru masuk ke Group PIC dengan tombol **`[ ✅ Ambil Tiket (PIC) ]`**.
2. Klik tombol tersebut — PostgreSQL melakukan **Atomic Locking** (jika 2 PIC klik bersamaan, hanya 1 tercepat yang berhasil).
3. Kartu di Group berubah menjadi **`🟡 ASSIGNED`** menampilkan **Pelapor**, tombol **`[ 💬 Direct Chat Pelapor ]`** (langsung terisi sapaan + nomor tiket `#NET-...`), dan tombol **`[ ✔️ Selesaikan Tiket (Isi Laporan) ]`**.

### Menyelesaikan Tiket (Wajib 5 Langkah Laporan RCA di DM Bot)
Sebelum tiket dapat ditutup, PIC wajib melengkapi format laporan insiden standar tim:
1. Klik **`[ ✔️ Selesaikan Tiket (Isi Laporan) ]`** pada kartu tiket di Group.
2. Buka **DM pribadi dengan Bot** lalu jawab 5 langkah berurutan *(ketik `/batal` jika ingin membatalkan)*:
   * **`[1/5] Issue`** — Ringkasan kendala/masalah yang terjadi.
   * **`[2/5] Root Cause`** — Akar penyebab gangguan jaringan.
   * **`[3/5] Resolve`** — Langkah perbaikan yang dilakukan.
   * **`[4/5] Result`** — Hasil akhir setelah perbaikan.
   * **`[5/5] Evidence`** — Kirim **foto/screenshot bukti** (monitoring, ping, dashboard, dll) langsung di chat *(atau ketik `skip` jika memang tidak ada lampiran)*.
3. Setelah langkah ke-5 dikirim:
   * Status tiket otomatis menjadi **`CLOSED`**.
   * Kartu di Group ter-update menampilkan ringkasan **Issue / Root Cause / Resolve / Result**.
   * Laporan beserta foto Evidence langsung tersimpan dan dapat dilihat/dicetak dari **Operations Console**.
   * Pelapor otomatis dikirimi notifikasi selesai & permintaan **Rating Tim**.

---

## 3. Panduan Operations Console (Web Admin)

### Akses
* **Lokal:** `http://127.0.0.1:3000`
* **Proxmox Produksi:** Hanya melalui **VPN Kantor / SSH Port Forwarding** (`ssh -L 3000:127.0.0.1:3000 user@<IP-VM>`).

### Menu Sidebar
1. **Tiket & Laporan:**
   * Filter status & pencarian bebas.
   * Klik **`Lihat RCA + Foto`** pada tiket selesai untuk melihat **Laporan Insiden standar (Tanggal, Issue, Root Cause, Resolve, Result, & Foto Evidence)** lengkap dengan tombol **`Print / PDF`**.
2. **Tim PIC:**
   * Setujui/tolak pengajuan `/daftar`, klik **`+ Tambah PIC`** (modal bersih), ubah role (`PIC`/`LEAD`), atau **Nonaktifkan (Offboarding 1 klik)**.
3. **Audit Log:**
   * Viewer *Read-Only* seluruh catatan kronologis *append-only* (**ISO 27001 A.8.15**).
4. **Export Laporan (Sidebar & Header):**
   * **Excel (`.xlsx`):** Format workbook dengan header terformat, *auto-filter*, *freeze panes*, waktu WIB, dan proteksi *Formula Injection*.
   * **CSV (`.csv`):** UTF-8 BOM dengan delimiter `;` untuk kompatibilitas Microsoft Excel dan proteksi *Formula Injection*.

---

## 4. Troubleshooting Cepat

| Gejala | Penyebab Umum | Solusi |
| :--- | :--- | :--- |
| Bot tidak merespons chat | Container `netops-ticketing-admin` (Long Poller) belum menyala atau workflow belum aktif | Jalankan `docker compose up -d` lalu cek `docker logs netops-ticketing-admin --tail 20`. |
| Muncul error `409 Conflict` di log poller | Token bot yang sama dipakai di 2 server bersamaan | Pastikan 1 `TELEGRAM_BOT_TOKEN` hanya dijalankan oleh 1 server aktif. |
| PIC terjebak di tengah sesi laporan 5 langkah | Ingin membatalkan atau mengulang pengisian laporan | Ketik **`/batal`** di DM Bot untuk mereset sesi kembali ke normal. |
| Tiket ditolak saat user kirim pesan berulang | Proteksi anti-spam (maksimal 3 tiket `OPEN` per pelapor) | Ambil (*claim*) tiket sebelumnya yang masih `OPEN` di Group PIC. |
| Tiket tidak masuk ke Group PIC | Bot belum menjadi Admin atau grup berubah menjadi Supergroup (`-100...`) | Jadikan bot Admin dan update `engineer_group_id` di tabel `bot_config`. |
