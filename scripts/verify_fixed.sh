#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23840}"
DIRECT_PORT="${LAB_DIRECT_PORT:-23841}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-vendor-console-lab"

TMP_DIR="$(mktemp -d)"
TMP_LOGIN=""
LOG_RENAMED=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

psql_db() {
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -q -U postgres -d lab_hr_store -t -A -c "$1"
}

cleanup() {
  if [[ "$LOG_RENAMED" -eq 1 ]]; then
    psql_db "ALTER TABLE IF EXISTS console_access_logs_verify_hold RENAME TO console_access_logs;" >/dev/null 2>&1 || true
    LOG_RENAMED=0
  fi
  if [[ -n "$TMP_LOGIN" ]]; then
    psql_db "DELETE FROM console_operators WHERE login_id = '${TMP_LOGIN}';" >/dev/null 2>&1 || true
    TMP_LOGIN=""
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("variant")=="hardened-solution" and d.get("records_seeded")==6 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

echo "=== [1] Layer 1: management entrance is not reachable from outside; public pages still work ==="
code="$(curl -s -o "$TMP_DIR/portal.html" -w '%{http_code}' -m 5 "${BASE_URL}/")"
[[ "$code" == "200" ]] || fail "public portal / expected 200, got ${code}"
grep -q 'data-lab-page="portal"' "$TMP_DIR/portal.html" || fail "public portal marker missing"

blocked_checked=0
for path in "/console/" "/console" "/console/api/records" "//console/api/records" "/console/../console/api/records" \
            "/%63onsole/api/records" "/./console/api/records" "/CONSOLE/api/records" "/docs" "/openapi.json"; do
  for cred in "none" "lab_vendor_shared:lab-initial-0000" "lab_ops_a:demo-ops-a-pass-2026"; do
    if [[ "$cred" == "none" ]]; then
      code="$(curl -s --path-as-is -o "$TMP_DIR/blocked.out" -w '%{http_code}' -m 5 "${BASE_URL}${path}")"
    else
      code="$(curl -s --path-as-is -o "$TMP_DIR/blocked.out" -w '%{http_code}' -m 5 -u "$cred" "${BASE_URL}${path}")"
    fi
    [[ "$code" == "404" ]] || fail "expected 404 from gateway for ${path} (cred=${cred%%:*}), got ${code}"
    if grep -q -e 'lab-console-entrance' -e '山田 太郎' -e '090-0000-00' -e 'records_list' -e 'console/api' "$TMP_DIR/blocked.out"; then
      fail "console content leaked through gateway for ${path}"
    fi
    blocked_checked=$((blocked_checked + 1))
  done
done

app_cid="$(docker compose ps -q app)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
[[ -n "$app_cid" && -n "$db_cid" && -n "$gw_cid" ]] || fail "could not find app/db/gateway containers for this project"

python3 - "$app_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys

app_cid, db_cid, gw_cid, port = sys.argv[1:5]
def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True))

for label, cid in (("app", app_cid), ("db", db_cid)):
    p = inspect(cid, "{{json .NetworkSettings.Ports}}") or {}
    if any(v for v in p.values()):
        sys.exit(f"FAIL: {label} has published host ports: {p}")
gw = inspect(gw_cid, "{{json .NetworkSettings.Ports}}") or {}
published = {k: v for k, v in gw.items() if v}
b = published.get("8080/tcp") or []
if set(published) != {"8080/tcp"} or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {gw}")

db_nets = inspect(db_cid, "{{json .NetworkSettings.Networks}}") or {}
if len(db_nets) != 1:
    sys.exit(f"FAIL: db should be attached to exactly one network, got {list(db_nets)}")
net_name = next(iter(db_nets))
internal = inspect(net_name, "{{json .Internal}}")
if internal is not True:
    sys.exit(f"FAIL: db network {net_name} is not internal")
PY

set +e
curl -s -o "$TMP_DIR/direct_ready.out" -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready"
direct_rc=$?
set -e
if [[ "$direct_rc" -eq 0 ]]; then
  if grep -q -e "$SERVICE_ID" -e 'lab-console-entrance' -e '山田 太郎' "$TMP_DIR/direct_ready.out"; then
    fail "direct port ${DIRECT_PORT} still serves ${SERVICE_ID}"
  fi
  echo "NOTE [1]: port ${DIRECT_PORT} answered from an unrelated local process (not ${SERVICE_ID}); container inspect confirmed app/db have no published ports."
