"""外部の広告計測ツールに見立てた受信サーバー（教材用・架空）。

端末（利用者のブラウザやアプリ）から届いた計測イベントをメモリに貯め、
パートナー企業の分析担当が見る一覧として /collected で返す。
このサービス自体は演習の修正対象ではない（外部事業者の持ち物という想定）。
"""
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SERVICE_ID = "jusnity-ad-collector-lab"
MAX_BODY = 16 * 1024
_events: list[dict] = []
_lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    server_version = "demo-ad-collector"
    sys_version = ""

    def _send(self, status: int, obj: dict | None = None) -> None:
        body = b"" if obj is None else json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        if obj is not None:
            self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def log_message(self, fmt, *args):  # noqa: N802
        return

    def do_GET(self):  # noqa: N802
        if self.path == "/ready":
            self._send(200, {"service": SERVICE_ID})
        elif self.path == "/collected":
            with _lock:
                self._send(200, {"count": len(_events), "events": list(_events)})
        else:
            self._send(404, {"detail": "not_found"})

    def do_POST(self):  # noqa: N802
        if self.path != "/collect":
            self._send(404, {"detail": "not_found"})
            return
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            length = -1
        if length <= 0 or length > MAX_BODY:
            self._send(400, {"detail": "bad_length"})
            return
        try:
            obj = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            self._send(400, {"detail": "bad_json"})
            return
        if not isinstance(obj, dict):
            self._send(400, {"detail": "bad_json"})
            return
        with _lock:
            _events.append(obj)
        self._send(204)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 9000), Handler).serve_forever()
