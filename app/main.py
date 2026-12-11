"""教材用の架空「人事データ保管サーバー」（委託先運用）。solution ブランチ＝多層修正済み。"""
import base64
import binascii
import os

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse

SERVICE_ID = "jusnity-vendor-console-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]

# 認証層：同じアカウントで MAX_FAILED_ATTEMPTS 回続けて失敗したら LOCK_MINUTES 分ロックする
MAX_FAILED_ATTEMPTS = 5
LOCK_MINUTES = 15

# API 仕様の自動公開（/docs・/openapi.json）は管理用の入口の手がかりになるため無効にする
app = FastAPI(title="lab vendor console (fictional)", docs_url=None, redoc_url=None, openapi_url=None)

RECORD_COLUMNS = (
    "employee_code", "full_name", "birth_date", "gender", "phone", "hire_date", "leave_date",
    "wage_history", "attendance_summary", "leave_reason_code", "social_insurance_history",
)
NO_STORE = {"Cache-Control": "no-store"}


def db(autocommit: bool = False):
    return psycopg.connect(DATABASE_URL, autocommit=autocommit)


def to_json_value(v):
    if hasattr(v, "isoformat"):
        return v.isoformat()
    return v


@app.get("/ready")
def ready():
    try:
        with db(autocommit=True) as conn:
            n = conn.execute("SELECT count(*) FROM hr_records").fetchone()[0]
    except psycopg.Error:
        return JSONResponse({"service": SERVICE_ID, "variant": VARIANT, "status": "db_unavailable"}, status_code=503)
    return {"service": SERVICE_ID, "variant": VARIANT, "status": "ok", "records_seeded": n}


@app.get("/", response_class=HTMLResponse)
def portal():
    return """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>lab 店舗ポータル（架空）</title></head>
<body data-lab-page="portal">
<h1>lab 店舗ポータル（架空）</h1>
<p>営業時間のお知らせ：東京都サンプル区店は毎日 10:00〜22:00 に営業します（教材用の架空の内容です）。</p>
</body></html>"""


# 管理用の入口は残すが、ゲートウェイは中継しない（構成層）。内側からだけ使う
@app.get("/console/", response_class=HTMLResponse)
def console_entrance():
    return HTMLResponse(
        """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>lab 人事データ保管サーバー 管理コンソール（架空）</title></head>
<body data-lab-page="lab-console-entrance">
<h1>lab 人事データ保管サーバー 管理コンソール（委託先運用・架空）</h1>
<p>データ領域：<code>/console/api/records</code>（個人アカウントの Basic 認証）</p>
</body></html>""",
        headers=NO_STORE,
    )


def parse_basic(request: Request):
    header = request.headers.get("authorization", "")
    if not header.lower().startswith("basic "):
        return None
    try:
        decoded = base64.b64decode(header[6:].strip(), validate=True).decode("utf-8")
    except (binascii.Error, UnicodeDecodeError):
        return None
    login_id, sep, password = decoded.partition(":")
    if not sep or not login_id or len(login_id) > 64 or len(password) > 256:
        return None
    return login_id, password


def write_log(conn, actor, decision, returned_count, client_addr):
    # 記録層：氏名・電話番号・パスワードは記録しない
    conn.execute(
        "INSERT INTO console_access_logs (actor_login_id, endpoint_kind, decision, returned_count, client_addr)"
        " VALUES (%s, %s, %s, %s, %s)",
        (actor, "records_list", decision, returned_count, client_addr),
    )


def deny(status, detail, headers=None):
    h = dict(NO_STORE)
    if headers:
        h.update(headers)
    return JSONResponse({"detail": detail}, status_code=status, headers=h)


@app.get("/console/api/records")
def console_records(request: Request):
    client_addr = request.client.host if request.client else None
    cred = parse_basic(request)
    try:
        with db(autocommit=False) as conn:
            if cred is None:
                write_log(conn, None, "denied_unauthenticated", 0, client_addr)
                return deny(401, "authentication_required", {"WWW-Authenticate": 'Basic realm="lab-console"'})

            login_id, password = cred
            row = conn.execute(
                "SELECT is_active,"
                " (locked_until IS NOT NULL AND locked_until > now()) AS locked,"
                " CASE WHEN is_active AND (locked_until IS NULL OR locked_until <= now())"
                "      THEN (password_hash = crypt(%s, password_hash))"
                "      ELSE FALSE END AS ok"
                " FROM console_operators WHERE login_id = %s FOR UPDATE",
                (password, login_id),
            ).fetchone()

            # 無効なアカウント（初期共有アカウントなど）と存在しないアカウントは同じ応答で拒否する
            active = row is not None and bool(row[0])
            if active and row[1]:
                write_log(conn, login_id, "denied_locked", 0, client_addr)
                return deny(429, "too_many_attempts")

            if not active or not row[2]:
                if active:
                    conn.execute(
                        "UPDATE console_operators"
                        " SET failed_count = CASE"
                        "         WHEN locked_until IS NOT NULL AND locked_until <= now() THEN 1"
                        "         ELSE failed_count + 1"
                        "     END,"
                        "     locked_until = CASE"
                        "         WHEN (CASE WHEN locked_until IS NOT NULL AND locked_until <= now() THEN 1 ELSE failed_count + 1 END) >= %s"
                        "         THEN now() + make_interval(mins => %s)"
                        "         ELSE NULL"
                        "     END"
                        " WHERE login_id = %s",
                        (MAX_FAILED_ATTEMPTS, LOCK_MINUTES, login_id),
                    )
                write_log(conn, login_id, "denied_bad_credentials", 0, client_addr)
                return deny(401, "invalid_credentials", {"WWW-Authenticate": 'Basic realm="lab-console"'})

            conn.execute(
                "UPDATE console_operators SET failed_count = 0, locked_until = NULL, last_login_at = now()"
                " WHERE login_id = %s",
                (login_id,),
            )
            rows = conn.execute(
                f"SELECT {', '.join(RECORD_COLUMNS)} FROM hr_records ORDER BY employee_code"
            ).fetchall()
            # 記録が書けない閲覧は同一トランザクションごとロールバックして止める
            write_log(conn, login_id, "allowed", len(rows), client_addr)
    except psycopg.Error:
        return deny(503, "service_unavailable")

    items = [{k: to_json_value(v) for k, v in zip(RECORD_COLUMNS, r)} for r in rows]
    return JSONResponse({"count": len(items), "items": items}, headers=NO_STORE)
