"""Run via test_web.sh only. TLS trust is scoped to the test client."""
import asyncio
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import uuid

import aiohttp
from PIL import Image, TiffImagePlugin

import ingest
from pose_fixture import custom_pose
from device_client import DeviceClient, DeviceError


def serve_test_devices(port, *mounted):
    from devices import serve
    root = Path(os.environ["WEB_ORIGINALS"])
    reservation = None
    if mounted:
        from smb_scratch import Reservation
        fd, scratch, nonce = mounted
        reservation = Reservation(root, int(fd), int(scratch), nonce)

    def scan(**options):
        if reservation:
            reservation.check()
        return ingest.scan(root, **options)

    serve("127.0.0.1", int(port), scan=scan)


class Browser(unittest.IsolatedAsyncioTestCase):
    ip = "127.0.0.1"

    async def start_devices(self, port=0, *, scan_interval=0, auto_enqueue="", mount=None):
        # Only the test harness supplies a writable disposable root instead
        # of the production read-only bind mount. Use the normal settle time.
        fds = (mount.fd, mount.scratch) if mount else ()
        args = [*map(str, fds), mount.nonce] if mount else []
        child = await asyncio.create_subprocess_exec(sys.executable, "-c",
            "import sys; from web_scenario import serve_test_devices; serve_test_devices(*sys.argv[1:])",
            str(port), *args, pass_fds=fds,
            env=dict(os.environ, LUMA_SCAN_INTERVAL=str(scan_interval), LUMA_GEMMA_AUTO_ENQUEUE=auto_enqueue),
            stdout=asyncio.subprocess.PIPE)

        async def stop():
            if child.returncode is None:
                child.terminate()
                await child.wait()
        self.addAsyncCleanup(stop)
        ready = await asyncio.wait_for(child.stdout.readline(), timeout=10)
        self.assertTrue(ready, "device service failed to start")
        return int(ready.split()[-1]), stop

    async def panel(self, action="status", status=200, **fields):
        response = await self.client.post("/api/analysis", headers={"Origin": self.origin},
                                          json=dict(action=action, **fields))
        self.assertEqual(response.status, status, await response.text())
        if status == 200:
            return await response.json()

    async def invite(self, role="mac"):
        return await asyncio.to_thread(subprocess.check_output,
            [sys.executable, "devices.py", "invite", role], text=True)

    async def start(self, *command):
        child = await asyncio.create_subprocess_exec(*command)

        async def stop():
            if child.returncode is None:
                child.terminate()
                await child.wait()
        self.addAsyncCleanup(stop)
        return stop

    async def asyncSetUp(self):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        os.environ["WEB_PORT"] = str(port)
        self.origin = f"https://127.0.0.1:{port}"
        self.port = port
        data = Path(os.environ["PGHOST"]) / self._testMethodName
        os.environ["XDG_DATA_HOME"] = str(data)
        os.environ["WEB_IP"] = self.ip
        self.stop_caddy = await self.start("caddy", "run", "--config", self.caddyfile())
        root = data / "caddy/pki/authorities/local/root.crt"
        async with asyncio.timeout(8):
            while not root.exists():
                await asyncio.sleep(.1)
        self.ca = root
        self.published = data.resolve() / "public.crt"
        os.environ["WEB_ROOT_CERT"] = str(self.published)
        self.context = ssl.create_default_context(cafile=str(root))
        self.client = aiohttp.ClientSession(self.origin, connector=aiohttp.TCPConnector(
            ssl=self.context), cookie_jar=aiohttp.CookieJar(unsafe=True))
        self.addAsyncCleanup(self.client.close)
        await self.start_web()

    async def leaf(self):
        _, writer = await asyncio.open_connection("127.0.0.1", self.port, ssl=self.context)
        peer = writer.get_extra_info("ssl_object").getpeercert()
        writer.close()
        await writer.wait_closed()
        return peer

    async def restart_caddy(self):
        self.stop_caddy = await self.start("caddy", "run", "--config", self.caddyfile())
        async with asyncio.timeout(5):
            while True:
                try:
                    await self.leaf()  # Existing trust survives a fresh process.
                    break
                except ConnectionRefusedError:
                    await asyncio.sleep(.1)

    async def start_web(self):
        Path(os.environ["WEB_SOCKET"]).unlink(missing_ok=True)
        self.stop_web = await self.start(sys.executable, "webapp.py", "serve")
        async with asyncio.timeout(8):
            while not Path(os.environ["WEB_SOCKET"]).is_socket():
                await asyncio.sleep(.1)

    def caddyfile(self):
        return "Caddyfile"

    async def reset(self, password="password-for-test"):
        await asyncio.to_thread(subprocess.run, [sys.executable, "webapp.py", "reset"],
                                check=True, text=True, input=f"{password}\n{password}\n")

    async def login(self, password="password-for-test", origin=None):
        return await self.client.post("/login", headers={"Origin": origin or self.origin},
                                      data={"username": "admin", "password": password},
                                      allow_redirects=False)


class ContainerIP(Browser):
    ip = "192.168.2.10"

    async def test_ip_literal_without_sni(self):
        # Only the certificate identity is different. TCP still stays on loopback.
        _, writer = await asyncio.open_connection("127.0.0.1", self.port,
                                                  ssl=self.context, server_hostname=self.ip)
        writer.close()
        await writer.wait_closed()