fi
echo "PASS [1]: ${blocked_checked} outside requests to the console were 404, only gateway 127.0.0.1:${PORT} is published, direct port ${DIRECT_PORT} does not serve this lab, db is on an internal network."

echo "=== [2] Layer 2: data-area authentication (shared account disabled, per-account lockout, hashed passwords) ==="
suffix="${RANDOM}${RANDOM}"
TMP_LOGIN="lab_ops_verify_${suffix}"
TMP_PASS="verify-pass-${suffix}"
inserted="$(psql_db "INSERT INTO console_operators (login_id, display_name, password_hash, is_shared, is_active) VALUES ('${TMP_LOGIN}', '検証用の一時アカウント（架空）', crypt('${TMP_PASS}', gen_salt('bf', 8)), FALSE, TRUE) RETURNING login_id;")"
[[ "$inserted" == "$TMP_LOGIN" ]] || fail "could not create temporary operator (got '${inserted}')"

docker compose exec -T -e TMP_LOGIN="$TMP_LOGIN" -e TMP_PASS="$TMP_PASS" app python3 - <<'PY'
import base64, json, os, sys, urllib.error, urllib.request

BASE = "http://127.0.0.1:8000"
PII = ("山田 太郎", "佐藤 花子", "090-0000-0011", "090-0000-0012")

def get(path, cred=None):
    req = urllib.request.Request(BASE + path)
    if cred is not None:
        req.add_header("Authorization", "Basic " + base64.b64encode(cred.encode("utf-8")).decode("ascii"))
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, dict(r.headers), r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read().decode("utf-8", "replace")

def expect(label, got, status, detail=None):
    st, hdr, body = got
    if st != status:
        sys.exit(f"FAIL: {label}: expected {status}, got {st} body={body[:200]}")
    if any(p in body for p in PII) and status != 200:
        sys.exit(f"FAIL: {label}: personal data leaked in a denied response")
    if detail is not None and json.loads(body) != {"detail": detail}:
        sys.exit(f"FAIL: {label}: unexpected body {body[:200]}")
    return body

tmp_login, tmp_pass = os.environ["TMP_LOGIN"], os.environ["TMP_PASS"]

body = expect("inside entrance", get("/console/"), 200)
if 'data-lab-page="lab-console-entrance"' not in body or "lab_vendor_shared" in body:
    sys.exit("FAIL: inside entrance page missing marker or still advertising the shared account")

expect("no credentials", get("/console/api/records"), 401, "authentication_required")
expect("malformed header", get("/console/api/records", "no-colon-here"), 401, "authentication_required")
expect("shared initial account", get("/console/api/records", "lab_vendor_shared:lab-initial-0000"), 401, "invalid_credentials")
expect("shared account empty password", get("/console/api/records", "lab_vendor_shared:"), 401, "invalid_credentials")
expect("unknown account", get("/console/api/records", "lab_unknown_user:lab-initial-0000"), 401, "invalid_credentials")

st, hdr, body = get("/console/api/records", "lab_ops_a:demo-ops-a-pass-2026")
if st != 200:
    sys.exit(f"FAIL: personal account lab_ops_a expected 200, got {st}")
if (hdr.get("Cache-Control") or hdr.get("cache-control")) != "no-store":
    sys.exit("FAIL: records response missing Cache-Control: no-store")
d = json.loads(body)
if d.get("count") != 6 or [x["employee_code"] for x in d["items"]] != [f"E-100{i}" for i in range(1, 7)] or d["items"][0]["full_name"] != "山田 太郎":
    sys.exit("FAIL: personal account did not receive the expected 6 records")

expect("temporary account before failures", get("/console/api/records", f"{tmp_login}:{tmp_pass}"), 200)
for i in range(1, 6):
    expect(f"temporary account wrong password {i}", get("/console/api/records", f"{tmp_login}:wrong-{i}"), 401, "invalid_credentials")
