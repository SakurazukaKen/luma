"""Loopback and browser-preview fixture for the Windows node. No worker imports."""
from contextlib import redirect_stderr, redirect_stdout
import http.client
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    import nv_web
finally:
    sys.path.pop(0)


INVITATION = "luma1.worker." + "a" * 64 + "." + "z" * 43
PAIR = dict(host="192.168.1.10", port=7443, name="影像工作站", code=INVITATION)


class Demo:
    def __init__(self):
        self.status = dict(
            state="idle", paired=False, ready=True, running=False, cuda="12.8", capability="8.9",
            vramMiB=16375, dpapi="ok", model="EmbeddingGemma 2 · 560", completed=0, failed=0,
            profile="semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", dimensions=768,
            message="本机检查通过，可以配对。", host="", name="", port=7443,
        )

    def snapshot(self):
        return self.status.copy()

    def action(self, name, fields):
        if name == "check" and not fields:
            self.status.update(state="idle", ready=True, message="本机检查通过。")
        elif name == "pair" and fields == PAIR:
            self.status.update(state="idle", paired=True, host=fields["host"], port=fields["port"],
                               name=fields["name"], message="配对成功，可以启动。")
        elif name == "start" and not fields:
            self.status.update(state="waiting", running=True, message="等待 NAS 分派任务。")
        elif name == "pause" and not fields:
            self.status.update(state="paused", running=False, message="已在本机暂停。")
        else:
            raise ValueError("unavailable")


class SurfaceStatus(unittest.TestCase):
    def test_standby_rejects_task_selection_and_exposes_only_capabilities_and_public_warning(self):
        from contextlib import nullcontext
        from types import SimpleNamespace

        manager = Demo()
        selected = []
        manager.action = lambda action, fields: selected.append((action, fields))
        manager.status.update(largeAvailable=True, gemmaAvailable=True, faceAvailable=True, task="face",
                              model="SCRFD-10GF + LVFace-B · CUDA", profile="face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2",
                              dimensions=512, warning="姿态不可用", model_dir="private",
                              faces={"detections": [{"vector": ["private"]}]}, detections=["private"])
        server = SimpleNamespace(manager=manager, token="fixture", dispatch=nullcontext())
        for payload, expected in ((dict(action="select", task="gemma"), 400), (dict(action="status"), 200)):
            body = json.dumps(payload).encode()
            headers = {"Content-Type": "application/json", "Content-Length": str(len(body)),
                       "Authorization": "Bearer fixture"}
            request = http.client.HTTPMessage()
            for key, value in headers.items():
                request[key] = value
            response = []
            handler = SimpleNamespace(requestline="POST /api HTTP/1.1", server=server, headers=request,
                                      rfile=io.BytesIO(body), reply=lambda *args: response.append(args))
            nv_web.Handler.do_POST(handler)
            self.assertEqual(response[0][0], expected)
        self.assertEqual(selected, [])
        self.assertNotIn("largeAvailable", json.loads(response[0][2]))
        self.assertEqual(json.loads(response[0][2])["warning"], "姿态不可用")
        self.assertIs(json.loads(response[0][2])["gemmaAvailable"], True)
        report = json.loads(response[0][2])
        self.assertIs(report["faceAvailable"], True)
        self.assertEqual((report["task"], report["profile"], report["dimensions"]),
                         ("face", "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2", 512))
        self.assertNotIn(b"private", response[0][2])

    def test_the_panel_only_receives_boolean_capabilities_never_a_lease_or_geometry(self):
        from contextlib import nullcontext
        from types import SimpleNamespace

        for value in (True, False, {"vertices": "private"}):
            manager = Demo()
            manager.status.update(surfaceInstalled=True, surfaceAvailable=value, lease="private",
                                  surface={"faces": "private"}, guide={"nose": "private"})
            server = SimpleNamespace(manager=manager, token="fixture", dispatch=nullcontext())
            headers = http.client.HTTPMessage()
            body = b'{"action":"status"}'
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = str(len(body))
            headers["Authorization"] = "Bearer fixture"
            response = []
            handler = SimpleNamespace(requestline="POST /api HTTP/1.1", server=server, headers=headers,
                                      rfile=io.BytesIO(body), reply=lambda *args: response.append(args))
            nv_web.Handler.do_POST(handler)
            code, _, data = response[0]
            self.assertEqual(code, 200)
            status = json.loads(data)
            self.assertIs(status["surfaceInstalled"], True)
            self.assertIs(status["surfaceAvailable"], value is True)
            self.assertNotIn(b"private", data)


