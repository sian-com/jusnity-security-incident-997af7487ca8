#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23420}"
COLLECTOR_PORT="${LAB_COLLECTOR_PORT:-23421}"
BASE_URL="http://127.0.0.1:${PORT}"
COLLECTOR_URL="http://127.0.0.1:${COLLECTOR_PORT}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# req METHOD PATH TOKEN BODY OUTFILE -> HTTP ステータスを標準出力へ（接続失敗は 000）
req() {
  local method="$1" path="$2" token="$3" body="$4" out="$5"
  local args=(-s -m 5 -o "$out" -w '%{http_code}' -X "$method")
  if [[ -n "$token" ]]; then
    args+=(-H "Authorization: Bearer ${token}")
  fi
  if [[ -n "$body" ]]; then
    args+=(-H "Content-Type: application/json" --data "$body")
  fi
  curl "${args[@]}" "${BASE_URL}${path}" || true
}

expect_status() {
  local got="$1" want="$2" label="$3"
  if [[ "$got" != "$want" ]]; then
    echo "FAIL: ${label}: expected HTTP ${want}, got ${got}" >&2
    exit 1
  fi
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready, ${COLLECTOR_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  app_resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  col_resp="$(curl -fsS -m 2 "${COLLECTOR_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$app_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-game-tag-lab" else 1)' 2>/dev/null \
    && printf '%s' "$col_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-ad-collector-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-game-tag-lab / jusnity-ad-collector-lab did not become ready on ${BASE_URL} / ${COLLECTOR_URL}" >&2
  exit 1
fi

echo "=== [1] Layer 1: the ad tag payload sent from the device carries the internal user identifier (member & guest) ==="
code="$(req POST /api/guest-login "" "" "$TMP_DIR/guest.json")"
expect_status "$code" 201 "guest login"
guest_token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$TMP_DIR/guest.json")"

for who in member guest; do
  if [[ "$who" == "member" ]]; then tok="tok_player_yamada"; else tok="$guest_token"; fi
  code="$(req GET /api/me "$tok" "" "$TMP_DIR/me_${who}.json")"
  expect_status "$code" 200 "/api/me (${who})"
  code="$(req GET "/api/ad-tag/payload?event=stage_clear" "$tok" "" "$TMP_DIR/tag_${who}.json")"
  expect_status "$code" 200 "/api/ad-tag/payload (${who})"
  # 端末の計測タグと同じく、返ってきた payload をそのまま外部の広告計測ツールへ送る
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["payload"], ensure_ascii=False))' "$TMP_DIR/tag_${who}.json" > "$TMP_DIR/beacon_${who}.json"
  code="$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "@$TMP_DIR/beacon_${who}.json" "${COLLECTOR_URL}/collect" || true)"
  expect_status "$code" 204 "beacon to collector (${who})"
done
code="$(curl -s -m 5 -o "$TMP_DIR/collected.json" -w '%{http_code}' "${COLLECTOR_URL}/collected" || true)"
expect_status "$code" 200 "collector /collected"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys

d = pathlib.Path(sys.argv[1])
collected = json.loads((d / "collected.json").read_text(encoding="utf-8")).get("events", [])
for who, kind in (("member", "member"), ("guest", "guest")):
    me = json.loads((d / f"me_{who}.json").read_text(encoding="utf-8"))
    iid = me.get("internal_user_id") or ""
    if not iid.startswith("iu_") or me.get("session_kind") != kind:
        sys.exit(f"FAIL: unexpected /api/me for {who}: {me}")
    payload = json.loads((d / f"tag_{who}.json").read_text(encoding="utf-8")).get("payload", {})
    if payload.get("internal_user_id") != iid:
        sys.exit(f"FAIL: expected payload for {who} to carry its internal identifier on vulnerable main, got {payload}")
    if payload.get("event") != "stage_clear" or payload.get("session_kind") != kind:
        sys.exit(f"FAIL: unexpected payload shape for {who}: {payload}")
    if not any(isinstance(e, dict) and e.get("internal_user_id") == iid for e in collected):
        sys.exit(f"FAIL: collector did not store the {who} internal identifier")
    print(f"REPRODUCED [1] ({who}): internal identifier {iid[:7]}... reached the external ad measurement tool")
PY

echo "=== [2] Layer 2: a tag config change is applied at once (no field check, no review by the other organization) ==="
body='{"send_fields": ["event", "ad_placement", "os", "session_kind", "internal_user_id", "app_version"], "reason": "reproduce: change without review"}'
code="$(req POST /api/admin/tag-config/changes tok_partner_editor "$body" "$TMP_DIR/change.json")"
expect_status "$code" 201 "tag config change by partner editor"
code="$(req GET /api/admin/tag-config tok_partner_editor "" "$TMP_DIR/active.json")"
expect_status "$code" 200 "active tag config"
code="$(req GET "/api/ad-tag/payload?event=stage_clear" tok_player_sato "" "$TMP_DIR/tag_after.json")"
expect_status "$code" 200 "/api/ad-tag/payload after change"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys

d = pathlib.Path(sys.argv[1])
change = json.loads((d / "change.json").read_text(encoding="utf-8"))
active = json.loads((d / "active.json").read_text(encoding="utf-8"))
payload = json.loads((d / "tag_after.json").read_text(encoding="utf-8")).get("payload", {})
if change.get("status") != "applied":
    sys.exit(f"FAIL: expected the change to be applied immediately on vulnerable main, got {change}")
if active.get("change_id") != change.get("change_id") or "internal_user_id" not in active.get("send_fields", []):
    sys.exit(f"FAIL: expected the submitted change (with internal_user_id) to be the active config, got {active}")
if "app_version" not in payload or "internal_user_id" not in payload:
    sys.exit(f"FAIL: expected the change to reach the device payload at once, got {payload}")
print(f"REPRODUCED [2]: change {change['change_id']} with internal_user_id was applied by the submitter alone (no review, no field check)")
PY

echo "=== [3] Layer 3: the public external-transmission notice does not list what is actually sent ==="
code="$(req GET /api/privacy/external-transmissions "" "" "$TMP_DIR/disclosure.json")"
expect_status "$code" 200 "external transmission notice"

python3 - "$TMP_DIR" <<'PY'
import json, pathlib, sys

d = pathlib.Path(sys.argv[1])
disc = json.loads((d / "disclosure.json").read_text(encoding="utf-8"))
payload = json.loads((d / "tag_after.json").read_text(encoding="utf-8")).get("payload", {})
listed = {i.get("field") for dest in disc.get("destinations", []) for i in dest.get("items", [])}
missing = sorted(set(payload) - listed)
if "internal_user_id" not in missing or "app_version" not in missing:
    sys.exit(f"FAIL: expected internal_user_id and app_version to be missing from the notice on vulnerable main, missing={missing}")
print(f"REPRODUCED [3]: fields sent but not disclosed = {missing}")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