expect("temporary account 6th wrong password", get("/console/api/records", f"{tmp_login}:wrong-6"), 429, "too_many_attempts")
expect("temporary account correct password while locked", get("/console/api/records", f"{tmp_login}:{tmp_pass}"), 429, "too_many_attempts")
expect("lab_ops_a not affected by another account's lock", get("/console/api/records", "lab_ops_a:demo-ops-a-pass-2026"), 200)
print("PASS [2a]: shared/unknown/malformed denied, personal account 200, lockout after 5 failures (429 even with correct password), lock is per-account.")
PY

plain_or_unhashed="$(psql_db "SELECT count(*) FROM console_operators WHERE password_hash IN ('lab-initial-0000', 'demo-ops-a-pass-2026', 'demo-ops-b-pass-2026', '${TMP_PASS}') OR password_hash NOT LIKE '\$2_\$%';")"
[[ "$plain_or_unhashed" == "0" ]] || fail "found ${plain_or_unhashed} operator passwords stored in plain text or not as bcrypt"
shared_active="$(psql_db "SELECT count(*) FROM console_operators WHERE is_shared AND is_active;")"
[[ "$shared_active" == "0" ]] || fail "a shared account is still active"
echo "PASS [2b]: all operator passwords are bcrypt hashes and no shared account is active."

echo "=== [3] Layer 3: allowed and denied data-area access is recorded without personal data or passwords ==="
start_max_id="$(psql_db "SELECT coalesce(max(log_id), 0) FROM console_access_logs;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read max log_id (got '${start_max_id}')"

docker compose exec -T app python3 - <<'PY'
import base64, sys, urllib.error, urllib.request

def status(cred=None):
    req = urllib.request.Request("http://127.0.0.1:8000/console/api/records")
    if cred is not None:
        req.add_header("Authorization", "Basic " + base64.b64encode(cred.encode("utf-8")).decode("ascii"))
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code

got = [status("lab_ops_a:demo-ops-a-pass-2026"), status(None), status("lab_vendor_shared:lab-initial-0000"), status("lab_unknown_user:secret-typo-pass")]
if got != [200, 401, 401, 401]:
    sys.exit(f"FAIL: unexpected statuses for audit traffic: {got}")
PY

psql_db "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, actor_login_id, endpoint_kind, decision, returned_count, client_addr FROM console_access_logs WHERE log_id > ${start_max_id}) t;" > "$TMP_DIR/new_logs.json"

