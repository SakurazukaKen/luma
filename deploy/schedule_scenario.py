"""Disposable loopback Web admin and direct paired workers, via test_web.sh schedule."""
import asyncio
import base64
from datetime import datetime, timezone
import os
from pathlib import Path
import struct
import subprocess
import sys
import time
import uuid

from PIL import Image

from archives import Archives

from web_scenario import Browser
from device_client import DeviceClient
import ingest
from job_scenario import queue


host = os.environ.get("PGHOST", "")
if (not host.startswith("/tmp/luma48-test.") or os.environ.get("LUMA_IO_PRESSURE") != host + "/io"
        or os.environ.get("WEB_ORIGINALS") != host + "/originals"
        or os.environ.get("LUMA_JOB_ORIGINALS") != host + "/originals"):
    raise RuntimeError("Run via test_web.sh schedule")


class Schedule(Browser):
    async def check_service(self, port, stop):
        probe = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Probe")
        config = Path(host) / "probe"
        probe.save(config)
        identity = probe.call("status")["id"]
        command = [sys.executable, "-I", "windows_worker.py", "--config", config, "--check"]
        self.assertEqual(subprocess.check_output(command, text=True, timeout=10).strip(), "ready")
        process = await asyncio.create_subprocess_exec(
            *command, "--serve", "--poll", "1", stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        async def expect(state):
            async with asyncio.timeout(10):
                while True:
                    line = await process.stdout.readline()
                    if not line:
                        self.fail((await process.stderr.read()).decode())
                    if line.decode().strip() == state:
                        return
        try:
            await expect("ready")
            await stop()
            await expect("offline")
            await self.start_devices(port)
            await expect("ready")
            report = await self.panel()
            self.assertEqual(report["active"], 0)
            node = next(n for n in report["nodes"] if n["id"] == identity)
            self.assertFalse(node["online"])
            self.assertIsNone(node["backend"])
            subprocess.run([sys.executable, "devices.py", "revoke", identity], check=True)
            _, error = await asyncio.wait_for(process.communicate(), timeout=10)
            self.assertNotEqual(process.returncode, 0)
            self.assertIn(b"unauthorized", error)
        finally:
            if process.returncode is None:
                process.terminate()
                await process.wait()

    async def test_admin(self):
        port, stop = await self.start_devices()
        await self.panel(status=401)
        await self.reset()
        await self.login()
        self.assertEqual((await self.panel())["state"], "disabled")
        root = Path(os.environ["WEB_ORIGINALS"])
        for name in ("day", "night"):
            (root / name).mkdir()
            (root / name / "a.jpg").write_bytes(name.encode())
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        mac = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Mac")
        profile = queue("enqueue", "--experimental")["profile"]
        report = await self.panel()
        await self.check_service(port, stop)
        self.assertEqual(report["profile"], profile)
        self.assertEqual(report["waiting"], 2)
        self.assertEqual(report["nodes"][0]["name"], "Mac")
        self.assertEqual((await self.panel(folder="DAY"))["total"], 1)
        def claim(worker=mac, **extra):
            return worker.call("jobs.claim", dict(profile=profile, backend="mac", **extra))
        def configure(mode, start=0, end=0, node=None, status=200):
            return self.panel("configure", mode=mode, start=start, end=end, node=node,
                              profile=profile, status=status)
        await configure("paused")
        self.assertEqual(claim()["state"], "paused")
        node = (await self.panel())["nodes"][0]
        self.assertEqual(node["backend"], "mac")
        peer = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Windows")
        other = next(n for n in (await self.panel())["nodes"] if n["name"] == "Windows")
        await configure("full", node=other["id"], status=400)
        hour = time.gmtime().tm_hour
        await configure("eco", (hour + 2) % 24, (hour + 4) % 24)
        self.assertEqual(claim()["state"], "paused")
        await configure("balanced", node=node["id"])
        self.assertEqual(claim(peer)["state"], "waiting")
        # A status probe does not refresh the worker heartbeat. A sleeping
        # preferred node must not strand its formats on the queue.
        await asyncio.sleep(2.1)
        mac.call("status")
        old = next(n for n in (await self.panel())["nodes"] if n["name"] == "Mac")
        self.assertFalse(old["online"])
        await configure("full", node=node["id"], status=400)
        sampled = await self.panel("configure", mode="balanced", start=0, end=0, profile=profile, sample=20)
        self.assertEqual(sampled["schedule"]["node"], node["id"])
        self.assertEqual(sampled["schedule"]["sample"], 20)
        paused = await self.panel("configure", mode="paused", start=0, end=0, profile=profile)
        self.assertEqual(paused["schedule"]["node"], node["id"])
        self.assertEqual(claim(peer)["state"], "paused")
        await self.panel("configure", mode="balanced", start=0, end=0, profile=profile)
        takeover = claim(peer)
        self.assertEqual(takeover["state"], "leased")
        self.assertEqual(mac.call("jobs.fail", dict(takeover, reason="interrupted"))["state"], "stale")
        self.assertEqual(peer.call("jobs.fail", dict(takeover, reason="interrupted"))["state"], "retry")
        self.assertEqual(peer.call("jobs.fail", dict(takeover, reason="interrupted"))["state"], "stale")
        self.assertEqual(peer.call("jobs.input", dict(takeover, offset=0))["state"], "stale")
        self.assertEqual((await self.panel())["active"], 0)
        self.assertEqual(mac.call("jobs.claim", {"profile": "old"})["state"], "incompatible")
        # An unrecognized profile must not overwrite the last Gemma report.
        # An invalid capability for the current profile invalidates that report.
        self.assertEqual(claim(extensions=[])["state"], "incompatible")
        changed = next(n for n in (await self.panel())["nodes"] if n["name"] == "Mac")
        self.assertTrue(changed["online"])
        self.assertFalse(changed["compatible"])
        await configure("full", node=node["id"], status=400)
        await self.panel("rebuild", profile=profile, folder=".")
        job = claim()
        self.assertEqual(job["state"], "leased")
        self.assertGreater(job["delay"], 0)
        await configure("full")
        for pressure in ("game", "battery"):
            self.assertEqual(claim(pressure=pressure)["state"], "paused")
        Path(os.environ["LUMA_IO_PRESSURE"]).write_text("some avg10=28.00 avg60=0.0\n")
        self.assertEqual(claim()["state"], "paused")
        self.assertTrue((await self.panel())["schedule"]["paused"])
        # A foreground node yields to a live, idle peer. Reconfirm the
        # peer just before testing, then let its two-second heartbeat expire.
        self.assertEqual(claim(peer)["state"], "paused")
        Path(os.environ["LUMA_IO_PRESSURE"]).write_text("some avg10=1.20 avg60=0.0\n")
        self.assertEqual(claim(pressure="foreground")["state"], "waiting")
        await asyncio.sleep(2.1)
        second = claim(pressure="foreground")
        self.assertEqual(second["state"], "leased")
        self.assertGreater(second["delay"], job["delay"])
        vector = base64.b64encode(struct.pack("<f", 1.0) + bytes(3068)).decode()
        def change(action, **fields):
            return self.panel(action, profile=profile, **fields)
        def submit(lease):
            return mac.call("jobs.submit", dict(profile=lease["profile"], lease=lease["lease"], vector=vector))["state"]
        def failed(lease):
            return mac.call("jobs.fail", dict(lease, reason="decode"))["state"]

        day = (await self.client.get("/api/photos?offset=0&limit=10"))
        item = next(i for i in (await day.json())["items"] if i["files"][0]["path"].startswith("day/"))
        if item["photo"] != job["frame"]:
            job, second = second, job
        self.assertEqual(submit(second), "accepted")
        self.assertEqual(failed(job), "retry")
        self.assertEqual(failed(claim()), "retry")
        self.assertEqual(failed(claim()), "failed")
        report = await self.panel()
        self.assertEqual(report["completed"], 1)
        self.assertEqual(report["failures"], {"decode": 1})
        self.assertEqual(report["failed"][0]["revision"], item["revision"])
        self.assertEqual(report["samples"], 1)
        self.assertGreater(report["secondsPerFrame"], 0)
        self.assertEqual(report["vectorBytes"], 3072)
        node = next(n for n in report["nodes"] if n["name"] == "Mac")
        self.assertEqual(node["completed"], 1)
        self.assertEqual(node["samples"], 1)
        self.assertEqual((await change("retry", folder="night"))["waiting"], 0)
        self.assertEqual((await change("retry", revisions=[item["revision"]]))["waiting"], 1)
        await change("hold", folder="day")
        self.assertEqual(claim()["state"], "waiting")
        await change("resume", folder="day")
        late = claim()
        await change("clear", folder="day")
        self.assertEqual(submit(late), "stale")
        self.assertEqual(claim()["state"], "waiting")
        self.assertEqual((await self.panel())["completed"], 1)
        await change("rebuild", folder=".")
        await change("focus", revisions=[item["revision"]])
        current = claim()
        self.assertEqual(current["frame"], item["photo"])
        self.assertEqual(submit(current), "accepted")
        self.assertEqual(submit(claim()), "accepted")
        self.assertEqual((await self.panel())["completed"], 2)
        rated = await self.client.post("/api/ratings", headers={"Origin": self.origin},
            json=dict(photo=item["photo"], base=[], id=str(uuid.uuid4()), stars=4))
        self.assertEqual(rated.status, 200)
        await change("clear", folder=".")
        photos = await (await self.client.get("/api/photos?offset=0&limit=10")).json()
        self.assertEqual(next(i["rating"]["stars"] for i in photos["items"] if i["photo"] == item["photo"]), 4)
        await change("unfocus", folder=".")
        await change("rebuild", folder=".")
        (root / "new.jpg").write_bytes(b"just arrived")
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        queue("enqueue", "--experimental")
        await self.panel("configure", mode="eco", start=0, end=0, profile=profile, sample=2)
        for _ in range(2):
            lease = claim()
            self.assertGreater(lease["delay"], 1)
            self.assertEqual(submit(lease), "accepted")
        self.assertEqual(claim()["state"], "paused")
        self.assertEqual((await self.panel(folder="night"))["waiting"], 1)
        self.assertEqual((await self.panel())["samples"], 2)
        await configure("full")
        remaining = claim()
        self.assertEqual(remaining["delay"], 0)
        self.assertEqual(submit(remaining), "accepted")
        self.assertEqual((await self.panel())["completed"], 3)
        Image.new("RGB", (54, 54), color="navy").save(root / "image.jpg")
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        image = next(i for i in (await (await self.client.get("/api/photos")).json())["items"]
                     if i["name"] == "image.jpg")
        for kind in ("thumb", "preview"):
            response = await self.client.get(f"/api/photos/{image['revision']}/{kind}")
            self.assertEqual(response.status, 200)
        hdd = root.parent / "backup"
        hdd.mkdir()
        report = Archives(root.parent, hdd, lambda: None).run("scheduled", datetime.now(timezone.utc))
        self.assertIsNone(report["alert"])
        space = await self.panel("storage")
        self.assertEqual(space["backupBytes"], sum(f.stat().st_size for f in hdd.rglob("*") if f.is_file()))
        self.assertGreater(space["thumb"], 0)
        self.assertGreater(space["preview"], 0)
        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", "DAY"], check=True)
        self.assertEqual((await self.panel(revisions=[item["revision"]]))["samples"], 0)
        self.assertEqual((await change("rebuild", revisions=[item["revision"]]))["total"], 0)
        self.assertEqual((await self.panel())["completed"], 2)
        await self.panel("clear", profile=profile, status=400)
        await self.panel("rebuild", revisions=[], profile=profile, status=400)
        await self.panel("retry", folder=".", profile="old", status=400)
        self.assertEqual(claim()["state"], "waiting")
        (root / "raw.nef").write_bytes(b"RAW-only")
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        queue("enqueue", "--experimental")
        await configure("paused")
        self.assertEqual(peer.call("jobs.claim", dict(profile=profile, backend="cuda",
                         extensions=["jpg", "png"]))["state"], "paused")
        await configure("full", node=other["id"])
        self.assertEqual(claim()["state"], "leased")
        # A busy preferred GPU yields its formats while gaming, then takes them back.
        await change("rebuild", folder="night")
        self.assertEqual(claim()["state"], "waiting")
        self.assertEqual(peer.call("jobs.claim", dict(profile=profile, backend="cuda",
                         extensions=["jpg", "png"], pressure="game"))["state"], "paused")
        self.assertEqual(claim()["state"], "leased")
        self.assertEqual((await self.panel())["schedule"]["node"], other["id"])
        await change("rebuild", folder="night")
        await change("focus", folder="night")
        # Repeated game starts consume the sampling budget but must leave the frame eligible.
        await self.panel("configure", profile=profile, mode="full", start=0, end=0, sample=3)
        for _ in range(3):
            leased = peer.call("jobs.claim", dict(profile=profile, backend="cuda", extensions=["jpg", "png"]))
            self.assertEqual(leased["state"], "leased")
            release = dict(leased, reason="interrupted", pressure="game")
            self.assertEqual(mac.call("jobs.fail", release)["state"], "stale")
            self.assertEqual(peer.call("jobs.fail", release)["state"], "retry")
            self.assertEqual(peer.call("jobs.fail", release)["state"], "stale")
        report = await self.panel(folder="night")
        self.assertEqual(report["schedule"]["reason"], "sample")
        self.assertEqual((report["waiting"], report["failures"]), (1, {}))
        self.assertEqual(next(n["pressure"] for n in report["nodes"] if n["id"] == other["id"]), "game")
        self.assertEqual(claim()["state"], "paused")
        await self.panel("configure", profile=profile, mode="full", start=0, end=0)
        takeover = claim()
        self.assertEqual(takeover["frame"], leased["frame"])
        self.assertEqual(peer.call("jobs.submit", dict(profile=leased["profile"], lease=leased["lease"], vector=vector))["state"], "stale")
        self.assertEqual(submit(takeover), "accepted")
        await change("unfocus", folder="night")
        await change("rebuild", folder="night")
        self.assertEqual(peer.call("jobs.claim", dict(profile=profile, backend="cuda",
                         extensions=["jpg", "png"]))["state"], "leased")
        await change("rebuild", folder="night")
        self.assertEqual(claim()["state"], "waiting")
        # Even a fresh pin cannot reserve JPEGs after its authorization is revoked.
        subprocess.run([sys.executable, "devices.py", "revoke", other["id"]], check=True)
        await change("rebuild", folder="night")
        self.assertEqual(claim()["state"], "leased")
        self.assertNotIn(other["id"], [n["id"] for n in (await self.panel())["nodes"]])
        # A scoped snapshot counts contiguous input bytes once, even on a retry.
        (root / "large").mkdir()
        (root / "large/sample.jpg").write_bytes(b"L" * (3 * 1024 * 1024))
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        queue("enqueue", "--experimental")
        await change("focus", folder="large")
        current = claim()
        for _ in range(2):
            self.assertEqual(mac.call("jobs.input", dict(current, offset=0))["state"], "ok")
        async def transfer():
            snapshot = await self.panel(folder="large")
            return next(n for n in snapshot["nodes"] if n["id"] == node["id"])
        active = await transfer()
        self.assertEqual((active["transferred"], active["inputBytes"]), (2097152, 3145728))
        self.assertEqual(submit(current), "accepted")
        done = await transfer()
        self.assertEqual((done["transferred"], done["inputBytes"]), (0, 0))
        if os.getenv("LUMA_TEST_WORKER_LOOP") == "1":
            await self.check_power(port, profile)
            pose = queue("enqueue", "--experimental", "--module", "pose")
            await self.check_power(port, pose["profile"])

    async def check_power(self, port, profile):
        await self.panel("configure", profile=profile, mode="full", start=0, end=0, node=None)
        await self.panel("hold", profile=profile, folder=".")
        await self.panel("rebuild", profile=profile, folder="large")
        process = await asyncio.create_subprocess_exec(
            Path(host) / "worker-test", str(port), profile,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
        try:
            process.stdin.write((await self.invite("worker")).strip().encode() + b"\n")
            delays = []
            async with asyncio.timeout(15):
                while line := await process.stdout.readline():
                    if line.startswith(b"sleep "):
                        delays.append(float(line.split()[1]))
                    elif line == b"pressure\n":
                        report = await self.panel(profile=profile, folder="large")
                        active = next((n for n in report["nodes"] if n["active"]), None)
                        signal = ""
                        # Foreground defers startup. Then unplug before the first block,
                        # between blocks and before encoding. Finally throttle a warm node.
                        stage = len(delays)
                        if stage in (0, 4):
                            signal = "foreground"
                        elif active:
                            read, total = active["transferred"], active["inputBytes"]
                            if (stage == 1 and read == 0 or stage == 2 and 0 < read < total
                                    or stage == 3 and read == total):
                                signal = "battery"
                        process.stdin.write(signal.encode() + b"\n")
                self.assertEqual(await process.wait(), 0)
            self.assertEqual(delays, [15, 15, 15, 15, 3])
            report = await self.panel(profile=profile, folder="large")
            self.assertEqual((report["completed"], report["failures"]), (1, {}))
            print("PASS · Swift foreground throttle, three battery yields and recovery", profile)
        finally:
            if process.returncode is None:
                process.terminate()
                await process.wait()
