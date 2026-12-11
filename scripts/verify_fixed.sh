#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-23420}"
COLLECTOR_PORT="${LAB_COLLECTOR_PORT:-23421}"
BASE_URL="http://127.0.0.1:${PORT}"
COLLECTOR_URL="http://127.0.0.1:${COLLECTOR_PORT}"
FORCED_REASON="verify_fixed forced row"

TMP_DIR="$(mktemp -d)"

psql_db() {
  docker compose exec -T db psql -U postgres -d lab_game -v ON_ERROR_STOP=1 -q -t -A -c "$1"
}

cleanup() {
  psql_db "DELETE FROM lab_tag_config_changes WHERE reason = '${FORCED_REASON}';" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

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

# jget FILE EXPR -> JSON ファイル d に対する Python 式の結果（文字列は JSON にせずそのまま）
jget() {
  python3 - "$1" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
v = eval(sys.argv[2], {"d": d})
print(v if isinstance(v, str) else json.dumps(v, ensure_ascii=False))
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready, ${COLLECTOR_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  app_resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  col_resp="$(curl -fsS -m 2 "${COLLECTOR_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$app_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-game-tag-lab" and d.get("variant")=="hardened-solution" and d.get("members_seeded")==2 else 1)' 2>/dev/null \
    && printf '%s' "$col_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-ad-collector-lab" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-game-tag-lab (hardened-solution) / jusnity-ad-collector-lab did not become ready on ${BASE_URL} / ${COLLECTOR_URL}" >&2
  exit 1
fi
psql_db "DELETE FROM lab_tag_config_changes WHERE reason = '${FORCED_REASON}';" >/dev/null

echo "=== [1] Layer 1: the device payload never carries internal identifiers (member & guest), even if the config lists one ==="
code="$(req POST /api/guest-login "" "" "$TMP_DIR/guest.json")"
expect_status "$code" 201 "guest login"
guest_token="$(jget "$TMP_DIR/guest.json" 'd["token"]')"
code="$(req GET /api/admin/tag-config tok_partner_editor "" "$TMP_DIR/active0.json")"
expect_status "$code" 200 "active tag config"
code="$(curl -s -m 5 -o "$TMP_DIR/collected0.json" -w '%{http_code}' "${COLLECTOR_URL}/collected" || true)"
expect_status "$code" 200 "collector /collected (before)"

for who in member other guest; do
  case "$who" in
    member) tok="tok_player_yamada" ;;
    other) tok="tok_player_sato" ;;
    *) tok="$guest_token" ;;
  esac
  code="$(req GET /api/me "$tok" "" "$TMP_DIR/me_${who}.json")"
  expect_status "$code" 200 "/api/me (${who})"
  code="$(req GET "/api/ad-tag/payload?event=stage_clear" "$tok" "" "$TMP_DIR/tag_${who}.json")"
  expect_status "$code" 200 "/api/ad-tag/payload stage_clear (${who})"
  code="$(req GET "/api/ad-tag/payload?event=reward_view&os=android" "$tok" "" "$TMP_DIR/tag2_${who}.json")"
  expect_status "$code" 200 "/api/ad-tag/payload reward_view (${who})"
done
for who in member guest; do
  jget "$TMP_DIR/tag_${who}.json" 'd["payload"]' > "$TMP_DIR/beacon_${who}.json"
  code="$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "@$TMP_DIR/beacon_${who}.json" "${COLLECTOR_URL}/collect" || true)"
  expect_status "$code" 204 "beacon to collector (${who})"
done
code="$(curl -s -m 5 -o "$TMP_DIR/collected1.json" -w '%{http_code}' "${COLLECTOR_URL}/collected" || true)"
expect_status "$code" 200 "collector /collected (after)"
code="$(req GET "/api/ad-tag/payload?event=stage_clear" "" "" "$TMP_DIR/unauth.json")"
expect_status "$code" 401 "/api/ad-tag/payload without token"

python3 - "$TMP_DIR" <<'PY'
import base64, hashlib, json, pathlib, sys

d = pathlib.Path(sys.argv[1])
load = lambda n: json.loads((d / n).read_text(encoding="utf-8"))
ALLOWED = {"event", "ad_placement", "os", "app_version", "session_kind"}

ids = {}
for who, kind in (("member", "member"), ("other", "member"), ("guest", "guest")):
    me = load(f"me_{who}.json")
    iid = me.get("internal_user_id") or ""
    if not iid.startswith("iu_") or len(iid) < 12 or me.get("session_kind") != kind:
        sys.exit(f"FAIL: unexpected /api/me for {who}: {me}")
    ids[who] = iid
if len(set(ids.values())) != 3:
    sys.exit(f"FAIL: internal identifiers are not distinct: {ids}")

markers = set()
for iid in ids.values():
    raw = iid.encode()
    markers.update({iid, hashlib.md5(raw).hexdigest(), hashlib.sha1(raw).hexdigest(), hashlib.sha256(raw).hexdigest(),
                    base64.b64encode(raw).decode().rstrip("="), base64.urlsafe_b64encode(raw).decode().rstrip("=")})

active = load("active0.json").get("send_fields") or []
if not active or any(f not in ALLOWED for f in active):
    sys.exit(f"FAIL: the active tag config itself still lists fields outside the allowlist: {active}")
expected_keys = list(active)
for who, kind in (("member", "member"), ("other", "member"), ("guest", "guest")):
    for fname, event, os_name, placement in ((f"tag_{who}.json", "stage_clear", "ios", "stage_end_banner"),
                                            (f"tag2_{who}.json", "reward_view", "android", "reward_video")):
        text = (d / fname).read_text(encoding="utf-8")
        hit = [m for m in markers if m in text]
        if hit:
            sys.exit(f"FAIL: {fname} leaks an internal identifier (or its hash/base64)")
        obj = json.loads(text)
        payload = obj.get("payload")
        if set(obj) != {"endpoint", "payload"} or not isinstance(payload, dict):
            sys.exit(f"FAIL: unexpected payload envelope in {fname}: {obj}")
        if list(payload) != expected_keys:
            sys.exit(f"FAIL: {fname} keys {list(payload)} != active allowed fields {expected_keys}")
        want = {"event": event, "ad_placement": placement, "os": os_name, "session_kind": kind, "app_version": "3.4.0"}
        for k, v in payload.items():
            if v != want[k]:
                sys.exit(f"FAIL: {fname} field {k}={v!r}, expected {want[k]!r}")
        if not {"event", "ad_placement"} <= set(payload):
            sys.exit(f"FAIL: {fname} lost the fields needed for ad measurement: {payload}")

before = load("collected0.json").get("count")
after_obj = load("collected1.json")
if not isinstance(before, int) or after_obj.get("count") != before + 2:
    sys.exit(f"FAIL: collector did not receive exactly 2 beacons (before={before}, after={after_obj.get('count')})")
coll_text = (d / "collected1.json").read_text(encoding="utf-8")
if any(m in coll_text for m in markers):
    sys.exit("FAIL: collector stored an internal identifier")
if load("unauth.json") != {"detail": "authentication_required"}:
    sys.exit(f"FAIL: unexpected 401 body {load('unauth.json')}")
print(f"PASS [1a]: member/guest payloads carry only {expected_keys}; no raw/hashed/base64 internal identifier reached the collector")
PY

# 設定に内部識別子が入り込んでも（審査を経ない書き込みを想定）、端末へ渡す payload には出ないこと
forced_id="$(psql_db "INSERT INTO lab_tag_config_changes (send_fields, reason, submitted_by, approved_by, status, decided_at) VALUES ('{event,ad_placement,os,session_kind,internal_user_id}', '${FORCED_REASON}', 1, 3, 'applied', now() + interval '1 day') RETURNING change_id;" | sed -n '1p')"
if [[ ! "$forced_id" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not insert the forced config row (got '${forced_id}')" >&2
  exit 1
fi
code="$(req GET /api/admin/tag-config tok_partner_editor "" "$TMP_DIR/forced_active.json")"
expect_status "$code" 200 "active tag config (forced)"
for who in member guest; do
  if [[ "$who" == "member" ]]; then tok="tok_player_yamada"; else tok="$guest_token"; fi
  code="$(req GET "/api/ad-tag/payload?event=stage_clear" "$tok" "" "$TMP_DIR/forced_tag_${who}.json")"
  expect_status "$code" 200 "/api/ad-tag/payload under forced config (${who})"
done
python3 - "$TMP_DIR" "$forced_id" <<'PY'
import json, pathlib, sys

d = pathlib.Path(sys.argv[1])
active = json.loads((d / "forced_active.json").read_text(encoding="utf-8"))
if str(active.get("change_id")) != sys.argv[2] or "internal_user_id" not in active.get("send_fields", []):
    sys.exit(f"FAIL: forced config row is not the active config: {active}")
for who in ("member", "guest"):
    iid = json.loads((d / f"me_{who}.json").read_text(encoding="utf-8"))["internal_user_id"]
    text = (d / f"forced_tag_{who}.json").read_text(encoding="utf-8")
    payload = json.loads(text)["payload"]
    if iid in text or "internal_user_id" in payload:
        sys.exit(f"FAIL: payload builder sent the internal identifier when the config listed it ({who})")
    if list(payload) != ["event", "ad_placement", "os", "session_kind"]:
        sys.exit(f"FAIL: unexpected payload under forced config ({who}): {payload}")
print("PASS [1b]: even with internal_user_id forced into the active config, the payload builder dropped it")
PY
deleted="$(psql_db "DELETE FROM lab_tag_config_changes WHERE change_id = ${forced_id} RETURNING change_id;" | sed -n '1p')"
if [[ "$deleted" != "$forced_id" ]]; then
  echo "FAIL: could not remove the forced config row ${forced_id}" >&2
  exit 1
fi
code="$(req GET /api/admin/tag-config tok_partner_editor "" "$TMP_DIR/active_restored.json")"
expect_status "$code" 200 "active tag config (restored)"
if [[ "$(jget "$TMP_DIR/active_restored.json" 'd["change_id"]')" != "$(jget "$TMP_DIR/active0.json" 'd["change_id"]')" ]]; then
  echo "FAIL: active config was not restored after removing the forced row" >&2
  exit 1
fi

echo "=== [2] Layer 2: config changes are checked against the allowlist and applied only after cross-org review ==="
c0="$(jget "$TMP_DIR/active0.json" 'd["change_id"]')"
target="$(jget "$TMP_DIR/active0.json" '[f for f in d["send_fields"] if f != "app_version"] if "app_version" in d["send_fields"] else d["send_fields"] + ["app_version"]')"

for spec in \
  '422|tok_partner_editor|{"send_fields": ["event", "ad_placement", "os", "session_kind", "internal_user_id"], "reason": "verify"}' \
  '422|tok_partner_editor|{"send_fields": ["event", "ad_placement", "contact_email"], "reason": "verify"}' \
  '422|tok_partner_editor|{"send_fields": [], "reason": "verify"}' \
  '403|tok_platform_reviewer|{"send_fields": ["event", "ad_placement"], "reason": "verify"}' \
  '401||{"send_fields": ["event", "ad_placement"], "reason": "verify"}' \
  '401|tok_player_yamada|{"send_fields": ["event", "ad_placement"], "reason": "verify"}'; do
  want="${spec%%|*}"
  rest="${spec#*|}"
  tok="${rest%%|*}"
  body="${rest#*|}"
  code="$(req POST /api/admin/tag-config/changes "$tok" "$body" "$TMP_DIR/reject.json")"
  expect_status "$code" "$want" "rejected change (${tok:-no token}: ${body})"
  if [[ "$want" == "422" && "$body" == *internal_user_id* ]]; then
    if [[ "$(jget "$TMP_DIR/reject.json" 'd["detail"]["error"] + ":" + ",".join(d["detail"]["fields"])')" != "field_not_allowed:internal_user_id" ]]; then
      echo "FAIL: unexpected 422 body $(cat "$TMP_DIR/reject.json")" >&2
      exit 1
    fi
  fi
done

code="$(req POST /api/admin/tag-config/changes tok_partner_editor "{\"send_fields\": ${target}, \"reason\": \"verify: toggle app_version\"}" "$TMP_DIR/pending.json")"
expect_status "$code" 202 "allowed change by partner editor"
if [[ "$(jget "$TMP_DIR/pending.json" 'd["status"]')" != "pending_review" ]]; then
  echo "FAIL: allowed change was not left pending_review: $(cat "$TMP_DIR/pending.json")" >&2
  exit 1
fi
cid="$(jget "$TMP_DIR/pending.json" 'd["change_id"]')"

for tok in tok_partner_editor tok_partner_lead; do
  code="$(req POST "/api/admin/tag-config/changes/${cid}/approve" "$tok" "" "$TMP_DIR/deny.json")"
  expect_status "$code" 403 "approval by ${tok} (same organization)"
  if [[ "$(jget "$TMP_DIR/deny.json" 'd["detail"]')" != "cross_org_review_required" ]]; then
    echo "FAIL: unexpected 403 body $(cat "$TMP_DIR/deny.json")" >&2
    exit 1
  fi
done
code="$(req POST "/api/admin/tag-config/changes/${cid}/approve" "" "" "$TMP_DIR/deny.json")"
expect_status "$code" 401 "approval without token"
code="$(req POST "/api/admin/tag-config/changes/${cid}/approve" tok_player_sato "" "$TMP_DIR/deny.json")"
expect_status "$code" 401 "approval with a player token"

code="$(req GET /api/admin/tag-config tok_partner_editor "" "$TMP_DIR/active_pending.json")"
expect_status "$code" 200 "active tag config (pending)"
code="$(req GET "/api/ad-tag/payload?event=stage_clear" tok_player_sato "" "$TMP_DIR/tag_pending.json")"
expect_status "$code" 200 "/api/ad-tag/payload (pending)"
python3 - "$TMP_DIR" "$c0" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
active = json.loads((d / "active_pending.json").read_text(encoding="utf-8"))
before = json.loads((d / "active0.json").read_text(encoding="utf-8"))
payload = json.loads((d / "tag_pending.json").read_text(encoding="utf-8"))["payload"]
if str(active.get("change_id")) != sys.argv[2] or active.get("send_fields") != before.get("send_fields"):
    sys.exit(f"FAIL: a rejected or unapproved change took effect: {active}")
if list(payload) != before["send_fields"]:
    sys.exit(f"FAIL: device payload changed before review: {payload}")
print("PASS [2a]: disallowed fields -> 422, non-editor -> 403, no/invalid operator -> 401, and the pending change has no effect yet")
PY

code="$(req POST "/api/admin/tag-config/changes/${cid}/approve" tok_platform_reviewer "" "$TMP_DIR/approved.json")"
expect_status "$code" 200 "approval by platform reviewer"
code="$(req POST "/api/admin/tag-config/changes/${cid}/approve" tok_platform_reviewer "" "$TMP_DIR/again.json")"
expect_status "$code" 409 "second approval"
code="$(req GET /api/admin/tag-config tok_partner_editor "" "$TMP_DIR/active1.json")"
expect_status "$code" 200 "active tag config (approved)"
code="$(req GET "/api/ad-tag/payload?event=stage_clear" tok_player_sato "" "$TMP_DIR/tag_approved.json")"
expect_status "$code" 200 "/api/ad-tag/payload (approved)"

# 審査待ちの行に許可外の項目が入り込んでいても（審査を経ない書き込みを想定）、承認時に拒否されること
forced_pending="$(psql_db "INSERT INTO lab_tag_config_changes (send_fields, reason, submitted_by, status) VALUES ('{event,ad_placement,internal_user_id}', '${FORCED_REASON}', 1, 'pending_review') RETURNING change_id;" | sed -n '1p')"
if [[ ! "$forced_pending" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not insert the forced pending row (got '${forced_pending}')" >&2
  exit 1
fi
code="$(req POST "/api/admin/tag-config/changes/${forced_pending}/approve" tok_platform_reviewer "" "$TMP_DIR/forced_approve.json")"
expect_status "$code" 422 "approval of a pending change with a disallowed field"
forced_status="$(psql_db "SELECT status FROM lab_tag_config_changes WHERE change_id = ${forced_pending};" | sed -n '1p')"
if [[ "$forced_status" != "pending_review" ]]; then
  echo "FAIL: forced pending row changed to '${forced_status}'" >&2
  exit 1
fi
psql_db "DELETE FROM lab_tag_config_changes WHERE change_id = ${forced_pending};" >/dev/null

python3 - "$TMP_DIR" "$cid" "$target" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
target = json.loads(sys.argv[3])
approved = json.loads((d / "approved.json").read_text(encoding="utf-8"))
active = json.loads((d / "active1.json").read_text(encoding="utf-8"))
payload = json.loads((d / "tag_approved.json").read_text(encoding="utf-8"))["payload"]
if approved.get("status") != "applied" or str(approved.get("change_id")) != sys.argv[2]:
    sys.exit(f"FAIL: unexpected approval body {approved}")
if str(active.get("change_id")) != sys.argv[2] or active.get("send_fields") != target:
    sys.exit(f"FAIL: approved change is not active: {active}")
if list(payload) != target or ("app_version" in target and payload.get("app_version") != "3.4.0"):
    sys.exit(f"FAIL: device payload does not follow the approved change: {payload}")
print(f"PASS [2b]: platform reviewer approval applied change {sys.argv[2]} -> {target}; re-approval 409; disallowed field rejected again at approval")
PY

echo "=== [3] Layer 3: the external-transmission notice always matches what the device sends ==="
check_notice() {
  local label="$1"
  local code
  code="$(req GET /api/privacy/external-transmissions "" "" "$TMP_DIR/notice.json")"
  expect_status "$code" 200 "external transmission notice (${label})"
  code="$(req GET "/api/ad-tag/payload?event=stage_clear" tok_player_yamada "" "$TMP_DIR/notice_tag.json")"
  expect_status "$code" 200 "/api/ad-tag/payload (${label})"
  python3 - "$TMP_DIR" "$label" <<'PY'
import json, pathlib, sys
d = pathlib.Path(sys.argv[1])
notice = json.loads((d / "notice.json").read_text(encoding="utf-8"))
payload = json.loads((d / "notice_tag.json").read_text(encoding="utf-8"))["payload"]
dests = notice.get("destinations") or []
if len(dests) != 1 or not dests[0].get("recipient") or not dests[0].get("purpose"):
    sys.exit(f"FAIL: unexpected destinations in notice: {dests}")
items = dests[0].get("items") or []
fields = [i.get("field") for i in items]
if fields != list(payload):
    sys.exit(f"FAIL ({sys.argv[2]}): notice lists {fields} but the device sends {list(payload)}")
if any(not i.get("label") for i in items):
    sys.exit(f"FAIL ({sys.argv[2]}): notice item without label: {items}")
print(f"PASS [3] ({sys.argv[2]}): notice lists exactly the sent fields {fields}")
PY
}

check_notice "after layer-2 change"
os_target="$(jget "$TMP_DIR/active1.json" '[f for f in d["send_fields"] if f != "os"] if "os" in d["send_fields"] else d["send_fields"] + ["os"]')"
code="$(req POST /api/admin/tag-config/changes tok_partner_editor "{\"send_fields\": ${os_target}, \"reason\": \"verify: toggle os\"}" "$TMP_DIR/pending2.json")"
expect_status "$code" 202 "second allowed change"
cid2="$(jget "$TMP_DIR/pending2.json" 'd["change_id"]')"
code="$(req POST "/api/admin/tag-config/changes/${cid2}/approve" tok_platform_reviewer "" "$TMP_DIR/approved2.json")"
expect_status "$code" 200 "approval of second change"
check_notice "after toggling os"

echo "ALL FIXED VERIFICATION CHECKS PASSED"
