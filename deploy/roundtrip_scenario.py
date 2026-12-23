"""Run via test_web.sh roundtrip. A live SDK requires the explicit --lightroom option."""
import asyncio
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
from types import SimpleNamespace
import uuid

from PIL import Image, ImageDraw

import devices
import smb_scratch
from device_client import DeviceClient
from web_scenario import Browser, check_isolation
from roundtrip_catalog import Catalog, LiveCatalog


class RoundTrip(Browser):
    mounted_smb = None

    async def resume_devices(self, root, port):
        # Hold a real authenticated request in transit while the Mac user
        # changes modes. The ordinary TLS handler processes the original bytes.
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(await asyncio.to_thread(devices.initialize))

        async def serve(reader, writer):
            async def delayed():
                line = await reader.readline()
                pause, waiting = root / "delay", root / "inflight"
                if pause.exists() and json.loads(line[len(devices.PREFIX):])["op"] == "ratings.sync":
                    pause.rename(waiting)
                    while waiting.exists():
                        await asyncio.sleep(.01)
                return line
            await devices.handle(SimpleNamespace(readline=delayed), writer)

        service = await asyncio.start_server(serve, "127.0.0.1", port, ssl=tls, limit=devices.LIMIT)
        self.addAsyncCleanup(service.wait_closed)
        self.addCleanup(service.close)

    async def asyncSetUp(self):
        tmp = subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()
        check_isolation(tmp + "luma57-test.")
        self.mount = None
        if self.mounted_smb:
            self.mount = self.enterContext(smb_scratch.reserve(*self.mounted_smb, smb_scratch.ROUNDTRIP))
            self.addCleanup(os.environ.__setitem__, "WEB_ORIGINALS", os.environ["WEB_ORIGINALS"])
            os.environ["WEB_ORIGINALS"] = str(self.mount.path)
        await super().asyncSetUp()

    async def test_roundtrip(self):
        root = Path(os.environ["PGHOST"])
        card = root / "Card/DCIM"
        card.mkdir(parents=True)
        # Easily distinguished at filmstrip size, with detail beyond preview resolution.
        for letter, color in (("A", "#174952"), ("B", "#853C2C")):
            image = Image.new("RGB", (2880, 1920), color)
            draw = ImageDraw.Draw(image)
            for radius in range(260, 980, 72):
                draw.circle((1440, 960), radius, outline="#F6CE88", width=4)
            draw.text((1440, 960), letter, fill="white", anchor="mm", font_size=390)
            image.save(card / f"{letter}.JPG")
        (card / "A.xmp").write_bytes(b"<xmp/>")
        originals = {f.name: f.read_bytes() for f in card.iterdir()}

        live = os.environ.get("WEB_TEST_LIGHTROOM") == "1"
        catalog = (LiveCatalog if live else Catalog)(root)
        self.addCleanup(catalog.close)
        if live:
            print(f"在隔离的 Lightroom Classic 新建空目录 {catalog.path}，再加载 {catalog.plugin}。等待 10 分钟。", flush=True)
        ready = await asyncio.to_thread(catalog.command, "ready", 600) if live else catalog.command("ready")
        self.assertEqual(ready, "ready")

        mount = self.mount
        backup = None

        async def mac(phase, *args, code=None):
            nonlocal backup
            command = [os.environ["WEB_TEST_MAC"], phase, root, *args]
            if mount:
                mount.check()
                command.extend(["--mounted-smb", str(mount.fd), mount.nonce])
            await asyncio.to_thread(subprocess.run, command, pass_fds=(mount.fd,) if mount else (),
                                    env=dict(os.environ, WEB_TEST_CATALOG=str(catalog.path)),
                                    text=True, check=True, input=code, timeout=45)
            for folder, day in [(card, ""), (root / "Mac", "2026/2026-01-05"), (root / "originals", "2026/2026-01-05")]:
                files = sorted(f for f in folder.rglob("*") if f.is_file() and not f.name.startswith("."))
                if (phase == "import" or mount) and folder == root / "originals":
                    self.assertFalse(files)
                    continue
                self.assertEqual(files, sorted(folder / day / name for name in originals))
                for f in files:
                    self.assertEqual(f.read_bytes(), originals[f.name])
            if mount:
                mount.check()
                if phase == "import":
                    self.assertEqual(os.listdir(mount.fd), [])
                elif phase == "offline":
                    backup = smb_scratch.roundtrip_proof(mount, originals)
                    print("SMB · Swift 已备份 2 组，卡、Mac、SMB 与两份回读记录一致", flush=True)
                else:
                    self.assertEqual(smb_scratch.roundtrip_proof(mount, originals), backup)

        await mac("import")
        await mac("offline")
        identity, receipt = catalog.confirm_import()

        await self.reset()
        session = (await self.login()).cookies["__Host-luma"].value

        async def ratings():
            page = await (await self.client.get("/api/photos")).json()
            self.assertEqual(page["count"], 2)
            return {row["name"]: row["rating"]["stars"] for row in page["items"]}

        ca = Path(os.environ["XDG_DATA_HOME"]) / "caddy/pki/authorities/local/root.crt"

        browser = os.getenv("WEB_TEST_BROWSER")
        script = "test_roundtrip_web.cjs" if browser else "roundtrip.cjs"
        tablet = await asyncio.create_subprocess_exec("node", script, self.origin,
            env=dict(os.environ, NODE_EXTRA_CA_CERTS=str(ca)),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)

        async def close_tablet():
            if tablet.returncode is None:
                # Playwright handles SIGTERM, but Node may still be awaiting a
                # phase on stdin after the browser exits.
                tablet.stdin.close()
                tablet.terminate()
                try:
                    await asyncio.wait_for(tablet.wait(), 5)
                except TimeoutError:
                    tablet.kill()
                    await asyncio.wait_for(tablet.wait(), 5)
        self.addAsyncCleanup(close_tablet)
        if not browser:
            tablet.stdin.write((session + "\n").encode())

        async def observed(expected):
            result = await asyncio.wait_for(tablet.stdout.readline(), 35 if browser else 15)
            self.assertEqual(result.decode().strip(), expected)

        # The Mac has exited. Both verified groups must appear on the same
        # open tablet without a manual scan, AI setup, reload or Mac sync.
        await observed("empty")
        port, stop_devices = await self.start_devices(scan_interval=1, mount=mount)
        await observed("ingested")
        self.assertEqual(await ratings(), {"A.JPG": 0, "B.JPG": 0})
        print("PASS · Mac 退出后原平板页面自动出现 2 组照片，未启用语义任务")
        code = await self.invite()
        await mac("pair", str(port), code=code)
        self.assertEqual(await ratings(), {"A.JPG": 3, "B.JPG": 0})
        tablet.stdin.write(b"paired\n")
        if not browser:
            tablet.stdin.close()
        elif browser == "pwa":
            await observed("cached")
            await asyncio.wait_for(self.stop_caddy(), 10)
            with self.assertRaises(ConnectionRefusedError):
                await self.leaf()
            tablet.stdin.write(b"offline\n")
            await observed("reopened")
            await self.restart_caddy()
            print("PASS · Caddy 停机，WebKit 从离线缓存打开两组，A 从 3 改为 4 星，关页重开仍待同步")
        await observed("saved")
        self.assertEqual(await ratings(), {"A.JPG": 4, "B.JPG": 0})
        if browser == "pwa":
            tagged = await (await self.client.get("/api/photos", params={"collection": "tag:断网"})).json()
            self.assertEqual([row["name"] for row in tagged["items"]], ["B.JPG"])
            print("PASS · WebKit 重连后 A 的评分和 B 的离线标签均已保存")
        await mac("manual")
        await mac("reconnect")
        self.assertNotIn("等手动同步", str(await (await self.client.get("/api/views")).json()))
        self.assertEqual(catalog.command("read"), f"{identity} 3 5")

        async def with_plugin(phase):
            task = asyncio.create_task(mac(phase))
            while not task.done():
                catalog.poll()
                await asyncio.sleep(.05)
            await task

        await with_plugin("recover")
        self.assertIn("等手动同步", str(await (await self.client.get("/api/views")).json()))
        self.assertEqual(catalog.command("read"), f"{identity} 4 5")
        self.assertEqual(catalog.command("clear"), f"{identity} 0 5")
        await with_plugin("clear")
        self.assertEqual(catalog.command("read"), f"{identity} 0 5")
        self.assertEqual(await ratings(), {"A.JPG": 0, "B.JPG": 0})

        await observed("cleared")
        await stop_devices()
        await asyncio.wait_for(self.stop_web(), 10)
        self.assertEqual((await self.client.get("/api/photos")).status, 502)
        await mac("stopped")
        if browser:
            tablet.stdin.write(b"stopped\n")
            tablet.stdin.close()
            await observed("queued")
        await self.start_web()
        await self.resume_devices(root, port)
        if browser:
            await observed("reconnected")
        page = await (await self.client.get("/api/photos")).json()
        b = next(row for row in page["items"] if row["name"] == "B.JPG")
        if not browser:
            edit = dict(photo=b["photo"], id=str(uuid.uuid4()).upper(), base=b["rating"]["base"], stars=5)
            reply = await self.client.post("/api/ratings", json=edit, headers={"Origin": self.origin})
            self.assertEqual(reply.status, 200)
        self.assertEqual(await ratings(), {"A.JPG": 0, "B.JPG": 5})
        (root / "delay").touch()
        await mac("conflict")
        self.assertEqual(await ratings(), {"A.JPG": 0, "B.JPG": None})
        await observed("conflict")
        self.assertEqual(await asyncio.wait_for(tablet.wait(), 5), 0)
        print("PASS · Web 3 → 4 星，", "断网重开" if browser == "pwa" else "丢失响应后重开",
              "，持续打开收到清分和服务重启后的冲突", sep="")
        a = next(row for row in page["items"] if row["name"] == "A.JPG")
        tag = dict(photo=a["photo"], id=str(uuid.uuid4()), field="tag:Web", base=[], present=True)
        reply = await self.client.post("/api/ratings", json=tag, headers={"Origin": self.origin})
        self.assertEqual(reply.status, 200)
        (root / "delay").touch()
        await mac("off")
        self.assertNotIn("favorite", (await (await self.client.get("/api/photos")).json())["collections"])
        await mac("resume")
        peer = await asyncio.to_thread(DeviceClient.pair, "127.0.0.1", port, await self.invite(), "另一台 Mac")
        before = await asyncio.to_thread(peer.call, "protection.sync")
        self.assertTrue((await asyncio.to_thread(peer.call, "protection.ack", before))["accepted"])
        await asyncio.to_thread(subprocess.run, [sys.executable, "ingest.py", "exclude", "--ai", "2026/2026-01-05"],
                                check=True)
        late = dict(photo=b["photo"], id=str(uuid.uuid4()), field="album:过期", initial=False,
                    source="Mac", base=[], before=dict(choices={}), after=dict(choices={"Mac": 1}))
        denied = await asyncio.to_thread(peer.call, "ratings.sync", dict(protection=before, edits=[late]))
        self.assertEqual(denied, {"changed": True})
        self.assertNotIn("album:过期", (await (await self.client.get("/api/photos")).json())["collections"])
        removal = dict(id=str(uuid.uuid4()), location="2026/2026-01-05/b", frame=b["photo"], action="soft", files=["B.JPG"])
        await asyncio.to_thread(peer.call, "protection.sync", dict(records=[removal]))
        await mac("protect")
        page = await (await self.client.get("/api/photos")).json()
        self.assertEqual([row["name"] for row in page["items"]], ["A.JPG"])
        self.assertCountEqual(page["collections"], ["favorite", "tag:同步", "tag:Web"])
        clients = json.loads(await asyncio.to_thread(subprocess.check_output,
                             [sys.executable, "devices.py", "list"], text=True))
        identifier = next(device["id"] for device in clients if device["name"] == "三端往返")
        await asyncio.to_thread(subprocess.run, [sys.executable, "devices.py", "revoke", identifier], check=True)
        await mac("revoked")
        self.assertNotIn("tag:撤销后", (await (await self.client.get("/api/photos")).json())["collections"])
        self.assertEqual(catalog.command("read"), f"{identity} 0 5")
        self.assertEqual(catalog.command("done"), f"{identity} 0 5")
        self.assertCountEqual(catalog.box.glob("*.job*"), [receipt, catalog.box / "preserve.job.result"])
        print("PASS ·", "Lightroom Classic SDK" if live else "模拟 SDK", "主照片 3 → 4 → 0，虚拟副本 5")
        if mount:
            measured, digest = backup
            for name, checksum in measured.items():
                print(checksum, f"{smb_scratch.YEAR}/{smb_scratch.DAY}/{name}")
            print("cleanup-roundtrip", digest)


if __name__ == "__main__":
    import argparse
    import unittest
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--mounted-smb", nargs=3, required=True, metavar=("SCRATCH", "SHARE", "NONCE"))
    RoundTrip.mounted_smb = parser.parse_args().mounted_smb
    unittest.main(argv=["roundtrip_scenario", "RoundTrip.test_roundtrip"], verbosity=2)