class DeviceAccess(Browser):
    async def devices(self, action="list", **fields):
        return await self.client.post("/api/devices", json=dict(action=action, **fields),
                                      headers={"Origin": self.origin, "X-Luma-Site": "2"})

    async def test_existing_listener_can_publish_its_own_identity_without_restarting(self):
        await self.reset()
        await self.login()
        port, _ = await self.start_devices()
        owner = DeviceClient.pair(self.ip, port, await self.invite(), "Owner")
        # Legacy database fixture: paired devices and invitations predate publication.
        check_isolation()
        from server import database
        with database() as db:
            db.execute("DROP TABLE IF EXISTS public.device_identity")

        async def publish(port):
            return await asyncio.to_thread(subprocess.run,
                [sys.executable, "devices.py", "publish", "--port", str(port)], capture_output=True)

        self.assertNotEqual((await publish(self.port)).returncode, 0)  # Web TLS is a different identity.
        state = await (await self.devices()).json()
        self.assertFalse(state["canInvite"])
        self.assertIn(owner.call("status")["id"], [row["id"] for row in state["devices"]])
        self.assertEqual((await self.devices("invite", role="worker", challenge=state["challenge"],
                                            current="password-for-test")).status, 503)
        published = await publish(port)
        self.assertEqual(published.returncode, 0)
        self.assertEqual(published.stdout, b"")
        state = await (await self.devices()).json()
        self.assertTrue(state["canInvite"])
        result = await self.devices("invite", role="worker", challenge=state["challenge"], current="password-for-test")
        worker = DeviceClient.pair(self.ip, port, (await result.json())["code"], "Test")
        self.assertEqual(worker.call("status")["role"], "worker")
        self.assertEqual(owner.call("status")["role"], "mac")

    async def test_web_invite_pairs_once_on_the_independent_listener(self):
        await self.reset("春")
        await self.login("春")
        port, _ = await self.start_devices()
        for role in ("mac", "worker"):
            state = await (await self.devices()).json()
            self.assertTrue(state["canInvite"])
            response = await self.devices("invite", role=role, current="春",
                                          challenge=state["challenge"])
            self.assertEqual(response.status, 200)
            self.assertIn("no-store", response.headers["Cache-Control"])
            invitation = await response.json()
            self.assertEqual(set(invitation), {"code", "expiresIn"})
            self.assertEqual(invitation["expiresIn"], 600)
            code = invitation["code"]
            peer = DeviceClient.pair(self.ip, port, code, "Test")
            self.assertEqual(peer.call("status")["role"], role)
            with self.assertRaisesRegex(DeviceError, "unauthorized"):
                DeviceClient.pair(self.ip, port, code, "Replay")
            with self.assertRaisesRegex(DeviceError, "forbidden"):
                peer.call("devices", {"action": "list"})
            if role == "worker":
                with self.assertRaisesRegex(DeviceError, "forbidden"):
                    peer.call("ratings.sync")

    async def test_revoke_only_the_selected_device_even_after_it_reconnects(self):
        await self.reset()
        await self.login()
        port, stop = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Twin")
        node = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Twin")
        identifier = node.call("status")["id"]
        state = await (await self.devices()).json()
        fields = dict(id=identifier, challenge=state["challenge"])
        wrong = await self.devices("revoke", current="wrong", **fields)
        self.assertEqual(wrong.status, 400)
        self.assertEqual(node.call("status")["role"], "worker")
        revoked = await self.devices("revoke", current="password-for-test", **fields)
        self.assertEqual(revoked.status, 200)
        state = await (await self.devices()).json()
        listed = next(row for row in state["devices"] if row["id"] == identifier)
        self.assertEqual(listed["state"], "revoked")
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            node.call("jobs.claim")
        await stop()
        await self.start_devices(port)
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            node.call("status")
        self.assertEqual(mac.call("status")["role"], "mac")

    async def test_only_a_current_page_can_confirm_once_even_after_another_login(self):
        await self.reset()
        await self.login()
        await self.start_devices()
        url = "/api/devices"
        headers = {"Origin": self.origin, "X-Luma-Site": "2"}
        for origin in [{}, {"Origin": "null"}, {"Origin": "https://127.0.0.1:1"}]:
            response = await self.client.post(url, json={"action": "list"}, headers={"X-Luma-Site": "2", **origin})
            self.assertEqual(response.status, 403)
        old = await self.client.post(url, json={"action": "list"}, headers={"Origin": self.origin})
        self.assertEqual(old.status, 409)
        state = await (await self.devices()).json()
        fields = dict(action="invite", role="mac", challenge=state["challenge"], current="password-for-test")
        self.assertEqual((await self.client.post(url, data=fields, headers=headers)).status, 415)
        self.assertEqual((await self.client.post(url + "?role=mac", json=fields, headers=headers)).status, 400)
        for bad in [{}, [], dict(fields, role="admin"), dict(fields, role=[]), dict(fields, current="\ud800"),
                    dict(fields, current=""), dict(fields, current="x" * 257), dict(fields, current="\n"),
                    dict(fields, current="\x00"),
                    dict(fields, id="0"), dict(fields, challenge=1), dict(fields, action="pair"),
                    dict(fields, pin="0" * 64), dict(fields, action="revoke", id="0")]:
            self.assertEqual((await self.client.post(url, json=bad, headers=headers)).status, 400)
        duplicate = '{"role":"worker",' + json.dumps(fields)[1:]
        result = await self.client.post(url, headers={**headers, "Content-Type": "application/json"}, data=duplicate)
        self.assertEqual(result.status, 400)
        self.assertEqual((await self.login()).status, 303)
        for _ in range(5):
            self.assertEqual((await self.devices(**dict(fields, current="old"))).status, 409)
        self.assertEqual((await self.devices(**fields)).status, 409)
        fields["challenge"] = (await (await self.devices()).json())["challenge"]
        responses = await asyncio.gather(self.devices(**fields), self.devices(**fields))
        self.assertEqual(sorted(r.status for r in responses), [200, 409])
        self.assertEqual((await self.devices(**fields)).status, 409)
        fields["challenge"] = (await (await self.devices()).json())["challenge"]
        self.assertEqual((await self.login("wrong")).status, 401)
        for _ in range(4):
            denied = await self.devices(**dict(fields, current="wrong"))
            self.assertEqual(denied.status, 400)
            self.assertEqual(await denied.json(), {"error": "current"})
        self.assertEqual((await self.devices(**fields)).status, 429)
        self.assertEqual((await self.change_password_for_limit()).status, 429)

    async def change_password_for_limit(self):
        return await self.client.post("/api/password", headers={"Origin": self.origin},
                                      json=dict(current="password-for-test", new="my-replacement-password"))

    async def test_list_shows_authorization_and_last_activity_without_credentials(self):
        self.assertEqual((await self.devices()).status, 401)
        port, _ = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "<b>Mac</b>")
        device = mac.call("status")
        await self.reset()
        await self.login()
        result = await self.devices()
        self.assertEqual(result.status, 200)
        self.assertIn("no-store", result.headers["Cache-Control"])
        data = await result.json()
        self.assertEqual(set(data), {"devices", "canInvite", "challenge"})
        listed = next(row for row in data["devices"] if row["id"] == device["id"])
        seen = listed.pop("last_seen")
        self.assertRegex(seen, r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z$")
        self.assertEqual(listed, {**device, "state": "active"})
        mac.call("status")
        rows = (await (await self.devices()).json())["devices"]
        self.assertGreater(next(row["last_seen"] for row in rows if row["id"] == device["id"]), seen)


class Login(Browser):
    async def test_trial_tab_cannot_replay_ratings_after_a_production_login(self):
        await self.reset()
        await self.login()
        headers = {"Origin": self.origin, "Sec-Fetch-Mode": "cors"}
        previous = await self.client.post("/api/ratings", headers=headers, json={})
        self.assertEqual(previous.status, 409)
        current = await self.client.post("/api/ratings", headers={**headers, "X-Luma-Site": "2"}, json={})
        self.assertEqual(current.status, 400)

    async def change(self, current="password-for-test", new="my-replacement-password"):
        return await self.client.post("/api/password", headers={"Origin": self.origin},
                                      json={"current": current, "new": new})

    async def test_change_checks_origin_shape_and_password_policy(self):
        await self.reset()
        await self.login()
        fields = {"current": "password-for-test", "new": "my-replacement-password"}
        for origin in [{}, {"Origin": "https://127.0.0.1:1"}, {"Origin": "null"}]:
            self.assertEqual((await self.client.post("/api/password", headers=origin, json=fields)).status, 403)
        headers = {"Origin": self.origin}
        self.assertEqual((await self.client.post("/api/password", headers=headers, data=fields)).status, 415)
        malformed = await self.client.post("/api/password", headers={**headers, "Content-Type": "application/json"},
                                           data="{")
        self.assertEqual(malformed.status, 400)
        for invalid in [{}, [], {**fields, "current": 1}, {**fields, "new": []}]:
            self.assertEqual((await self.client.post("/api/password", headers=headers, json=invalid)).status, 400)
        for new in ["", "x" * 257, "password-for-test", "x\n", "x\r", "x\x00", "\ud800"]:
            self.assertEqual((await self.change(new=new)).status, 400)
        self.assertEqual((await self.client.get("/api/session")).status, 200)
        self.assertEqual((await self.change(new="春")).status, 204)
        self.assertEqual((await self.login("春")).status, 303)

    async def test_password_change_revokes_every_session(self):
        await self.reset()
        self.assertEqual((await self.change()).status, 401)
        first = (await self.login()).cookies["__Host-luma"].value
        second = (await self.login()).cookies["__Host-luma"].value
        async with self.client.ws_connect("/ws", origin=self.origin) as ws:
            self.assertEqual(await ws.receive_json(), {"username": "admin"})
            result = await self.change()
            self.assertEqual(result.status, 204)
            self.assertEqual(result.cookies["__Host-luma"]["max-age"], "0")
            self.assertEqual((await self.client.get("/api/session")).status, 401)
            for cookie in [first, second]:
                replay = await self.client.get("/api/session", cookies={"__Host-luma": cookie})
                self.assertEqual(replay.status, 401)
            async with asyncio.timeout(6):
                self.assertEqual((await ws.receive()).data, 1008)
        self.assertEqual((await self.login()).status, 401)
        self.assertEqual((await self.login("my-replacement-password")).status, 303)

    async def test_wrong_current_password_shares_the_login_limit(self):
        await self.reset()
        await self.login()
        self.assertEqual((await self.login("wrong")).status, 401)
        for _ in range(4):
            response = await self.change(current="invalid-current")
            self.assertEqual(response.status, 400)
            self.assertEqual(await response.json(), {"error": "current"})
        blocked = await self.change()
        self.assertEqual(blocked.status, 429)
        self.assertEqual(blocked.headers["Retry-After"], "60")
        self.assertEqual((await self.login()).status, 429)
        self.assertEqual((await self.client.get("/api/session")).status, 200)
        await self.reset()

    async def test_certificate_help_on_both_sides_of_login(self):
        def certificate(text):
            self.assertIn('href="/Luma-CA.crt"', text)
            self.assertIn("下载根证书", text)
            self.assertIn("核对", text)
            self.assertIn("SHA-256", text)
            self.assertIn(fingerprint, text)

        def unavailable(text):
            self.assertIn("根证书暂不可用", text)
            self.assertNotIn('href="/Luma-CA.crt"', text)

        unavailable(await (await self.client.get("/")).text())
        self.published.write_bytes(self.ca.read_bytes())
        fingerprint = hashlib.sha256(ssl.PEM_cert_to_DER_cert(self.ca.read_text())).digest().hex(":").upper()
        html = await (await self.client.get("/")).text()
        certificate(html)
        self.assertIn('value="admin"', html)
        self.assertIn("初始密码", html)
        self.assertIn("重置", html)
        self.assertNotIn("/Users/", html)
        await self.reset()
        failure = await self.login("do-not-reflect-me")
        self.assertNotIn("do-not-reflect-me", await failure.text())
        certificate(await failure.text())
        await self.login()
        html = await (await self.client.get("/")).text()
        certificate(html.split('id="settings-panel"', 1)[1].split("</aside>", 1)[0])
        self.published.unlink()
        unavailable(await (await self.client.get("/")).text())

    async def test_public_icon_matches_the_mac_app(self):
        icon = await self.client.get("/luma.png")
        self.assertEqual(icon.status, 200)
        self.assertEqual(icon.content_type, "image/png")
        png = await icon.read()
        self.assertIn(png, Path("../Luma.icns").read_bytes())
        self.assertEqual(Image.open(io.BytesIO(png)).size, (256, 256))
        self.assertEqual(await (await self.client.get("/favicon.ico")).read(), png)
        self.assertEqual((await self.client.get("/static/gallery.js")).status, 401)
        self.assertIn('rel="icon" href="/luma.png"', await (await self.client.get("/")).text())
        await self.reset()
        await self.login()
        self.assertIn('rel="icon" href="/luma.png"', await (await self.client.get("/")).text())

    async def test_public_root_certificate(self):
        self.published.write_bytes(self.ca.read_bytes())
        response = await self.client.get("/Luma-CA.crt")
        self.assertEqual(response.status, 200)
        self.assertEqual(response.headers["Content-Disposition"], 'attachment; filename="Luma-CA.crt"')
        self.assertEqual(response.headers["Cache-Control"], "no-store")
        self.assertEqual(response.content_type, "application/x-x509-ca-cert")
        self.assertEqual(await response.read(), self.ca.read_bytes())
        self.assertEqual((await self.client.get("/api/session")).status, 401)

    async def test_reject_unsafe_certificate_files(self):
        root = self.ca.read_bytes()

        async def unavailable():
            response = await self.client.get("/Luma-CA.crt", timeout=aiohttp.ClientTimeout(total=3))
            self.assertEqual(response.status, 404)
            self.assertNotIn(b"-----BEGIN", await response.read())
            self.published.unlink(missing_ok=True)

        await unavailable()
        for data in [root + b"-----BEGIN PRIVATE KEY-----\nsecret\n-----END PRIVATE KEY-----\n",
                     b"unexpected\n" + root, root + root, root + b"\n" * 16384,
                     self.ca.with_name("intermediate.crt").read_bytes()]:
            self.published.write_bytes(data)
            await unavailable()
        self.published.symlink_to(self.ca)
        await unavailable()
        os.link(self.ca, self.published)
        await unavailable()
        os.mkfifo(self.published)
        await unavailable()

    async def test_only_current_self_signed_ca_can_be_downloaded(self):
        from datetime import datetime, timedelta, timezone
        from cryptography import x509
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import ec
        key = ec.generate_private_key(ec.SECP256R1())
        other = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "Test")])
        now = datetime.now(timezone.utc)
        day = timedelta(days=1)
        template = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
                    .serial_number(1).public_key(key.public_key()))
        for ca, sign, signer, start, end in [
            (False, False, key, -1, 1), (True, False, key, -1, 1), (True, True, other, -1, 1),
            (True, True, key, -2, -1), (True, True, key, 1, 2),
        ]:
            with self.subTest(ca=ca, sign=sign, start=start, end=end, self_signed=signer is key):
                usage = x509.KeyUsage(False, False, False, False, False, sign, False, False, False)
                cert = (template.not_valid_before(now + start * day).not_valid_after(now + end * day)
                        .add_extension(x509.BasicConstraints(ca, None), critical=True)
                        .add_extension(usage, critical=True).sign(signer, hashes.SHA256()))
                self.published.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
                self.assertEqual((await self.client.get("/Luma-CA.crt")).status, 404)

    async def test_login(self):
        async with aiohttp.ClientSession(self.origin) as untrusted:
            with self.assertRaises(aiohttp.ClientConnectorCertificateError):
                await untrusted.get("/")
        page = await self.client.get("/")
        self.assertIn('type="password"', await page.text())
        self.assertEqual(page.headers["Referrer-Policy"], "same-origin")
        self.assertEqual((await self.client.get("/api/session")).status, 401)
        self.assertEqual((await self.client.get("/api/people/characters")).status, 401)
        await self.reset()
        failure = await self.login("wrong")
        self.assertEqual(failure.status, 401)
        self.assertIn("账号或密码错误", await failure.text())
        self.assertIn('type="password"', await failure.text())
        response = await self.login()
        self.assertEqual(response.status, 303)
        cookie = response.cookies["__Host-luma"]
        self.assertTrue(cookie["secure"] and cookie["httponly"])
        self.assertEqual(cookie["samesite"], "Strict")
        self.assertEqual(await (await self.client.get("/api/session")).json(), {"username": "admin"})

    async def test_invalid_reset_preserves_password_and_session(self):
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        for entry in ["\n\n", "7\n8\n", "x" * 257 + "\n" + "x" * 257 + "\n"]:
            result = await asyncio.to_thread(subprocess.run, [sys.executable, "webapp.py", "reset"],
                                             text=True, input=entry, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
        self.assertEqual((await self.client.get("/api/session")).status, 200)
        self.assertEqual((await self.login()).status, 303)

    async def test_reset_and_logout(self):
        await self.reset()
        self.assertEqual((await self.login(origin="https://127.0.0.1:1")).status, 403)
        self.assertEqual((await self.login()).status, 303)
        await self.reset("7")
        self.assertEqual((await self.client.get("/api/session")).status, 401)
        self.assertEqual((await self.login()).status, 401)
        response = await self.login("7")
        self.assertEqual(response.status, 303)
        cookie = response.cookies["__Host-luma"].value
        self.assertEqual((await self.client.post("/logout")).status, 403)
        result = await self.client.post("/logout", headers={"Origin": self.origin},
                                        allow_redirects=False)
        self.assertEqual(result.status, 303)
        replay = await self.client.get("/api/session", cookies={"__Host-luma": cookie})
        self.assertEqual(replay.status, 401)
        for _ in range(5):
            self.assertEqual((await self.login("wrong")).status, 401)
        self.assertEqual((await self.login("7")).status, 429)
        await self.reset()
        self.assertEqual((await self.login()).status, 303)

    async def test_device_credentials_are_separate(self):
        port, _ = await self.start_devices()
        code = await self.invite()
        mac = DeviceClient.pair("127.0.0.1", port, code, "Mac")
        denied = await self.client.get("/api/session", cookies={"__Host-luma": mac.token})
        self.assertEqual(denied.status, 401)
        await self.reset()
        token = (await self.login()).cookies["__Host-luma"].value
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            DeviceClient(mac.host, port, mac.pin, token).call("status")
        await self.stop_caddy()
        self.assertEqual(mac.call("status")["role"], "mac")

    async def test_pose_viewer(self):
        paths = ["/static/" + name for name in ("pose.html", "pose.js", "pose-female.js", "pose-model.js", "pose-export.js", "pose.css")]
        for path in paths:
            self.assertEqual((await self.client.get(path)).status, 401)
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        self.assertIn('href="/static/pose.html"', await (await self.client.get("/")).text())
        worker = await (await self.client.get("/offline.js")).text()
        for path in paths:
            async with self.client.get(path) as asset:
                self.assertEqual(asset.status, 200)
                self.assertEqual(await asset.read(), (Path("web") / Path(path).name).read_bytes())
            self.assertIn(path, worker)
        html = await (await self.client.get(paths[0])).text()
        self.assertNotIn("/api/", html)
        self.assertNotIn("gallery.js", html)

    async def test_custom_pose(self):
        path = "/api/poses"
        self.assertEqual((await self.client.get(path)).status, 401)
        await self.reset()
        await self.login()
        item = custom_pose()

        async def save(row):
            return await self.client.post(path, json=row, headers={"Origin": self.origin})

        self.assertEqual((await self.client.post(path, json=item)).status, 403)
        for _ in range(2):
            response = await save(item)
            self.assertEqual(response.status, 200, await response.text())
        collapsed = custom_pose()
        collapsed["snapshot"]["body"] = dict.fromkeys(item["snapshot"]["body"], [0, 0, 0])
        self.assertEqual((await save(collapsed)).status, 400)
        self.assertEqual((await save(dict(item, name="覆盖"))).status, 400)
        self.assertEqual((await save(dict(item, id=str(uuid.uuid4()).upper(), photo="private"))).status, 400)
        await self.stop_web()
        await self.start_web()
        page = await (await self.client.get(path)).json()
        self.assertEqual([row for row in page["poses"] if row["id"] == item["id"]], [item])

        if binary := os.getenv("WEB_TEST_MAC"):
            # A headless Mac client reopens the Web work, saves its own version
            # offline, and resends it over the device listener after restart.
            port, _ = await self.start_devices()
            port = str(port)
            code = await self.invite("worker")
            worker = DeviceClient.pair("127.0.0.1", int(port), code, "Worker")
            with self.assertRaisesRegex(DeviceError, "forbidden"):
                worker.call("poses.sync")
            code = await self.invite()
            await asyncio.to_thread(subprocess.run, [binary, port, item["id"],
                Path(os.environ["PGHOST"]) / "poses.sqlite", "poses"], input=code, text=True, check=True)
            rows = (await (await self.client.get(path)).json())["poses"]
            self.assertEqual(rows[0]["name"], "离线")
            self.assertEqual(rows[0]["snapshot"], item["snapshot"])
            self.assertNotEqual(rows[0]["id"], item["id"])
            # A restore to the previous day's core omits the newest manual version.
            from server import database
            with database() as db:
                db.execute("DELETE FROM public.custom_poses WHERE id=%s", (rows[0]["id"],))
            code = await self.invite()
            await asyncio.to_thread(subprocess.run, [binary, port, item["id"],
                Path(os.environ["PGHOST"]) / "poses.sqlite", "poses-recover"], input=code, text=True, check=True)
            self.assertIn(rows[0], (await (await self.client.get(path)).json())["poses"])

    async def test_private_assets_and_socket(self):
        image = b"\xff\xd8\xff\xd9"
        key = hashlib.sha256(image).hexdigest()
        cache = Path(os.environ["WEB_PREVIEWS"])
        (cache / f"{key}.jpg").write_bytes(image)
        (cache / ("f"*64 + ".jpg")).symlink_to(Path("Caddyfile").resolve())
        preview = "/previews/" + key + ".jpg"
        for path in ("/static/luma.css", preview):
            self.assertEqual((await self.client.get(path)).status, 401)
        with self.assertRaises(aiohttp.WSServerHandshakeError) as denied:
            await self.client.ws_connect("/ws", origin=self.origin)
        self.assertEqual(denied.exception.status, 401)
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        self.assertIn("/logout", await (await self.client.get("/")).text())
        self.assertEqual((await self.client.get("/static/luma.css")).content_type, "text/css")
        response = await self.client.get(preview)
        self.assertEqual(response.headers["Cache-Control"], "no-store")
        self.assertEqual(response.content_type, "image/jpeg")
        self.assertEqual(await response.read(), image)
        for path in ("/previews/" + "f"*64 + ".jpg", "/previews/other.jpg",
                     "/previews/%2e%2e%2fwebapp.py", "/admin", "/devices", "/root.crt"):
            self.assertEqual((await self.client.get(path)).status, 404)
        with self.assertRaises(aiohttp.WSServerHandshakeError) as foreign:
            await self.client.ws_connect("/ws", origin="https://127.0.0.1:1")
        self.assertEqual(foreign.exception.status, 403)
        async with self.client.ws_connect("/ws", origin=self.origin) as ws:
            self.assertEqual(await ws.receive_json(), {"username": "admin"})
            await self.reset()
            async with asyncio.timeout(6):
                self.assertEqual((await ws.receive()).data, 1008)


class Gallery(Browser):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.root = Path(os.environ["WEB_ORIGINALS"])
        folder = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        await self.reset()

    async def scan(self):
        self.assertTrue(await asyncio.to_thread(ingest.scan, self.root, settle=0))

    async def test_offline_thumbnails(self):
        from server import database
        Image.new("RGB", (800, 600), "navy").save(self.folder / "first.jpg")
        await self.scan()
        await self.scan()
        current = self.folder / "正在浏览"
        current.mkdir()
        photo = current / "last.jpg"
        exif = Image.Exif()
        exif[34665] = {36867: "2026:10:28 09:15:02"}
        Image.new("RGB", (900, 600), "orange").save(photo, exif=exif)
        for i in range(250):
            # Every member needs a distinct photo identity, even after JPEG quantization.
            Image.new("RGB", (64, 64), ((i % 16) * 16, (i // 16) * 16, 100)).save(current / f"extra{i}.jpg", exif=exif)
        await self.scan()
        await self.scan()
        with database() as db:
            # Simulate the day-only index from the previous release.
            count = db.execute("UPDATE public.nas_groups SET capture=capture-'captured' "
                               "WHERE capture->>'day'='2026-10-28'").rowcount
            self.assertEqual(count, 251)
        await self.scan()
        with database() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM public.nas_groups "
                                        "WHERE capture->>'captured'='2026:10:28 09:15:02'").fetchone()[0], 251)
        port, stop = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Mac")
        policy = mac.call("protection.sync")
        mac.call("protection.ack", dict(token=policy["token"], epoch=policy["epoch"]))
        folder = current.relative_to(self.root).as_posix()
        if binary := os.getenv("WEB_TEST_OFFLINE"):
            async def browse(phase):
                await asyncio.to_thread(subprocess.run, [binary, str(port), phase, folder], check=True, text=True,
                                        input=await self.invite() if phase == "interrupt" else "")

            await browse("interrupt")
            await stop()
            await browse("offline")
            _, stop = await self.start_devices(port)
            await browse("resume")
        page = mac.call("library.sync", dict(policy=policy["epoch"], priority=folder))
        self.assertFalse(page["complete"])
        self.assertTrue(all(group["location"].startswith(folder + "/") for group in page["groups"]))
        groups = {}
        while True:
            groups.update({row["location"]: row["revision"] for row in page["groups"]})
            if page["complete"]:
                break
            page = mac.call("library.sync", dict(policy=policy["epoch"], cursor=page["cursor"]))
        self.assertEqual(len(groups), 252)
        groups = {key: groups[key] for key in [folder + "/last", self.folder.name + "/first"]}

        request = dict(token=policy["token"], inventory=page["cursor"], revisions=list(groups.values()))
        reply = mac.call("library.thumbnails", request)
        self.assertEqual(reply["state"], "ok")
        tiles = reply["tiles"]
        self.assertEqual(set(tiles), {str(r) for r in groups.values()})
        key = str(groups[folder + "/last"])
        with Image.open(io.BytesIO(base64.b64decode(tiles[key], validate=True))) as tile:
            self.assertEqual(tile.size, (480, 320))
            self.assertGreater(tile.getpixel((10, 10))[0], 220)
            self.assertFalse(tile.getexif())
        photo.write_bytes(b"replacement")
        self.assertNotIn(key, mac.call("library.thumbnails", request)["tiles"])
        await self.scan()
        self.assertEqual(mac.call("library.thumbnails", request), {"state": "stale"})
        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Worker")
        with self.assertRaisesRegex(DeviceError, "forbidden"):
            worker.call("library.thumbnails", request)
        if binary:
            await stop()
            await browse("cached")

    async def test_shared_selection(self):
        port, _ = await self.start_devices()
        owner = DeviceClient.pair(self.ip, port, await self.invite(), "Mac")
        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Worker")

        async def selection(**fields):
            return await self.client.post("/api/selection", json=fields, headers={"Origin": self.origin})

        self.assertEqual((await selection(active=True)).status, 401)
        await self.login()
        self.assertEqual((await (await selection(active=True, deadline=0)).json())["state"], "invalid")
        self.assertEqual(owner.call("jobs.selection", {})["remaining"], 0)
        self.assertGreater((await (await selection(active=True)).json())["remaining"], 115)
        self.assertGreater(owner.call("jobs.selection", {})["remaining"], 115)
        with self.assertRaisesRegex(DeviceError, "forbidden"):
            worker.call("jobs.selection", {"active": True})
        self.assertGreater(owner.call("jobs.selection", {"active": True})["remaining"], 115)
        self.assertGreater((await (await selection()).json())["remaining"], 115)

    async def test_grid(self):
        Image.new("RGB", (32, 32)).save(self.folder / "星河.JPG")
        (self.folder / "星河.xmp").write_text("test")
        await self.scan()
        (self.folder / "later.jpg").write_text("pending")
        await self.scan()
        url = "/api/photos"
        self.assertEqual((await self.client.get(url)).status, 401)
        await self.login()
        page = await (await self.client.get(url)).json()
        self.assertEqual(page["count"], 1)
        self.assertEqual([item["name"] for item in page["items"]], ["星河.JPG"])
        self.assertEqual(len(page["items"][0]["files"]), 2)
        self.assertEqual((await self.client.get(url+"?offset=-1")).status, 400)
        await self.scan()
        page = await (await self.client.get(url+"?offset=1&limit=1")).json()
        self.assertEqual((page["count"], len(page["items"])), (2, 1))


    async def test_verified_folders(self):
        first = self.root / "261215"
        second = self.root / "251013 秋"
        for path in (first, second):
            path.mkdir()
            self.addCleanup(shutil.rmtree, path)
        (first / "子目录").mkdir()
        (first / "A.jpg").write_bytes(b"shared")
        (first / "子目录" / "A.jpg").write_bytes(b"shared")
        (first / "子目录" / "B.jpg").write_bytes(b"another")
        (second / "C.jpg").write_bytes(b"shared")
        await self.scan()
        (self.folder / "尚未核验.jpg").write_bytes(b"pending")
        await self.scan()
        self.assertEqual((await self.client.get("/api/folders")).status, 401)
        await self.login()
        page = await (await self.client.get("/api/photos?limit=1")).json()
        photo = (await (await self.client.get("/api/photos?day=251013+秋")).json())["items"][0]
        edit = dict(photo=photo["photo"], id=str(uuid.uuid4()).upper(), stars=1, base=[])
        receipt = await self.rate(edit)
        folders = await (await self.client.get("/api/folders")).json()
        self.assertEqual(folders, dict(inventory=page["version"]["inventory"], count=2,
                                       folders={"261215": 2, "251013 秋": 1},
                                       journal=receipt.headers["X-Luma-Journal"], settled=None, rated=1,
                                       ratedFolders={"261215": 1, "251013 秋": 1}))
        for value, parents, expected in [(0, [edit["id"]], 0), (3, [], 0)]:
            # A new independent choice conflicts with the clear, so neither
            # copy of the shared identity has an agreed positive score.
            result = await self.rate(dict(edit, id=str(uuid.uuid4()).upper(), base=parents, stars=value))
            updated = await (await self.client.get("/api/folders")).json()
            self.assertEqual(updated, dict(folders, journal=result.headers["X-Luma-Journal"],
                                           rated=expected, ratedFolders={"261215": expected, "251013 秋": expected}))

    async def observe(self):
        # Move the first observation back by the normal settling interval.
        # The independent Web process still sees real time and no second scan.
        with patch("time.time", return_value=time.time() - ingest.SETTLE_SECONDS - 1):
            self.assertTrue(await asyncio.to_thread(ingest.scan, self.root, automatic=True))
        await self.login()

    async def test_folders_before_first_readback(self):
        for day in ("261215", "250102 秋"):
            folder = self.root / day
            self.addCleanup(shutil.rmtree, folder)
            nested = folder / "相机"
            nested.mkdir(parents=True)
            Image.new("RGB", (12, 9), "teal").save(nested / "A.JPG")
        (self.folder / "empty.jpg").touch()
        (self.folder / "busy.jpg").write_bytes(b"pending")
        marker = ".luma-transfer-" + hashlib.sha256(b"busy").hexdigest()[:32]
        (self.folder / marker).write_text('{"complete":false}')
        await self.observe()
        result = await (await self.client.get("/api/folders")).json()
        self.assertEqual(result["folders"], {"261215": 1, "250102 秋": 1})
        self.assertEqual(result["count"], 2)
        self.assertEqual(result["ratedFolders"], {"261215": 0, "250102 秋": 0})
        self.assertEqual(result["rated"], 0)
        self.assertEqual((await self.panel())["ingest"]["ready"], 0)

    async def test_open_gallery_notified_when_candidates_settle(self):
        Image.new("RGB", (10, 12), "teal").save(self.folder / "A.JPG")
        await self.login()
        with patch("time.time", return_value=time.time() - ingest.SETTLE_SECONDS + 2):
            self.assertTrue(await asyncio.to_thread(ingest.scan, self.root, automatic=True))
        async with self.client.ws_connect("/ws?gallery=1", origin=self.origin) as ws:
            hello = await ws.receive_json()
            self.assertEqual((await (await self.client.get("/api/folders")).json())["count"], 0)
            async with asyncio.timeout(5):
                notice = await ws.receive_json()
            self.assertNotEqual(notice["version"], hello["version"])
            self.assertEqual((await (await self.client.get("/api/folders")).json())["count"], 1)
            self.assertEqual((await self.panel())["ingest"]["ready"], 0)

    async def test_browse_before_first_readback(self):
        nested = self.folder / "子目录"
        nested.mkdir()
        Image.new("RGB", (16, 12), "teal").save(nested / "A.JPG")
        (nested / "A.ARW").write_bytes(b"paired raw")
        Image.new("RGB", (8, 9), "orange").save(nested / "B.JPG")
        await self.observe()
        for index, name in enumerate(["B.JPG", "A.ARW"]):
            response = await self.client.get("/api/photos", params=dict(day=self.folder.name, limit=1, offset=index))
            result = await response.json()
            self.assertEqual(result["count"], 2)
            item, = result["items"]
            self.assertEqual(item["name"], name)
            self.assertFalse(item.get("photo"))
            self.assertFalse(any("sha256" in member for member in item["files"]))
            for kind in ("thumb", "preview"):
                response = await self.client.get(f"/api/photos/{item['revision']}/{kind}")
                self.assertEqual(response.status, 200)
                with Image.open(io.BytesIO(await response.read())) as image:
                    self.assertEqual(image.size, (16, 12) if index else (8, 9))
        self.assertEqual((await self.panel())["ingest"]["ready"], 0)

    async def test_candidates_check_the_whole_group_before_rendering(self):
        for name in ("removed", "changed", "link", "transfer"):
            Image.new("RGB", (16, 12), "teal").save(self.folder / (name + ".JPG"))
            (self.folder / (name + ".ARW")).write_bytes(b"paired raw")
        await self.observe()
        result = await (await self.client.get("/api/photos")).json()
        self.assertEqual(result["count"], 4)
        (self.folder / "removed.ARW").unlink()
        (self.folder / "changed.ARW").write_bytes(b"new raw")
        (self.folder / "link.ARW").unlink()
        (self.folder / "link.ARW").symlink_to(self.folder / "transfer.ARW")
        marker = ".luma-transfer-" + hashlib.sha256(b"transfer").hexdigest()[:32]
        (self.folder / marker).write_text('{"complete":false}')
        for item in result["items"]:
            path = f"/api/photos/{item['revision']}"
            self.assertEqual((await self.client.get(path + "/thumb")).status, 503, item["name"])
            self.assertEqual((await self.identify(item)).status, 409)
        self.assertEqual((await self.panel())["ingest"]["ready"], 0)

    async def identify(self, item):
        return await self.client.post(f"/api/photos/{item['revision']}/identify", headers={"Origin": self.origin})

    async def test_select_one_group_before_first_readback(self):
        raw = self.folder / "B.ARW"
        raw.write_bytes(b"paired raw")
        Image.new("RGB", (8, 9), "teal").save(self.folder / "B.JPG")
        Image.new("RGB", (7, 6), "orange").save(self.folder / "A.JPG")
        await self.observe()
        first, other = (await (await self.client.get("/api/photos")).json())["items"]
        response = await self.identify(first)
        self.assertEqual(response.status, 200)
        item = await response.json()
        self.assertEqual(item["photo"], base64.b64encode(hashlib.sha256(raw.read_bytes()).digest()).decode())
        self.assertEqual(item["rating"], {"stars": 0, "base": []})
        self.assertNotEqual(first["revision"], item["revision"])
        self.assertEqual((await self.panel())["ingest"]["ready"], 1)
        # A thumbnail or edit requested concurrently still addresses the same observation.
        self.assertEqual((await self.client.get(f"/api/photos/{first['revision']}/thumb")).status, 200)
        self.assertEqual((await (await self.identify(first)).json())["photo"], item["photo"])
        change = dict(id=str(uuid.uuid4()).upper(), photo=item["photo"], stars=4, base=[])
        self.assertEqual((await self.rate(change)).status, 200)
        ready, pending = (await (await self.client.get("/api/photos")).json())["items"]
        self.assertEqual(ready["rating"], {"stars": 4, "base": [change["id"]]})
        self.assertEqual(other, pending)
        await self.scan()
        after, _ = (await (await self.client.get("/api/photos")).json())["items"]
        self.assertEqual(after, ready)

    async def test_readback_refuses_a_remount_or_a_new_companion(self):
        path = self.folder / "A.JPG"
        Image.new("RGB", (10, 8), "orange").save(path)
        await self.observe()
        item, = (await (await self.client.get("/api/photos")).json())["items"]
        old = self.root.rename(self.root.with_name("detached"))
        self.root.mkdir()
        try:
            self.assertEqual((await self.identify(item)).status, 409)
            self.assertEqual((await self.client.get(f"/api/photos/{item['revision']}/thumb")).status, 503)
        finally:
            self.root.rmdir()
            old.rename(self.root)
        (self.folder / "A.ARW").write_bytes(b"new raw")
        self.assertEqual((await self.identify(item)).status, 409)
        self.assertEqual((await self.panel())["ingest"]["ready"], 0)

    async def test_readback_while_scan_is_busy(self):
        photo = self.folder / "A.jpeg"
        Image.new("RGB", (8, 9), "orange").save(photo)
        (self.folder / "A.xmp").write_bytes(b"notes")
        await self.observe()
        item, = (await (await self.client.get("/api/photos")).json())["items"]
        # Pause only the scanner's file open. The independent Web process
        # should be able to publish, then keep its revision when the scan wins back CPU.
        reached, resume = threading.Event(), threading.Event()
        open_file = os.open

        def pause(path, *args, **kwargs):
            if path == photo.name:
                reached.set()
                if not resume.wait(5):
                    raise TimeoutError()
            return open_file(path, *args, **kwargs)

        with patch("os.open", pause):
            scan = asyncio.create_task(asyncio.to_thread(ingest.scan, self.root, automatic=True))
            try:
                self.assertTrue(await asyncio.to_thread(reached.wait, 3))
                verified = await (await self.identify(item)).json()
            finally:
                resume.set()
                self.assertTrue(await scan)
        current, = (await (await self.client.get("/api/photos")).json())["items"]
        self.assertEqual(current["photo"], verified["photo"])
        self.assertEqual(current["revision"], verified["revision"])
        self.assertEqual(current["observation"], item["revision"])

    async def test_folder_scope_includes_descendants_and_preserves_paging(self):
        (self.folder / "A.jpg").write_bytes(b"first")
        (self.folder / "嵌套").mkdir()
        (self.folder / "嵌套" / "B.jpg").write_bytes(b"second")
        sibling = self.root / (self.folder.name + "1")
        sibling.mkdir()
        self.addCleanup(shutil.rmtree, sibling)
        (sibling / "C.jpg").write_bytes(b"third")
        await self.photo()
        for index, name in enumerate(["B.jpg", "A.jpg"]):
            response = await self.client.get("/api/photos", params=dict(day=self.folder.name, limit=1, offset=index))
            page = await response.json()
            self.assertEqual((page["count"], [i["name"] for i in page["items"]]), (2, [name]))
        for invalid in ("..", "/private", "a/b", "a\\b"):
            self.assertEqual((await self.client.get("/api/photos", params=dict(day=invalid))).status, 400)

    async def photo(self):
        await self.scan()
        await self.scan()
        await self.login()
        return (await (await self.client.get("/api/photos")).json())["items"][0]

    async def rate(self, edit):
        return await self.client.post("/api/ratings", json=edit, headers={"Origin": self.origin})

    async def test_visible_states(self):
        source = self.folder / "秋.jpg"
        source.write_bytes(b"visible photo")
        item = await self.photo()
        edit = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), stars=3, base=[])
        receipt = await self.rate(edit)
        tag = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), field="favorite", present=True, base=[])
        marked = await self.rate(tag)

        async def visible(keys):
            return await self.client.post("/api/photo-states", json=keys, headers={"Origin": self.origin})

        for invalid in [["0"], ["invalid"], [item["revision"]] * 121, {"photo": item["photo"]}]:
            self.assertEqual((await visible(invalid)).status, 400)
        result = await (await visible([item["revision"]])).json()
        self.assertLess(int(receipt.headers["X-Luma-Journal"]), int(result["version"]["journal"]))
        self.assertEqual(marked.headers["X-Luma-Journal"], result["version"]["journal"])
        self.assertEqual(result["items"], [dict(photo=item["photo"], revision=item["revision"],
            rating=dict(stars=3, base=[edit["id"]]), marks={"favorite": dict(present=True, base=[tag["id"]])})])
        source.write_bytes(b"replacement photo")
        await self.scan()
        await self.scan()
        self.assertEqual((await (await visible([item["revision"]])).json())["items"], [])

    async def test_delayed_rating(self):
        from rating_scenario import edit
        for name in ("five", "clear"):
            (self.folder / (name + ".jpg")).write_text("delayed rating " + name)
        await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Offline Mac")

        async def photos():
            return {row["name"]: row for row in (await (await self.client.get("/api/photos")).json())["items"]}

        # At 16:00 a Mac with a stable clock 90 seconds fast reconnects.
        hour = 3600000
        now = int(time.time() * 1000)
        library = mac.call("ratings.sync")["library"]
        for name, stars in (("five.jpg", 5), ("clear.jpg", 0)):
            photo = (await photos())[name]["photo"]
            early = dict(edit(photo, 3), at=now - 2*hour + 90000, offset=-90000)
            web = dict(photo=photo, id=str(uuid.uuid4()).upper(), base=[], stars=stars,
                       at=now - hour, offset=0, library=library, device=str(uuid.uuid4()))
            receipt = await self.rate(web)
            self.assertEqual(receipt.status, 200, await receipt.text())
            for _ in range(2):
                page = mac.call("ratings.sync", dict(library=library, edits=[early], sentAt=now + 90000))
                self.assertEqual(page["receipts"], [dict(id=early["id"], status="accepted")])
                self.assertEqual((await photos())[name]["rating"], dict(base=[web["id"]], stars=stars))
                changes = [event["edit"] for event in page["events"] if event["edit"]["photo"] == photo]
                self.assertEqual(changes[1:], [early])

    @unittest.skipUnless(os.getenv("WEB_TEST_MAC"), "requires native Mac client")
    async def test_offline_mac_replays(self):
        for stars in (5, 0):
            (self.folder / f"{stars}.jpg").write_text("offline Mac " + str(stars))
        await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Observer")
        library = mac.call("ratings.sync")["library"]
        for row in (await (await self.client.get("/api/photos")).json())["items"]:
            source = self.folder / row["name"]
            path = Path(os.environ["PGHOST"]) / source.stem / "ratings.sqlite"

            async def native(mode):
                await asyncio.to_thread(subprocess.run, [os.environ["WEB_TEST_MAC"], str(port), source,
                                        path, "delayed-" + mode, source.stem],
                                        input=await self.invite(), text=True, check=True)

            await native("offline")
            await asyncio.sleep(1.1)
            web = dict(photo=row["photo"], id=str(uuid.uuid4()).upper(), stars=int(source.stem),
                       base=[], library=library, device=str(uuid.uuid4()), at=int(time.time()*1000), offset=0)
            self.assertEqual((await self.rate(web)).status, 200)
            await native("resume")
            result = (await (await self.client.get("/api/photos")).json())["items"]
            item = next(x for x in result if x["photo"] == row["photo"])
            self.assertEqual(item["rating"], dict(stars=web["stars"], base=[web["id"]]))

    async def test_clock_jump_and_unrelated_edits(self):
        from rating_scenario import edit
        for name in ("disputed", "other"):
            (self.folder / (name + ".jpg")).write_text("clock " + name)
        await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Offline Mac")
        library = mac.call("ratings.sync")["library"]
        response = await self.client.get("/api/photos")
        self.assertEqual(response.headers.get("X-Luma-Library"), library)
        now = int(response.headers["X-Luma-Time"])
        first, other = (row["photo"] for row in (await response.json())["items"])
        device = str(uuid.uuid4())

        def web(photo, stars, base=()):
            return dict(photo=photo, id=str(uuid.uuid4()).upper(), base=list(base), stars=stars,
                        at=now - 5000, offset=0, library=library, device=device)

        old, next_edit = web(first, 5), web(other, 4)
        blocked = dict(old, library=str(uuid.uuid4()))
        result = await (await self.rate(dict(edits=[blocked, next_edit]))).json()
        self.assertEqual(result["receipts"][0]["error"], 409)
        self.assertEqual(result["receipts"][1]["rating"]["stars"], 4)
        self.assertEqual((await self.rate(old)).status, 200)
        outlier = dict(edit(first, 2), at=now + 900000, offset=0)
        prior = dict(edit(other, 1), at=now - 3600000, offset=0, base=[next_edit["id"]])
        page = mac.call("ratings.sync", dict(library=library, edits=[outlier, prior], sentAt=now))
        self.assertEqual([r["status"] for r in page["receipts"]], ["accepted", "accepted"])
        status = {r["photo"]: r["rating"] for r in (await (await self.client.get("/api/photos")).json())["items"]}
        self.assertEqual(status[other], dict(stars=1, base=[prior["id"]]))
        self.assertIsNone(status[first]["stars"])
        self.assertCountEqual(status[first]["base"], [old["id"], outlier["id"]])
        undo = dict(photo=other, id=str(uuid.uuid4()).upper(), base=[next_edit["id"]], undoOf=next_edit["id"])
        stale = await (await self.rate(undo)).json()
        self.assertEqual(stale["status"], "stale")
        self.assertEqual(stale["rating"], status[other])

    async def test_mac_receives_change_notification(self):
        (self.folder / "push.jpg").write_text("push to paired Mac")
        item = await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Watcher")
        page = mac.call("ratings.sync")
        request = dict(cursor=page["cursor"], library=page["library"])
        waiting = asyncio.create_task(asyncio.to_thread(mac.call, "ratings.watch", request))
        await asyncio.sleep(.2)
        change = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), base=[], stars=5)
        self.assertEqual((await self.rate(change)).status, 200)
        self.assertEqual(await asyncio.wait_for(waiting, 4), {"changed": True})
        self.assertEqual(mac.call("ratings.watch", request), {"changed": True})
        delta = mac.call("ratings.sync", request)
        self.assertEqual([e["edit"]["id"] for e in delta["events"]], [change["id"]])

    async def test_manual_observation_replay(self):
        (self.folder / "manual.jpg").write_text("manual correction")
        item = await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Manual review")
        library = mac.call("ratings.sync")["library"]
        url = "/api/people/" + item["revision"]
        frame = (await (await self.client.get(url)).json())["frame"]
        change = dict(library=library, device=str(uuid.uuid4()), at=int(time.time()*1000), offset=0,
                      id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                      person=dict(frame=frame, role="primary", box=[0,0,1,1], model="",
                                  look="夜景", session="", representative=False))
        for _ in range(2):
            response = await self.client.post(url, json=change, headers={"Origin": self.origin})
            self.assertEqual(response.status, 200)
        rows = [e for e in mac.call("people.sync")["events"] if e["id"] == change["id"]]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["person"]["look"], "夜景")
        self.assertEqual(rows[0]["at"], change["at"])
        page = await (await self.client.get(url)).json()
        self.assertNotIn(change["device"], str(page))

    async def test_manual_order_mac(self):
        if not (binary := os.getenv("WEB_TEST_MAC")):
            self.skipTest("Native SQLite client requires macOS")
        source = self.folder / "人物.jpg"
        Image.new("RGB", (17, 23)).save(source)
        item = await self.photo()
        port, _ = await self.start_devices()
        peer = DeviceClient.pair(self.ip, port, await self.invite(), "Reader")
        library = peer.call("ratings.sync")["library"]
        url = "/api/people/" + item["revision"]
        frame = (await (await self.client.get(url)).json())["frame"]
        path = Path(os.environ["PGHOST"]) / "manual.sqlite"

        async def sync(stage):
            result = await asyncio.to_thread(subprocess.check_output, [binary, str(port), source, path, stage],
                                             input=await self.invite(), text=True)
            return result.strip()

        def uid():
            return str(uuid.uuid4()).upper()

        async def write(edit, status=200):
            reply = await self.client.post(url, json=edit, headers={"Origin": self.origin})
            self.assertEqual(reply.status, status, await reply.text())
            if status == 200:
                return await reply.json()

        start = dict(library=library, device=uid(), at=int(time.time()*1000)-20000, offset=0,
                     id=uid(), version=uid(), person=dict(frame=frame, role="primary", box=[0,0,1,1],
                     model="", look="原始", session="", representative=False))
        await write(start)
        offline = int(await sync("manual-offline"))
        await asyncio.sleep(1.2)
        later = dict(start, version=uid(), base=start["version"], at=int(time.time()*1000),
                     person=dict(start["person"], look="Web 后改"))
        await write(later)
        self.assertEqual(await sync("manual-check"), "Web 后改")
        history = [e for e in peer.call("people.sync")["events"] if e["id"] == start["id"]]
        self.assertEqual(sum(e["at"] == offline for e in history), 1)
        self.assertEqual(history[-1]["person"]["look"], "Web 后改")
        self.assertEqual(await sync("manual-check"), "Web 后改")

        # The Web client can reconnect last too. Its retry gets the same effective value.
        old = dict(start, version=uid(), base=start["version"], at=offline-5000)
        for _ in range(2):
            reply = await write(old)
            self.assertEqual(reply["current"]["person"]["look"], "Web 后改")
        # Clock drift makes a conflicting choice incomparable. Preserve it for review.
        await write(dict(old, version=uid(), offset=900000), 409)
        self.assertEqual((await (await self.client.get(url)).json())["people"][0]["person"]["look"], "Web 后改")

    async def test_manual_corrected_clock_and_confirmation(self):
        (self.folder / "portrait.jpg").write_text("manual confirmation")
        item = await self.photo()
        port, _ = await self.start_devices()
        peer = DeviceClient.pair(self.ip, port, await self.invite(), "Reader")
        library = peer.call("ratings.sync")["library"]
        url = "/api/people/" + item["revision"]
        frame = (await (await self.client.get(url)).json())["frame"]
        now = int(time.time()*1000)

        def uid():
            return str(uuid.uuid4()).upper()

        peer.call("cos.sync", dict(entries=[dict(id="manual-work", type="作品", name="星空")]))
        empty = dict(work="", character="", costume="")
        work = dict(empty, work="manual-work")
        model = dict(id=uid(), version=uid(), profile=dict(cn="林", aliases="", homepage="", notes=""))
        first = dict(id=uid(), version=uid(), person=dict(frame=frame, role="primary", box=[0,0,1,1],
                     model="", look="", session="", representative=False))
        manual = dict(first, version=uid(), base=first["version"], at=now-5000, offset=0,
                      person=dict(first["person"], model=model["id"], cos=work, look="早"))
        result = peer.call("people.sync", dict(library=library, sentAt=now, edits=[model, first, manual]))
        self.assertEqual(result["receipts"], ["accepted"] * 3)
        proposal = dict(model=model["id"], cos=work)
        # Web clock is 60s behind. Its later edit wins, but a suggestion
        # cannot demote the explicit confirmation that Web had not seen.
        later = dict(first, version=uid(), base=first["version"], at=now-62000, offset=60000,
                     library=library, device=uid(), person=dict(first["person"], look="晚", cos=empty, proposal=proposal))
        reply = await self.client.post(url, json=later, headers={
            "Origin": self.origin, "X-Luma-Sent-At": str(now-60000)})
        self.assertEqual(reply.status, 200, await reply.text())
        latest = (await reply.json())["current"]
        self.assertEqual(latest["person"]["model"], model["id"])
        self.assertEqual(latest["person"]["proposal"]["model"], "")
        self.assertEqual(latest["person"]["cos"], work)
        self.assertEqual(latest["person"]["proposal"]["cos"], empty)
        self.assertEqual(latest["person"]["look"], "晚")
        self.assertNotIn(later["device"], str(latest))
        # A known child wins even across a clock rollback.
        child = dict(id=first["id"], version=uid(), base=latest["version"], at=now-90000,
                     person=dict(latest["person"], look="再改"))
        ambiguous = dict(manual, version=uid(), at=child["at"]+20, person=dict(manual["person"], look="冲突"))
        unrelated = dict(id=uid(), version=uid(), person=first["person"])
        result = peer.call("people.sync", dict(library=library, edits=[child, ambiguous, unrelated]))
        self.assertEqual(result["receipts"], ["accepted", "stale", "accepted"])
        page = await (await self.client.get(url)).json()
        self.assertCountEqual([row["person"]["look"] for row in page["people"]], ["再改", ""])

    async def test_live_ratings(self):
        (self.folder / "春.jpg").write_bytes(b"live photo")
        item = await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair("127.0.0.1", port, await self.invite(), "Mac")
        # Mac redacts catalog paths before the device exchange. Its replay
        # check expects the exact same source after a service rollback.
        source = "LrC · " + hashlib.sha256(b"/private/live.lrcat").hexdigest()[:16]
        change = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), field="rating",
                      source=source, initial=False, base=[], before={"choices": {}},
                      after={"choices": {source: 4}})

        async def snapshot():
            return await (await self.client.get("/api/photos")).json()

        async def rated():
            folders = await (await self.client.get("/api/folders")).json()
            return folders["ratedFolders"][self.folder.name], folders["rated"]

        async with self.client.ws_connect("/ws?gallery=1", origin=self.origin) as ws:
            first = (await snapshot())["version"]
            self.assertEqual(await rated(), (0, 0))
            self.assertEqual(await ws.receive_json(), {"username": "admin", "version": first})
            mac.call("ratings.sync", {"edits": [change]})
            update = await ws.receive_json(timeout=6)
            page = await snapshot()
            self.assertEqual(update, {"version": page["version"]})
            self.assertNotEqual(first["journal"], update["version"]["journal"])
            self.assertNotIn(source, str([update, page]))
            self.assertEqual(page["items"][0]["rating"], {"stars": 4, "base": [change["id"]]})
            self.assertEqual(await rated(), (1, 1))

        # An edit missed during disconnection is visible on the next handshake.
        clear = dict(change, id=str(uuid.uuid4()).upper(), base=[change["id"]],
                     before=change["after"], after={"choices": {source: 0}})
        mac.call("ratings.sync", {"edits": [clear]})
        async with self.client.ws_connect("/ws?gallery=1", origin=self.origin) as ws:
            version = (await ws.receive_json())["version"]
            self.assertNotEqual(version["journal"], update["version"]["journal"])
            page = await snapshot()
            self.assertEqual(page["version"], version)
            self.assertEqual(page["items"][0]["rating"], {"stars": 0, "base": [clear["id"]]})
            self.assertEqual(await rated(), (0, 0))
            (self.folder / "夏.jpg").write_bytes(b"another live photo")
            await self.scan()
            await self.scan()
            notice = await ws.receive_json(timeout=6)
            self.assertNotEqual(notice["version"]["inventory"], version["inventory"])
            self.assertEqual((await snapshot())["count"], 2)
            await self.reset()
            self.assertEqual((await ws.receive(timeout=6)).data, 1008)

    async def save_view(self, **kwargs):
        view = dict(id=str(uuid.uuid4()).upper(), scope="all", order="descending", filter=0,
                    search=dict(include=[], exclude=[], any=False))
        view.update(kwargs)
        response = await self.client.post("/api/views", json=view, headers={"Origin": self.origin})
        self.assertEqual(response.status, 200, await response.text())
        return view

    async def test_folder_can_override_a_saved_day_without_rewriting_the_view(self):
        (self.folder / "A.jpg").write_bytes(b"first")
        other = self.root / "251013 秋"
        other.mkdir()
        self.addCleanup(shutil.rmtree, other)
        (other / "B.jpg").write_bytes(b"second")
        (other / "C.png").write_bytes(b"third")
        await self.photo()
        rules = dict(include=[{"filename": {"_0": ".jpg"}}], exclude=[], any=False)
        view = await self.save_view(name="按文件名", search=rules, day=self.folder.name)

        async def search(day):
            response = await self.client.post("/api/search", headers={"Origin": self.origin}, json=dict(
                view=view["id"], strictOnly=True, conditions=rules, day=day))
            return sorted(i["name"] for i in (await response.json())["items"])

        self.assertEqual(await search(other.name), ["B.jpg"])
        self.assertEqual(await search(""), ["A.jpg", "B.jpg"])
        page = await (await self.client.get("/api/photos", params=dict(view=view["id"]))).json()
        self.assertEqual([i["name"] for i in page["items"]], ["A.jpg"])

    async def test_smart(self):
        path = self.folder / "蓝.jpg"
        path.write_bytes(b"smart")
        item = await self.photo()
        search = dict(include=[{"stars": {"_0": 4}}], exclude=[], any=False)
        view = await self.save_view(name="蓝", search=search)
        url = "/api/photos?view=" + view["id"]
        self.assertEqual((await (await self.client.get(url)).json())["count"], 0)
        for field in ("album:蓝", "favorite"):
            self.assertEqual((await self.rate(dict(photo=item["photo"], id=str(uuid.uuid4()),
                                                  field=field, base=[], present=True))).status, 200)
        self.assertEqual((await (await self.client.get(url)).json())["count"], 0)
        self.assertEqual((await self.rate(dict(photo=item["photo"], id=str(uuid.uuid4()),
                                              base=[], stars=5))).status, 200)
        page = await (await self.client.get(url)).json()
        self.assertEqual([row["photo"] for row in page["items"]], [item["photo"]])
        self.assertEqual(set(page["items"][0]["marks"]), {"album:蓝", "favorite"})
        self.assertIn(view, (await (await self.client.get("/api/views")).json())["views"])
        self.assertEqual(list(self.folder.iterdir()), [path])
        self.assertEqual(path.read_bytes(), b"smart")

    async def test_resume(self):
        for name in "ABCD":
            (self.folder / (name + ".jpg")).write_bytes(("resume" + name).encode())
        await self.photo()
        page = await (await self.client.get("/api/photos")).json()
        photo = page["items"][1]["photo"]
        view = await self.save_view(scope="nas", order="ascending", photo=photo,
                                    day=self.folder.name, filter=1)
        url = "/api/photos?limit=2&focus=1&view=" + view["id"]
        (self.folder / "C.jpg").rename(self.folder / "Z.jpg")
        await self.scan()
        await self.scan()
        page = await (await self.client.get(url)).json()
        self.assertEqual((page["offset"], page["position"]), (2, 1))
        self.assertEqual([i["name"] for i in page["items"]], ["D.jpg", "Z.jpg"])
        await self.rate(dict(photo=photo, id=str(uuid.uuid4()), base=[], stars=3))
        self.assertEqual((await (await self.client.get(url)).json())["reason"], "filtered")
        for extra in [dict(layout="left"), dict(shortcut="g"), dict(photo="not a photo"),
                      dict(search=dict(include=[dict(text={"_0": "file:///Users/private"})], exclude=[], any=False)),
                      dict(search=dict(include=[dict(text={"_0": "照片 /Users/private"})], exclude=[], any=False)),
                      dict(search=dict(include=[dict(path={"_0": "/Users/private"})], exclude=[], any=False))]:
            request = dict(view, **extra)
            request["id"] = str(uuid.uuid4()).upper()
            self.assertEqual((await self.client.post("/api/views", json=request,
                             headers={"Origin": self.origin})).status, 400)
        (self.folder / "Z.jpg").unlink()
        await self.scan()
        self.assertEqual((await (await self.client.get(url)).json())["reason"], "unavailable")
        self.assertNotIn(photo, await (await self.client.get("/api/views")).text())

    async def test_smart_metadata(self):
        exif = Image.Exif()
        exif[272] = "Studio Camera"
        for n, name in enumerate(("选A", "选B", "选C")):
            Image.new("RGB", (24, 32 + n)).save(self.folder / (name + ".jpg"), exif=exif if n else b"")
        await self.photo()
        search = dict(include=[dict(filename={"_0": "选"}), dict(path={"_0": self.folder.name}),
                               dict(camera={"_0": "studio"})], exclude=[dict(text={"_0": "选B"})], any=False)
        response = await self.client.post("/api/search", headers={"Origin": self.origin},
                                          json=dict(conditions=search, strictOnly=True))
        self.assertEqual(response.status, 200)
        self.assertEqual([i["name"] for i in (await response.json())["items"]], ["选C.jpg"])
        view = await self.save_view(name="相机", search=search)
        page = await (await self.client.get("/api/photos?view=" + view["id"])).json()
        self.assertEqual([i["name"] for i in page["items"]], ["选C.jpg"])
        search.update(any=True, exclude=[dict(focalLength={"_1": 50})])
        view = await self.save_view(name="未知焦距", search=search)
        page = await (await self.client.get("/api/photos?view=" + view["id"])).json()
        self.assertEqual(page["count"], 0)

    async def test_scene_search(self):
        exif = Image.Exif()
        exif[34665] = {37386: TiffImagePlugin.IFDRational(85)}
        Image.new("RGB", (32, 42)).save(self.folder / "秋.jpg", exif=exif)
        item = await self.photo()

        async def mark(field, present=True, base=()):
            change = dict(photo=item["photo"], field=field, id=str(uuid.uuid4()).upper(), present=present, base=base)
            self.assertEqual((await self.rate(change)).status, 200)
            return change["id"]

        async def search(include=(), exclude=(), any_match=False, **scope):
            response = await self.client.post("/api/search", headers={"Origin": self.origin},
                json=dict(strictOnly=True, conditions=dict(include=include, exclude=exclude, any=any_match), **scope))
            self.assertEqual(response.status, 200, await response.text())
            return (await response.json())["count"]

        up, down = ({"pitch": {"_0": value}} for value in ("仰拍", "俯拍"))
        leaf, moon, flower, tower = ({"background": {"_0": value}} for value in ("枫叶", "月亮", "花朵", "钟楼"))
        self.assertEqual(await search(exclude=[leaf]), 0)
        self.assertEqual(await search(exclude=[down]), 0)
        for field in ("album:入选", "tag:机位：仰拍", "tag:机位：远景", "tag:背景：枫叶", "tag:背景：月亮", "tag:背景：钟楼"):
            await mark(field)
        combined = [{"focalLength": {"_0": 85, "_1": 85}}, up, leaf, moon, tower]
        self.assertEqual(await search(combined, collection="album:入选"), 1)
        self.assertEqual(await search(combined, unrated=True), 1)
        self.assertEqual(await search(combined, collection="album:落选"), 0)
        self.assertEqual(await search([*combined, flower]), 0)
        self.assertEqual(await search([{"background": {"_0": "楼"}}]), 0)
        self.assertEqual(await search([down, moon], [flower], any_match=True), 1)
        self.assertEqual(await search([down, moon], [leaf], any_match=True), 0)
        # A pending edit may change scene or stars. Only independent matches
        # keep an OR result visible when those local choices no longer match.
        for other, independent in (({"stars": {"_0": 4}}, False), ({"filename": {"_0": "秋"}}, True)):
            response = await self.client.post("/api/search", headers={"Origin": self.origin}, json=dict(
                strictOnly=True, conditions=dict(include=[up, other], exclude=[], any=True)))
            hit = (await response.json())["items"][0]
            self.assertEqual(hit.get("matchesOtherRule", False), independent)
        await mark("tag:机位：平拍")
        self.assertEqual(await search([up]), 0)
        self.assertEqual(await search(exclude=[down]), 0)
        await mark("tag:机位：平拍", False)
        self.assertEqual(await search([up]), 0)
        self.assertEqual(await search(exclude=[down]), 0)
        await mark("tag:背景：枫叶", False)
        self.assertEqual(await search([leaf]), 0)
        self.assertEqual(await search([moon]), 1)
        self.assertEqual(await search([moon], [leaf]), 0)

    async def test_scene_views(self):
        (self.folder / "夜景.jpg").write_bytes(b"moon")
        item = await self.photo()
        port, _ = await self.start_devices()
        mac = DeviceClient.pair("127.0.0.1", port, await self.invite(), "Mac")
        moon, hair = {"background": {"_0": "月亮"}}, {"hair": {"_0": "银"}}
        down = {"pitch": {"_0": "俯拍"}}
        scene = await self.save_view(name="月夜", search=dict(include=[moon], exclude=[], any=False))
        for bad in ({"pitch": {"_0": "侧拍"}}, {"pitch": {"_0": "仰拍", "_1": "平拍"}},
                    {"pose": {"_0": "持剑", "_1": "扶帽"}},
                    *({"pose": {"_0": value}} for value in
                      (None, "", " 持剑", "持剑、举手", "/private", "坐" * 41)),
                    *({"background": {"_0": value}} for value in
                      (None, "", "月\n亮", " 月亮", "e\u0301", "/private", "叶" * 78))):
            search = dict(include=[], exclude=[bad], any=False)
            for url, body in (("/api/search", dict(strictOnly=True, conditions=search)),
                              ("/api/views", dict(scene, id=str(uuid.uuid4()).upper(), search=search))):
                response = await self.client.post(url, json=body, headers={"Origin": self.origin})
                self.assertEqual(response.status, 400, (url, bad, await response.text()))
        color = await self.save_view(name="银", search=dict(include=[hair], exclude=[], any=False))
        both = await self.save_view(name="月下", search=dict(include=[hair, moon], exclude=[down], any=False))
        pose = {"pose": {"_0": "持剑"}}
        action = await self.save_view(name="持剑", search=dict(include=[pose], exclude=[], any=False))
        all_fields = await self.save_view(name="银发", search=dict(include=[moon, hair], exclude=[pose], any=False))
        position = await self.save_view(photo=item["photo"], search=dict(include=[], exclude=[down], any=False))
        simple = await self.save_view(name="仍可读取")
        ids = {row["id"] for row in (scene, color, both, action, all_fields, position, simple)}
        for colors, scenes, poses, expected in (
                (False, False, False, [simple]), (True, False, False, [simple, color]),
                (False, True, False, [simple, position, scene]), (False, False, True, [simple, action]),
                (True, True, False, [simple, position, both, color, scene]),
                (True, True, True, [simple, position, all_fields, action, both, color, scene])):
            flags = dict(personColors=colors, sceneMarks=scenes, personPoses=poses)
            rows = mac.call("views.sync", flags)["rows"]
            self.assertEqual([row["view"] for row in reversed(rows) if row["view"]["id"] in ids], expected)
            headers = {"X-Luma-Person-Colors": str(int(colors)), "X-Luma-Scene-Marks": str(int(scenes)),
                       "X-Luma-Person-Poses": str(int(poses))}
            page = await (await self.client.get("/api/views", headers=headers)).json()
            self.assertEqual([row for row in page["views"] if row["id"] in ids],
                             [{k: v for k, v in row.items() if k != "photo"} for row in expected])

    async def test_smart_copies(self):
        for name in ("A.jpg", "Z.jpg"):
            (self.folder / name).write_bytes(b"same source")
        await self.photo()
        view = await self.save_view(name="指定副本", search=dict(
            include=[dict(filename={"_0": "A.jpg"})], exclude=[], any=False))
        page = await (await self.client.get("/api/photos?view=" + view["id"])).json()
        self.assertEqual([i["name"] for i in page["items"]], ["A.jpg"])
        self.assertEqual(len(page["items"][0]["files"]), 2)

    async def test_indexed_order_and_year_folders(self):
        from server import database
        year = self.root / "2026"
        self.addCleanup(shutil.rmtree, year)
        entries = [
            ("2026-06-02", "P10", "09:00:00"), ("2026-06-02", "P2", "09:00:00"),
            ("2026-06-02", "DSC_0001", "11:00:00"), ("2026-06-02", "DSC_9999", "10:00:00"),
            ("2026-06-02", "OnlyDay", None), ("2026-06-01", "Older", "08:00:00"),
            ("2026-06-01", "Unknown", None)]
        for day, name, _ in entries:
            folder = year / day / "场次"
            folder.mkdir(parents=True, exist_ok=True)
            (folder / (name + ".jpg")).write_bytes(name.encode())
        await self.photo()
        with database() as db:
            for day, name, clock in entries[:-1]:
                db.execute("UPDATE public.nas_groups SET capture=%s::jsonb WHERE location=%s",
                           (json.dumps(dict(day=day, captured=day + " " + clock if clock else None)),
                            f"2026/{day}/场次/{name.lower()}"))
        expected = ["P2", "P10", "DSC_9999", "DSC_0001", "OnlyDay", "Older", "Unknown"]
        async def read(**options):
            response = await self.client.get("/api/photos", params=options)
            self.assertEqual(response.status, 200, await response.text())
            return (await response.json())["items"]
        for offset in range(8):
            rows = await read(limit=3, offset=offset)
            self.assertEqual([Path(i["name"]).stem for i in rows], expected[offset:offset+3])
        item = (await read())[2]
        edit = dict(photo=item["photo"], id=str(uuid.uuid4()), stars=5, base=[])
        self.assertEqual((await self.rate(edit)).status, 200)
        self.assertEqual([Path(i["name"]).stem for i in await read()], expected)
        counts = await (await self.client.get("/api/folders")).json()
        self.assertEqual(counts["folders"], {"2026-06-01": 2, "2026-06-02": 5})
        self.assertEqual(counts["ratedFolders"]["2026-06-02"], 1)
        self.assertEqual(len(await read(day="2026")), 7)
        self.assertEqual([Path(i["name"]).stem for i in await read(day="2026-06-02")], expected[:5])

    async def test_both_ends_of_filtered_gallery(self):
        for name in "ABCDEFGH":
            (self.folder / (name + ".jpg")).write_bytes(name.encode())
        (self.folder / "Z.jpg").write_bytes(b"B")
        await self.photo()
        search = dict(include=[], exclude=[dict(filename={"_0": "Z.jpg"})], any=False)
        for order, names in (("ascending", "ABCDEFGH"), ("descending", "HGFEDCBA")):
            view = await self.save_view(name=order, order=order, search=search)
            for offset in (0, 3, 4, 5, 6, 7, 8, 2**31 - 1):
                response = await self.client.get("/api/photos", params=dict(
                    view=view["id"], limit=3, offset=offset))
                page = await response.json()
                self.assertEqual((page["count"], page["offset"]), (8, offset))
                self.assertEqual([item["name"] for item in page["items"]],
                                 [name + ".jpg" for name in names[offset:offset + 3]])

    async def test_star_search_uses_all_current_versions(self):
        (self.folder / "A.jpg").write_bytes(b"one identity")
        item = await self.photo()

        async def current(**change):
            edit = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), base=[])
            edit.update(change)
            result = await (await self.rate(edit)).json()
            self.assertEqual(result["status"], "accepted")
            return edit["id"]

        async def search(include=(), exclude=()):
            response = await self.client.post("/api/search", headers={"Origin": self.origin},
                json=dict(strictOnly=True, conditions=dict(include=include, exclude=exclude, any=False)))
            self.assertEqual(response.status, 200)
            return [row["rating"] for row in (await response.json())["items"]]

        high = [{"stars": {"_0": 4}}]
        low = [{"stars": {"_1": 3}}]
        first = await current(stars=4)
        undo = await current(base=[first], undoOf=first)
        self.assertEqual(await search(low), [dict(stars=0, base=[undo])])
        a = await current(stars=4, base=[undo])
        b = await current(stars=4, base=[undo], batch=str(uuid.uuid4()))
        self.assertEqual(await search(high), [dict(stars=4, base=sorted([a, b]))])
        clear = await current(stars=0, base=[a, b])
        restored = await current(base=[clear], undoOf=clear)
        self.assertEqual(await search(high), [dict(stars=4, base=[restored])])
        # A conflict is unknown even when every value meets the threshold.
        await current(stars=5, base=[clear])
        self.assertEqual(await search(high), [])
        self.assertEqual(await search(exclude=low), [])
        view = await self.save_view(name="待核对", filter=16)
        page = await (await self.client.get("/api/photos?view=" + view["id"])).json()
        self.assertEqual([row["photo"] for row in page["items"]], [item["photo"]])

    async def test_star_search_anchors_only_on_eligible_copies(self):
        other = self.folder / "z"
        other.mkdir()
        (self.folder / "A.jpg").write_bytes(b"shared")
        (other / "B.jpg").write_bytes(b"shared")
        item = await self.photo()
        edit = dict(photo=item["photo"], id=str(uuid.uuid4()), stars=5, base=[])
        self.assertEqual((await self.rate(edit)).status, 200)
        view = await self.save_view(name="五星", filter=5)
        url = "/api/photos?view=" + view["id"]
        self.assertEqual((await (await self.client.get(url)).json())["items"][0]["name"], "B.jpg")

        async def exclude(folder):
            await asyncio.to_thread(subprocess.run,
                [sys.executable, "ingest.py", "exclude", str(folder.relative_to(self.root))], check=True)
            return await (await self.client.get(url)).json()

        page = await exclude(other)
        self.assertEqual((page["count"], page["items"][0]["name"]), (1, "A.jpg"))
        self.assertEqual(len(page["items"][0]["files"]), 2)
        self.assertEqual((await exclude(self.folder))["count"], 0)

    async def test_views_mac(self):
        if not (binary := os.getenv("WEB_TEST_MAC")):
            self.skipTest("Native SQLite client requires macOS")
        source = self.folder / "Z选.jpg"
        source.write_bytes(b"views mac")
        item = await self.photo()
        with subprocess.Popen([sys.executable, "-c", "from devices import serve; serve('127.0.0.1', 0)"],
                              stdout=subprocess.PIPE, text=True) as native:
            try:
                port = (await asyncio.wait_for(asyncio.to_thread(native.stdout.readline), 10)).split()[-1]

                async def sync(stage):
                    code = await asyncio.to_thread(subprocess.check_output,
                        [sys.executable, "devices.py", "invite", "mac"], text=True)
                    return await asyncio.to_thread(subprocess.check_output,
                        [binary, port, source, Path(os.environ["PGHOST"]) / "views.sqlite", stage],
                        input=code, text=True)

                code = await asyncio.to_thread(subprocess.check_output,
                    [sys.executable, "devices.py", "invite", "worker"], text=True)
                worker = DeviceClient.pair("127.0.0.1", int(port), code, "Worker")
                with self.assertRaisesRegex(DeviceError, "forbidden"):
                    worker.call("views.sync")
                code = await asyncio.to_thread(subprocess.check_output,
                    [sys.executable, "devices.py", "invite", "mac"], text=True)
                peer = DeviceClient.pair("127.0.0.1", int(port), code, "Peer")
                private = (await sync("views-add")).strip()
                response = await (await self.client.get("/api/views")).text()
                self.assertNotIn(private, response)
                self.assertNotIn(str(self.folder), response)
                page = (await (await self.client.get("/api/views")).json())["views"]
                conflict = next(view for view in page if view.get("name") == "冲突")
                self.assertEqual(conflict["filter"], 16)
                result = await (await self.client.get("/api/photos?view=" + conflict["id"])).json()
                self.assertEqual(result["count"], 0)
                album = next(view for view in page if view.get("name") == "原片")
                bookmark = next(view for view in page if not view.get("name"))
                result = await (await self.client.get("/api/photos?view=" + album["id"])).json()
                self.assertEqual([r["photo"] for r in result["items"]], [item["photo"]])
                self.assertEqual((await (await self.client.get(
                    "/api/photos?focus=1&view=" + bookmark["id"])).json())["reason"], "unavailable")
                search = dict(include=[dict(filename={"_0": "选"})], exclude=[], any=False)
                updates = peer.call("views.sync", {"cursor": bookmark["id"]})
                self.assertEqual(updates["rows"], [])
                await self.save_view(name="共享", order="ascending", search=search)
                await self.save_view(photo=item["photo"], filter=1, order="ascending", search=search)
                await sync("views-check")
            finally:
                native.terminate()

    async def test_people(self):
        raw = self.folder / "影.ARW"
        raw.write_bytes(b"raw")
        source = self.folder / "影.jpg"
        Image.new("RGB", (14, 12)).save(source)
        item = await self.photo()
        url = "/api/people/" + item["revision"]

        async def post(edit):
            return await self.client.post(url, json=edit, headers={"Origin": self.origin})

        def uid():
            return str(uuid.uuid4()).upper()

        async def check_portrait(photo, expected_size):
            preview = await self.client.get("/api/photos/" + photo["revision"] + "/portrait")
            self.assertEqual(preview.status, 200)
            self.assertEqual(Image.open(io.BytesIO(await preview.read())).size, expected_size)

        await check_portrait(item, (14, 12))
        frame = (await (await self.client.get(url)).json())["frame"]
        self.assertEqual(frame, item["photo"] + "." + next(
            f["sha256"] for f in item["files"] if f["path"].endswith(".jpg")))
        profile = dict(cn="蓝", aliases="天空、兰", homepage="", notes="冬季")
        edit = dict(id=uid(), version=uid(), profile=profile)
        self.assertEqual((await post(edit)).status, 200)
        model = edit["id"]
        person = dict(frame=frame, box=[0, .1, .5, .8], role="primary",
                      model=model, look="银发", session="2025 冬", representative=True)
        first = dict(id=uid(), version=uid(), person=person)
        for _ in range(2):
            self.assertEqual((await post(first)).status, 200)
        second = dict(id=uid(), version=uid(), person=dict(person, box=[.5, 0, 1, 1],
                      model="", role="background", representative=False))
        self.assertEqual((await post(second)).status, 200)
        change = dict(second, base=second["version"], version=uid(), person=dict(second["person"], role="ignored"))
        self.assertEqual((await post(change)).status, 200)
        self.assertEqual((await post(dict(change, version=uid()))).status, 409)
        for bad in [dict(person, box=[0, .1, 2, .9]), dict(person, model=uid()), dict(person, role="admin")]:
            self.assertEqual((await post(dict(id=uid(), version=uid(), person=bad))).status, 400)
        page = await (await self.client.get(url + "?model=" + model)).json()
        self.assertIn(dict(edit, source="Web"), page["profiles"])
        self.assertCountEqual(page["people"], [dict(first, source="Web"), dict(change, source="Web")])
        self.assertEqual(page["records"][0]["revision"], item["revision"])
        tags = Image.Exif()
        tags[40094] = b"tags"
        Image.new("RGB", (14, 12)).save(source, exif=tags)
        changed = await self.photo()
        self.assertNotEqual(changed["files"], item["files"])
        url = "/api/people/" + changed["revision"]
        kept = await (await self.client.get(url)).json()
        self.assertEqual(kept["frame"], frame)
        self.assertCountEqual(kept["people"], page["people"])
        await check_portrait(changed, (14, 12))
        tags[274] = 6
        Image.new("RGB", (14, 12)).save(source, exif=tags)
        rotated = await self.photo()
        url = "/api/people/" + rotated["revision"]
        await check_portrait(rotated, (12, 14))
        self.assertEqual((await (await self.client.get(url)).json())["people"], [])
        Image.new("RGB", (8, 8)).save(source)
        new = await self.photo()
        self.assertEqual((await post(first)).status, 404)
        url = "/api/people/" + new["revision"]
        self.assertEqual((await post(first)).status, 409)
        self.assertEqual((await (await self.client.get(url)).json())["people"], [])
        await self.reset()
        self.assertEqual((await post(first)).status, 401)

    async def test_person_colors(self):
        Image.new("RGB", (14, 12)).save(self.folder / "异色瞳.jpg")
        item = await self.photo()
        url = "/api/people/" + item["revision"]

        def uid():
            return str(uuid.uuid4()).upper()

        async def post(edit, status=200):
            response = await self.client.post(url, json=edit, headers={"Origin": self.origin})
            self.assertEqual(response.status, status, await response.text())

        def update(row, **changes):
            return dict(id=row["id"], version=uid(), base=row["version"], person=dict(row["person"], **changes))

        person = dict(frame=item["photo"], box=[0, 0, .5, 1], role="primary",
                      model="", look="", session="", representative=False)
        left = dict(id=uid(), version=uid(), person=person)
        right = dict(id=uid(), version=uid(), person=dict(person, box=[.5, 0, 1, 1], role="secondary"))
        await post(left)
        await post(right)
        colors = dict(subject=left["id"], hair=["银白", "深蓝"], clothing=["黑", "白"], iris=["金", "红"])
        saved = update(left, colors=colors)
        await post(saved)
        await post(saved)  # A lost response is safe to replay.
        page = await (await self.client.get(url)).json()
        self.assertCountEqual(page["people"], [dict(saved, source="Web"), dict(right, source="Web")])

        for bad in (None, dict(colors, subject=right["id"]), dict(colors, model="prediction"),
                    dict(subject=left["id"], hair=[]), dict(colors, clothing=None),
                    *(dict(colors, iris=values) for values in (
                        ["金", "金色"], ["BLUE", "blue"], ["未知"], [" 红"], [""], ["a"*17],
                        ["桃、白"], ["/private/file"], ["a"]*9, [1], "蓝"))):
            await post(update(saved, colors=bad), 400)
        await post(update(left, look="离线旧版本"), 409)
        legacy = update(saved, look="旧客户端")
        del legacy["person"]["colors"]
        await post(legacy, 409)
        new_id = uid()
        await post(dict(id=new_id, version=uid(), person=dict(person, colors=dict(colors, subject=new_id))), 409)
        await post(update(saved, box=[0, 0, .4, .9]), 409)
        await post(update(saved, role="ignored", colors=dict(colors, iris=[])), 409)
        parked = update(saved, role="background")
        await post(parked)
        await post(update(parked, colors=dict(colors, hair=[])), 409)
        visible = update(parked, role="secondary", look="假发")
        await post(visible)
        corrected = update(visible, colors=dict(colors, hair=["粉"], iris=[]))
        await post(corrected)
        cleared = update(corrected, colors=dict(subject=left["id"]))
        await post(cleared)
        await post(update(cleared, box=[0, 0, .4, .9], colors=colors), 409)
        reboxed = update(cleared, box=[0, 0, .4, .9])
        await post(reboxed)
        page = await (await self.client.get(url)).json()
        self.assertCountEqual(page["people"], [dict(reboxed, source="Web"), dict(right, source="Web")])
        await self.reset()
        await post(update(reboxed, colors=colors), 401)

    async def test_color_search_tracks_frame_and_edits(self):
        source = self.folder / "frame.jpg"
        source.with_suffix(".ARW").write_bytes(b"frame search")
        image = Image.new("RGB", (18, 12))
        image.save(source)
        item = await self.photo()
        url = "/api/people/" + item["revision"]
        headers = {"Origin": self.origin}

        def uid():
            return str(uuid.uuid4()).upper()

        async def submit(edit, status=200):
            response = await self.client.post(url, json=edit, headers=headers)
            self.assertEqual(response.status, status, await response.text())
            return edit

        async def search(n, *extra, candidates=False, include=None, exclude=()):
            selected = colors if include is None else include
            conditions = dict(include=[*selected, *extra], exclude=exclude, any=False, candidates=candidates)
            response = await self.client.post("/api/search", headers=headers,
                                              json=dict(strictOnly=True, conditions=conditions))
            self.assertEqual(response.status, 200, await response.text())
            page = await response.json()
            self.assertEqual(page["count"], n)
            self.assertEqual([hit["photo"] for hit in page["items"]], [item["photo"]] * n)
            return page

        frame = (await (await self.client.get(url)).json())["frame"]
        profile = await submit(dict(id=uid(), version=uid(),
            profile=dict(cn="云雀", aliases="", homepage="", notes="")))
        person = dict(frame=frame, box=[0, 0, .5, 1], role="primary", look="", session="",
                      model="", representative=False, proposal=dict(model=profile["id"],
                      cos=dict(work="", character="", costume="")))
        first = await submit(dict(id=uid(), version=uid(), person=person))
        colors = [{field: {"_0": name}} for field, name in (("hair", "银"), ("clothing", "白色"), ("iris", "金"))]
        values = dict(subject=first["id"], hair=["银色", "蓝", "MiXeD 紫"], clothing=["白"], iris=["金"])
        await search(0)
        confirmed = await submit(dict(first, base=first["version"], version=uid(), person=dict(person, colors=values)))
        await search(1)
        model = {"model": {"_0": "云雀"}}
        blue = {"iris": {"_0": "蓝"}}
        await search(1, include=colors[:2], exclude=[blue])
        for name, hits in (("银色", 1), ("银色色", 0), ("ＭＩＸＥＤ 紫色", 1), ("紫", 0)):
            selected = [{"hair": {"_0": name}}, *colors[1:]]
            await search(hits, include=selected)
            await search(hits, model, candidates=True, include=selected)
        await search(0, model)
        hit = (await search(1, model, candidates=True))["items"][0]
        self.assertEqual(hit["evidence"], ["人工候选 · Web · 模特 云雀"])
        await submit(dict(confirmed, version=uid()), 409)
        await self.stop_web()
        await self.start_web()
        await search(1)
        moon = {"background": {"_0": "月亮"}}
        field = "tag:背景：月亮"
        change = dict(photo=item["photo"], field=field, id=uid(), present=True, base=[])
        self.assertEqual((await self.rate(change)).status, 200)
        await search(1, moon)
        same = dict(change, id=uid())
        self.assertEqual((await self.rate(same)).status, 200)
        await search(1, moon, moon)
        await search(0, moon, {"background": {"_0": "枫叶"}})
        other = dict(change, id=uid(), present=False)
        self.assertEqual((await self.rate(other)).status, 200)
        self.assertNotIn(field, (await search(0, moon))["collections"])
        resolved = dict(change, id=uid(), base=[change["id"], same["id"], other["id"]])
        self.assertEqual((await self.rate(resolved)).status, 200)
        self.assertIn(field, (await search(1, moon))["collections"])

        # Same RAW identity, different orientation. Only the original frame
        # can inherit the confirmed colors, even after a metadata-only edit.
        exif = Image.Exif()
        exif[274] = 6
        image.save(source, exif=exif)
        self.assertEqual((await self.photo())["photo"], item["photo"])
        await search(0)
        exif[274] = 1
        exif[40094] = b"updated"
        image.save(source, exif=exif)
        restored = await self.photo()
        url = "/api/people/" + restored["revision"]
        self.assertEqual((await search(1, moon))["items"][0]["revision"], restored["revision"])
        hidden = await submit(dict(confirmed, base=confirmed["version"], version=uid(),
                                  person=dict(person, colors=dict(values, iris=[]))))
        await search(0)
        await search(0, include=colors[:2], exclude=[blue])
        await submit(dict(hidden, base=hidden["version"], version=uid(),
                         person=dict(person, colors=dict(subject=first["id"]))))
        await search(0, include=colors[:2])
        await search(0)

    async def test_person_pose(self):
        Image.new("RGB", (13, 12)).save(self.folder / "两人.jpg")
        item = await self.photo()
        url = "/api/people/" + item["revision"]

        def uid():
            return str(uuid.uuid4()).upper()

        async def post(edit, status=200):
            result = await self.client.post(url, json=edit, headers={"Origin": self.origin})
            self.assertEqual(result.status, status, await result.text())

        def update(row, **fields):
            return dict(id=row["id"], base=row["version"], version=uid(), person=dict(row["person"], **fields))

        async def search(count, excluding=False):
            query = dict(include=[], exclude=[], any=False)
            query["exclude" if excluding else "include"] = [{"pose": {"_0": "持剑" if excluding else "扶帽"}}]
            response = await self.client.post("/api/search", json=dict(conditions=query, strictOnly=True),
                                              headers={"Origin": self.origin})
            self.assertEqual(response.status, 200)
            self.assertEqual((await response.json())["count"], count)

        person = dict(frame=item["photo"], box=[0, .1, .5, .8], role="primary",
                      model="", look="", session="", representative=False)
        left = dict(id=uid(), version=uid(), person=person)
        right = dict(id=uid(), version=uid(), person=dict(person, box=[.5, 0, 1, 1], role="secondary"))
        await post(left)
        await post(right)
        confirmed = update(left, pose=dict(subject=left["id"], tags=["坐姿", "扶帽"]))
        rejected = update(right, pose=dict(subject=right["id"], tags=[]))
        await post(confirmed)
        await post(confirmed)  # lost receipt
        await search(1)
        await search(0, excluding=True)  # the second subject is unknown
        await post(rejected)
        await search(1, excluding=True)  # explicit rejection is evidence
        page = await (await self.client.get(url)).json()
        self.assertCountEqual(page["people"], [dict(confirmed, source="Web"), dict(rejected, source="Web")])
        withdrawn = update(rejected, pose=dict(subject=right["id"]))
        await post(withdrawn)
        await search(0, excluding=True)
        page = await (await self.client.get(url)).json()
        self.assertCountEqual(page["people"], [dict(confirmed, source="Web"), dict(withdrawn, source="Web")])
        # Unknown fields, wrong subject and malformed labels never enter a core backup.
        decision = confirmed["person"]["pose"]
        for bad in (None, dict(decision, joints={}), dict(decision, face={}), dict(decision, estimate={}),
                    dict(decision, subject=right["id"]), dict(decision, tags=None),
                    *(dict(decision, tags=tags) for tags in (
                        [1], [""], [" 扶帽"], ["扶帽、坐姿"], ["扶帽", "扶帽"], ["é", "e\u0301"],
                        ["/private/path"], ["坐" * 41], [str(i) for i in range(17)]))):
            await post(update(confirmed, pose=bad), 400)
        await post(update(left, pose=decision), 409)
        new_subject = uid()
        await post(dict(id=new_subject, version=uid(), person=dict(person, pose=dict(subject=new_subject, tags=[]))), 409)
        await post(update(confirmed, frame=item["photo"] + ".missing"), 409)
        await post(update(confirmed, box=right["person"]["box"]), 409)
        legacy = update(confirmed, look="旧版")
        del legacy["person"]["pose"]
        await post(legacy, 409)
        edited = update(confirmed, role="secondary", look="银发")
        await post(edited)
        await post(update(edited, role="ignored", pose=dict(decision, tags=[])), 409)
        hidden = update(edited, role="ignored")
        await post(hidden)
        await search(0)
        await post(update(hidden, pose=dict(decision, tags=[])), 409)
        edited = update(hidden, role="primary")
        await post(edited)
        await search(1)
        moved = update(edited, box=[0, 0, .4, .8], pose=dict(subject=left["id"]))
        await post(moved)
        await search(0)
        await post(update(moved, box=person["box"], pose=decision), 409)
        await post(update(moved, role="background", pose=decision), 409)
        await post(update(moved, pose=dict(decision, tags=["持剑"])))
        await self.reset()
        await post(update(withdrawn, pose=dict(subject=right["id"], tags=[])), 401)

    async def test_people_search(self):
        source = self.folder / "同框.jpg"
        source.with_suffix(".ARW").write_bytes(b"pair")
        image = Image.new("RGB", (800, 540), "#293549")
        image.paste("#505269", (240, 0, 480, 540))
        image.paste("#324e5a", (480, 0, 720, 540))
        exif = Image.Exif()
        exif[34665] = {37386: TiffImagePlugin.IFDRational(85)}
        image.save(source, exif=exif)
        item = await self.photo()
        url = "/api/people/" + item["revision"]
        headers = {"Origin": self.origin}
        frame = (await (await self.client.get(url)).json())["frame"]
        port, _ = await self.start_devices()
        mac = DeviceClient.pair("127.0.0.1", port, await self.invite(), "Mac")
        entries = [dict(type="作品", id="w1", name="海"),
                   dict(type="角色", id="c1", name="鱼", links=["w1"], aliases=["Fish", "甘雨"]),
                   dict(type="角色", id="c2", name="鸟"), dict(type="角色", id="c3", name="月"),
                   dict(type="服装", id="s2", name="羽", links=["c2"], style="同人"),
                   dict(type="服装", id="s1", name="银", links=["c1"], style="私设")]
        self.assertEqual(mac.call("cos.sync", {"entries": entries}), dict(accepted=True))

        async def save(**data):
            edit = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(), **data)
            self.assertEqual((await self.client.post(url, json=edit, headers=headers)).status, 200)
            return edit

        # Scene tags and the rating belong to the photo. Appearance and pose
        # must stay with their own subject through paired and tablet edits.
        rating = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), base=[], stars=4)
        self.assertEqual((await self.rate(rating)).status, 200)
        scene_tags = {"tag:背景：枫叶", "tag:背景：月亮", "tag:机位：仰拍", "tag:背景：花朵", "album:秋景"}
        for field in scene_tags:
            mark = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), base=[], field=field, present=True)
            self.assertEqual((await self.rate(mark)).status, 200)

        for i, (name, aliases, role) in enumerate([
                ("蓝", "天空、甲", "primary"), ("白", "乙", "secondary"), ("黑", "丙", "background")]):
            model = await save(profile=dict(cn=name, aliases=aliases, homepage="", notes=""))
            row = await save(person=dict(frame=frame, box=[.3*i, 0, .3*i+.3, 1], role=role, model=model["id"],
                                   look="", session="", representative=False,
                                   **({"proposal": dict(model="", cos=dict(work="", character="", costume="s2"))}
                                      if i == 1 else {}),
                                   cos=dict(character="c"+str(i+1), work="" if i else "w1", costume="" if i else "s1")))
            if i < 2:
                colors = dict(subject=row["id"], hair=["黑"] if i else ["银色", "深蓝"],
                              clothing=["绿"] if i else ["黑", "白"], iris=[] if i else ["金", "红"])
                change = dict(id=row["id"], version=str(uuid.uuid4()).upper(), base=row["version"],
                              person=dict(row["person"], colors=colors))
                if i == 0:
                    primary = row["id"]
                change["person"]["pose"] = dict(subject=row["id"], tags=["扶帽"] if i else ["持剑", "举左手"])
                self.assertEqual((await self.client.post(url, json=change, headers=headers)).status, 200)

        names = await self.client.get("/api/people/characters")
        self.assertEqual(names.status, 200)
        characters = (await names.json())["characters"]
        # The catalog survives a gallery reset. Other characters (including
        # namesakes from earlier imports) must retain their own alias groups.
        for group in [["鱼", "Fish", "甘雨"], ["鸟"], ["月"]]:
            self.assertIn(group, characters)
        self.assertEqual(sum("甘雨" in group for group in characters), 1)
        cases = json.loads(Path("people_search.json").read_text())
        parsed = json.loads(subprocess.check_output(["node", "-e",
            'require("./web/conditions.js"); const names = JSON.parse(process.argv[2]); '
            'console.log(JSON.stringify(JSON.parse(process.argv[1]).map(([q])=>parseLumaQuery(q,names))))',
            json.dumps(cases), json.dumps(characters)]))
        for (text, count, *candidate), query in zip(cases, parsed):
            if candidate:
                query["search"]["candidates"] = candidate[0]
            self.assertEqual(query["query"], "", text)
            response = await self.client.post("/api/search", headers=headers,
                                              json=dict(conditions=query["search"], strictOnly=True))
            self.assertEqual(response.status, 200, text)
            result = await response.json()
            self.assertEqual(result["count"], count, text)
            if candidate and count:
                notes = result["items"][0].get("evidence", [])
                self.assertEqual("人工候选 · Web · 服装 羽" in notes, len(candidate) == 1, text)
            self.assertEqual([hit["revision"] for hit in result["items"]], [item["revision"]] * count, text)

        # An older client must neither widen the query nor fail to decode the
        # next compatible view. Upgrading pulls the complete view history.
        rules = [{kind: {"_0": value}} for kind, value in (
            ("model", "甲"), ("hair", "深蓝"), ("clothing", "白"), ("iris", "金"), ("stars", 4))]
        combined = dict(include=rules, exclude=[], any=False)
        saved = await self.save_view(name="金瞳", search=dict(combined, collection="tag:背景：月亮"))
        strict = dict(include=rules + [{"focalLength": {"_0": 85, "_1": 85}}, {"pitch": {"_0": "仰拍"}},
                                       {"background": {"_0": "枫叶"}}, {"background": {"_0": "月亮"}}],
                      exclude=[{"background": {"_0": "雪山"}}], collection="album:秋景", any=False)
        await self.save_view(name="月下枫叶", search=strict)
        posed = dict(strict, include=[*strict["include"], {"character": {"_0": "甘雨"}},
                                      {"pose": {"_0": "持剑"}}, {"pose": {"_0": "举左手"}}],
                     exclude=[*strict["exclude"], {"pose": {"_0": "坐姿"}}])
        await self.save_view(name="持剑的甘雨", search=posed)
        normal = await self.save_view(name="同框测试", search=dict(include=[{"model": {"_0": "甲"}}], exclude=[], any=False))
        legacy = mac.call("views.sync")["rows"]
        self.assertIn(normal, [row["view"] for row in legacy])
        self.assertNotIn(saved, [row["view"] for row in legacy])
        self.assertNotIn(saved, (await (await self.client.get("/api/views")).json())["views"])
        upgraded = await self.client.get("/api/views", headers={"X-Luma-Person-Colors": "1"})
        self.assertIn(saved, (await upgraded.json())["views"])
        result = await (await self.client.get("/api/photos?view=" + saved["id"])).json()
        self.assertEqual([hit["revision"] for hit in result["items"]], [item["revision"]])

        for collection, extra, count in [("tag:机位：仰拍", [], 1), ("tag:机位：俯拍", [], 0),
                                         ("tag:背景：月亮", [{"clothing": {"_0": "绿"}}], 0)]:
            query = dict(conditions=dict(combined, include=rules + extra), collection=collection, strictOnly=True)
            result = await self.client.post("/api/search", headers=headers, json=query)
            self.assertEqual((await result.json())["count"], count)

        if binary := os.getenv("WEB_TEST_MAC"):
            path = Path(os.environ["PGHOST"]) / "search" / "people.sqlite"
            await asyncio.to_thread(subprocess.run, [binary, str(port), source, path, "people-search"],
                                    input=await self.invite(), text=True, check=True)
            headers = {"X-Luma-Person-Colors": "1", "X-Luma-Scene-Marks": "1", "X-Luma-Person-Poses": "1"}
            views = (await (await self.client.get("/api/views", headers=headers)).json())["views"]
            resume = next(view for view in views if "name" not in view)
            self.assertEqual(resume["search"], posed)
            self.assertNotIn("本机旧标注", json.dumps(views, ensure_ascii=False))
            self.assertFalse(any("name" not in row for row in (await (await self.client.get(
                "/api/views", headers={"X-Luma-Person-Colors": "1", "X-Luma-Scene-Marks": "1"})).json())["views"]))
            self.assertEqual(resume["order"], "ascending")
            hit = await (await self.client.get("/api/photos?view=" + resume["id"] + "&focus=1")).json()
            self.assertEqual(hit["position"], 0)
            self.assertEqual(hit["items"][0]["photo"], item["photo"])
        if os.environ.get("LUMA_TEST_COLORS_WEBKIT") == "1":
            await asyncio.to_thread(subprocess.run, ["node", "test_people_colors.cjs"], check=True)
        if os.environ.get("LUMA_TEST_SCENE_BROWSERS") == "1":
            await asyncio.to_thread(subprocess.run, ["node", "test_scene_search.cjs"], check=True)

        people = (await (await self.client.get(url)).json())["people"]
        person = next(edit["person"] for edit in people if edit["id"] == primary)
        self.assertEqual(person["pose"], dict(subject=primary, tags=["持剑", "举左手"]))
        hit = (await (await self.client.get("/api/photos?view=" + saved["id"])).json())["items"][0]
        self.assertEqual(hit["rating"], dict(stars=4, base=[rating["id"]]))
        self.assertEqual(set(hit["marks"]), scene_tags)

    async def test_person_pose_mac(self):
        if not (binary := os.getenv("WEB_TEST_MAC")):
            self.skipTest("Native SQLite client requires macOS")
        source = self.folder / "姿势.jpg"
        source.with_suffix(".ARW").write_bytes(b"pose pair")
        Image.new("RGB", (17, 25)).save(source)
        item = await self.photo()
        url = "/api/people/" + item["revision"]
        port, _ = await self.start_devices()
        path = Path(os.environ["PGHOST"]) / "pose" / "ratings.sqlite"

        async def sync(stage):
            await asyncio.to_thread(subprocess.run, [binary, str(port), source, path, "people-pose-" + stage],
                                    check=True, input=await self.invite(), text=True)

        async def pair():
            page = await (await self.client.get(url)).json()
            return sorted(page["people"], key=lambda p: p["person"]["box"][0])

        await sync("add")
        left, right = await pair()
        self.assertNotIn("pose", left["person"])
        self.assertNotIn("pose", right["person"])  # no eligible frames
        self.assertNotIn("colors", right["person"])
        await sync("send")
        first, second = await pair()
        self.assertEqual(first, left)  # local confirmation is never auto-published
        colors = dict(subject=right["id"], hair=["黑"], clothing=["金"], iris=[])
        self.assertEqual(second["person"], dict(right["person"], colors=colors,
                                                pose=dict(subject=right["id"], tags=["坐姿", "扶帽"])))

        async def decide(row, tags, **fields):
            pose = dict(subject=row["id"], tags=tags)
            edit = dict(id=row["id"], base=row["version"], version=str(uuid.uuid4()).upper(),
                        person=dict(row["person"], pose=pose, **fields))
            result = await self.client.post(url, json=edit, headers={"Origin": self.origin})
            self.assertEqual(result.status, 200)

        await decide(first, ["侧身"])
        await decide(second, [])
        await sync("review")
        first, second = await pair()
        added = dict(subject=left["id"], hair=["银"], clothing=[], iris=[])
        await decide(first, ["蹲姿"], colors=added)
        await decide(second, ["持剑"], role="primary", look="冬季", colors=dict(colors, clothing=["黑", "白"]))
        await sync("resolve")
        first, second = await pair()
        self.assertEqual(first["person"]["look"], "夏季")
        self.assertEqual(first["person"]["colors"], added)
        self.assertEqual(second["person"]["colors"], dict(colors, clothing=["黑", "白"], iris=["橙", "蓝"]))
        self.assertEqual(first["person"]["pose"]["tags"], ["蹲姿"])  # concurrent look-only edit
        self.assertEqual(second["person"]["pose"], dict(subject=right["id"]))  # explicit withdrawal
        self.assertEqual((second["person"]["role"], second["person"]["look"]), ("primary", "冬季"))
        # A simultaneous rebox requires explicit reconciliation before a pose
        # can be confirmed on the original box again.
        moved = dict(id=first["id"], base=first["version"], version=str(uuid.uuid4()).upper(),
                     person=dict(first["person"], box=[0, 0, .3, .9], pose=dict(subject=first["id"]),
                                 colors=dict(subject=first["id"])))
        self.assertEqual((await self.client.post(url, json=moved, headers={"Origin": self.origin})).status, 200)
        await sync("rebind")
        kept, other = await pair()
        self.assertEqual(kept["person"], dict(first["person"], pose=dict(subject=first["id"], tags=["站姿"])))
        self.assertEqual(other, second)
        # Rehearse an operator restoring a point before either Web author existed.
        from server import database
        with database() as db:
            db.execute("DELETE FROM public.people_events WHERE frame=%s", (first["person"]["frame"],))
        await sync("recover")
        self.assertEqual([e["person"] for e in await pair()], [kept["person"], other["person"]])

    async def test_people_mac(self):
        if not (binary := os.getenv("WEB_TEST_MAC")):
            self.skipTest("Native SQLite client requires macOS")
        source = self.folder / "会场.jpg"
        source.with_suffix(".ARW").write_bytes(b"paired raw")
        tags = Image.Exif()
        tags[274] = 6
        tags[40094] = b"first"
        Image.new("RGB", (17, 23)).save(source, exif=tags)
        item = await self.photo()
        url = "/api/people/" + item["revision"]
        with subprocess.Popen([sys.executable, "-c",
                               "from devices import serve; serve('127.0.0.1', 0)"],
                              stdout=subprocess.PIPE, text=True) as native:
            try:
                ready = await asyncio.wait_for(asyncio.to_thread(native.stdout.readline), 10)
                port = ready.split()[-1]
                path = Path(os.environ["PGHOST"]) / "people.sqlite"

                async def code(role):
                    return await asyncio.to_thread(subprocess.check_output,
                        [sys.executable, "devices.py", "invite", role], text=True)

                async def sync(stage):
                    result = await asyncio.to_thread(subprocess.check_output, [binary, port, source, path, stage],
                                                     input=await code("mac"), text=True)
                    return result.strip()

                worker = DeviceClient.pair("127.0.0.1", int(port), await code("worker"), "Worker")
                with self.assertRaisesRegex(DeviceError, "forbidden"):
                    worker.call("people.sync")
                with self.assertRaisesRegex(DeviceError, "forbidden"):
                    worker.call("cos.sync")
                model = await sync("people-add")
                tags[40094] = b"second"
                Image.new("RGB", (17, 23)).save(source, exif=tags)
                item = await self.photo()
                url = "/api/people/" + item["revision"]
                before = await (await self.client.get(url)).json()
                self.assertEqual(before["people"][0]["person"]["model"], model)
                # Simulate restoring the service to before model creation while
                # the Mac still has a newer, offline costume annotation.
                from server import database
                with database() as db:
                    db.execute("DELETE FROM public.people_events WHERE entity=%s OR model=%s", (model, model))
                await sync("people-restore")
                restored = await (await self.client.get(url)).json()
                self.assertIn(model, {profile["id"] for profile in restored["profiles"]})
                self.assertEqual(restored["people"][0]["person"]["look"], "银色")
                mac = DeviceClient.pair("127.0.0.1", int(port), await code("mac"), "Mac")
                candidate = dict(type="作品", id="different", name="新")
                for invalid in [dict(image="private"), dict(source="/private/file"),
                                dict(authorized=True), dict(links=["missing"]), dict(name="/private/file"),
                                dict(aliases=["~/Private/file"]), dict(traits=["C:/Pictures/photo"])]:
                    self.assertEqual(mac.call("cos.sync", {"entries": [dict(candidate, **invalid)]}),
                                     dict(error="invalid"))
                self.assertEqual(mac.call("cos.sync", {"entries": [candidate, dict(candidate, id="w")]}),
                                 dict(error="conflict"))
                page = await (await self.client.get(url)).json()
                first, = page["people"]
                self.assertEqual(first["source"], "Mac")
                self.assertEqual(first["person"]["cos"], dict(work="w", character="c", costume="s"))
                self.assertCountEqual([e for e in page["cos"] if e["id"] in ("w", "c", "s")], [
                    dict(type="作品", id="w", name="海"),
                    dict(type="角色", id="c", name="鱼", links=["w"], aliases=["Fish"], traits=["蓝色"]),
                    dict(type="服装", id="s", name="银", links=["c"], style="私设")])
                self.assertEqual(first["person"]["model"], model)
                self.assertIn(model, {profile["id"] for profile in page["profiles"]})
                edit = dict(id=first["id"], base=first["version"], version=str(uuid.uuid4()).upper(),
                            person=dict(first["person"], role="secondary", look="蓝色",
                                        cos=dict(work="w", character="", costume="")))
                legacy = dict(edit["person"])
                del legacy["cos"]
                response = await self.client.post(url, json=dict(edit, person=legacy), headers={"Origin": self.origin})
                self.assertEqual(response.status, 409)
                for bad in [dict(work="missing"), dict(character="w"), dict(image="private")]:
                    bad_person = dict(edit["person"], cos=dict(edit["person"]["cos"], **bad))
                    response = await self.client.post(url, json=dict(edit, person=bad_person),
                                                      headers={"Origin": self.origin})
                    self.assertEqual(response.status, 400)
                response = await self.client.post(url, json=edit, headers={"Origin": self.origin})
                self.assertEqual(response.status, 200)
                await sync("people-merge")
                page = await (await self.client.get(url)).json()
                self.assertEqual(page["people"], [dict(edit, source="Web")])
            finally:
                native.terminate()

    async def test_rating_scope(self):
        raw = self.folder / "雪.ARW"
        raw.write_bytes(b"private inventory")
        Image.new("RGB", (15, 19)).save(self.folder / "雪.jpg")
        item = await self.photo()
        companion = next(f for f in item["files"] if f["path"].endswith(".jpg"))
        edit = dict(photo=item["photo"], id=str(uuid.uuid4()), base=[], stars=5)
        self.assertEqual((await self.client.post("/api/ratings", json=edit)).status, 403)
        for bad in [None, {}, dict(edit, stars=True), dict(edit, stars=7), dict(edit, base=[1]),
                    dict(edit, source="Mac"), dict(edit, field="favorite"), dict(edit, cursor="")]:
            self.assertEqual((await self.rate(bad)).status, 400 if bad is not None else 415)
        self.assertEqual((await self.rate(dict(edit, photo=companion["sha256"]))).status, 404)
        await asyncio.to_thread(subprocess.run,
            [sys.executable, "ingest.py", "exclude", self.folder.name], check=True)
        page = await (await self.client.get("/api/photos")).json()
        self.assertTrue(page["items"][0]["excluded"])
        self.assertEqual((await self.rate(edit)).status, 200)  # manual rating stays available
        raw.unlink()
        await self.scan()
        self.assertEqual((await self.rate(edit)).status, 404)  # even a replay leaks no old result
        await self.reset()
        self.assertEqual((await self.rate(edit)).status, 401)

    async def test_organization(self):
        source = self.folder / "夜空.jpg"
        Image.new("RGB", (23, 19)).save(source)
        original = source.read_bytes()
        copy = self.folder / "副本.jpg"
        copy.write_bytes(original)
        item = await self.photo()

        async def page(field=""):
            return await (await self.client.get("/api/photos", params={"collection": field})).json()

        self.assertEqual((await page())["count"], 1)
        photo = item["photo"]
        await self.rate(dict(photo=photo, id=str(uuid.uuid4()), stars=3, base=[]))
        for field in ["favorite", "album:样片", "tag:夜景", "album:外拍"]:
            edit = dict(id=str(uuid.uuid4()).upper(), photo=photo, field=field, present=True, base=[])
            for _ in range(2):
                self.assertEqual((await (await self.rate(edit)).json())["status"], "accepted")
            photos = await page(field)
            self.assertEqual(photos["count"], 1)
            self.assertEqual(photos["items"][0]["marks"][field], dict(present=True, base=[edit["id"]]))
        for field in ["favorite", "album:样片", "tag:夜景"]:
            base = (await page())["items"][0]["marks"][field]["base"]
            change = dict(id=str(uuid.uuid4()), photo=photo, field=field, present=False, base=base)
            self.assertEqual((await self.rate(change)).status, 200)
            self.assertEqual((await page(field))["count"], 0)
        photos = await page("album:外拍")
        self.assertEqual(photos["items"][0]["rating"]["stars"], 3)
        self.assertEqual(photos["collections"], ["album:外拍"])
        self.assertEqual([f.read_bytes() for f in self.folder.iterdir()], [original, original])
        source.unlink()
        copy.unlink()
        await self.scan()
        self.assertEqual((await page())["collections"], [])
        self.assertEqual((await self.rate(edit)).status, 404)

    async def test_membership_conflict(self):
        Image.new("RGB", (12, 13)).save(self.folder / "海.jpg")
        item = await self.photo()
        field = "album:小样"

        async def change(**kwargs):
            data = dict(photo=item["photo"], field=field, id=str(uuid.uuid4()).upper(), base=[])
            data.update(kwargs)
            return await self.rate(data)

        for bad in ["rating", "tag:", "album: ", "tag:夜\n景", "album:" + "名"*81]:
            self.assertEqual((await change(field=bad, present=True)).status, 400)
        add = await (await change(present=True)).json()
        remove = await (await change(present=False)).json()
        self.assertIsNone(remove["mark"]["present"])
        base = remove["mark"]["base"]
        stale = await (await change(undoOf=add["id"], base=[add["id"]])).json()
        self.assertEqual(stale["status"], "stale")
        resolved = await (await change(present=True, base=base)).json()
        undo = await (await change(undoOf=resolved["id"], base=[resolved["id"]])).json()
        self.assertIsNone(undo["mark"]["present"])
        removed = await (await change(present=False, base=[undo["id"]])).json()
        self.assertTrue(removed["mark"]["empty"])

    async def test_mac_scene_marks(self):
        if not (binary := os.getenv("WEB_TEST_MAC")):
            self.skipTest("Native SQLite client requires macOS")
        source = self.folder / "月夜.jpg"
        raw = source.with_suffix(".ARW")
        raw.write_bytes(b"scene pair")
        Image.new("RGB", (18, 20)).save(source)
        original = source.read_bytes()
        item = await self.photo()
        port, _ = await self.start_devices()
        path = Path(os.environ["PGHOST"]) / "scene" / "ratings.sqlite"
        for field in ["tag:机位：仰拍", "tag:背景：月亮", "album:外拍"]:
            edit = dict(photo=item["photo"], field=field, id=str(uuid.uuid4()), present=True, base=[])
            self.assertEqual((await self.rate(edit)).status, 200)
        await asyncio.to_thread(subprocess.run, [binary, str(port), source, path, "scene-edit"],
                                check=True, input=await self.invite(), text=True)
        page = await (await self.client.get("/api/photos", params={"collection": "tag:机位：俯拍"})).json()
        self.assertEqual(page["count"], 1)
        self.assertEqual(set(page["collections"]), {"tag:机位：俯拍", "tag:背景：月亮", "tag:背景：枫叶", "album:外拍"})
        self.assertEqual(page["items"][0]["rating"], item["rating"])
        self.assertEqual(source.read_bytes(), original)
        Image.new("RGB", (20, 18)).save(source)
        replaced = await self.photo()
        self.assertNotEqual(replaced["revision"], item["revision"])
        self.assertEqual(replaced["marks"], page["items"][0]["marks"])
        self.assertEqual(raw.read_bytes(), b"scene pair")

    async def test_mac_organization(self):
        if not (binary := os.getenv("WEB_TEST_MAC")):
            self.skipTest("Native SQLite client requires macOS")
        source = self.folder / "光.jpg"
        Image.new("RGB", (14, 21)).save(source)
        original = source.read_bytes()
        item = await self.photo()
        photo = item["photo"]
        with subprocess.Popen([sys.executable, "-c",
                               "from devices import serve; serve('127.0.0.1', 0)"],
                              stdout=subprocess.PIPE, text=True) as native:
            try:
                ready = await asyncio.wait_for(asyncio.to_thread(native.stdout.readline), 10)
                port = ready.split()[-1]
                path = Path(os.environ["PGHOST"]) / "organize.sqlite"

                async def sync(stage):
                    pairing = await asyncio.to_thread(subprocess.check_output,
                        [sys.executable, "devices.py", "invite", "mac"], text=True)
                    await asyncio.to_thread(subprocess.run, [binary, port, source, path, stage],
                                            input=pairing, text=True, check=True)

                await sync("add")
                page = await (await self.client.get("/api/photos")).json()
                self.assertEqual(set(page["collections"]), {"favorite", "tag:日出", "album:一", "album:二"})
                self.assertNotIn("仅本机", str(page))
                for field in ["favorite", "tag:日出", "album:一", "tag:清晨", "album:三"]:
                    marks = page["items"][0]["marks"]
                    edit = dict(photo=photo, field=field, id=str(uuid.uuid4()), present=field not in marks,
                                base=marks.get(field, {}).get("base", []))
                    self.assertEqual((await self.rate(edit)).status, 200)
                await sync("merge")
                page = await (await self.client.get("/api/photos")).json()
                self.assertEqual(set(page["collections"]), {"tag:清晨", "tag:离线", "album:三", "tag:旅途"})
                self.assertEqual(page["items"][0]["rating"]["stars"], 3)
                edit = dict(photo=photo, id=str(uuid.uuid4()), stars=4, base=page["items"][0]["rating"]["base"])
                self.assertEqual((await self.rate(edit)).status, 200)
                await sync("batch")
                page = await (await self.client.get("/api/photos")).json()
                self.assertEqual(set(page["collections"]), {"tag:清晨", "tag:离线", "album:三"})
                self.assertEqual(page["items"][0]["rating"]["stars"], 4)
                await sync("rollback-add")
                page = await (await self.client.get("/api/photos")).json()
                web = dict(photo=photo, id=str(uuid.uuid4()), stars=5, base=page["items"][0]["rating"]["base"])
                self.assertEqual((await self.rate(web)).status, 200)
                await sync("rollback-offline")
                # Restore to the Web edit, losing both the stale undo and
                # the accepted rerating that observed that undo offline.
                from server import database
                with database() as db:
                    removed = db.execute("""
                        DELETE FROM public.rating_events WHERE photo=%s AND revision>(
                            SELECT revision FROM public.rating_events WHERE id=%s)
                        RETURNING accepted
                    """, (photo, web["id"])).fetchall()
                    self.assertCountEqual(removed, [(False,), (True,)])
                for _ in range(2):
                    await sync("rollback-retry")
                    page = await (await self.client.get("/api/photos")).json()
                    self.assertEqual(page["items"][0]["rating"]["stars"], 5)
                    self.assertIn("album:重连", page["collections"])
            finally:
                native.terminate()
        self.assertEqual([f.read_bytes() for f in self.folder.iterdir()], [original])

    async def test_batch(self):
        source = self.folder / "星光.jpg"
        Image.new("RGB", (11, 23)).save(source)
        original = source.read_bytes()
        item = await self.photo()
        batch = str(uuid.uuid4()).upper()
        edit = dict(photo=item["photo"], batch=batch, id=str(uuid.uuid4()).upper(), stars=3, base=[])
        self.assertEqual((await self.rate(dict(edit, batch="Mac"))).status, 400)
        for _ in range(2):
            result = await (await self.rate(edit)).json()
            self.assertEqual(result["rating"], {"stars": 3, "base": [edit["id"]]})
        tag = dict(photo=item["photo"], batch=batch, id=str(uuid.uuid4()).upper(), field="tag:星",
                   present=True, base=[])
        self.assertEqual((await self.rate(tag)).status, 200)
        with subprocess.Popen([sys.executable, "-c", "from devices import serve; serve('127.0.0.1', 0)"],
                              stdout=subprocess.PIPE, text=True) as native:
            try:
                ready = await asyncio.wait_for(asyncio.to_thread(native.stdout.readline), 10)
                code = await asyncio.to_thread(subprocess.check_output,
                    [sys.executable, "devices.py", "invite", "mac"], text=True)
                mac = DeviceClient.pair("127.0.0.1", int(ready.split()[-1]), code, "Mac")
                rows = [e["edit"] for e in mac.call("ratings.sync")["events"] if e["edit"]["photo"] == item["photo"]]
                self.assertEqual([e["source"] for e in rows], ["Web · 批量 " + batch] * 2)
                local = dict(rows[0], id=str(uuid.uuid4()).upper(), source="Mac",
                             before=rows[0]["after"], after={"choices": {"Mac": 5}}, base=[edit["id"]])
                mac.call("ratings.sync", {"edits": [local]})
                undo = dict(photo=item["photo"], batch=batch, id=str(uuid.uuid4()).upper(),
                            base=[edit["id"]], undoOf=edit["id"])
                for _ in range(2):
                    response = await (await self.rate(undo)).json()
                    self.assertEqual(response["status"], "stale")
                    self.assertEqual(response["rating"]["stars"], 5)
                # An offline rerating observed the undo before learning it was stale.
                later = dict(edit, id=str(uuid.uuid4()).upper(), base=[undo["id"]], stars=1)
                for _ in range(2):
                    reply = await self.rate(later)
                    self.assertEqual(reply.status, 200)
                    result = await reply.json()
                    self.assertEqual(result["status"], "accepted")
                    self.assertIsNone(result["rating"]["stars"])
                    self.assertCountEqual(result["rating"]["base"], [local["id"], later["id"]])
                revert = dict(undo, id=str(uuid.uuid4()).upper(), base=[tag["id"]], undoOf=tag["id"], field="tag:星")
                self.assertFalse((await (await self.rate(revert)).json())["mark"]["present"])
                event = mac.call("ratings.sync")["events"][-1]["edit"]
                self.assertEqual(event["undoOf"], tag["id"])
                self.assertEqual(event["after"], {"choices": {}})
            finally:
                native.terminate()
        self.assertEqual(source.read_bytes(), original)

    async def test_web_rating(self):
        source = self.folder / "白露.jpg"
        Image.new("RGB", (14, 17)).save(source)
        original = source.read_bytes()
        item = await self.photo()
        self.assertEqual(item["rating"], {"stars": 0, "base": []})
        edit = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(), stars=4, base=[])
        for _ in range(2):  # retry after the receipt was lost
            self.assertEqual(await (await self.rate(edit)).json(), {
                "id": edit["id"], "status": "accepted", "rating": {"stars": 4, "base": [edit["id"]]}})
        with subprocess.Popen([sys.executable, "-c",
                               "from devices import serve; serve('127.0.0.1', 0)"],
                              stdout=subprocess.PIPE, text=True) as native:
            try:
                ready = await asyncio.wait_for(asyncio.to_thread(native.stdout.readline), 10)
                port = int(ready.split()[-1])
                code = await asyncio.to_thread(subprocess.check_output,
                    [sys.executable, "devices.py", "invite", "mac"], text=True)
                mac = DeviceClient.pair("127.0.0.1", port, code, "Mac")
                events = mac.call("ratings.sync")["events"]
                change, = [e["edit"] for e in events if e["edit"]["photo"] == item["photo"]]
                self.assertEqual(change["after"], {"choices": {"Web": 4}})
                self.assertEqual(change["source"], "Web")
                inventory = mac.call("library.sync")
                self.assertTrue(inventory["complete"])
                verify = dict(cursor=inventory["cursor"], location=inventory["groups"][0]["location"],
                              photo=item["photo"], versions=[edit["id"]])
                self.assertFalse(mac.call("ratings.check", verify)["current"])
                self.assertTrue(mac.call("ratings.check", dict(verify, expectedStars=4))["current"])
                self.assertFalse(mac.call("ratings.check", dict(verify, expectedStars=3))["current"])
                if binary := os.getenv("WEB_TEST_MAC"):
                    pairing = await asyncio.to_thread(subprocess.check_output,
                        [sys.executable, "devices.py", "invite", "mac"], text=True)
                    path = Path(os.environ["PGHOST"]) / "mac.sqlite"
                    await asyncio.to_thread(subprocess.run, [binary, str(port), source, path],
                                            input=pairing, text=True, check=True)

                path = "LrC · /private/test.lrcat"
                local = dict(change, id=str(uuid.uuid4()).upper(), source=path,
                             before=change["after"], after={"choices": {path: 2}}, base=[edit["id"]])
                mac.call("ratings.sync", {"edits": [local]})
                page = await (await self.client.get("/api/photos")).json()
                self.assertNotIn(path, str(page))
                self.assertEqual(page["items"][0]["rating"], {"stars": 2, "base": [local["id"]]})

                clear = dict(edit, id=str(uuid.uuid4()).upper(), stars=0, base=[local["id"]])
                cleared = await (await self.rate(clear)).json()
                self.assertEqual(cleared["rating"], {"stars": 0, "base": [clear["id"]]})
                undo = dict(photo=item["photo"], id=str(uuid.uuid4()).upper(),
                            base=[clear["id"]], undoOf=clear["id"])
                restored = await (await self.rate(undo)).json()
                self.assertEqual(restored["rating"]["stars"], 2)
                self.assertNotIn(path, str(restored))
                self.assertEqual(mac.call("ratings.sync")["events"][-1]["edit"]["after"], local["after"])

                concurrent = dict(edit, id=str(uuid.uuid4()).upper(), base=[local["id"]])
                result = await (await self.rate(concurrent)).json()
                self.assertIsNone(result["rating"]["stars"])
                stale = dict(undo, id=str(uuid.uuid4()).upper(),
                             base=[concurrent["id"]], undoOf=concurrent["id"])
                self.assertEqual((await (await self.rate(stale)).json())["status"], "stale")
            finally:
                native.terminate()
        self.assertEqual(list(self.folder.iterdir()), [source])
        self.assertEqual(source.read_bytes(), original)

    async def test_heif_preview(self):
        # Encode in the client process. The fresh server must open HEIF on its first request.
        from pillow_heif import from_pillow

        file = self.folder / "初雪.heic"
        from_pillow(Image.new("RGB", (64, 96), "blue")).save(file)
        original = file.read_bytes()
        item = await self.photo()
        result = await self.client.get(f"/api/photos/{item['revision']}/preview")
        self.assertEqual(result.status, 200)
        with Image.open(io.BytesIO(await result.read())) as image:
            self.assertEqual((image.format, image.size), ("JPEG", (64, 96)))
        self.assertEqual(file.read_bytes(), original)

    async def test_render(self):
        file = self.folder / "海边.jpg"
        exif = Image.Exif()
        exif[274] = 6
        Image.new("RGB", (3200, 1600), "teal").save(file, exif=exif)
        raw = self.folder / "海边.ARW"
        raw.write_bytes(b"synthetic raw")
        original = file.read_bytes()
        item = await self.photo()
        self.assertEqual(item["name"], "海边.ARW")
        url = f"/api/photos/{item['revision']}/"
        for size, expected in (("thumb", (240, 480)), ("preview", (1280, 2560)),
                               ("full", (1600, 3200))):
            result = await self.client.get(url + size)
            self.assertEqual(result.status, 200)
            self.assertEqual(result.content_type, "image/jpeg")
            image = Image.open(io.BytesIO(await result.read()))
            self.assertEqual(image.size, expected)
            self.assertFalse(image.getexif())
        self.assertEqual((await self.client.get(url + "raw")).status, 404)
        self.assertEqual(file.read_bytes(), original)
        self.assertEqual(raw.read_bytes(), b"synthetic raw")
        self.assertEqual(len(list(self.folder.iterdir())), 2)
        await self.reset()
        self.assertEqual((await self.client.get(url + "preview")).status, 401)


    async def test_compare(self):
        # Small differences within a burst must survive as separate photographs.
        originals = {}
        for i in range(4):
            frame = Image.new("RGB", (3000, 1000), "teal")
            frame.paste("white", (1500 + i * 8, 500, 1550 + i * 8, 550))
            file = self.folder / f"连拍{i}.jpg"
            frame.save(file)
            originals[file] = file.read_bytes()
        await self.photo()

        async def catalog():
            return (await (await self.client.get("/api/photos")).json())["items"]

        items = await catalog()
        self.assertEqual(len({item["photo"] for item in items}), 4)
        responses = await asyncio.gather(*(self.client.get(f"/api/photos/{item['revision']}/full")
                                           for item in items))
        for response in responses:
            self.assertEqual(response.status, 200)
            self.assertEqual(Image.open(io.BytesIO(await response.read())).size, (3000, 1000))
        self.assertEqual(await catalog(), items)
        self.assertEqual({file: file.read_bytes() for file in self.folder.iterdir()}, originals)

    async def test_shared_cache(self):
        file = self.folder / "林.jpg"
        Image.new("RGB", (32, 48), "green").save(file)
        item = await self.photo()
        url = f"/api/photos/{item['revision']}/"
        cache = Path(os.environ["WEB_PREVIEWS"])
        before = set(cache.rglob("*.jpg"))
        preview = await (await self.client.get(url + "preview")).read()
        await self.login()
        self.assertEqual(await (await self.client.get(url + "preview")).read(), preview)
        self.assertEqual(len(set(cache.rglob("*.jpg")) - before), 1)
        for kind in ("thumb", "thumb", "full"):
            self.assertEqual((await self.client.get(url + kind)).status, 200)
        self.assertEqual(len(set(cache.rglob("*.jpg")) - before), 2)
        # Even a cached link must not follow a replacement to another tree.
        other = self.folder.with_name(self.folder.name + "-old")
        self.folder.rename(other)
        self.addCleanup(other.rename, self.folder)
        self.folder.symlink_to(other)
        self.addCleanup(self.folder.unlink)
        self.assertEqual((await self.client.get(url + "preview")).status, 503)
        await self.scan()
        self.assertEqual((await self.client.get(url + "preview")).status, 404)


    async def test_photo_info(self):
        raw = Image.Exif()
        raw[272] = "RAW Camera"
        raw[34665] = {37386: TiffImagePlugin.IFDRational(35), 41989: 0, 42036: "RAW Lens"}
        paired = Image.Exif()
        paired[272] = "JPEG Camera"
        paired[34665] = {37386: TiffImagePlugin.IFDRational(55), 41989: 50}
        paired[306] = "2024:08:14 16:02:53"
        image = Image.new("RGB", (30, 40))
        image.save(self.folder / "晨光.dng", "TIFF", exif=raw.tobytes())
        image.save(self.folder / "晨光.jpg", exif=paired)
        item = await self.photo()
        info = await (await self.client.get(f"/api/photos/{item['revision']}/info")).json()
        self.assertEqual(info["camera"], "RAW Camera")
        self.assertEqual(info["date"], "2024:08:14 16:02:53")
        self.assertEqual(info["lens"], "RAW Lens")
        self.assertEqual(info["focal"], "35")
        self.assertEqual(info["equivalent"], "50")


    async def test_offline_shell(self):
        self.assertEqual((await self.client.get("/offline.js")).status, 401)
        self.assertNotIn("X-Luma-Expires", (await self.client.get("/")).headers)
        await self.login()
        page = await self.client.get("/")
        self.assertGreater(int(page.headers["X-Luma-Expires"]), 0)
        worker = await self.client.get("/offline.js")
        self.assertIn("javascript", worker.content_type)
        self.assertIn("/static/gallery.js", await worker.text())
        self.assertIn("/static/compare.js", await worker.text())
        self.assertIn("/static/scene.js", await worker.text())
        self.assertNotIn("X-Luma-Expires", (await self.client.get("/api/session")).headers)
        result = await self.client.post("/logout", headers={"Origin": self.origin, "X-Luma-Logout": "clear"})
        self.assertEqual(result.status, 204)
        self.assertEqual((await self.client.get("/offline.js")).status, 401)

    async def test_gallery_page(self):
        script = "/static/gallery.js"
        self.assertEqual((await self.client.get(script)).status, 401)
        await self.login()
        page = await (await self.client.get("/")).text()
        for control in ("网格", "单张", "照片信息", "胶片带", "原大", "锁图对比", script):
            self.assertIn(control, page)
        response = await self.client.get(script)
        self.assertEqual(response.status, 200)
        self.assertIn("javascript", response.content_type)
        self.assertIn("javascript", (await self.client.get("/static/ratings.js")).content_type)
        self.assertIn("javascript", (await self.client.get("/static/gestures.js")).content_type)
        self.assertIn("javascript", (await self.client.get("/static/compare.js")).content_type)


    async def test_raw(self):
        # Minimal uncompressed DNG with a 2x2 Bayer color filter array.
        tags = TiffImagePlugin.ImageFileDirectory_v2()
        tags.tagtype.update({33422: 1, 50706: 1, 50778: 3, 50717: 4})
        tags.update({262: 32803, 33421: (2, 2), 33422: bytes([0, 1, 1, 2]),
                     50706: bytes([1, 4, 0, 0]), 50708: "Luma DNG", 50717: 4095, 50778: 21})
        Image.new("I;16", (128, 128), 1024).save(self.folder / "夜.dng", "TIFF", tiffinfo=tags)
        pair = self.folder / "夜.jpg"
        pair.write_bytes(b"broken")
        item = await self.photo()
        result = await self.client.get(f"/api/photos/{item['revision']}/preview")
        self.assertEqual(result.status, 200)
        self.assertEqual(Image.open(io.BytesIO(await result.read())).size, (128, 128))
        pair.unlink()
        item = await self.photo()
        result = await self.client.get(f"/api/photos/{item['revision']}/full")
        self.assertEqual(result.status, 200)
        self.assertEqual(Image.open(io.BytesIO(await result.read())).size, (128, 128))


