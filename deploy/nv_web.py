"""Loopback-only management panel for the Windows tray process."""
from base64 import b64encode
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import secrets
from threading import Lock, Thread

PUBLIC = ("state", "paired", "ready", "running", "task", "poseAvailable", "cuda", "capability", "vramMiB", "dpapi",
          "model", "profile", "dimensions", "completed", "failed", "message", "warning", "host", "name", "port")
STATIC = Path(__file__).with_name("nv")
FILES = {
    "/": ("index.html", "text/html"),
    "/app.js": ("app.js", "text/javascript"),
    "/style.css": ("style.css", "text/css"),
}
CLEAR_FRAGMENT = "history.replaceState(null, '', location.pathname)"
CLEAR_ONLY = "'sha256-" + b64encode(sha256(CLEAR_FRAGMENT.encode()).digest()).decode() + "'"
UNAVAILABLE = f"""<!doctype html><html lang="zh-CN">
<meta charset="utf-8"><meta name="color-scheme" content="dark">
<title>Luma · 无法打开管理页</title><script>{CLEAR_FRAGMENT}</script>
<h1>无法读取 Luma 管理页文件</h1>
<p>请从系统托盘退出 Luma 计算节点，核验桌面包并重新解压到新目录，再创建快捷方式并启动。</p>
</html>""".encode()
CSP = ("default-src 'none'; style-src 'self'; connect-src 'self'; "
       "base-uri 'none'; form-action 'none'; frame-ancestors 'none'; script-src ")


def load_assets():
    """Keep one complete set for the session, or offer repair without loading any files."""
    assets = {}
    try:
        for route, (name, kind) in FILES.items():
            data = (STATIC / name).read_bytes()
            if not data.strip():
                return {}
            assets[route] = kind, data
    except OSError:
        return {}
    return assets


def unique_object(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError
    return fields


def valid_pair(fields):
    # The node additionally verifies the address range and invitation before any connection.
    if fields.keys() != {"host", "port", "name", "code"}:
        return False
    host, port, name, code = (fields[k] for k in ("host", "port", "name", "code"))
    return (isinstance(host, str) and re.fullmatch(r"[0-9.]{7,15}", host)
            and type(port) is int and 1 <= port <= 65535
            and isinstance(name, str) and name.strip() and len(name) <= 64 and name.isprintable()
            and isinstance(code, str) and re.fullmatch(r"luma1\.worker\.[0-9a-f]{64}\.[A-Za-z0-9_-]{43}", code))


class LocalServer(ThreadingHTTPServer):
    allow_reuse_address = False

    def handle_error(self, request, client_address):
        # The default traceback may include credentials from requests or node errors.
        pass


class Handler(BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, *args):
        pass

    def reply(self, status, kind="text/plain", body=b"", scripts="'self'"):
        self.send_response_only(status)
        self.send_header("Content-Type", kind + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", CSP + scripts)
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(body)

    def send_error(self, code, message=None, explain=None):
        self.reply(code)

    def parse_request(self):
        if not super().parse_request():
            return False
        hosts = self.headers.get_all("Host")
        origins = self.headers.get_all("Origin")
        sites = self.headers.get_all("Sec-Fetch-Site")
        static = self.command == "GET"
        origin_ok = origins == [self.server.origin] or (static and origins is None)
        site_ok = sites in (None, ["same-origin"]) or (static and sites == ["none"])
        if hosts != [self.server.authority] or not origin_ok or not site_ok:
            self.reply(403)
            return False
        return True

    def do_GET(self):
        # Use the original target. BaseHTTPRequestHandler normalizes leading slashes.
        target = self.requestline.split()[1]
        if target not in FILES:
            return self.reply(404)
        if not self.server.assets:
            return self.reply(503, "text/html", UNAVAILABLE, CLEAR_ONLY)
        self.reply(200, *self.server.assets[target])

    def do_POST(self):
        if self.requestline.split()[1] != "/api":
            return self.reply(404)
        auth = self.headers.get_all("Authorization", [])
        if (len(auth) != 1 or not auth[0].isascii()
                or not secrets.compare_digest(auth[0], "Bearer " + self.server.token)):
            return self.reply(403)
        lengths = self.headers.get_all("Content-Length", [])
        if (self.headers.get_all("Content-Type") != ["application/json"]
                or len(lengths) != 1 or not re.fullmatch("[1-9][0-9]{0,3}", lengths[0])
                or int(lengths[0]) > 4096 or "Transfer-Encoding" in self.headers
                or "Content-Encoding" in self.headers):
            return self.reply(400)
        try:
            body = self.rfile.read(int(lengths[0]))
            if len(body) != int(lengths[0]):
                return self.reply(400)
            data = json.loads(body.decode("utf-8"), object_pairs_hook=unique_object)
        except (ValueError, RecursionError):
            return self.reply(400)
        if not isinstance(data, dict):
            return self.reply(400)
        action = data.pop("action", None)
        if action == "pair":
            if not valid_pair(data):
                return self.reply(400)
        elif action not in ("status", "check", "start", "pause") or data:
            return self.reply(400)
        try:
            # An authenticated request can still be waiting for its body when the tray exits.
            with self.server.dispatch:
                if not self.server.token:
                    return self.reply(403)
                if action != "status":
                    self.server.manager.action(action, data)
                state = self.server.manager.snapshot()
            report = {key: state[key] for key in PUBLIC if key in state}
            for key in ("surfaceInstalled", "surfaceAvailable", "surfaceFailed",
                        "largeAvailable", "gemmaAvailable", "faceAvailable"):
                if key in state:
                    report[key] = state[key] is True
            body = json.dumps(report).encode()
        except ValueError:
            return self.reply(409)
        except Exception:
            return self.reply(500)
        self.reply(200, "application/json", body)


class Panel:
    def __init__(self, manager):
        self.manager = manager
        self.server = None

    def start(self) -> str:
        if not self.server:
            server = LocalServer(("127.0.0.1", 0), Handler)
            server.assets = load_assets()
            server.authority = f"127.0.0.1:{server.server_port}"
            server.origin = "http://" + server.authority
            server.token = secrets.token_urlsafe(32)
            server.manager = self.manager
            server.dispatch = Lock()
            Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
            self.server = server
        return f"{self.server.origin}/#{self.server.token}"

    def close(self):
        if self.server:
            with self.server.dispatch:
                self.server.token = ""
            self.server.shutdown()
            self.server.server_close()
            self.server = None
