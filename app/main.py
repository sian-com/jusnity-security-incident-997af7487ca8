"""教材用のゲーム配信ポータル（架空）。

ゲーム画面に埋め込んだ広告計測タグ（SDK 相当）は、/api/ad-tag/payload が返す内容を
そのまま外部の広告計測ツール（collector）へ端末から送る。送る項目は計測タグの設定
（lab_tag_config_changes の有効な行）で決まる。
"""
import os
import secrets

import psycopg
from fastapi import FastAPI, Header, HTTPException, Query
from fastapi.responses import HTMLResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
COLLECTOR_PUBLIC_URL = os.environ.get("COLLECTOR_PUBLIC_URL", "http://127.0.0.1:23421/collect")
SERVICE_ID = "jusnity-game-tag-lab"
VARIANT = "vulnerable-main"
APP_VERSION = "3.4.0"

AD_PLACEMENTS = {
    "stage_clear": "stage_end_banner",
    "reward_view": "reward_video",
    "title_open": "title_banner",
}

# 送る項目ごとの値の取り出し方（教材用の計測 SDK に相当）
FIELD_RESOLVERS = {
    "event": lambda ctx: ctx["event"],
    "ad_placement": lambda ctx: AD_PLACEMENTS[ctx["event"]],
    "os": lambda ctx: ctx["os"],
    "app_version": lambda ctx: APP_VERSION,
    "session_kind": lambda ctx: ctx["player"]["session_kind"],
    "internal_user_id": lambda ctx: ctx["player"]["internal_user_id"],
}

FIELD_LABELS = {
    "event": "ゲーム内のイベント名",
    "ad_placement": "広告の表示枠",
    "os": "端末のOSの種類",
    "app_version": "アプリのバージョン",
    "session_kind": "ログインの種類（会員・ゲスト）",
    "internal_user_id": "利用者の内部識別子",
}

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


class TagConfigChange(BaseModel):
    send_fields: list[str]
    reason: str = ""


def db() -> psycopg.Connection:
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def bearer(authorization: str | None) -> str | None:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    tok = authorization[len("Bearer "):].strip()
    return tok or None


def current_player(conn: psycopg.Connection, authorization: str | None) -> dict:
    tok = bearer(authorization)
    row = conn.execute(
        "SELECT player_id, display_name, session_kind, internal_user_id FROM lab_players WHERE player_token = %s",
        (tok,),
    ).fetchone() if tok else None
    if not row:
        raise HTTPException(status_code=401, detail="authentication_required")
    return row


def current_operator(conn: psycopg.Connection, authorization: str | None) -> dict:
    tok = bearer(authorization)
    row = conn.execute(
        "SELECT operator_id, display_name, org, role FROM lab_operators WHERE operator_token = %s",
        (tok,),
    ).fetchone() if tok else None
    if not row:
        raise HTTPException(status_code=401, detail="authentication_required")
    return row


def active_config(conn: psycopg.Connection) -> dict:
    row = conn.execute(
        "SELECT change_id, send_fields, decided_at FROM lab_tag_config_changes "
        "WHERE status = 'applied' ORDER BY decided_at DESC, change_id DESC LIMIT 1"
    ).fetchone()
    if not row:
        raise HTTPException(status_code=503, detail="no_active_tag_config")
    return row


def build_payload(fields: list[str], ctx: dict) -> dict:
    payload = {}
    for field in fields:
        resolver = FIELD_RESOLVERS.get(field)
        if resolver is None:
            continue
        payload[field] = resolver(ctx)
    return payload


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_players WHERE session_kind = 'member'").fetchone()["n"]
    return {"service": SERVICE_ID, "variant": VARIANT, "members_seeded": n}


@app.get("/play", response_class=HTMLResponse)
def play():
    return """<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><title>demo puzzle（教材用）</title></head>
<body>
<h1>demo puzzle</h1>
<p>ステージをクリアすると、広告計測タグが計測イベントを送ります（教材用の架空ゲーム）。</p>
<button id="clear">ステージクリア</button>
<script id="demo-ad-tag">
document.getElementById("clear").addEventListener("click", async () => {
  const token = sessionStorage.getItem("demo_player_token");
  const r = await fetch("/api/ad-tag/payload?event=stage_clear", {headers: {Authorization: "Bearer " + token}});
  if (!r.ok) return;
  const tag = await r.json();
  navigator.sendBeacon(tag.endpoint, new Blob([JSON.stringify(tag.payload)], {type: "application/json"}));
});
</script>
</body></html>"""