class PanelTests(unittest.TestCase):
    def setUp(self):
        self.manager = Demo()
        self.panel = nv_web.Panel(self.manager)
        self.addCleanup(self.panel.close)
        self.url = urlsplit(self.panel.start())

    def headers(self):
        return {"Origin": "http://" + self.url.netloc, "Content-Type": "application/json",
                "Authorization": "Bearer " + self.url.fragment}

    def api(self, action="status", **fields):
        return self.request("/api", "POST", headers=self.headers(), body=json.dumps(dict(action=action, **fields)))

    def request(self, path="/", method="GET", **kwargs):
        connection = http.client.HTTPConnection(self.url.netloc, timeout=2)
        try:
            connection.request(method, path, **kwargs)
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    def test_open_and_close_local_panel(self):
        self.assertEqual(self.url.scheme, "http")
        self.assertEqual(self.url.hostname, "127.0.0.1")
        self.assertGreater(self.url.port, 0)
        self.assertFalse(self.url.query)
        self.assertRegex(self.url.fragment, r"^[A-Za-z0-9_-]{43}$")
        status, headers, body = self.request()
        self.assertEqual(status, 200)
        self.assertEqual(headers.get_content_type(), "text/html")
        self.assertIn("计算节点", body.decode())
        self.assertNotIn(self.url.fragment.encode(), body)
        self.panel.close()
        with self.assertRaises(OSError):
            self.request()

    def test_only_serve_bundled_files_with_isolation_and_no_cache(self):
        for path, kind in [("/", "text/html"), ("/style.css", "text/css"), ("/app.js", "text/javascript")]:
            status, headers, body = self.request(path)
            self.assertEqual(status, 200)
            self.assertEqual(headers.get_content_type(), kind)
            self.assertTrue(body)
            self.assertNotIn(self.url.fragment.encode(), body)
            self.assertNotIn("Access-Control-Allow-Origin", headers)
            self.assertNotIn("Set-Cookie", headers)
            self.assertEqual(headers["Cache-Control"], "no-store")
            self.assertEqual(headers["Referrer-Policy"], "no-referrer")
            self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
            for rule in ("default-src 'none'", "script-src 'self'", "connect-src 'self'",
                         "frame-ancestors 'none'", "form-action 'none'", "base-uri 'none'"):
                self.assertIn(rule, headers["Content-Security-Policy"])
        for path in ("/../nv_web.py", "/index.html", "//app.js", "/app.js?v=1", "/%2e%2e/.env"):
            self.assertEqual(self.request(path)[0], 404)

    def test_missing_assets_show_a_private_repair_message_instead_of_a_loading_screen(self):
        read_bytes = Path.read_bytes
        for filename in ("app.js", "index.html", "style.css"):
            def read(path):
                if path.name == filename:
                    raise OSError("private-path " + self.url.geturl())
                return read_bytes(path)

            stream = io.StringIO()
            self.panel.close()
            with patch.object(Path, "read_bytes", read), redirect_stderr(stream), redirect_stdout(stream):
                self.url = urlsplit(self.panel.start())
                for target in ("/", "/app.js", "/style.css"):
                    status, headers, body = self.request(target)
                    self.assertEqual(status, 503, filename)
                    self.assertEqual(headers["Cache-Control"], "no-store")
                    text = body.decode()
                    self.assertIn("管理页", text)
                    self.assertIn("重新解压", text)
                    self.assertNotIn("正在读取", text)
                    for secret in ("private-path", self.url.netloc, self.url.fragment, filename, "http://"):
                        self.assertNotIn(secret, text)
            self.assertEqual(stream.getvalue(), "")

    def test_repair_page_can_clear_the_fragment_without_loading_any_script_file(self):
        self.panel.close()
        with patch.object(Path, "read_bytes", side_effect=PermissionError):
            self.url = urlsplit(self.panel.start())
            status, headers, body = self.request()
        self.assertEqual(status, 503)
        self.assertIn(b"history.replaceState", body)
        self.assertNotIn(b" src=", body)
        self.assertIn("script-src 'sha256-", headers["Content-Security-Policy"])
        self.assertNotIn("'unsafe-inline'", headers["Content-Security-Policy"])

    def test_empty_browser_script_recovers_after_replacing_kit_and_restarting(self):
        self.panel.close()
        read_bytes = Path.read_bytes
        with patch.object(Path, "read_bytes", lambda path: b"" if path.name == "app.js" else read_bytes(path)):
            self.url = urlsplit(self.panel.start())
            self.assertEqual(self.request()[0], 503)
        self.panel.close()
        self.url = urlsplit(self.panel.start())
        self.assertEqual(self.request()[0], 200)
        self.assertEqual(self.request("/app.js")[0], 200)

    def test_local_host_and_origin_only(self):
        for headers in [{"Host": "localhost:" + str(self.url.port)}, {"Host": "attacker.invalid"},
                        {"Host": "127.0.0.1"}, {"Origin": "null"}, {"Origin": "https://attacker.invalid"},
                        {"Origin": "http://127.0.0.1:1"}, {"Sec-Fetch-Site": "cross-site"}]:
            self.assertEqual(self.request(headers=headers)[0], 403)
            status, response, body = self.request("/api", "POST", headers=self.headers() | headers,
                                                  body='{"action":"status"}')
            self.assertEqual(status, 403)
            self.assertNotIn("Access-Control-Allow-Origin", response)
            self.assertFalse(body)
        self.assertNotEqual(self.request("/api", "OPTIONS")[0], 200)

    def test_status_needs_origin_and_this_session_token_and_only_returns_public_fields(self):
        other = nv_web.Panel(Demo())
        self.addCleanup(other.close)
        old_token = urlsplit(other.start()).fragment
        for bad in [{"Authorization": "Bearer " + old_token}, {"Authorization": "Bearer not-an-invitation"},
                    {"Authorization": None}, {"Origin": None}]:
            headers = {k: v for k, v in (self.headers() | bad).items() if v}
            status, _, body = self.request("/api", "POST", headers=headers, body='{"action":"status"}')
            self.assertEqual(status, 403)
            self.assertFalse(body)
        expected = self.manager.snapshot()
        self.manager.snapshot = lambda: expected | {"token": "private", "path": "local", "code": "secret"}
        status, headers, body = self.api()
        self.assertEqual(status, 200)
        self.assertEqual(headers.get_content_type(), "application/json")
        self.assertEqual(headers["Cache-Control"], "no-store")
        self.assertEqual(json.loads(body), expected)

    def test_check_pair_start_pause_and_resume(self):
        self.manager.status.update(state="error", ready=False)
        for action, state in (("check", "idle"), ("pair", "idle"), ("start", "waiting"),
                              ("pause", "paused"), ("start", "waiting")):
            status, _, body = self.api(action, **(PAIR if action == "pair" else {}))
            self.assertEqual(status, 200)
            self.assertEqual(json.loads(body)["state"], state)
            self.assertNotIn(INVITATION.encode(), body)
        current = json.loads(self.api()[2])
        self.assertTrue(current["running"])
        self.assertTrue(current["paired"])
        self.assertEqual(current["name"], PAIR["name"])

    def test_previously_valid_selection_actions_are_rejected(self):
        for task in ("pose-v4", "semantic", "gemma"):
            self.assertEqual(self.api("select", task=task)[0], 400)

    def test_reject_malformed_requests_before_dispatch(self):
        def rejected(*args):
            self.fail("a rejected request reached the node")

        self.manager.action = rejected
        for data in [b'{"action":"pause","action":"start"}', b'{"action":"launch"}', b'\xff', b'[]',
                     b'{"action":"start","path":"worker.exe"}', b'{"action":"pair"}', b" " * 5000,
                     b'{"action":"select"}', b'{"action":"select","task":["pose-v4"]}',
                     b'{"action":"select","task":"pose-v4","path":"private"}',
                     b'{"action":"select","task":"pose-v3"}', b'{"action":"start","task":"pose-v4"}',
                     b'{"action":"check","code":"other"}', b'{"action":"status","host":"other"}']:
            status, _, _ = self.request("/api", "POST", headers=self.headers(), body=data)
            self.assertEqual(status, 400)
        for change in (dict(name=" "), dict(name=["NAS"]), dict(host=1), dict(port=True), dict(port=0),
                       dict(port=65536), dict(code=None), dict(code=INVITATION.replace("worker", "mac"))):
            self.assertEqual(self.api("pair", **(PAIR | change))[0], 400)
        for headers in ({"Content-Type": "text/plain"}, {"Transfer-Encoding": "chunked"},
                        {"Content-Encoding": "gzip"}, {"Content-Length": "-1"}):
            status, _, _ = self.request("/api", "POST", headers=self.headers() | headers, body='{"action":"check"}')
            self.assertEqual(status, 400)

    def test_never_log_or_echo_errors_and_invitation(self):
        stream = io.StringIO()
        with redirect_stdout(stream), redirect_stderr(stream):
            for error, expected in ((ValueError, 409), (RuntimeError, 500)):
                def fail(*args):
                    raise error("sensitive")

                self.manager.action = fail
                status, _, body = self.api("pair", **PAIR)
                self.assertEqual(status, expected)
                self.assertFalse(body)
            self.manager.snapshot = fail
            self.assertEqual(self.api()[0], 500)
            self.assertEqual(self.request("/?secret=sensitive")[0], 404)
            self.assertEqual(self.request("/", "sensitive")[2], b"")
        self.assertEqual(stream.getvalue(), "")

    def test_exit_revokes_incomplete_requests(self):
        body = b'{"action":"start"}'
        pending = http.client.HTTPConnection(self.url.netloc, timeout=2)
        self.addCleanup(pending.close)
        pending.putrequest("POST", "/api")
        for key, value in self.headers().items():
            pending.putheader(key, value)
        pending.putheader("Content-Length", str(len(body)))
        pending.endheaders()
        self.assertEqual(self.request()[0], 200)
        self.panel.close()
        pending.send(body)
        self.assertEqual(pending.getresponse().status, 403)
        self.assertFalse(self.manager.snapshot()["running"])

    def test_reject_ambiguous_headers_and_navigation_posts(self):
        body = b'{"action":"status"}'
        headers = self.headers() | {"Content-Length": str(len(body)), "Host": self.url.netloc}
        for duplicate in ("Host", "Origin", "Authorization", "Content-Length", "Content-Type", None):
            pending = http.client.HTTPConnection(self.url.netloc, timeout=2)
            self.addCleanup(pending.close)
            pending.putrequest("POST", "/api", skip_host=True)
            for key, value in headers.items():
                pending.putheader(key, value)
            if duplicate:
                pending.putheader(duplicate, headers[duplicate])
            else:
                pending.putheader("Sec-Fetch-Site", "none")
            pending.endheaders(body)
            self.assertIn(pending.getresponse().status, (400, 403), duplicate)


def preview():
    """Preview synthetic states in the default browser. Never print the launch URL."""
    import argparse
    from threading import Event
    import webbrowser

    parser = argparse.ArgumentParser(description="仅供测试，使用虚构的节点状态。")
    parser.add_argument("--preview", choices=("idle", "working", "error"), nargs="?", const="idle")
    mode = parser.parse_args().preview
    manager = Demo()
    if mode == "working":
        manager.action("pair", PAIR)
        manager.status.update(state="working", running=True, completed=128, failed=2,
                              message="正在处理语义分析任务。")
    elif mode == "error":
        manager.status.update(state="error", ready=False, message="请检查本机模型目录和六个模型文件的完整性。")
    manager.status["message"] = "模拟预览 · " + manager.status["message"]
    panel = nv_web.Panel(manager)
    try:
        if not webbrowser.open(panel.start(), new=2):
            raise SystemExit("无法打开默认浏览器。")
        print("仅供测试，使用模拟节点。按 Ctrl+C 结束预览。", flush=True)
        Event().wait()
    except KeyboardInterrupt:
        pass
    finally:
        panel.close()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--preview"]:
        preview()
    else:
        unittest.main()
