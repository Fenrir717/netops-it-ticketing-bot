import base64
import csv
import hashlib
import hmac
import html
import io
import json
import logging
import os
import secrets
import time
import urllib.parse
import urllib.request
from contextlib import asynccontextmanager, contextmanager
from datetime import date, datetime, timezone, timedelta
from typing import Optional

import openpyxl
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
import psycopg
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool
from fastapi import Depends, FastAPI, HTTPException, Query, Request, status
from fastapi.responses import FileResponse, HTMLResponse, RedirectResponse, Response, StreamingResponse
from pydantic import BaseModel, Field

from poller import TelegramLongPoller, cache_telegram_file

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(name)s] %(levelname)s: %(message)s")

DB_HOST = os.getenv("DB_HOST", "postgres")
DB_PORT = int(os.getenv("DB_PORT", "5432"))
DB_NAME = os.getenv("DB_NAME", "netops_ticketing")
DB_USER = os.getenv("DB_USER", "netops_bot")
DB_PASS = os.getenv("DB_PASS", "")

ADMIN_USER = os.getenv("ADMIN_PANEL_USER", "admin")
ADMIN_PASS = os.getenv("ADMIN_PANEL_PASSWORD", "")
TELEGRAM_BOT_TOKEN = os.getenv("TELEGRAM_BOT_TOKEN", "")
N8N_INTERNAL_WEBHOOK_URL = os.getenv("N8N_INTERNAL_WEBHOOK_URL", "http://n8n:5678/webhook/netops-ticketing-internal-hook")

poller = TelegramLongPoller(TELEGRAM_BOT_TOKEN, N8N_INTERNAL_WEBHOOK_URL)
db_pool: Optional[ConnectionPool] = None


def _build_conninfo() -> str:
    return f"host={DB_HOST} port={DB_PORT} dbname={DB_NAME} user={DB_USER} password={DB_PASS}"


@asynccontextmanager
async def lifespan(_: FastAPI):
    global db_pool
    db_pool = ConnectionPool(
        conninfo=_build_conninfo(),
        min_size=2,
        max_size=12,
        timeout=10.0,
        kwargs={"row_factory": dict_row},
        open=True,
    )
    poller.start()
    yield
    poller.stop()
    if db_pool is not None:
        db_pool.close()
        db_pool = None


app = FastAPI(
    title="Network IT Support - Operations Console",
    docs_url=None,
    redoc_url=None,
    lifespan=lifespan,
)

SESSION_COOKIE = "netops_session"
SESSION_TTL_SEC = 12 * 3600
SESSION_SECRET = os.getenv("SESSION_SECRET") or hashlib.sha256(
    (ADMIN_PASS + "::" + DB_PASS + "::netops-session").encode("utf-8")
).hexdigest()


def _sign_session(username: str, exp: int) -> str:
    msg = f"{username}:{exp}".encode("utf-8")
    sig = hmac.new(SESSION_SECRET.encode("utf-8"), msg, hashlib.sha256).hexdigest()
    return f"{username}:{exp}:{sig}"


def _verify_session_token(token: Optional[str]) -> Optional[str]:
    if not token or token.count(":") != 2:
        return None
    username, exp_s, sig = token.split(":", 2)
    try:
        exp = int(exp_s)
    except ValueError:
        return None
    if exp < int(time.time()):
        return None
    expected = _sign_session(username, exp)
    if secrets.compare_digest(token.encode("utf-8"), expected.encode("utf-8")):
        return username
    return None


def _check_credentials(username: str, password: str) -> bool:
    if not ADMIN_PASS:
        return False
    u_ok = secrets.compare_digest(username.encode("utf-8"), ADMIN_USER.encode("utf-8"))
    p_ok = secrets.compare_digest(password.encode("utf-8"), ADMIN_PASS.encode("utf-8"))
    return u_ok and p_ok


def _extract_basic_user(auth_header: Optional[str]) -> Optional[str]:
    if not auth_header or not auth_header.lower().startswith("basic "):
        return None
    try:
        decoded = base64.b64decode(auth_header.split(" ", 1)[1]).decode("utf-8")
        u, p = decoded.split(":", 1)
        if _check_credentials(u, p):
            return u
    except Exception:
        return None
    return None


def verify_admin(request: Request) -> str:
    if not ADMIN_PASS:
        raise HTTPException(status_code=500, detail="ADMIN_PANEL_PASSWORD belum dikonfigurasi.")
    user = _verify_session_token(request.cookies.get(SESSION_COOKIE))
    if user:
        return user
    basic_user = _extract_basic_user(request.headers.get("Authorization"))
    if basic_user:
        return basic_user
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="Silakan login terlebih dahulu.",
    )


@contextmanager
def get_db():
    if db_pool is not None:
        with db_pool.connection() as conn:
            try:
                yield conn
                conn.commit()
            except Exception:
                conn.rollback()
                raise
        return

    conn = psycopg.connect(
        host=DB_HOST,
        port=DB_PORT,
        dbname=DB_NAME,
        user=DB_USER,
        password=DB_PASS,
        row_factory=dict_row,
    )
    try:
        yield conn
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def notify_telegram_user(chat_id: int, text: str) -> None:
    if not TELEGRAM_BOT_TOKEN or not chat_id:
        return
    try:
        payload = json.dumps({"chat_id": chat_id, "text": text, "parse_mode": "HTML"}).encode("utf-8")
        req = urllib.request.Request(
            f"https://api.telegram.org/bot{TELEGRAM_BOT_TOKEN}/sendMessage",
            data=payload,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5):
            pass
    except Exception:
        pass


class EngineerCreate(BaseModel):
    telegram_user_id: int = Field(..., gt=0)
    telegram_username: str = Field(..., min_length=1, max_length=64)
    full_name: str = Field(..., min_length=1, max_length=120)
    site_code: str = Field("GENERAL", min_length=2, max_length=16)
    role: str = Field("PIC", pattern="^(PIC|LEAD)$")


class EngineerUpdate(BaseModel):
    site_code: Optional[str] = Field(None, min_length=2, max_length=16)
    role: Optional[str] = Field(None, pattern="^(PIC|LEAD)$")
    is_active: Optional[bool] = None
    full_name: Optional[str] = Field(None, min_length=1, max_length=120)


class RequestReview(BaseModel):
    decision: str = Field(..., pattern="^(APPROVE|REJECT)$")
    role: str = Field("PIC", pattern="^(PIC|LEAD)$")


class SiteUpdate(BaseModel):
    site_name: str = Field(..., min_length=2, max_length=100)
    city: str = Field(..., min_length=2, max_length=64)
    address: str = Field("", max_length=500)


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/login", response_class=HTMLResponse)
def login_page(request: Request):
    if _verify_session_token(request.cookies.get(SESSION_COOKIE)):
        return RedirectResponse(url="/", status_code=302)
    with open("/app/static/login.html", "r", encoding="utf-8") as f:
        return HTMLResponse(content=f.read())


@app.post("/login")
async def do_login(request: Request):
    raw_body = (await request.body()).decode("utf-8", errors="ignore")
    form = urllib.parse.parse_qs(raw_body)
    username = (form.get("username") or [""])[0]
    password = (form.get("password") or [""])[0]
    if not _check_credentials(username, password):
        return RedirectResponse(url="/login?error=1", status_code=303)
    token = _sign_session(username, int(time.time()) + SESSION_TTL_SEC)
    resp = RedirectResponse(url="/", status_code=303)
    resp.set_cookie(
        key=SESSION_COOKIE,
        value=token,
        httponly=True,
        samesite="lax",
        max_age=SESSION_TTL_SEC,
    )
    return resp