python3 - "$TMP_DIR/new_logs.json" <<'PY'
import json, pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]"
rows = json.loads(raw)
expected = [
    ("lab_ops_a", "records_list", "allowed", 6),
    (None, "records_list", "denied_unauthenticated", 0),
    ("lab_vendor_shared", "records_list", "denied_bad_credentials", 0),
    ("lab_unknown_user", "records_list", "denied_bad_credentials", 0),
]
actual = [(r["actor_login_id"], r["endpoint_kind"], r["decision"], r["returned_count"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: access log rows mismatch\nexpected: {expected}\nactual:   {actual}")
if any(not r.get("client_addr") for r in rows):
    sys.exit("FAIL: client_addr missing in access log rows")
for secret in ("山田 太郎", "佐藤 花子", "090-0000-00", "lab-initial-0000", "demo-ops-a-pass-2026", "secret-typo-pass"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive value '{secret}' leaked into console_access_logs")
print(f"PASS [3a]: {len(actual)} requests matched 1-to-1 in console_access_logs with no personal data or passwords.")
PY

# 記録が書けないときは閲覧を止める（fail closed）。記録の表を一時的に別名にして確かめ、すぐ戻す
# （権限を外す方法だと、権限層の不備（SUPERUSER）に結果が左右されるため表名で確かめる）
psql_db "ALTER TABLE console_access_logs RENAME TO console_access_logs_verify_hold;"
LOG_RENAMED=1
set +e
docker compose exec -T app python3 - <<'PY'
import base64, sys, urllib.error, urllib.request
req = urllib.request.Request("http://127.0.0.1:8000/console/api/records")
req.add_header("Authorization", "Basic " + base64.b64encode(b"lab_ops_a:demo-ops-a-pass-2026").decode("ascii"))
try:
    with urllib.request.urlopen(req, timeout=5) as r:
        st, body = r.status, r.read().decode("utf-8", "replace")
except urllib.error.HTTPError as e:
    st, body = e.code, e.read().decode("utf-8", "replace")
if st != 503 or "山田 太郎" in body:
    sys.exit(f"FAIL: expected 503 without data when the access log cannot be written, got {st}")
PY
failclosed_rc=$?
set -e
psql_db "ALTER TABLE console_access_logs_verify_hold RENAME TO console_access_logs;"
LOG_RENAMED=0
[[ "$failclosed_rc" -eq 0 ]] || fail "data area did not fail closed when logging was impossible"
echo "PASS [3b]: when the access log cannot be written, the data area returns 503 without data."

echo "=== [4] Layer 4: least privilege for the DB role and the app process ==="
docker compose exec -T app python3 - <<'PY'
import os, sys, psycopg

denied_ops = [
    ("delete_hr", "DELETE FROM hr_records WHERE employee_code = 'E-1001'"),
    ("update_hr", "UPDATE hr_records SET phone = phone WHERE employee_code = 'E-1001'"),
    ("insert_hr", "INSERT INTO hr_records (employee_code, full_name, birth_date, gender, phone, wage_history, attendance_summary) VALUES ('E-9999', 'x', '2000-01-01', 'x', 'x', '[]', 'x')"),
    ("truncate_hr", "TRUNCATE hr_records"),
    ("drop_hr", "DROP TABLE hr_records"),
    ("operator_password", "UPDATE console_operators SET password_hash = 'x' WHERE login_id = 'lab_ops_a'"),
    ("operator_reactivate", "UPDATE console_operators SET is_active = TRUE WHERE login_id = 'lab_vendor_shared'"),
    ("operator_insert", "INSERT INTO console_operators (login_id, display_name, password_hash) VALUES ('x', 'x', 'x')"),
    ("operator_display_name", "SELECT display_name FROM console_operators LIMIT 1"),
    ("log_select", "SELECT * FROM console_access_logs LIMIT 1"),
    ("log_update", "UPDATE console_access_logs SET decision = 'allowed'"),
    ("log_delete", "DELETE FROM console_access_logs"),
    ("log_truncate", "TRUNCATE console_access_logs"),
    ("create_table", "CREATE TABLE lab_probe (x int)"),
    ("read_server_file", "SELECT pg_read_file('/etc/hostname')"),
]

with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    if conn.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()[0] is not False:
        sys.exit("FAIL: app DB role is still a superuser")
    if conn.execute("SELECT count(*) FROM hr_records").fetchone()[0] != 6:
        sys.exit("FAIL: app DB role can no longer read hr_records (normal path broken)")
    for label, sql in denied_ops:
        try:
            conn.execute("BEGIN")
            conn.execute(sql)
            conn.execute("ROLLBACK")
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
        except psycopg.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except psycopg.Error:
                pass
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
print(f"PASS [4a]: app DB role is not a superuser, can read hr_records, and {len(denied_ops)} unneeded operations were denied with 42501.")
PY

pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
[[ "$pid1_uid" =~ ^[0-9]+$ && "$pid1_uid" != "0" ]] || fail "app PID 1 runs as root or uid unreadable (uid='${pid1_uid}')"
python3 - "$app_cid" <<'PY'
import json, subprocess, sys
hc = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .HostConfig}}", sys.argv[1]], text=True))
if "ALL" not in (hc.get("CapDrop") or []):
    sys.exit(f"FAIL: app does not drop all capabilities: {hc.get('CapDrop')}")
if not any(o.startswith("no-new-privileges") for o in (hc.get("SecurityOpt") or [])):
    sys.exit(f"FAIL: app lacks no-new-privileges: {hc.get('SecurityOpt')}")
if hc.get("ReadonlyRootfs") is not True:
    sys.exit("FAIL: app root filesystem is not read-only")
PY
echo "PASS [4b]: app PID 1 uid=${pid1_uid} (non-root), all capabilities dropped, no-new-privileges, read-only root filesystem."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
