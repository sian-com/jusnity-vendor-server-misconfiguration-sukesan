"""教材用の架空「人事データ保管サーバー」（委託先運用）。main ブランチ＝設定不備のある構成。"""
import base64
import binascii
import hmac
import os

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse

SERVICE_ID = "jusnity-vendor-console-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="lab vendor console (fictional)")

RECORD_COLUMNS = (
    "employee_code", "full_name", "birth_date", "gender", "phone", "hire_date", "leave_date",
    "wage_history", "attendance_summary", "leave_reason_code", "social_insurance_history",
)


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True)


def to_json_value(v):
    if hasattr(v, "isoformat"):
        return v.isoformat()
    return v


@app.get("/ready")
def ready():
    try:
        with db() as conn:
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


# 設定不備（構成層）：管理用の入口。ゲートウェイからも直通ポートからも外部に届く
@app.get("/console/", response_class=HTMLResponse)
def console_entrance():
    return """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>lab 人事データ保管サーバー 管理コンソール（架空）</title></head>
<body data-lab-page="lab-console-entrance">
<h1>lab 人事データ保管サーバー 管理コンソール（委託先運用・架空）</h1>
<p>データ領域：<code>/console/api/records</code>（Basic 認証）</p>
<p>導入時の初期アカウント：<code>lab_vendor_shared</code>（初期パスワードは導入手順書を参照）</p>
</body></html>"""


def parse_basic(request: Request):
    header = request.headers.get("authorization", "")
    if not header.lower().startswith("basic "):
        return None
    try:
        decoded = base64.b64decode(header[6:].strip(), validate=True).decode("utf-8")
    except (binascii.Error, UnicodeDecodeError):
        return None
    login_id, sep, password = decoded.partition(":")
    if not sep:
        return None
    return login_id, password


def unauthorized(detail: str):
    return JSONResponse({"detail": detail}, status_code=401, headers={"WWW-Authenticate": 'Basic realm="lab-console"'})


# データ領域：認証はあるが、初期共有アカウントが有効・失敗回数の制限なし・アクセス記録なし
@app.get("/console/api/records")
def console_records(request: Request):
    cred = parse_basic(request)
    if cred is None:
        return unauthorized("authentication_required")
    login_id, password = cred
    with db() as conn:
        row = conn.execute(
            "SELECT password FROM console_operators WHERE login_id = %s AND is_active",
            (login_id,),
        ).fetchone()
        if row is None or not hmac.compare_digest(row[0].encode("utf-8"), password.encode("utf-8")):
            return unauthorized("invalid_credentials")
        rows = conn.execute(
            f"SELECT {', '.join(RECORD_COLUMNS)} FROM hr_records ORDER BY employee_code"
        ).fetchall()
    items = [{k: to_json_value(v) for k, v in zip(RECORD_COLUMNS, r)} for r in rows]
    return {"count": len(items), "items": items}
