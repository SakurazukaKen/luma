"""Run only via test_web.sh. Web always uses loopback. Windows LAN access requires explicit opt-in."""
import asyncio
import base64
import configparser
import hashlib
import io
import json
import os
from pathlib import Path
import secrets
import ssl
import struct
import subprocess
import threading
from types import SimpleNamespace
import uuid

import aiohttp
from PIL import Image

from device_client import DeviceClient
from job_scenario import queue
import ingest
import smb_scratch
import outage_peer
from device_scenario import admin
from web_scenario import Browser, check_isolation
import windows_worker


class Outage(Browser):
    updates = "/ws?gallery=1"
    mounted_smb = None
    windows = None

    async def asyncSetUp(self):
        tmp = subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()
        check_isolation(tmp + "luma48-test.")
        self.mount = None
        if self.mounted_smb:
            self.mount = self.enterContext(smb_scratch.reserve(*self.mounted_smb, smb_scratch.OUTAGE))
            for key in ("WEB_ORIGINALS", "LUMA_JOB_ORIGINALS"):
                self.addCleanup(os.environ.__setitem__, key, os.environ[key])
                os.environ[key] = str(self.mount.path)
        await super().asyncSetUp()

    async def browser(self, expected):
        ca = Path(os.environ["XDG_DATA_HOME"]) / "caddy/pki/authorities/local/root.crt"
        shown = await asyncio.to_thread(subprocess.check_output,
            [Path(os.environ["PGHOST"]) / "browser"], input=ssl.PEM_cert_to_DER_cert(ca.read_text()), timeout=20)
        self.assertCountEqual(shown.decode().splitlines(), expected)

    async def online(self, names, *, recovered=False):
        # macOS trust is independent of Python's CA bundle. Provide the same
        # root to a single verification as a positive control, never install it.
        ca = Path(os.environ["XDG_DATA_HOME"]) / "caddy/pki/authorities/local"
        verify = ["security", "verify-cert", "-q", "-L", "-l", "-c", ca / "intermediate.crt"]
        self.assertNotEqual(subprocess.run(verify, capture_output=True).returncode, 0)
        subprocess.run([*verify, "-r", ca / "root.crt"], check=True)
        async with aiohttp.ClientSession(self.origin) as untrusted:
            with self.assertRaises(aiohttp.ClientConnectorCertificateError):
                await untrusted.get("/")
        gallery = await (await self.client.get("/api/photos")).json()
        if self.mount and not recovered:
            # A fresh SMB write can still be settling after two scans. Wait
            # only for the seed image, never rescan to hide a failed transfer.
            for _ in range(20):
                if gallery["items"]:
                    break
                self.assertTrue(gallery["online"])
                print("SMB · red.jpg 尚未出现在在线图库，等待扫描稳定", flush=True)
                await asyncio.sleep(.2)
                await self.scan(self.mount.path)
                gallery = await (await self.client.get("/api/photos")).json()
        items = gallery["items"]
        self.assertCountEqual([item["name"] for item in items], names)
        if self.mount:
            print("SMB · API 已显示", ", ".join(names), flush=True)
        await self.browser(names)
        photo = next(item for item in items if item["name"] == "red.jpg")
        previews = [f"/api/photos/{photo['revision']}/{kind}" for kind in ("thumb", "preview", "full")]
        for path in previews:
            response = await self.client.get(path)
            self.assertEqual(response.status, 200)
            self.assertGreater(Image.open(io.BytesIO(await response.read())).getpixel((0, 0))[0], 240)
        async with self.client.ws_connect(self.updates, origin=self.origin) as ws:
            self.assertEqual(await ws.receive_json(timeout=6), {"username": "admin", "version": gallery["version"]})
            if recovered:
                edit = dict(id=str(uuid.uuid4()), photo=photo["photo"], base=[], stars=4)
                saved = await self.client.post("/api/ratings", headers={"Origin": self.origin}, json=edit)
                self.assertEqual(saved.status, 200)
                update = await ws.receive_json(timeout=6)
                current = await (await self.client.get("/api/photos")).json()
                self.assertEqual(update, {"version": current["version"]})
                self.assertNotEqual(current["version"]["journal"], gallery["version"]["journal"])
                red = next(item for item in current["items"] if item["name"] == "red.jpg")
                self.assertEqual(red["rating"]["stars"], 4)
        if recovered:
            # Reference search uses the submitted vectors directly, with no text encoder.
            for ref in items:
                result = await self.client.post("/api/search", headers={"Origin": self.origin},
                                                json={"reference": ref["revision"]})
                self.assertEqual(result.status, 200)
                page = await result.json()
                self.assertEqual(page["coverage"], 2)
                self.assertEqual(page["items"][0]["name"], ref["name"])
        return previews

    async def offline(self, previews):
        await self.browser(["refused"])
        for path in ("/api/photos", *previews, self.updates):
            with self.assertRaises(aiohttp.ClientConnectorError) as error:
                if path == self.updates:
                    await self.client.ws_connect(path, origin=self.origin)
                else:
                    await self.client.get(path)
            self.assertIsInstance(error.exception.os_error, ConnectionRefusedError)

    def share(self, originals):
        # No system mount, credentials or named pipes. Expose only synthetic originals.
        from impacket.ntlm import compute_nthash
        from impacket.smb3structs import SMB2_DIALECT_002
        from impacket.smbconnection import SMBConnection
        from impacket.smbserver import SMBSERVER
        config = configparser.ConfigParser(interpolation=None)
        config["global"] = dict(server_name="test", server_os="test", server_domain="test",
            log_file="None", credentials_file="", challenge=secrets.token_hex(8),
            SMB2Support="yes", anonymous_logon="no")
        config["NAS"] = {"path": str(originals), "read only": "no", "share type": "0", "comment": ""}
        server = self.enterContext(SMBSERVER((self.ip, 0), config_parser=config))
        server.daemon_threads = True
        server.processConfigFile()
        password = secrets.token_hex(20)
        server.addCredential("test", 1, "", compute_nthash(password))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        client = SMBConnection(self.ip, self.ip, sess_port=server.server_address[1],
                               preferredDialect=SMB2_DIALECT_002, timeout=5)
        self.addCleanup(client.close)
        client.login("test", password)
        return client

    async def scan(self, originals):
        for _ in range(2):
            if self.mount:
                self.mount.check()
            self.assertTrue(await asyncio.to_thread(ingest.scan, originals, settle=0))

    async def test_caddy_only(self):
        await self.drill(Path(os.environ["LUMA_TEST_RUNTIME"]))

    async def test_caddy_core(self):
        await self.drill(None)

    async def red_job(self, root, port, worker):
        plan = await asyncio.to_thread(queue, "enqueue", "--experimental")
        self.assertEqual(plan["waiting"], 1)
        interrupted = worker.call("jobs.claim", {"profile": plan["profile"]})
        self.assertEqual(interrupted["state"], "leased")
        release = dict(interrupted, reason="interrupted")
        self.assertEqual(worker.call("jobs.fail", release)["state"], "retry")
        self.assertEqual(worker.call("jobs.fail", release)["state"], "stale")

        # Only red has been scanned. The native node takes over the released job.
        outcome = await asyncio.to_thread(subprocess.check_output,
            [root / "offline", root, str(port), "--worker"], input=await self.invite("worker"),
            text=True, timeout=30)
        self.assertEqual(outcome.strip(), "accepted")
        self.assertEqual(worker.call("jobs.input", dict(interrupted, offset=0))["state"], "stale")
        return interrupted

    async def blue_job(self, worker, interrupted):
        plan = await asyncio.to_thread(queue, "enqueue", "--experimental")
        self.assertEqual((plan["completed"], plan["waiting"]), (1, 1))
        blue = struct.pack("<2f", 0, 1) + bytes(4088)
        late = dict(profile=interrupted["profile"], lease=interrupted["lease"], vector=base64.b64encode(blue).decode())
        self.assertEqual(worker.call("jobs.submit", late)["state"], "stale")

        def encode(data):
            self.assertGreater(windows_worker.decode(data).getpixel((0, 0))[2], 240)
            return blue

        args = SimpleNamespace(check=False, serve=False, device="cpu", poll=1)
        if self.windows:
            await asyncio.to_thread(admin, "revoke", worker.call("status")["id"])
            await outage_peer.run(self.windows, self.invite)
        else:
            await asyncio.to_thread(windows_worker.run, worker, args, lambda: encode)
        replay = await asyncio.to_thread(queue, "enqueue", "--experimental")
        self.assertEqual((replay["completed"], replay["waiting"], replay["active"]), (2, 0, 0))

    def relay(self, smb, folder):
        # Only the loopback test needs a relay. Swift verifies the bytes
        # returned by the SMB2 server before publishing its receipt.
        from impacket.smb3structs import FILE_CREATE
        smb.createDirectory("NAS", "2026")
        smb.createDirectory("NAS", "2026/2026-01-05")
        for name in [smb_scratch.RECEIPT, "blue.jpg", "blue.xmp"]:
            with (folder / name).open("rb") as data:
                smb.putFile("NAS", "2026/2026-01-05/" + name, data.read, mode=FILE_CREATE)
        for name in ["blue.jpg", "blue.xmp"]:
            with (folder / name).open("wb") as data:
                smb.getFile("NAS", "2026/2026-01-05/" + name, data.write)

    async def drill(self, runtime):
        root = Path(os.environ["PGHOST"])
        originals = Path(os.environ["WEB_ORIGINALS"])
        red = io.BytesIO()
        Image.new("RGB", (48, 32), "red").save(red, format="JPEG")
        if self.mount:
            self.mount.check()
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
        target = "red.jpg" if self.mount else originals / "red.jpg"
        parent = self.mount.fd if self.mount else None
        with os.fdopen(os.open(target, flags, 0o600, dir_fd=parent), "wb") as image:
            image.write(red.getvalue())
        smb = None if self.mount else self.share(originals)
        await self.scan(originals)
        port, _ = await self.start_devices()
        await self.reset()
        login = await self.login()
        self.assertEqual(login.status, 303)
        previews = await self.online(["red.jpg"])
        extra = [runtime] if runtime else []
        if self.mount:
            self.mount.check()
            extra = ["--mounted-smb", str(self.mount.fd), self.mount.nonce]
        mac = await asyncio.create_subprocess_exec(root / "offline", root, str(port), *extra,
            pass_fds=(self.mount.fd,) if self.mount else (),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)

        async def stop():
            if mac.returncode is None:
                mac.kill()
                await mac.wait()
        self.addAsyncCleanup(stop)

        async def expect(phase, instruction="continue"):
            mac.stdin.write((instruction.strip() + "\n").encode())
            self.assertEqual(await asyncio.wait_for(mac.stdout.readline(), 30), phase + b"\n")

        await expect(b"synced", await self.invite())
        await self.stop_caddy()
        await self.offline(previews)
        if self.mount:
            print("SMB · 临时 Caddy 已停，新 WebKit 会话、API、预览与 WebSocket 均被拒绝", flush=True)
        name = "Interrupted" if self.windows else "Windows CPU"
        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), name)
        pinned = aiohttp.TCPConnector(ssl=aiohttp.Fingerprint(bytes.fromhex(worker.pin)))
        async with aiohttp.ClientSession(f"https://{self.ip}:{port}", connector=pinned,
                cookies={"__Host-luma": login.cookies["__Host-luma"].value}) as device:
            for path in ("/", "/api/photos", *previews, self.updates):
                with self.assertRaises(aiohttp.ServerDisconnectedError):
                    if path == self.updates:
                        await device.ws_connect(path, origin=self.origin)
                    else:
                        await device.get(path)

        if runtime is None:
            interrupted = await self.red_job(root, port, worker)
        source = root / "Mac"
        source.mkdir()
        if self.mount:
            self.mount.check()
        else:
            (root / "transfer").mkdir()
        Image.new("RGB", (48, 32), "blue").save(source / "blue.jpg")
        (source / "blue.xmp").write_bytes(b"<xmp/>")
        expected = {p.name: p.read_bytes() for p in source.iterdir()}
        await expect(b"written")
        if smb:
            self.relay(smb, root / "transfer/2026/2026-01-05")
        folder = originals / "2026/2026-01-05"
        marker = folder / smb_scratch.RECEIPT
        pending = json.loads(marker.read_bytes())
        self.assertIs(pending["complete"], False)
        self.assertCountEqual(pending["files"], expected.keys())
        if runtime is None:
            await self.scan(originals)
            plan = await asyncio.to_thread(queue, "enqueue", "--experimental")
            self.assertEqual((plan["completed"], plan["waiting"]), (1, 0))
        await expect(b"verified")
        if smb:
            with (root / "transfer/2026/2026-01-05" / marker.name).open("rb") as data:
                smb.putFile("NAS", "2026/2026-01-05/" + marker.name, data.read)
        receipt = json.loads(marker.read_bytes())
        self.assertIs(receipt["complete"], True)
        self.assertCountEqual(receipt["files"], expected.keys())
        self.assertEqual(receipt["sha256"], {name: base64.b64encode(hashlib.sha256(data).digest()).decode()
                                             for name, data in expected.items()})
        for name, data in expected.items():
            self.assertEqual((folder / name).read_bytes(), data)
            self.assertEqual((source / name).read_bytes(), data)
        await self.scan(originals)
        if self.mount:
            print("SMB · Swift 已直接写入并回读 JPG 和 XMP，待核验时未入队，源文件和传输记录摘要一致", flush=True)

        if runtime is None:
            await self.blue_job(worker, interrupted)
        else:
            self.assertEqual(queue("enqueue", "--experimental")["waiting"], 2)
            mac_job = await asyncio.to_thread(subprocess.check_output,
                [root / "node", "once", "--experimental", runtime, self.ip, str(port), "Mac"],
                input=await self.invite("worker"), text=True, timeout=120)
            self.assertEqual(mac_job.strip(), "accepted")
            self.assertEqual(queue("status")["completed"], 1)
            credentials = root / "worker"
            worker.save(credentials)
            windows_job = await asyncio.to_thread(subprocess.check_output,
                [runtime / ".venv/bin/python", "-I", "-B", "windows_worker.py", "--experimental",
                 "--device", "cpu", "--config", credentials, "--model", runtime / "model"],
                text=True, timeout=120)
            self.assertIn("accepted", windows_job.splitlines())
            self.assertEqual(queue("status")["completed"], 2)
        mac.stdin.write(b"continue\n")
        self.assertEqual(await asyncio.wait_for(mac.wait(), 120), 0)
        await self.offline(previews)
        await self.restart_caddy()
        await self.online(["red.jpg", "blue.jpg"], recovered=True)
        report = await self.client.post("/api/analysis", headers={"Origin": self.origin},
                                        json={"action": "status"})
        self.assertEqual(report.status, 200)
        status = await report.json()
        self.assertEqual(status["state"], "ok")
        self.assertEqual(status["completed"], 2)
        self.assertCountEqual([(node["name"], node["completed"]) for node in status["nodes"]],
                              [("Mac", 1), ("Windows CPU", 1)])
        self.assertEqual((originals / "red.jpg").read_bytes(), red.getvalue())
        if self.mount:
            self.mount.check()
            for path in [originals / "red.jpg", folder / "blue.jpg", folder / "blue.xmp", marker]:
                print(hashlib.sha256(path.read_bytes()).hexdigest(), path.relative_to(originals))
            print("cleanup-outage", smb_scratch.outage_proof(self.mount))


if __name__ == "__main__":
    import unittest
    Outage.mounted_smb, Outage.windows = outage_peer.options()
    unittest.main(argv=["outage_scenario", "Outage.test_caddy_core"], verbosity=2)