@app.post("/logout")
@app.get("/logout")
def do_logout():
    resp = RedirectResponse(url="/login", status_code=303)
    resp.delete_cookie(SESSION_COOKIE)
    return resp


@app.get("/", response_class=HTMLResponse)
def index(request: Request):
    user = _verify_session_token(request.cookies.get(SESSION_COOKIE)) or _extract_basic_user(request.headers.get("Authorization"))
    if not user:
        return RedirectResponse(url="/login", status_code=302)
    with open("/app/static/index.html", "r", encoding="utf-8") as f:
        return HTMLResponse(content=f.read())


@app.get("/api/overview")
def get_overview(_: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("""
            SELECT
                COUNT(*) AS total,
                COUNT(*) FILTER (WHERE status = 'OPEN') AS open_count,
                COUNT(*) FILTER (WHERE status = 'ESCALATED') AS escalated_count,
                COUNT(*) FILTER (WHERE status = 'ASSIGNED') AS assigned_count,
                COUNT(*) FILTER (WHERE status = 'PENDING_USER') AS pending_count,
                COUNT(*) FILTER (WHERE status = 'RESOLVED') AS resolved_count,
                COUNT(*) FILTER (WHERE status = 'CLOSED') AS closed_count,
                ROUND(AVG(EXTRACT(EPOCH FROM (claimed_at - created_at)) / 60.0)::numeric, 1) AS avg_mtta_min,
                ROUND(AVG(EXTRACT(EPOCH FROM (resolved_at - created_at)) / 60.0)::numeric, 1) AS avg_mttr_min,
                ROUND(AVG(rating)::numeric, 1) AS avg_rating,
                COUNT(rating) AS rated_count
            FROM tickets;
        """)
        summary = cur.fetchone()

        cur.execute("""
            SELECT s.site_code, s.site_name, s.city,
                   COUNT(t.ticket_id) AS total_tickets,
                   COUNT(t.ticket_id) FILTER (WHERE t.status IN ('OPEN', 'ESCALATED')) AS open_tickets,
                   COUNT(t.ticket_id) FILTER (WHERE t.status = 'ASSIGNED') AS active_tickets,
                   (SELECT COUNT(*) FROM engineers e WHERE e.site_code = s.site_code AND e.is_active = TRUE) AS active_engineers
            FROM sites s
            LEFT JOIN tickets t ON t.site_code = s.site_code
            GROUP BY s.site_code, s.site_name, s.city
            ORDER BY s.site_code;
        """)
        by_site = cur.fetchall()

        cur.execute("SELECT COUNT(*) AS cnt FROM engineer_requests WHERE status = 'PENDING';")
        pending_reqs = cur.fetchone()["cnt"]

        cur.execute("SELECT COUNT(*) AS cnt FROM engineers WHERE is_active = TRUE;")
        active_engs = cur.fetchone()["cnt"]

    return {
        "summary": summary,
        "by_site": by_site,
        "pending_requests": pending_reqs,
        "active_engineers": active_engs,
        "poller": poller.state,
    }


def _parse_wib_bounds(date_from: Optional[str], date_to: Optional[str]):
    """Parse YYYY-MM-DD strings into inclusive Asia/Jakarta TIMESTAMPTZ bounds (start_dt, end_dt_exclusive, d_from, d_to)."""
    d_from = None
    d_to = None
    if date_from:
        try:
            d_from = date.fromisoformat(date_from.strip())
        except ValueError:
            raise HTTPException(status_code=400, detail="Format date_from harus YYYY-MM-DD.")
    if date_to:
        try:
            d_to = date.fromisoformat(date_to.strip())
        except ValueError:
            raise HTTPException(status_code=400, detail="Format date_to harus YYYY-MM-DD.")
    if d_from and d_to and d_from > d_to:
        d_from, d_to = d_to, d_from
    wib = timezone(timedelta(hours=7))
    start_dt = datetime(d_from.year, d_from.month, d_from.day, 0, 0, 0, tzinfo=wib) if d_from else None
    end_dt = datetime(d_to.year, d_to.month, d_to.day, 0, 0, 0, tzinfo=wib) + timedelta(days=1) if d_to else None
    return start_dt, end_dt, d_from, d_to


@app.get("/api/analytics")
def get_analytics(
    days: int = Query(14, ge=0, le=365),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    wib = timezone(timedelta(hours=7))
    today_wib = datetime.now(wib).date()
    start_dt, end_dt, d_from, d_to = _parse_wib_bounds(date_from, date_to)

    if d_from or d_to:
        eff_to = d_to or today_wib
        eff_from = d_from or (eff_to - timedelta(days=13))
        start_dt = datetime(eff_from.year, eff_from.month, eff_from.day, 0, 0, 0, tzinfo=wib)
        end_dt = datetime(eff_to.year, eff_to.month, eff_to.day, 0, 0, 0, tzinfo=wib) + timedelta(days=1)
        range_label = f"{eff_from.strftime('%d %b %Y')} – {eff_to.strftime('%d %b %Y')}"
    elif days > 0:
        eff_to = today_wib
        eff_from = today_wib - timedelta(days=days - 1)
        start_dt = datetime(eff_from.year, eff_from.month, eff_from.day, 0, 0, 0, tzinfo=wib)
        end_dt = datetime(eff_to.year, eff_to.month, eff_to.day, 0, 0, 0, tzinfo=wib) + timedelta(days=1)
        range_label = "Hari Ini (WIB)" if days == 1 else f"{days} hari terakhir (WIB)"
    else:
        eff_from = None
        eff_to = today_wib
        range_label = "Seluruh Waktu (WIB)"

    tk_where = ""
    tk_params = []
    if start_dt and end_dt:
        tk_where = "WHERE t.created_at >= %s AND t.created_at < %s"
        tk_params = [start_dt, end_dt]

    msg_where = ""
    msg_params = []
    if start_dt and end_dt:
        msg_where = "AND created_at >= %s AND created_at < %s"
        msg_params = [start_dt, end_dt]

    with get_db() as conn, conn.cursor() as cur:
        # 1. KPI Summary + SLA Compliance + Handle Duration
        cur.execute(f"""
            SELECT
                COUNT(*) AS total_tickets,
                COUNT(*) FILTER (WHERE t.status IN ('OPEN', 'ESCALATED')) AS open_tickets,
                COUNT(*) FILTER (WHERE t.status = 'ASSIGNED') AS assigned_tickets,
                COUNT(*) FILTER (WHERE t.status = 'PENDING_USER') AS pending_tickets,
                COUNT(*) FILTER (WHERE t.status IN ('RESOLVED', 'CLOSED')) AS closed_tickets,
                COUNT(*) FILTER (WHERE t.claimed_at IS NOT NULL AND t.sla_deadline IS NOT NULL AND t.claimed_at <= t.sla_deadline) AS sla_met,
                COUNT(*) FILTER (WHERE t.claimed_at IS NOT NULL AND t.sla_deadline IS NOT NULL) AS sla_total,
                ROUND(AVG(EXTRACT(EPOCH FROM (t.claimed_at - t.created_at)) / 60.0)::numeric, 1)::float AS avg_mtta_min,
                ROUND(AVG(EXTRACT(EPOCH FROM (COALESCE(t.closed_at, t.resolved_at) - t.created_at)) / 60.0)::numeric, 1)::float AS avg_mttr_min,
                ROUND(AVG(EXTRACT(EPOCH FROM (COALESCE(t.closed_at, t.resolved_at) - t.claimed_at)) / 60.0)::numeric, 1)::float AS avg_handle_min,
                ROUND(AVG(t.rating)::numeric, 1)::float AS avg_rating,
                COUNT(t.rating) AS rated_count
            FROM tickets t
            {tk_where};
        """, tk_params)
        kpi = dict(cur.fetchone())
        sla_total = kpi["sla_total"] or 0
        kpi["sla_compliance_pct"] = round((kpi["sla_met"] / sla_total) * 100.0, 1) if sla_total > 0 else 100.0

        # 2. Chat Relay Metrics + Inter-Message Reply Latency (LAG window)
        cur.execute(f"""
            WITH scoped AS (
                SELECT ticket_id, sender_role, message_type, created_at, id
                FROM ticket_messages
                WHERE sender_role IN ('CUSTOMER', 'PIC') {msg_where}
            ),
            ordered AS (
                SELECT
                    ticket_id, sender_role, message_type, created_at,
                    LAG(sender_role) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_role,
                    LAG(created_at) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_at
                FROM scoped
            ),
            turns AS (
                SELECT sender_role, EXTRACT(EPOCH FROM (created_at - prev_at)) AS diff_sec
                FROM ordered
                WHERE prev_role IS NOT NULL
                  AND prev_role <> sender_role
                  AND created_at >= prev_at
                  AND EXTRACT(EPOCH FROM (created_at - prev_at)) <= 86400
            )
            SELECT
                (SELECT COUNT(*) FROM scoped) AS total_messages,
                (SELECT COUNT(*) FROM scoped WHERE sender_role = 'PIC') AS pic_messages,
                (SELECT COUNT(*) FROM scoped WHERE sender_role = 'CUSTOMER') AS customer_messages,
                (SELECT COUNT(*) FROM scoped WHERE message_type = 'PHOTO') AS photo_messages,
                (SELECT COUNT(*) FROM scoped WHERE message_type = 'DOCUMENT') AS doc_messages,
                ROUND(AVG(diff_sec)::numeric, 1)::float AS avg_chat_reply_sec,
                ROUND(AVG(diff_sec) FILTER (WHERE sender_role = 'PIC')::numeric, 1)::float AS avg_pic_reply_sec,
                ROUND(AVG(diff_sec) FILTER (WHERE sender_role = 'CUSTOMER')::numeric, 1)::float AS avg_customer_reply_sec
            FROM turns;
        """, msg_params)
        chat_kpi = dict(cur.fetchone())
        kpi.update(chat_kpi)

        # 3. Daily Trend (always covers chosen date range; cap at 60 days for readability)
        if eff_from is None:
            cur.execute("SELECT MIN((created_at AT TIME ZONE 'Asia/Jakarta')::date) AS min_d FROM tickets;")
            min_d = cur.fetchone()["min_d"]
            trend_from = min_d if min_d else (today_wib - timedelta(days=13))
            if (eff_to - trend_from).days < 6:
                trend_from = eff_to - timedelta(days=6)
        else:
            trend_from = eff_from
        if (eff_to - trend_from).days > 60:
            trend_from = eff_to - timedelta(days=60)

        cur.execute("""
            WITH dates AS (
                SELECT generate_series(%s::date, %s::date, INTERVAL '1 day')::date AS d
            ),
            tk AS (
                SELECT (created_at AT TIME ZONE 'Asia/Jakarta')::date AS d,
                       COUNT(*) AS created_cnt,
                       COUNT(*) FILTER (WHERE status IN ('RESOLVED', 'CLOSED')) AS closed_cnt
                FROM tickets
                GROUP BY 1
            ),
            ms AS (
                SELECT (created_at AT TIME ZONE 'Asia/Jakarta')::date AS d,
                       COUNT(*) AS msg_cnt
                FROM ticket_messages
                WHERE sender_role IN ('CUSTOMER', 'PIC')
                GROUP BY 1
            )
            SELECT
                TO_CHAR(dates.d, 'YYYY-MM-DD') AS date,
                TO_CHAR(dates.d, 'DD Mon') AS label,
                COALESCE(tk.created_cnt, 0) AS tickets_created,
                COALESCE(tk.closed_cnt, 0) AS tickets_closed,
                COALESCE(ms.msg_cnt, 0) AS messages_count
            FROM dates
            LEFT JOIN tk ON tk.d = dates.d
            LEFT JOIN ms ON ms.d = dates.d
            ORDER BY dates.d ASC;
        """, (trend_from, eff_to))
        daily_trend = cur.fetchall()

        # 4. Ticket Handling & Chat Turn Duration (Latest 12 tickets in range)
        cur.execute(f"""
            WITH ordered AS (
                SELECT
                    ticket_id, sender_role, created_at,
                    LAG(sender_role) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_role,
                    LAG(created_at) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_at
                FROM ticket_messages
                WHERE sender_role IN ('CUSTOMER', 'PIC')
            ),
            msg_stats AS (
                SELECT
                    ticket_id,
                    COUNT(*) AS msg_count,
                    ROUND(
                        AVG(EXTRACT(EPOCH FROM (created_at - prev_at)))
                        FILTER (WHERE prev_role IS NOT NULL AND prev_role <> sender_role AND EXTRACT(EPOCH FROM (created_at - prev_at)) <= 86400)::numeric,
                        1
                    )::float AS avg_reply_sec,
                    ROUND((EXTRACT(EPOCH FROM (MAX(created_at) - MIN(created_at))) / 60.0)::numeric, 1)::float AS chat_span_min
                FROM ordered
                GROUP BY ticket_id
            )
            SELECT
                t.ticket_id, t.category, t.status, t.customer_name,
                COALESCE(e.full_name, 'Belum diambil') AS pic_name,
                ROUND(GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (COALESCE(t.claimed_at, NOW()) - t.created_at)) / 60.0, 0))::numeric, 1)::float AS queue_min,
                ROUND(GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (COALESCE(t.closed_at, t.resolved_at, NOW()) - t.claimed_at)) / 60.0, 0))::numeric, 1)::float AS handle_min,
                COALESCE(ms.msg_count, 0) AS msg_count,
                ms.avg_reply_sec,
                COALESCE(ms.chat_span_min, 0)::float AS chat_span_min,
                t.created_at
            FROM tickets t
            LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
            LEFT JOIN msg_stats ms ON ms.ticket_id = t.ticket_id
            {tk_where}
            ORDER BY t.created_at DESC
            LIMIT 12;
        """, tk_params)
        ticket_durations = cur.fetchall()

        # 5. Category Breakdown in range
        cur.execute(f"""
            SELECT
                COALESCE(NULLIF(t.category, ''), 'Network Support') AS category,
                COUNT(*) AS count,
                COUNT(*) FILTER (WHERE t.status IN ('RESOLVED', 'CLOSED')) AS closed_count,
                ROUND(AVG(EXTRACT(EPOCH FROM (COALESCE(t.closed_at, t.resolved_at) - t.created_at)) / 60.0)::numeric, 1)::float AS avg_mttr_min
            FROM tickets t
            {tk_where}
            GROUP BY 1
            ORDER BY count DESC;
        """, tk_params)
        by_category = cur.fetchall()

        # 6. PIC Performance Leaderboard in range
        tk_join_cond = "AND t.created_at >= %s AND t.created_at < %s" if (start_dt and end_dt) else ""
        pic_params = list(msg_params) + list(tk_params)
        cur.execute(f"""
            WITH ordered AS (
                SELECT
                    ticket_id, sender_role, sender_telegram_id, created_at,
                    LAG(sender_role) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_role,
                    LAG(created_at) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_at
                FROM ticket_messages
                WHERE sender_role IN ('CUSTOMER', 'PIC') {msg_where}
            ),
            pic_chat AS (
                SELECT
                    sender_telegram_id,
                    COUNT(*) AS sent_messages,
                    ROUND(
                        AVG(EXTRACT(EPOCH FROM (created_at - prev_at)))
                        FILTER (WHERE prev_role = 'CUSTOMER' AND EXTRACT(EPOCH FROM (created_at - prev_at)) <= 86400)::numeric,
                        1
                    )::float AS avg_reply_sec
                FROM ordered
                WHERE sender_role = 'PIC'
                GROUP BY sender_telegram_id
            )
            SELECT
                e.id, e.full_name, e.telegram_username, e.role, e.is_active,
                COUNT(t.ticket_id) AS total_tickets,
                COUNT(t.ticket_id) FILTER (WHERE t.status = 'ASSIGNED') AS active_tickets,
                COUNT(t.ticket_id) FILTER (WHERE t.status IN ('RESOLVED', 'CLOSED')) AS closed_tickets,
                ROUND(AVG(EXTRACT(EPOCH FROM (t.claimed_at - t.created_at)) / 60.0)::numeric, 1)::float AS avg_mtta_min,
                ROUND(AVG(EXTRACT(EPOCH FROM (COALESCE(t.closed_at, t.resolved_at) - t.created_at)) / 60.0)::numeric, 1)::float AS avg_mttr_min,
                COALESCE(pc.sent_messages, 0) AS sent_messages,
                pc.avg_reply_sec
            FROM engineers e
            LEFT JOIN tickets t ON t.assigned_engineer_id = e.id {tk_join_cond}
            LEFT JOIN pic_chat pc ON pc.sender_telegram_id = e.telegram_user_id
            GROUP BY e.id, pc.sent_messages, pc.avg_reply_sec
            ORDER BY total_tickets DESC, e.full_name ASC;
        """, pic_params)
        pic_performance = cur.fetchall()

        # 7. Active Live Queue (always real-time, termasuk PENDING_USER)
        cur.execute("""
            SELECT
                t.ticket_id, t.status, t.category, t.customer_name, t.description,
                e.full_name AS pic_name, t.created_at, t.claimed_at,
                (SELECT COUNT(*) FROM ticket_messages m WHERE m.ticket_id = t.ticket_id AND m.sender_role IN ('CUSTOMER', 'PIC')) AS msg_count
            FROM tickets t
            LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
            WHERE t.status IN ('OPEN', 'ESCALATED', 'ASSIGNED', 'PENDING_USER')
            ORDER BY t.created_at ASC
            LIMIT 20;
        """)
        active_queue = cur.fetchall()

        # 8. Repeat Incidents (>= 3 tickets by same customer within last 7 days)
        cur.execute("""
            SELECT
                customer_chat_id,
                MAX(customer_name) AS customer_name,
                MAX(customer_username) AS customer_username,
                COUNT(*) AS ticket_count_7d,
                (ARRAY_AGG(category ORDER BY created_at DESC))[1] AS last_category,
                (ARRAY_AGG(ticket_id ORDER BY created_at DESC))[1] AS last_ticket_id,
                MAX(created_at) AS last_created_at
            FROM tickets
            WHERE created_at >= NOW() - INTERVAL '7 days'
            GROUP BY customer_chat_id
            HAVING COUNT(*) >= 3
            ORDER BY ticket_count_7d DESC, last_created_at DESC
            LIMIT 10;
        """)
        repeat_incidents = cur.fetchall()

    return {
        "days": days,
        "date_from": eff_from.isoformat() if eff_from else None,
        "date_to": eff_to.isoformat() if eff_to else None,
        "range_label": range_label,
        "kpi": kpi,
        "daily_trend": daily_trend,
        "ticket_durations": ticket_durations,
        "by_category": by_category,
        "pic_performance": pic_performance,
        "active_queue": active_queue,
        "repeat_incidents": repeat_incidents,
    }


@app.get("/api/relay-sessions")
def list_relay_sessions(
    status_filter: Optional[str] = Query(None, alias="status"),
    q: Optional[str] = Query(None),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    conditions = []
    params = []
    start_dt, end_dt, _, _ = _parse_wib_bounds(date_from, date_to)
    if start_dt:
        conditions.append("t.created_at >= %s")
        params.append(start_dt)
    if end_dt:
        conditions.append("t.created_at < %s")
        params.append(end_dt)
    if status_filter == "LIVE":
        conditions.append("t.status = 'ASSIGNED'")
    elif status_filter == "CLOSED":
        conditions.append("t.status IN ('RESOLVED', 'CLOSED')")
    elif status_filter == "OPEN":
        conditions.append("t.status IN ('OPEN', 'ESCALATED')")

    if q:
        conditions.append(
            "(t.ticket_id ILIKE %s OR t.customer_name ILIKE %s OR t.description ILIKE %s "
            "OR EXISTS (SELECT 1 FROM ticket_messages m WHERE m.ticket_id = t.ticket_id AND m.content ILIKE %s))"
        )
        like = f"%{q}%"
        params.extend([like, like, like, like])

    where_sql = ("WHERE " + " AND ".join(conditions)) if conditions else ""
    sql = f"""
        WITH ordered AS (
            SELECT
                id, ticket_id, sender_role, message_type, content, file_name, created_at,
                LAG(sender_role) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_role,
                LAG(created_at) OVER (PARTITION BY ticket_id ORDER BY created_at ASC, id ASC) AS prev_at
            FROM ticket_messages
            WHERE sender_role IN ('CUSTOMER', 'PIC')
        ),
        agg AS (
            SELECT
                ticket_id,
                COUNT(*) AS message_count,
                COUNT(*) FILTER (WHERE sender_role = 'PIC') AS pic_msg_count,
                COUNT(*) FILTER (WHERE sender_role = 'CUSTOMER') AS customer_msg_count,
                COUNT(*) FILTER (WHERE message_type = 'PHOTO') AS photo_count,
                COUNT(*) FILTER (WHERE message_type = 'DOCUMENT') AS doc_count,
                ROUND((EXTRACT(EPOCH FROM (MAX(created_at) - MIN(created_at))) / 60.0)::numeric, 1)::float AS chat_span_min,
                ROUND(
                    AVG(EXTRACT(EPOCH FROM (created_at - prev_at)))
                    FILTER (WHERE prev_role IS NOT NULL AND prev_role <> sender_role AND EXTRACT(EPOCH FROM (created_at - prev_at)) <= 86400)::numeric,
                    1
                )::float AS avg_reply_sec,
                MAX(created_at) AS last_msg_at
            FROM ordered
            GROUP BY ticket_id
        ),
        last_m AS (
            SELECT DISTINCT ON (ticket_id)
                ticket_id, sender_role AS last_role, message_type AS last_type, content AS last_content, file_name AS last_file_name
            FROM ordered
            ORDER BY ticket_id, created_at DESC, id DESC
        )
        SELECT
            t.ticket_id, t.status, t.category, t.description,
            t.customer_name, t.customer_username,
            e.full_name AS engineer_name, e.telegram_username AS engineer_username,
            t.rating, t.feedback,
            t.report_issue, t.report_root_cause, t.report_resolve, t.report_result,
            (t.evidence_file_id IS NOT NULL) AS has_evidence, t.evidence_caption,
            t.created_at, t.claimed_at, t.closed_at, t.sla_deadline,
            ROUND(GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (COALESCE(t.claimed_at, NOW()) - t.created_at)) / 60.0, 0))::numeric, 1)::float AS queue_min,
            ROUND(GREATEST(0, COALESCE(EXTRACT(EPOCH FROM (COALESCE(t.closed_at, t.resolved_at, NOW()) - t.claimed_at)) / 60.0, 0))::numeric, 1)::float AS handle_min,
            COALESCE(a.message_count, 0) AS message_count,
            COALESCE(a.pic_msg_count, 0) AS pic_msg_count,
            COALESCE(a.customer_msg_count, 0) AS customer_msg_count,
            COALESCE(a.photo_count, 0) AS photo_count,
            COALESCE(a.doc_count, 0) AS doc_count,
            COALESCE(a.chat_span_min, 0)::float AS chat_span_min,
            a.avg_reply_sec,
            COALESCE(a.last_msg_at, t.claimed_at, t.created_at) AS last_activity_at,
            lm.last_role, lm.last_type, lm.last_content, lm.last_file_name
        FROM tickets t
        LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
        LEFT JOIN agg a ON a.ticket_id = t.ticket_id
        LEFT JOIN last_m lm ON lm.ticket_id = t.ticket_id
        {where_sql}
        ORDER BY
            CASE WHEN t.status = 'ASSIGNED' THEN 0 WHEN t.status IN ('OPEN', 'ESCALATED') THEN 1 ELSE 2 END,
            COALESCE(a.last_msg_at, t.created_at) DESC
        LIMIT 100;
    """
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(sql, params)
        rows = cur.fetchall()
    return {"items": rows}


@app.get("/api/tickets")
def list_tickets(
    site_code: Optional[str] = Query(None),
    ticket_status: Optional[str] = Query(None, alias="status"),
    category: Optional[str] = Query(None),
    has_evidence: Optional[bool] = Query(None),
    q: Optional[str] = Query(None),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    conditions = []
    params = []
    start_dt, end_dt, _, _ = _parse_wib_bounds(date_from, date_to)
    if start_dt:
        conditions.append("t.created_at >= %s")
        params.append(start_dt)
    if end_dt:
        conditions.append("t.created_at < %s")
        params.append(end_dt)
    if site_code:
        conditions.append("t.site_code = %s")
        params.append(site_code)
    if ticket_status:
        conditions.append("t.status = %s")
        params.append(ticket_status)
    if category:
        conditions.append("t.category = %s")
        params.append(category)
    if has_evidence is True:
        conditions.append("t.evidence_file_id IS NOT NULL")
    if q:
        conditions.append("(t.ticket_id ILIKE %s OR t.description ILIKE %s OR t.customer_name ILIKE %s OR COALESCE(t.report_issue,'') ILIKE %s OR COALESCE(t.report_root_cause,'') ILIKE %s)")
        like = f"%{q}%"
        params.extend([like, like, like, like, like])

    where_sql = ("WHERE " + " AND ".join(conditions)) if conditions else ""
    sql = f"""
        SELECT t.ticket_id, t.site_code, s.site_name, t.category, t.description, t.status,
               t.customer_name, t.customer_username,
               e.full_name AS engineer_name, e.telegram_username AS engineer_username,
               t.rating, t.feedback,
               t.report_issue, t.report_root_cause, t.report_resolve, t.report_result,
               (t.evidence_file_id IS NOT NULL) AS has_evidence, t.evidence_caption,
               (SELECT COUNT(*) FROM ticket_messages m WHERE m.ticket_id = t.ticket_id AND m.sender_role IN ('CUSTOMER', 'PIC')) AS message_count,
               (SELECT COUNT(*) FROM tickets t2 WHERE t2.customer_chat_id = t.customer_chat_id AND t2.created_at >= NOW() - INTERVAL '7 days') AS repeat_count_7d,
               t.created_at, t.claimed_at, t.resolved_at, t.closed_at, t.sla_deadline
        FROM tickets t
        JOIN sites s ON s.site_code = t.site_code
        LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
        {where_sql}
        ORDER BY t.created_at DESC
        LIMIT 200;
    """
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(sql, params)
        rows = cur.fetchall()
    return {"items": rows}


@app.get("/api/tickets/{ticket_id}/messages")
def get_ticket_messages(ticket_id: str, _: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(
            """
            SELECT id, ticket_id, sender_role, sender_name, message_type,
                   content, (file_id IS NOT NULL) AS has_file, file_name, created_at
            FROM ticket_messages
            WHERE ticket_id = %s
            ORDER BY created_at ASC, id ASC
            LIMIT 500;
            """,
            (ticket_id,),
        )
        rows = cur.fetchall()
    return {"items": rows}


@app.get("/api/tickets/{ticket_id}/messages/{msg_id}/media")
def get_ticket_message_media(ticket_id: str, msg_id: int, _: str = Depends(verify_admin)):
    if not TELEGRAM_BOT_TOKEN:
        raise HTTPException(status_code=500, detail="TELEGRAM_BOT_TOKEN tidak tersedia.")
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(
            "SELECT message_type, file_id, file_name FROM ticket_messages WHERE id = %s AND ticket_id = %s;",
            (msg_id, ticket_id),
        )
        row = cur.fetchone()
    if not row or not row["file_id"]:
        raise HTTPException(status_code=404, detail="Media tidak ditemukan.")
    try:
        path, mime = cache_telegram_file(TELEGRAM_BOT_TOKEN, row["file_id"], row.get("file_name") or "")
        headers = {"Cache-Control": "private, max-age=86400"}
        if row["message_type"] == "DOCUMENT" and row.get("file_name"):
            safe_fn = row["file_name"].replace('"', "").replace("\n", "").replace("\r", "")
            return FileResponse(path=str(path), media_type=mime, filename=safe_fn, headers=headers)
        return FileResponse(path=str(path), media_type=mime, headers=headers)
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Gagal memuat media dari Telegram: {exc}")


@app.get("/api/tickets/{ticket_id}/evidence")
def get_ticket_evidence(ticket_id: str, _: str = Depends(verify_admin)):
    if not TELEGRAM_BOT_TOKEN:
        raise HTTPException(status_code=500, detail="TELEGRAM_BOT_TOKEN tidak tersedia.")
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("SELECT evidence_file_id FROM tickets WHERE ticket_id = %s;", (ticket_id,))
        row = cur.fetchone()
    if not row or not row["evidence_file_id"]:
        raise HTTPException(status_code=404, detail="Evidence foto tidak ditemukan.")

    try:
        path, mime = cache_telegram_file(TELEGRAM_BOT_TOKEN, row["evidence_file_id"])
        return FileResponse(
            path=str(path),
            media_type=mime,
            headers={"Cache-Control": "private, max-age=86400"},
        )
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Gagal memuat evidence dari Telegram: {exc}")


WIB = timezone(timedelta(hours=7))


def _fmt_wib(dt) -> str:
    if not dt:
        return ""
    if getattr(dt, "tzinfo", None) is not None:
        dt = dt.astimezone(WIB)
    return dt.strftime("%Y-%m-%d %H:%M WIB")


def _clean_cell(val, single_line: bool = False) -> str:
    s = "" if val is None else str(val).strip()
    if single_line:
        s = " ".join(s.splitlines()).strip()
    # ISO 27001 CSV/Spreadsheet Formula Injection protection
    if s and s[0] in ("=", "+", "-", "@"):
        s = "'" + s
    return s


def _fetch_export_rows(date_from: Optional[str] = None, date_to: Optional[str] = None):
    conditions = []
    params = []
    start_dt, end_dt, d_from, d_to = _parse_wib_bounds(date_from, date_to)
    if start_dt:
        conditions.append("t.created_at >= %s")
        params.append(start_dt)
    if end_dt:
        conditions.append("t.created_at < %s")
        params.append(end_dt)
    where_sql = ("WHERE " + " AND ".join(conditions)) if conditions else ""
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(f"""
            SELECT t.ticket_id, t.created_at, t.category, t.status,
                   t.customer_name, t.customer_username, t.description,
                   e.full_name AS pic_name, e.telegram_username AS pic_username,
                   t.report_issue, t.report_root_cause, t.report_resolve, t.report_result,
                   (t.evidence_file_id IS NOT NULL) AS has_evidence,
                   t.rating, t.feedback, t.claimed_at, t.closed_at
            FROM tickets t
            LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
            {where_sql}
            ORDER BY t.created_at DESC;
        """, params)
        rows = cur.fetchall()
    suffix = ""
    if d_from and d_to:
        suffix = f"_{d_from.isoformat()}_to_{d_to.isoformat()}"
    elif d_from:
        suffix = f"_from_{d_from.isoformat()}"
    elif d_to:
        suffix = f"_until_{d_to.isoformat()}"
    return rows, suffix


EXPORT_HEADERS = [
    "No", "Ticket ID", "Tanggal Lapor", "Status", "Kategori",
    "Pelapor", "Keluhan Awal", "PIC",
    "Issue", "Root Cause", "Resolve", "Result", "Evidence Foto",
    "Rating Tim (1-5)", "Feedback", "Waktu Selesai",
]


@app.get("/api/tickets/export.csv")
def export_tickets_csv(
    delimiter: str = Query(";", pattern="^(;|,)$"),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    rows, suffix = _fetch_export_rows(date_from, date_to)
    buf = io.StringIO()
    buf.write("\ufeff")  # UTF-8 BOM agar karakter & kolom terbaca rapi di Excel
    writer = csv.writer(buf, delimiter=delimiter, quoting=csv.QUOTE_ALL, lineterminator="\r\n")
    writer.writerow(EXPORT_HEADERS)
    for idx, r in enumerate(rows, start=1):
        pelapor = r["customer_name"] + (f" (@{r['customer_username']})" if r["customer_username"] else "")
        pic = (r["pic_name"] + (f" (@{r['pic_username']})" if r["pic_username"] else "")) if r["pic_name"] else ""
        writer.writerow([
            idx,
            _clean_cell(r["ticket_id"], True),
            _fmt_wib(r["created_at"]),
            _clean_cell(r["status"], True),
            _clean_cell(r["category"], True),
            _clean_cell(pelapor, True),
            _clean_cell(r["description"], True),
            _clean_cell(pic, True),
            _clean_cell(r["report_issue"], True),
            _clean_cell(r["report_root_cause"], True),
            _clean_cell(r["report_resolve"], True),
            _clean_cell(r["report_result"], True),
            "Ada" if r["has_evidence"] else "Tidak",
            r["rating"] if r["rating"] is not None else "",
            _clean_cell(r["feedback"], True),
            _fmt_wib(r["closed_at"]),
        ])

    buf.seek(0)
    return StreamingResponse(
        iter([buf.getvalue()]),
        media_type="text/csv; charset=utf-8",
        headers={"Content-Disposition": f"attachment; filename=network-it-support-tickets{suffix}.csv"},
    )


@app.get("/api/tickets/export.xlsx")
def export_tickets_xlsx(
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    rows, suffix = _fetch_export_rows(date_from, date_to)
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Laporan Tiket IT Support"

    header_fill = PatternFill(start_color="0F172A", end_color="0F172A", fill_type="solid")
    header_font = Font(name="Calibri", size=11, bold=True, color="FFFFFF")
    body_font = Font(name="Calibri", size=10, color="0F172A")
    zebra_fill = PatternFill(start_color="F8FAFC", end_color="F8FAFC", fill_type="solid")
    thin = Side(style="thin", color="CBD5E1")
    border = Border(left=thin, right=thin, top=thin, bottom=thin)

    ws.append(EXPORT_HEADERS)
    ws.row_dimensions[1].height = 24
    for col_idx in range(1, len(EXPORT_HEADERS) + 1):
        cell = ws.cell(row=1, column=col_idx)
        cell.fill = header_fill
        cell.font = header_font
        cell.alignment = Alignment(horizontal="left", vertical="center", wrap_text=True)
        cell.border = border

    for idx, r in enumerate(rows, start=1):
        pelapor = r["customer_name"] + (f" (@{r['customer_username']})" if r["customer_username"] else "")
        pic = (r["pic_name"] + (f" (@{r['pic_username']})" if r["pic_username"] else "")) if r["pic_name"] else "-"
        row_vals = [
            idx,
            _clean_cell(r["ticket_id"]),
            _fmt_wib(r["created_at"]),
            _clean_cell(r["status"]),
            _clean_cell(r["category"]),
            _clean_cell(pelapor),
            _clean_cell(r["description"]),
            _clean_cell(pic),
            _clean_cell(r["report_issue"]),
            _clean_cell(r["report_root_cause"]),
            _clean_cell(r["report_resolve"]),
            _clean_cell(r["report_result"]),
            "Ada" if r["has_evidence"] else "Tidak",
            r["rating"] if r["rating"] is not None else "",
            _clean_cell(r["feedback"]),
            _fmt_wib(r["closed_at"]),
        ]
        ws.append(row_vals)
        row_num = idx + 1
        for col_idx in range(1, len(EXPORT_HEADERS) + 1):
            c = ws.cell(row=row_num, column=col_idx)
            c.font = body_font
            c.border = border
            c.alignment = Alignment(horizontal="center" if col_idx in (1, 4, 13, 14) else "left", vertical="top", wrap_text=True)
            if idx % 2 == 0:
                c.fill = zebra_fill

    col_widths = [5, 20, 18, 12, 16, 22, 34, 22, 32, 34, 34, 32, 13, 15, 28, 18]
    for i, w in enumerate(col_widths, start=1):
        ws.column_dimensions[openpyxl.utils.get_column_letter(i)].width = w

    ws.freeze_panes = "A2"
    ws.auto_filter.ref = f"A1:{openpyxl.utils.get_column_letter(len(EXPORT_HEADERS))}{max(len(rows) + 1, 1)}"

    out = io.BytesIO()
    wb.save(out)
    out.seek(0)
    return StreamingResponse(
        out,
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={"Content-Disposition": f"attachment; filename=network-it-support-tickets{suffix}.xlsx"},
    )


@app.get("/api/kb")
def search_knowledge_base(
    q: Optional[str] = Query(None),
    category: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    conditions = [
        "t.status = 'CLOSED'",
        "t.report_issue IS NOT NULL",
        "COALESCE(t.report_root_cause, '') NOT ILIKE 'Dibatalkan pelapor%%'",
    ]
    params = []
    if category:
        conditions.append("t.category = %s")
        params.append(category)
    if q:
        conditions.append(
            "(t.ticket_id ILIKE %s OR t.category ILIKE %s OR t.report_issue ILIKE %s "
            "OR COALESCE(t.report_root_cause,'') ILIKE %s OR COALESCE(t.report_resolve,'') ILIKE %s OR COALESCE(t.report_result,'') ILIKE %s)"
        )
        like = f"%{q}%"
        params.extend([like, like, like, like, like, like])

    where_sql = "WHERE " + " AND ".join(conditions)
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(f"""
            SELECT t.ticket_id, t.category, t.description,
                   t.report_issue, t.report_root_cause, t.report_resolve, t.report_result,
                   (t.evidence_file_id IS NOT NULL) AS has_evidence,
                   e.full_name AS pic_name, t.closed_at, t.created_at
            FROM tickets t
            LEFT JOIN engineers e ON e.id = t.assigned_engineer_id
            {where_sql}
            ORDER BY t.closed_at DESC NULLS LAST
            LIMIT 100;
        """, params)
        rows = cur.fetchall()
    return {"items": rows}


@app.get("/api/engineers")
def list_engineers(_: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("""
            SELECT e.id, e.telegram_user_id, e.telegram_username, e.full_name,
                   e.site_code, s.site_name, e.role, e.is_active, e.created_at,
                   (SELECT COUNT(*) FROM tickets t WHERE t.assigned_engineer_id = e.id) AS total_handled
            FROM engineers e
            JOIN sites s ON s.site_code = e.site_code
            ORDER BY e.is_active DESC, e.site_code, e.role DESC, e.full_name;
        """)
        rows = cur.fetchall()
    return {"items": rows}


@app.post("/api/engineers")
def add_engineer(body: EngineerCreate, admin_user: str = Depends(verify_admin)):
    username_clean = body.telegram_username.lstrip("@").strip()
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("SELECT 1 FROM sites WHERE site_code = %s;", (body.site_code,))
        if not cur.fetchone():
            raise HTTPException(status_code=400, detail="Kode lokasi tidak ditemukan.")

        cur.execute("""
            INSERT INTO engineers (telegram_user_id, telegram_username, full_name, site_code, role, is_active)
            VALUES (%s, %s, %s, %s, %s, TRUE)
            ON CONFLICT (telegram_user_id) DO UPDATE
            SET telegram_username = EXCLUDED.telegram_username,
                full_name = EXCLUDED.full_name,
                site_code = EXCLUDED.site_code,
                role = EXCLUDED.role,
                is_active = TRUE,
                updated_at = NOW()
            RETURNING id, telegram_user_id, telegram_username, full_name, site_code, role, is_active;
        """, (body.telegram_user_id, username_clean, body.full_name.strip(), body.site_code, body.role))
        eng = cur.fetchone()

        cur.execute("""
            INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
            VALUES (0, 'ADMIN_PANEL', 'ENGINEER_ADDED', %s::jsonb);
        """, (json.dumps({
            "admin": admin_user,
            "telegram_user_id": eng["telegram_user_id"],
            "username": eng["telegram_username"],
            "site_code": eng["site_code"],
            "role": eng["role"],
        }),))
    return {"item": eng}


@app.patch("/api/engineers/{eng_id}")
def update_engineer(eng_id: int, body: EngineerUpdate, admin_user: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("SELECT * FROM engineers WHERE id = %s;", (eng_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="PIC tidak ditemukan.")

        new_site = body.site_code if body.site_code is not None else existing["site_code"]
        new_role = body.role if body.role is not None else existing["role"]
        new_active = body.is_active if body.is_active is not None else existing["is_active"]
        new_name = body.full_name.strip() if body.full_name is not None else existing["full_name"]

        cur.execute("""
            UPDATE engineers
            SET site_code = %s, role = %s, is_active = %s, full_name = %s, updated_at = NOW()
            WHERE id = %s
            RETURNING id, telegram_user_id, telegram_username, full_name, site_code, role, is_active;
        """, (new_site, new_role, new_active, new_name, eng_id))
        updated = cur.fetchone()

        action = "ENGINEER_DEACTIVATED" if (existing["is_active"] and not new_active) else (
            "ENGINEER_REACTIVATED" if (not existing["is_active"] and new_active) else "ENGINEER_UPDATED"
        )
        cur.execute("""
            INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
            VALUES (0, 'ADMIN_PANEL', %s, %s::jsonb);
        """, (action, json.dumps({
            "admin": admin_user,
            "engineer_id": eng_id,
            "telegram_user_id": updated["telegram_user_id"],
            "site_code": new_site,
            "role": new_role,
            "is_active": new_active,
        }),))
    return {"item": updated}


@app.get("/api/requests")
def list_requests(_: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("""
            SELECT r.request_id, r.telegram_user_id, r.telegram_username, r.full_name,
                   r.site_code, s.site_name, r.status, r.assigned_role, r.reviewed_by,
                   r.created_at, r.reviewed_at
            FROM engineer_requests r
            JOIN sites s ON s.site_code = r.site_code
            ORDER BY CASE WHEN r.status = 'PENDING' THEN 0 ELSE 1 END, r.created_at DESC
            LIMIT 100;
        """)
        rows = cur.fetchall()
    return {"items": rows}


@app.post("/api/requests/{request_id}/review")
def review_request(request_id: int, body: RequestReview, admin_user: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("""
            UPDATE engineer_requests
            SET status = %s,
                assigned_role = %s,
                reviewed_by = %s,
                reviewed_at = NOW()
            WHERE request_id = %s AND status = 'PENDING'
            RETURNING *;
        """, (
            "APPROVED" if body.decision == "APPROVE" else "REJECTED",
            body.role if body.decision == "APPROVE" else None,
            f"Admin Panel ({admin_user})",
            request_id,
        ))
        req = cur.fetchone()
        if not req:
            raise HTTPException(status_code=409, detail="Permintaan tidak ditemukan atau sudah diproses.")

        cur.execute("SELECT site_name FROM sites WHERE site_code = %s;", (req["site_code"],))
        site_name = cur.fetchone()["site_name"]

        if body.decision == "APPROVE":
            cur.execute("""
                INSERT INTO engineers (telegram_user_id, telegram_username, full_name, site_code, role, is_active)
                VALUES (%s, %s, %s, %s, %s, TRUE)
                ON CONFLICT (telegram_user_id) DO UPDATE
                SET telegram_username = EXCLUDED.telegram_username,
                    full_name = EXCLUDED.full_name,
                    site_code = EXCLUDED.site_code,
                    role = EXCLUDED.role,
                    is_active = TRUE,
                    updated_at = NOW();
            """, (req["telegram_user_id"], req["telegram_username"] or "engineer", req["full_name"], req["site_code"], body.role))

            cur.execute("""
                INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
                VALUES (0, 'ADMIN_PANEL', 'ENGINEER_APPROVED', %s::jsonb);
            """, (json.dumps({
                "admin": admin_user,
                "request_id": request_id,
                "new_engineer_tg_id": req["telegram_user_id"],
                "site_code": req["site_code"],
                "role": body.role,
            }),))
            notify_telegram_user(
                req["telegram_user_id"],
                f"✅ <b>Pendaftaran Disetujui!</b>\n\nSelamat <b>{html.escape(req['full_name'])}</b>, Anda resmi terdaftar sebagai PIC <b>Network IT Support</b> (Role: <b>{html.escape(body.role)}</b>).\n\nAnda kini dapat mengambil tiket di Group PIC."
            )
        else:
            cur.execute("""
                INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
                VALUES (0, 'ADMIN_PANEL', 'ENGINEER_REJECTED', %s::jsonb);
            """, (json.dumps({
                "admin": admin_user,
                "request_id": request_id,
                "applicant_tg_id": req["telegram_user_id"],
            }),))
            notify_telegram_user(
                req["telegram_user_id"],
                f"❌ Pengajuan pendaftaran PIC Anda untuk area <b>{html.escape(site_name)}</b> tidak disetujui. Silakan hubungi Lead jika membutuhkan informasi lebih lanjut."
            )
    return {"status": "ok", "decision": body.decision}


@app.get("/api/sites")
def list_sites(_: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("SELECT site_code, site_name, city, address, is_active FROM sites ORDER BY site_code;")
        rows = cur.fetchall()
    return {"items": rows}


@app.patch("/api/sites/{site_code}")
def update_site(site_code: str, body: SiteUpdate, admin_user: str = Depends(verify_admin)):
    with get_db() as conn, conn.cursor() as cur:
        cur.execute("""
            UPDATE sites SET site_name = %s, city = %s, address = %s
            WHERE site_code = %s
            RETURNING site_code, site_name, city, address, is_active;
        """, (body.site_name.strip(), body.city.strip(), body.address.strip(), site_code))
        row = cur.fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="Site tidak ditemukan.")
        cur.execute("""
            INSERT INTO audit_logs (actor_telegram_id, actor_role, action, metadata)
            VALUES (0, 'ADMIN_PANEL', 'SITE_UPDATED', %s::jsonb);
        """, (json.dumps({"admin": admin_user, "site_code": site_code, "site_name": body.site_name}),))
    return {"item": row}


ALERT_ACTIONS = {
    "CLAIM_DENIED_UNAUTHORIZED",
    "ENGINEER_APPROVAL_DENIED",
    "SLA_BREACHED",
}
WARN_ACTIONS = {
    "CLAIM_DENIED_PIC_BUSY",
    "CLAIM_DENIED_WRONG_SITE",
    "TICKET_CREATE_BLOCKED_LIMIT",
    "TICKET_CANCELLED_BY_CUSTOMER",
    "TICKET_PENDING_USER",
    "REPEAT_INCIDENT_DETECTED",
    "ENGINEER_DEACTIVATED",
    "ENGINEER_REJECTED",
    "TICKET_FOLLOWUP",
}
RBAC_ACTIONS = {
    "ENGINEER_APPROVED",
    "ENGINEER_REJECTED",
    "ENGINEER_ADDED",
    "ENGINEER_UPDATED",
    "ENGINEER_DEACTIVATED",
    "ENGINEER_REACTIVATED",
    "ENGINEER_APPROVAL_DENIED",
    "SITE_UPDATED",
}


def _classify_audit(action: str) -> tuple[str, str]:
    act = (action or "").upper()
    if act in ALERT_ACTIONS:
        sev = "ALERT"
    elif act in WARN_ACTIONS:
        sev = "WARN"
    else:
        sev = "INFO"

    if act in ALERT_ACTIONS or act in {"CLAIM_DENIED_PIC_BUSY", "CLAIM_DENIED_WRONG_SITE", "TICKET_CREATE_BLOCKED_LIMIT"}:
        cat = "SECURITY"
    elif act in RBAC_ACTIONS:
        cat = "RBAC"
    elif act.startswith("TICKET_"):
        cat = "TICKET"
    else:
        cat = "SYSTEM"
    return sev, cat


def _query_audit_logs(
    action: Optional[str],
    role: Optional[str],
    severity: Optional[str],
    q: Optional[str],
    date_from: Optional[str],
    date_to: Optional[str],
    limit: int = 300,
):
    conditions = []
    params = []
    start_dt, end_dt, d_from, d_to = _parse_wib_bounds(date_from, date_to)
    if start_dt:
        conditions.append("occurred_at >= %s")
        params.append(start_dt)
    if end_dt:
        conditions.append("occurred_at < %s")
        params.append(end_dt)
    if action:
        conditions.append("action = %s")
        params.append(action)
    if role:
        conditions.append("actor_role = %s")
        params.append(role)
    if severity == "ALERT":
        conditions.append("action = ANY(%s)")
        params.append(list(ALERT_ACTIONS))
    elif severity == "WARN":
        conditions.append("action = ANY(%s)")
        params.append(list(WARN_ACTIONS))
    elif severity == "INFO":
        conditions.append("NOT (action = ANY(%s))")
        params.append(list(ALERT_ACTIONS | WARN_ACTIONS))
    if q:
        conditions.append(
            "(COALESCE(ticket_id,'') ILIKE %s OR action ILIKE %s OR actor_role ILIKE %s "
            "OR CAST(COALESCE(actor_telegram_id, 0) AS TEXT) ILIKE %s OR metadata::text ILIKE %s)"
        )
        like = f"%{q}%"
        params.extend([like, like, like, like, like])

    where_sql = ("WHERE " + " AND ".join(conditions)) if conditions else ""
    with get_db() as conn, conn.cursor() as cur:
        cur.execute(f"""
            SELECT log_id, occurred_at, actor_telegram_id, actor_role, action, ticket_id, metadata
            FROM audit_logs
            {where_sql}
            ORDER BY log_id DESC
            LIMIT %s;
        """, params + [limit])
        rows = cur.fetchall()

    enriched = []
    summary = {"total": 0, "security_alerts": 0, "ticket_ops": 0, "rbac_changes": 0, "warn_count": 0}
    for r in rows:
        item = dict(r)
        sev, cat = _classify_audit(item["action"])
        item["severity"] = sev
        item["category"] = cat
        enriched.append(item)
        summary["total"] += 1
        if sev == "ALERT":
            summary["security_alerts"] += 1
        if sev == "WARN":
            summary["warn_count"] += 1
        if cat == "TICKET":
            summary["ticket_ops"] += 1
        elif cat == "RBAC":
            summary["rbac_changes"] += 1

    suffix = ""
    if d_from and d_to:
        suffix = f"_{d_from.isoformat()}_to_{d_to.isoformat()}"
    elif d_from:
        suffix = f"_from_{d_from.isoformat()}"
    elif d_to:
        suffix = f"_until_{d_to.isoformat()}"
    return enriched, summary, suffix


@app.get("/api/audit-logs")
def list_audit_logs(
    action: Optional[str] = Query(None),
    role: Optional[str] = Query(None),
    severity: Optional[str] = Query(None),
    q: Optional[str] = Query(None),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    _: str = Depends(verify_admin),
):
    items, summary, _ = _query_audit_logs(action, role, severity, q, date_from, date_to, limit=300)
    return {"items": items, "summary": summary}


@app.get("/api/audit-logs/export.csv")
def export_audit_logs_csv(
    action: Optional[str] = Query(None),
    role: Optional[str] = Query(None),
    severity: Optional[str] = Query(None),
    q: Optional[str] = Query(None),
    date_from: Optional[str] = Query(None),
    date_to: Optional[str] = Query(None),
    delimiter: str = Query(";", pattern="^(;|,)$"),
    _: str = Depends(verify_admin),
):
    items, _, suffix = _query_audit_logs(action, role, severity, q, date_from, date_to, limit=2000)
    buf = io.StringIO()
    buf.write("\ufeff")
    writer = csv.writer(buf, delimiter=delimiter, quoting=csv.QUOTE_ALL, lineterminator="\r\n")
    writer.writerow(["Log ID", "Timestamp (WIB)", "Severity", "Category", "Actor Role", "Actor Telegram ID", "Action", "Ticket ID", "Metadata JSON"])
    for it in items:
        dt = it["occurred_at"]
        ts = dt.astimezone(WIB).strftime("%Y-%m-%d %H:%M:%S WIB") if dt else ""
        writer.writerow([
            it["log_id"],
            ts,
            it["severity"],
            it["category"],
            _clean_cell(it["actor_role"], True),
            it["actor_telegram_id"] or "",
            _clean_cell(it["action"], True),
            _clean_cell(it["ticket_id"], True),
            _clean_cell(json.dumps(it["metadata"], ensure_ascii=False), True),
        ])
    buf.seek(0)
    return StreamingResponse(
        iter([buf.getvalue()]),
        media_type="text/csv; charset=utf-8",
        headers={"Content-Disposition": f"attachment; filename=network-it-support-audit-logs{suffix}.csv"},
    )