@app.get("/api/me")
def me(authorization: str | None = Header(default=None)):
    with db() as conn:
        p = current_player(conn, authorization)
    return {"display_name": p["display_name"], "session_kind": p["session_kind"], "internal_user_id": p["internal_user_id"]}


@app.post("/api/guest-login", status_code=201)
def guest_login():
    tok = "tok_guest_" + secrets.token_hex(12)
    with db() as conn:
        conn.execute(
            "INSERT INTO lab_players (display_name, session_kind, player_token) VALUES ('ゲスト', 'guest', %s)",
            (tok,),
        )
    return {"token": tok, "session_kind": "guest"}


@app.get("/api/ad-tag/payload")
def ad_tag_payload(
    event: str = "stage_clear",
    device_os: str = Query(default="ios", alias="os"),
    authorization: str | None = Header(default=None),
):
    if event not in AD_PLACEMENTS:
        raise HTTPException(status_code=422, detail="unknown_event")
    if device_os not in ("ios", "android"):
        raise HTTPException(status_code=422, detail="unknown_os")
    with db() as conn:
        player = current_player(conn, authorization)
        cfg = active_config(conn)
    payload = build_payload(cfg["send_fields"], {"event": event, "os": device_os, "player": player})
    return {"endpoint": COLLECTOR_PUBLIC_URL, "payload": payload}


@app.get("/api/admin/tag-config")
def get_tag_config(authorization: str | None = Header(default=None)):
    with db() as conn:
        current_operator(conn, authorization)
        cfg = active_config(conn)
    return {"change_id": cfg["change_id"], "send_fields": cfg["send_fields"], "decided_at": cfg["decided_at"].isoformat()}


@app.get("/api/admin/tag-config/changes")
def list_tag_config_changes(authorization: str | None = Header(default=None)):
    with db() as conn:
        current_operator(conn, authorization)
        rows = conn.execute(
            "SELECT change_id, send_fields, reason, submitted_by, approved_by, status FROM lab_tag_config_changes ORDER BY change_id"
        ).fetchall()
    return {"changes": rows}


@app.post("/api/admin/tag-config/changes", status_code=201)
def submit_tag_config_change(body: TagConfigChange, authorization: str | None = Header(default=None)):
    with db() as conn:
        op = current_operator(conn, authorization)
        # 設定変更はそのまま有効になる（送る項目の中身も、別の人の確認も見ていない）
        row = conn.execute(
            "INSERT INTO lab_tag_config_changes (send_fields, reason, submitted_by, status, decided_at) "
            "VALUES (%s, %s, %s, 'applied', now()) RETURNING change_id, status, send_fields",
            (body.send_fields, body.reason, op["operator_id"]),
        ).fetchone()
    return row


@app.post("/api/admin/tag-config/changes/{change_id}/approve")
def approve_tag_config_change(change_id: int, authorization: str | None = Header(default=None)):
    with db() as conn:
        op = current_operator(conn, authorization)
        row = conn.execute(
            "SELECT change_id, status FROM lab_tag_config_changes WHERE change_id = %s", (change_id,)
        ).fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="change_not_found")
        if row["status"] != "pending_review":
            raise HTTPException(status_code=409, detail="not_pending")
        row = conn.execute(
            "UPDATE lab_tag_config_changes SET status = 'applied', approved_by = %s, decided_at = now() "
            "WHERE change_id = %s RETURNING change_id, status, send_fields",
            (op["operator_id"], change_id),
        ).fetchone()
    return row


@app.get("/api/privacy/external-transmissions")
def external_transmissions():
    # 利用者向けの「外部送信の公表」。手で書いた一覧をそのまま返す
    with db() as conn:
        rows = conn.execute(
            "SELECT recipient, purpose, item_field, item_label FROM lab_privacy_disclosures ORDER BY disclosure_id"
        ).fetchall()
    dest: dict[tuple, list] = {}
    for r in rows:
        dest.setdefault((r["recipient"], r["purpose"]), []).append({"field": r["item_field"], "label": r["item_label"]})
    return {
        "destinations": [
            {"recipient": rcpt, "purpose": purpose, "items": items}
            for (rcpt, purpose), items in dest.items()
        ]
    }
