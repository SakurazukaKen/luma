"""NAS service and authenticated Web, using only test_web.sh inventory fixtures."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import uuid

from PIL import Image

from device_client import DeviceClient
from job_scenario import queue
from web_scenario import Browser, check_isolation


check_isolation()
root = Path(os.environ["WEB_ORIGINALS"])
pressure = root.parent / "io"
if os.environ["LUMA_IO_PRESSURE"] != str(pressure) or os.environ["LUMA_JOB_ORIGINALS"] != str(root):
    raise RuntimeError("Run via test_web.sh inventory")


def backup(name, color, complete=True):
    photo = root / name
    photo.parent.mkdir(exist_ok=True)
    key = hashlib.sha256(photo.stem.lower().encode()).hexdigest()[:32]
    receipt = photo.with_name(".luma-transfer-" + key)
    receipt.write_text('{"complete":false}')
    exif = Image.Exif()
    exif[274] = 1
    Image.new("RGB", (24, 16), color).save(photo, exif=exif)
    if complete:
        digest = base64.b64encode(hashlib.sha256(photo.read_bytes()).digest()).decode()
        receipt.write_text(json.dumps(dict(complete=True, sha256={photo.name: digest})))


class Inventory(Browser):
    async def wait_for(self, **expected):
        deadline = time.monotonic() + 8
        while True:
            report = await self.panel()
            if all(report["ingest"][k] == v for k, v in expected.items()):
                return report
            if time.monotonic() > deadline:
                self.fail(f"Timeout waiting for {expected}: {report}")
            await asyncio.sleep(.1)

    async def test_background_inventory(self):
        await self.panel(status=401)
        await self.reset()
        await self.login()
        backup("ready.jpg", "navy")
        backup("partial.jpg", "green", complete=False)
        (root / "external.jpg").write_bytes(b"unverified")
        _, stop = await self.start_devices()
        report = await self.wait_for(state="disabled")
        self.assertIsNone(report["ingest"]["lastSuccess"])
        await stop()

        pressure.write_text("some avg10=20.00 avg60=0.0\n")
        port, stop = await self.start_devices(scan_interval=1, auto_enqueue="experimental")
        paused = await self.wait_for(state="disk")
        self.assertIsNone(paused["ingest"]["lastSuccess"])
        self.assertIsNotNone(paused["ingest"]["nextCheck"])
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Reading")
        self.assertEqual(mac.call("status")["role"], "mac")
        pressure.write_text("some avg10=0.00 avg60=0.0\n")
        report = await self.wait_for(state="waiting", ready=1, settling=1, transferring=1, enqueue="uninitialized")
        self.assertEqual(report["state"], "disabled")  # No AI schema.
        last = report["ingest"]["lastSuccess"]
        self.assertIsNotNone(last)
        self.assertEqual(mac.call("library.sync")["count"], 1)
        offline = root.rename(root.with_name("disconnected"))
        root.mkdir()
        failed = await self.wait_for(state="offline")
        self.assertEqual(failed["ingest"]["lastSuccess"], last)
        self.assertGreater(failed["ingest"]["nextCheck"], last)
        self.assertFalse(mac.call("library.sync")["online"])
        root.rmdir()
        offline.rename(root)
        backup("partial.jpg", "green")
        online = await self.wait_for(state="waiting", ready=2, transferring=0)
        self.assertGreater(online["ingest"]["lastSuccess"], last)
        page = await (await self.client.get("/api/photos")).json()
        self.assertCountEqual([photo["name"] for photo in page["items"]], ["ready.jpg", "partial.jpg"])
        await stop()
        (root / "external.jpg").unlink()
        await self.check_enrollment(page)

    async def check_enrollment(self, page):
        subprocess.run(["psql", "-X", "-v", "ON_ERROR_STOP=1", "-U", "postgres", "-d", "luma", "-c",
                        "CREATE SCHEMA luma_ai AUTHORIZATION luma"], check=True)
        profile = (await asyncio.to_thread(queue, "enqueue", "--experimental"))["profile"]
        for action, photo in zip(("hold", "clear"), page["items"]):
            await self.panel(action, profile=profile, revisions=[photo["revision"]])
        backup("new.jpg", "orange")
        _, stop = await self.start_devices(scan_interval=1)
        report = await self.wait_for(state="waiting", ready=3, enqueue="off")
        self.assertEqual((report["waiting"], report["held"]), (0, 2))
        await stop()

        async def configure(mode, start=0, end=0, sample=None):
            return await self.panel("configure", mode=mode, start=start, end=end,
                                    profile=profile, sample=sample)

        await configure("paused")
        await asyncio.to_thread(subprocess.run, [sys.executable, "ingest.py", "exclude", "--ai", "private"], check=True)
        backup("private/hidden.jpg", "red")
        port, stop = await self.start_devices(scan_interval=1, auto_enqueue="experimental")
        report = await self.wait_for(state="waiting", ready=4, enqueue="manual")
        self.assertEqual(report["waiting"], 0)
        hour = time.gmtime().tm_hour
        await configure("balanced", (hour + 2) % 24, (hour + 4) % 24)
        self.assertEqual((await self.wait_for(enqueue="hours"))["waiting"], 0)
        await configure("full", sample=1)
        report = await self.wait_for(enqueue="ok")
        self.assertEqual((report["waiting"], report["held"]), (1, 2))
        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Worker")
        lease = worker.call("jobs.claim", dict(profile=profile))
        self.assertEqual(lease["state"], "leased")
        self.assertEqual(worker.call("jobs.input", dict(lease, offset=0))["digest"],
                         base64.b64encode(hashlib.sha256((root / "new.jpg").read_bytes()).digest()).decode())
        backup("later.jpg", "cyan")
        report = await self.wait_for(ready=5, enqueue="sample")
        self.assertEqual((report["active"], report["waiting"], report["held"]), (1, 0, 2))
        await configure("balanced")
        report = await self.wait_for(enqueue="ok")
        self.assertEqual((report["active"], report["waiting"], report["held"]), (1, 1, 2))
        # Moving the last visible copies away and back must not silently
        # resume either an explicit hold or a scoped clear.
        for photo in page["items"]:
            (root / photo["name"]).rename(root.parent / photo["name"])
        await self.wait_for(state="waiting", ready=3)
        for photo in page["items"]:
            (root.parent / photo["name"]).rename(root / photo["name"])
        report = await self.wait_for(state="waiting", ready=5)
        self.assertEqual((report["active"], report["waiting"], report["held"]), (1, 1, 2))
        mac = DeviceClient.pair(self.ip, port, await self.invite(), "Owner")
        # The Mac can publish a removal before the file disappears via SMB.
        # Repeated checks must neither requeue it nor invalidate an unchanged page.
        async def photos():
            return await (await self.client.get("/api/photos")).json()

        later = next(item for item in (await photos())["items"] if item["name"] == "later.jpg")
        removal = dict(id=str(uuid.uuid4()), location="later", frame=later["photo"],
                       files=["later.jpg"], action="soft")
        mac.call("protection.sync", dict(records=[removal]))
        removed = await self.wait_for(state="waiting", ready=4)
        version = (await photos())["version"]
        async with asyncio.timeout(6):
            while (await self.panel())["ingest"]["lastSuccess"] == removed["ingest"]["lastSuccess"]:
                await asyncio.sleep(.1)
        self.assertEqual((await photos())["version"], version)
        self.assertEqual((await self.panel())["total"], 3)
        mac.call("protection.sync", dict(records=[dict(removal, action="restore")]))
        self.assertEqual((await self.wait_for(state="waiting", ready=5))["total"], 4)

        mac.call("protection.clear", dict(id=str(uuid.uuid4())))
        backup("after.jpg", "olive")
        report = await self.wait_for(ready=6, enqueue="uninitialized")
        self.assertEqual(report["total"], 0)
        self.assertEqual(worker.call("jobs.input", dict(lease, offset=0))["state"], "stale")
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile))["state"], "waiting")
        await stop()

        # A fresh administrator opt-in permits new batches. The same frame
        # in two folders still costs one task. No model or client is running.
        self.assertEqual((await asyncio.to_thread(queue, "enqueue", "--experimental"))["waiting"], 5)
        def import_batch():
            for index in range(1200):
                backup(f"batch/{index}.png", (index // 256, index % 256, 144))
            backup("copy.png", (0, 0, 144))
        await asyncio.to_thread(import_batch)
        await self.start_devices(scan_interval=1, auto_enqueue="experimental")
        report = await self.wait_for(state="waiting", ready=1207, enqueue="ok")
        self.assertEqual(report["waiting"], 1205)
        self.assertEqual((await self.panel(folder="private"))["total"], 0)
