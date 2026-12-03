import hashlib
import json
import logging
import mimetypes
import os
import re
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

logger = logging.getLogger("telegram_poller")
EVIDENCE_DIR = Path(os.getenv("EVIDENCE_CACHE_DIR", "/app/evidence"))


def get_cached_evidence(file_id: str) -> tuple[Path | None, str]:
    """Cek apakah file_id (foto/dokumen) sudah tersimpan di cache disk lokal."""
    if not file_id or not EVIDENCE_DIR.is_dir():
        return None, "application/octet-stream"
    key = hashlib.sha256(file_id.encode("utf-8")).hexdigest()[:32]
    for p in EVIDENCE_DIR.glob(f"{key}.*"):
        if p.is_file() and not p.name.startswith(".") and p.stat().st_size > 0:
            mime, _ = mimetypes.guess_type(p.name)
            return p, mime or "application/octet-stream"
    return None, "application/octet-stream"


def cache_telegram_file(bot_token: str, file_id: str, fallback_name: str = "") -> tuple[Path, str]:
    """Unduh foto/dokumen dari Telegram sekali saja, lalu simpan permanen di cache disk lokal."""
    cached_path, cached_mime = get_cached_evidence(file_id)
    if cached_path:
        return cached_path, cached_mime

    EVIDENCE_DIR.mkdir(parents=True, exist_ok=True)
    meta_url = f"https://api.telegram.org/bot{bot_token}/getFile?file_id={file_id}"
    with urllib.request.urlopen(meta_url, timeout=10) as resp:
        meta = json.loads(resp.read().decode("utf-8"))
    file_path = meta["result"]["file_path"]

    src_name = fallback_name or file_path
    ext = src_name.rsplit(".", 1)[-1].lower() if "." in src_name else "bin"
    ext = re.sub(r"[^a-z0-9]", "", ext)[:10] or "bin"
    if ext == "jpeg":
        ext = "jpg"
    mime, _ = mimetypes.guess_type(f"file.{ext}")
    if not mime:
        mime = {"jpg": "image/jpeg", "png": "image/png", "webp": "image/webp", "gif": "image/gif", "pdf": "application/pdf", "txt": "text/plain", "log": "text/plain"}.get(ext, "application/octet-stream")

    dl_url = f"https://api.telegram.org/file/bot{bot_token}/{file_path}"
    with urllib.request.urlopen(dl_url, timeout=25) as resp:
        raw_bytes = resp.read()

    key = hashlib.sha256(file_id.encode("utf-8")).hexdigest()[:32]
    target = EVIDENCE_DIR / f"{key}.{ext}"
    tmp = EVIDENCE_DIR / f".{key}.{ext}.tmp"
    tmp.write_bytes(raw_bytes)
    tmp.replace(target)
    return target, mime