class Certificates(Browser):
    def caddyfile(self):
        # Accelerate Caddy's own renewal schedule only in the disposable fixture.
        config = Path(os.environ["PGHOST"]) / "Caddyfile"
        text = Path("Caddyfile").read_text().replace(
            "skip_install_trust", "skip_install_trust\n\trenew_interval 1s").replace(
            "tls internal", "tls {\n\t\tissuer internal {\n\t\t\tlifetime 15s\n\t\t}\n\t}")
        config.write_text(text)
        return str(config)

    async def test_renewal_and_restart(self):
        first = await self.leaf()
        self.assertIn(("IP Address", "127.0.0.1"), first["subjectAltName"])
        async with asyncio.timeout(20):
            while (second := await self.leaf())["serialNumber"] == first["serialNumber"]:
                await asyncio.sleep(.3)
        self.assertGreater(ssl.cert_time_to_seconds(second["notAfter"]),
                           ssl.cert_time_to_seconds(first["notAfter"]))
        await self.stop_caddy()
        with self.assertRaises(ConnectionRefusedError):
            await self.leaf()
        await self.restart_caddy()
        self.assertEqual((await self.client.get("/")).status, 200)
        async with aiohttp.ClientSession() as plain:
            response = await plain.get(f"http://127.0.0.1:{self.port}/", allow_redirects=False)
            self.assertEqual(response.status, 400)


def check_isolation(prefix="/tmp/luma48-test."):
    if not (os.getenv("PGHOST", "").startswith(prefix) and
            os.getenv("WEB_ORIGINALS") == os.environ["PGHOST"] + "/originals" and
            os.getenv("WEB_PREVIEWS") == os.environ["PGHOST"] + "/previews" and
            os.getenv("LUMA_DEVICE_DIR") == os.environ["PGHOST"] + "/devices" and
            os.getenv("WEB_IP") == os.getenv("WEB_BIND") == "127.0.0.1"):
        sys.exit("Run in isolation via test_web.sh")


if __name__ == "__main__":
    check_isolation()
    unittest.main()
