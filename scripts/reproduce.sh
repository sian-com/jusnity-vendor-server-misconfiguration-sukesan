#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23840}"
DIRECT_PORT="${LAB_DIRECT_PORT:-23841}"
BASE_URL="http://127.0.0.1:${PORT}"
DIRECT_URL="http://127.0.0.1:${DIRECT_PORT}"
SERVICE_ID="jusnity-vendor-console-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("records_seeded")==6 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port, or still starting)" >&2
  exit 1
fi

pre_logs="$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_hr_store -t -A -c "SELECT count(*) FROM console_access_logs;")"
if ! [[ "$pre_logs" =~ ^[0-9]+$ ]]; then
  fail "could not read console_access_logs count (got '${pre_logs}')"
fi

echo "=== [1] Layer 1: management entrance reachable from outside (gateway and direct port) ==="
code="$(curl -s -o "$TMP_DIR/entrance.html" -w '%{http_code}' -m 5 "${BASE_URL}/console/")"
[[ "$code" == "200" ]] || fail "expected gateway /console/ to return 200 on vulnerable main, got ${code}"
grep -q 'data-lab-page="lab-console-entrance"' "$TMP_DIR/entrance.html" || fail "console entrance marker not found via gateway"

direct_code="$(curl -s -o "$TMP_DIR/direct_ready.json" -w '%{http_code}' -m 3 "${DIRECT_URL}/ready" || true)"
[[ "$direct_code" == "200" ]] || fail "expected direct port ${DIRECT_PORT} to answer /ready on vulnerable main, got ${direct_code}"
python3 - "$TMP_DIR/direct_ready.json" "$SERVICE_ID" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("service") != sys.argv[2]:
    sys.exit(f"FAIL: direct port served an unexpected service: {d}")
PY
echo "REPRODUCED Layer 1: /console/ is reachable through the gateway (${PORT}) and the direct port (${DIRECT_PORT})."

echo "=== [2] Layer 2: data area opened with the initial shared account (all 9 published item kinds) ==="
code="$(curl -s -o "$TMP_DIR/records_shared.json" -w '%{http_code}' -m 5 -u "lab_vendor_shared:lab-initial-0000" "${BASE_URL}/console/api/records")"
[[ "$code" == "200" ]] || fail "expected the initial shared account to read records on vulnerable main, got ${code}"
python3 - "$TMP_DIR/records_shared.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
items = d.get("items") or []
if len(items) != 6:
    sys.exit(f"FAIL: expected 6 records, got {len(items)}")
fields = ("full_name", "birth_date", "gender", "phone", "hire_date", "leave_date",
          "wage_history", "attendance_summary", "leave_reason_code", "social_insurance_history")
for f in fields:
    if not all(f in x for x in items):
        sys.exit(f"FAIL: field {f} missing from records")
names = [x["full_name"] for x in items]
if "山田 太郎" not in names or "090-0000-0011" not in [x["phone"] for x in items]:
    sys.exit("FAIL: expected fictional employee data in records")
print(f"REPRODUCED Layer 2a: initial shared account read {len(items)} records ({', '.join(names[:3])} ...).")
PY

echo "=== [2b] Layer 2: no limit on repeated wrong passwords (lab_ops_b) ==="
for i in $(seq 1 10); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -u "lab_ops_b:wrong-pass-${i}" "${BASE_URL}/console/api/records")"
  [[ "$code" == "401" ]] || fail "expected 401 for wrong password attempt ${i}, got ${code}"
done
code="$(curl -s -o "$TMP_DIR/records_b.json" -w '%{http_code}' -m 5 -u "lab_ops_b:demo-ops-b-pass-2026" "${BASE_URL}/console/api/records")"
[[ "$code" == "200" ]] || fail "expected lab_ops_b to still log in after 10 failures on vulnerable main, got ${code}"
grep -q '山田 太郎' "$TMP_DIR/records_b.json" || fail "records for lab_ops_b did not contain expected data"
echo "REPRODUCED Layer 2b: 10 wrong passwords were not limited; the correct password still opened the data area."

echo "=== [3] Layer 3: no access record was written for any of the requests above ==="
post_logs="$(docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_hr_store -t -A -c "SELECT count(*) FROM console_access_logs;")"
[[ "$post_logs" =~ ^[0-9]+$ ]] || fail "could not read console_access_logs count (got '${post_logs}')"
[[ "$post_logs" == "$pre_logs" ]] || fail "expected no new access logs on vulnerable main (pre=${pre_logs}, post=${post_logs})"
echo "REPRODUCED Layer 3: 12 data-area requests left 0 new rows in console_access_logs."

echo "=== [4] Layer 4: application DB role is a superuser ==="
is_super="$(docker compose exec -T app python3 -c 'import os,psycopg; c=psycopg.connect(os.environ["DATABASE_URL"]); print(c.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()[0])')"
[[ "$is_super" == "True" ]] || fail "expected the app DB role to be a superuser on vulnerable main, got '${is_super}'"
echo "REPRODUCED Layer 4: app DB role lab_console_app is SUPERUSER."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