class TelegramLongPoller:
    """
    Lightweight outbound-only Telegram Long Poller (Zero Inbound Port).
    Mengambil update dari api.telegram.org via getUpdates (timeout=25s) dan
    meneruskannya secara lokal ke n8n di dalam jaringan internal Docker.
    """

    def __init__(self, bot_token: str, n8n_webhook_url: str, max_workers: int = 8):
        self.bot_token = bot_token.strip()
        self.n8n_webhook_url = n8n_webhook_url.strip()
        self.api_base = f"https://api.telegram.org/bot{self.bot_token}"
        self._stop_event = threading.Event()
        self._thread = None
        self._pool = ThreadPoolExecutor(max_workers=max_workers, thread_name_prefix="tg-fwd")
        self._locks_guard = threading.Lock()
        self._chat_locks: dict[int, threading.Lock] = {}
        self._state_lock = threading.Lock()
        self.state = {
            "running": False,
            "mode": "LONG_POLLING_ZERO_INBOUND_CONCURRENT",
            "max_workers": max_workers,
            "updates_forwarded": 0,
            "updates_retried": 0,
            "updates_failed": 0,
            "last_error": None,
        }

    def start(self):
        if not self.bot_token or "CHANGE_ME" in self.bot_token:
            logger.warning("TELEGRAM_BOT_TOKEN belum diisi; Long Poller tidak dijalankan.")
            return
        self._thread = threading.Thread(target=self._run, name="tg-long-poller", daemon=True)
        self._thread.start()

    def stop(self):
        self._stop_event.set()
        self.state["running"] = False
        self._pool.shutdown(wait=False)

    def _get_chat_lock(self, chat_id: int) -> threading.Lock:
        with self._locks_guard:
            # Cegah map membengkak tak terbatas jika puluhan ribu chat unik
            if len(self._chat_locks) > 4096:
                idle_keys = [k for k, lk in self._chat_locks.items() if not lk.locked()]
                for k in idle_keys[:2048]:
                    del self._chat_locks[k]
            lk = self._chat_locks.get(chat_id)
            if lk is None:
                lk = threading.Lock()
                self._chat_locks[chat_id] = lk
            return lk

    @staticmethod
    def _extract_chat_id(update: dict) -> int:
        msg = update.get("message")
        if msg and msg.get("chat"):
            return int(msg["chat"].get("id") or 0)
        cq = update.get("callback_query")
        if cq:
            if cq.get("message") and cq["message"].get("chat"):
                return int(cq["message"]["chat"].get("id") or 0)
            if cq.get("from"):
                return int(cq["from"].get("id") or 0)
        return 0

    def _http_json(self, url: str, payload: dict | None = None, timeout: int = 35):
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
            req = urllib.request.Request(
                url, data=data, headers={"Content-Type": "application/json"}, method="POST"
            )
        else:
            req = urllib.request.Request(url, method="GET")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return json.loads(raw) if raw else {}

    def _wait_for_n8n(self):
        health_url = self.n8n_webhook_url.split("/webhook/")[0] + "/healthz"
        while not self._stop_event.is_set():
            try:
                with urllib.request.urlopen(health_url, timeout=5) as resp:
                    if resp.status == 200:
                        logger.info("Koneksi internal ke n8n siap (%s).", health_url)
                        return
            except Exception:
                pass
            self._stop_event.wait(2)

    def _ensure_no_webhook(self):
        try:
            self._http_json(f"{self.api_base}/deleteWebhook?drop_pending_updates=false", timeout=10)
            logger.info("Telegram webhook dibersihkan -> mode Long Polling aktif.")
        except Exception as exc:
            logger.warning("Gagal memanggil deleteWebhook: %s", exc)

    def _prefetch_media(self, update: dict):
        msg = update.get("message") or {}
        file_id = ""
        photos = msg.get("photo") or []
        if photos:
            file_id = photos[-1].get("file_id", "")
        elif (msg.get("document") or {}).get("mime_type", "").startswith("image/"):
            file_id = msg["document"].get("file_id", "")
        if file_id:
            def _bg():
                try:
                    cache_telegram_file(self.bot_token, file_id)
                except Exception as exc:
                    logger.warning("Pre-cache evidence gagal: %s", exc)
            threading.Thread(target=_bg, daemon=True).start()

    def _forward_to_n8n(self, update: dict):
        self._prefetch_media(update)
        data = json.dumps(update).encode("utf-8")
        last_exc = None
        for attempt in range(1, 4):
            try:
                req = urllib.request.Request(
                    self.n8n_webhook_url,
                    data=data,
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req, timeout=15) as resp:
                    resp.read()
                return
            except Exception as exc:
                last_exc = exc
                if attempt < 3 and not self._stop_event.is_set():
                    with self._state_lock:
                        self.state["updates_retried"] += 1
                    time.sleep(0.5 * (2 ** (attempt - 1)))
        raise last_exc

    def _dispatch_update(self, upd: dict):
        chat_id = self._extract_chat_id(upd)
        lk = self._get_chat_lock(chat_id)
        with lk:
            try:
                self._forward_to_n8n(upd)
                with self._state_lock:
                    self.state["updates_forwarded"] += 1
            except Exception as f_exc:
                with self._state_lock:
                    self.state["updates_failed"] += 1
                    self.state["last_error"] = f"Forward error: {f_exc}"
                logger.error("Gagal forward update %s ke n8n setelah retry: %s", upd.get("update_id"), f_exc)

    def _run(self):
        self._wait_for_n8n()
        self._ensure_no_webhook()
        offset = 0
        self.state["running"] = True
        logger.info("Telegram Long Poller aktif (concurrent=%d) -> target internal: %s", self.state["max_workers"], self.n8n_webhook_url)

        while not self._stop_event.is_set():
            try:
                url = (
                    f"{self.api_base}/getUpdates"
                    f"?timeout=25&offset={offset}&allowed_updates=%5B%22message%22,%22callback_query%22%5D"
                )
                res = self._http_json(url, timeout=35)
                if res.get("ok"):
                    with self._state_lock:
                        self.state["last_error"] = None
                    for upd in res.get("result", []):
                        offset = upd["update_id"] + 1
                        self._pool.submit(self._dispatch_update, upd)
                else:
                    with self._state_lock:
                        self.state["last_error"] = str(res)
                    self._stop_event.wait(3)
            except urllib.error.HTTPError as he:
                self.state["last_error"] = f"HTTP {he.code}: {he.reason}"
                logger.error("Telegram getUpdates HTTP error %s", he.code)
                if he.code == 409:
                    self._ensure_no_webhook()
                self._stop_event.wait(3)
            except Exception as exc:
                self.state["last_error"] = str(exc)
                logger.warning("Long polling retry: %s", exc)
                self._stop_event.wait(3)

        self.state["running"] = False
