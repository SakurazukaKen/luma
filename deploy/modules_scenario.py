"""Independent NAS analysis modules via test_web.sh modules, no model needed."""
import asyncio
import base64
import hashlib
import os
import struct
import subprocess
import sys
import time
import uuid
from pathlib import Path

from PIL import Image

from device_client import DeviceClient, DeviceError
import ingest
from job_scenario import queue
import jobs
from server import database
from web_scenario import Browser, check_isolation


check_isolation()
root = Path(os.environ["WEB_ORIGINALS"])
if os.environ.get("LUMA_JOB_ORIGINALS") != str(root):
    raise RuntimeError("Run via test_web.sh modules")


def scan():
    assert ingest.scan(root) and ingest.scan(root, settle=0)


def pose_queue(*args):
    return queue(*args, "--module", "pose")


BASE = "semantic/Siglip2-75de2d55-sRGB2560-v1"
LARGE = "semantic/Siglip2-787800c8-sRGB2560-v1"


def legacy_snapshot():
    """Before the scheduler, Base approval, inputs and deltas had no profile field."""
    with database() as db:
        db.execute("""
            CREATE TABLE luma_ai.approval(singleton boolean PRIMARY KEY, token uuid NOT NULL);
            INSERT INTO luma_ai.approval SELECT true,token FROM public.ai_policy ORDER BY epoch DESC LIMIT 1;
            CREATE TABLE luma_ai.inputs(location text PRIMARY KEY, parents text[], revision bigint, frame text);
            INSERT INTO luma_ai.inputs SELECT location,ARRAY['.'],revision,photo FROM public.nas_groups;
            CREATE TABLE luma_ai.jobs(profile text, frame text, device uuid, location text, revision bigint,
                epoch bigint, lease uuid UNIQUE, expires timestamptz, attempts int NOT NULL DEFAULT 0,
                reason text, vector bytea, PRIMARY KEY(profile,frame));
            CREATE TABLE luma_ai.delta(location text PRIMARY KEY, seq bigserial UNIQUE);
            INSERT INTO luma_ai.delta(location) VALUES('retired/only');
        """)
        db.execute("""INSERT INTO luma_ai.jobs(profile,frame,vector)
                      SELECT %s,frame,%s FROM luma_ai.inputs""", (BASE, struct.pack("<f", 1.) + bytes(3068)))


class Modules(Browser):
    async def test_independent_modules(self):
        port, _ = await self.start_devices()
        await self.reset()
        await self.login()
        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Mac")
        Image.new("RGB", (24, 16), "navy").save(root / "one.png")
        scan()
        legacy_snapshot()
        self.assertEqual(queue("status"), {"state": "disabled"})
        self.assertEqual(jobs.auto_enqueue(), "uninitialized")
        self.assertEqual((await self.client.post("/api/search", headers={"Origin": self.origin},
                                                  json=dict(profile=jobs.GEMMA_PROFILE, pending=True))).status, 503)
        self.assertEqual(pose_queue("status"), {"state": "disabled"})
        pose = pose_queue("enqueue", "--experimental")
        self.assertEqual(pose["waiting"], 1)
        self.assertEqual(pose_queue("status"), pose)
        self.assertEqual(queue("status"), {"state": "disabled"})
        self.assertEqual(jobs.auto_enqueue(), "uninitialized")
        self.assertEqual((await self.panel())["state"], "disabled")
        pending = await self.client.post("/api/search", headers={"Origin": self.origin}, json=dict(profile=jobs.GEMMA_PROFILE, pending=True))
        self.assertEqual(pending.status, 503)
        for op in ("jobs.check", "jobs.claim"):
            self.assertEqual(worker.call(op, dict(profile=jobs.PROFILE))["state"], "disabled")
        self.assertEqual(worker.call("jobs.check", dict(profile=pose["profile"]))["state"], "ready")
        image = (await (await self.client.get("/api/photos")).json())["items"][0]
        revision = int(image["revision"])
        self.check_pose(worker, pose["profile"], revision)
        if browser := os.getenv("LUMA_TEST_MODULE_BROWSER"):
            await self.check_browser(browser, pose["profile"])
        await self.check_schedule(worker, pose["profile"])
        await self.check_capabilities(worker, pose["profile"])
        owner = DeviceClient.pair(self.ip, port, await self.invite(), "Reader")
        await self.check_mirror(worker, owner, pose["profile"], revision)
        await self.check_protection(worker, owner, pose["profile"], revision)
        await self.check_formats(port, worker, owner, pose["profile"])

    async def check_capabilities(self, worker, profile):
        ident = worker.call("status")["id"]
        await self.panel("configure", profile=jobs.PROFILE, mode="paused", start=0, end=0)
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac",
                         pressure="battery", extensions=["png"]))["state"], "paused")
        semantic = dict(profile=jobs.PROFILE, backend="cpu", extensions=["jpg"])
        self.assertEqual(worker.call("jobs.claim", semantic)["state"], "paused")
        pose_node = (await self.panel(module="pose"))["nodes"][0]
        self.assertEqual((pose_node["backend"], pose_node["pressure"], pose_node["extensions"]),
                         ("mac", "battery", ["png"]))
        self.assertEqual((await self.panel())["nodes"][0]["backend"], "cpu")
        await self.panel("configure", profile=profile, mode="balanced", start=0, end=0, node=ident)
        self.assertIsNone((await self.panel())["schedule"]["node"])
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="cuda"))["state"], "incompatible")
        self.assertFalse((await self.panel(module="pose"))["nodes"][0]["compatible"])
        self.assertTrue((await self.panel())["nodes"][0]["compatible"])
        await self.panel("configure", profile=profile, mode="balanced", start=0, end=0, node=ident, status=400)
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac"))["state"], "waiting")
        await asyncio.sleep(2.1)
        worker.call("jobs.claim", semantic)
        self.assertTrue((await self.panel())["nodes"][0]["online"])
        self.assertFalse((await self.panel(module="pose"))["nodes"][0]["online"])
        await self.panel("configure", profile=profile, mode="balanced", start=0, end=0, node=None)
        await self.panel("configure", profile=jobs.PROFILE, mode="balanced", start=0, end=0)

    async def check_schedule(self, worker, profile):
        await self.panel(module="typo", status=400)
        report = await self.panel(module="pose")
        self.assertEqual(report["profile"], profile)
        self.assertEqual((report["completed"], report["samples"]), (1, 1))
        self.assertGreater(report["resultBytes"], 0)
        self.assertEqual(report["nodes"][0]["resultBytes"], report["resultBytes"])
        self.assertNotIn("joints", str(report))
        self.assertNotIn("vectorBytes", report)
        await self.panel("configure", module="pose", mode="paused", start=0, end=0, status=400)
        await self.panel("configure", module="pose", profile=jobs.PROFILE, mode="paused", start=0, end=0, status=400)
        await self.panel("configure", profile=profile, mode="paused", start=0, end=0, sample=1)
        semantic = queue("enqueue", "--experimental")["profile"]
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac"))["state"], "paused")
        self.assertEqual(semantic, jobs.GEMMA_PROFILE)
        self.assertEqual(worker.call("jobs.claim", dict(profile=LARGE))["state"], "incompatible")
        self.assertEqual(worker.call("jobs.check", dict(profile=semantic))["state"], "ready")
        self.assertEqual(worker.call("jobs.claim", dict(profile=BASE))["state"], "incompatible")
        await self.panel("status", profile=BASE, status=400)
        self.assertEqual((await self.panel())["waiting"], 1)
        self.assertEqual((await self.panel())["vectorBytes"], 0)
        self.assertIsNone((await self.panel())["schedule"]["sample"])
        Image.new("RGB", (24, 16), "green").save(root / "two.png")
        scan()
        photo = next(p for p in (await (await self.client.get("/api/photos")).json())["items"]
                     if p["name"] == "two.png")
        revisions = [photo["revision"]]
        fresh = await self.panel(module="pose", revisions=revisions)
        self.assertEqual((fresh["missing"], fresh["eligible"]), (1, 1))
        priority = await self.panel("enqueue", profile=profile, policy=fresh["policy"], revisions=revisions)
        self.assertEqual((priority["focused"], priority["waiting"], priority["schedule"]["sample"]), (1, 1, 1))
        self.assertEqual((await self.panel(revisions=revisions))["missing"], 1)
        self.assertEqual(jobs.auto_enqueue(), "ok")
        self.assertEqual((await self.panel())["waiting"], 2)
        self.assertEqual((await self.panel())["focused"], 0)
        self.assertEqual((await self.panel(module="pose"))["focused"], 1)
        await self.panel("configure", profile=profile, mode="eco", start=0, end=0, sample=1)
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac", pressure="battery"))["state"],
                         "paused")
        lease = worker.call("jobs.claim", dict(profile=profile, backend="mac", pressure="foreground"))
        self.assertEqual((lease["frame"], lease["delay"]), (photo["photo"], 3))
        self.assertEqual(worker.call("jobs.check", dict(profile=profile))["state"], "paused")
        self.assertEqual(worker.call("jobs.input", dict(lease, offset=0, profile=semantic))["state"], "stale")
        self.assertEqual(worker.call("jobs.fail", dict(lease, reason="decode", profile=semantic))["state"], "stale")
        self.assertEqual(worker.call("jobs.fail", dict(lease, reason="decode"))["state"], "retry")
        await self.panel("configure", profile=profile, mode="full", start=0, end=0)
        # Yielding a pose lease preserves both the range hold and the earlier decode failure.
        attempt = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        await self.panel("hold", profile=profile, revisions=revisions)
        self.assertEqual(worker.call("jobs.fail", dict(attempt, reason="interrupted", pressure="battery"))["state"],
                         "retry")
        paused = await self.panel(module="pose")
        self.assertEqual((paused["held"], paused["nodes"][0]["pressure"]), (1, "battery"))
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac"))["state"], "waiting")
        await self.panel("resume", profile=profile, revisions=revisions)
        for expected in ("retry", "failed"):
            attempt = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
            self.assertEqual(worker.call("jobs.fail", dict(attempt, reason="decode"))["state"], expected)
        failed = await self.panel(module="pose")
        self.assertEqual(failed["failures"], {"decode": 1})
        self.assertEqual(failed["failed"][0]["revision"], photo["revision"])
        self.assertEqual((await self.panel())["failures"], {})
        self.assertEqual(queue("retry")["waiting"], 2)
        self.assertEqual(pose_queue("status")["failures"], {"decode": 1})
        self.assertEqual((await self.panel("retry", profile=profile, revisions=revisions))["waiting"], 1)
        self.assertEqual((await self.panel("hold", profile=profile, revisions=revisions))["held"], 1)
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac"))["state"], "waiting")
        await self.panel("resume", profile=profile, revisions=revisions)
        fresh = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        key = dict(profile=profile, lease=fresh["lease"])
        empty = dict(width=24, height=16, digest=base64.b64encode(bytes(32)).decode(), bodies=[])
        self.assertEqual(worker.call("jobs.submit", dict(key, lease=lease["lease"], pose=empty))["state"], "stale")
        self.assertEqual(worker.call("jobs.submit", dict(key, pose=empty))["state"], "accepted")
        self.assertEqual((await self.panel(module="pose"))["completed"], 2)
        self.assertEqual((await self.panel())["completed"], 0)

    def check_pose(self, worker, profile, revision):
        for backend in ("cpu", "cuda", "other", None):
            self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend=backend))["state"], "incompatible")
        lease = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        self.assertEqual(lease["state"], "leased")
        key = dict(profile=profile, lease=lease["lease"])
        chunk = worker.call("jobs.input", dict(key, offset=0))
        self.assertEqual(base64.b64decode(chunk["data"]), (root / "one.png").read_bytes())
        self.assertEqual(chunk["digest"], lease["frame"])
        digest = base64.b64encode(hashlib.sha256(Image.open(root / "one.png").convert("RGBA").tobytes()).digest()).decode()
        pose = dict(width=24, height=16, digest=digest, bodies=[
            dict(joints=dict(root=dict(x=0, y=1, confidence=.7, visibility="visible"))),
            dict(joints=dict(leftKnee=dict(x=.2, y=.3, confidence=.2, visibility="unknown")))])
        point = pose["bodies"][0]["joints"]["root"]
        bad_points = [dict(x=.5), dict(point, name="person"), dict(point, x=True), dict(point, x="0"),
                      dict(point, y=-.1), dict(point, y=1.001), dict(point, confidence=0),
                      dict(point, confidence=1.1), dict(point, confidence=.699), dict(point, x=float("nan")),
                      dict(point, confidence=False), dict(point, visibility="unknown")]
        bad_bodies = [dict(joints=dict(root=value)) for value in bad_points] + [
            {}, dict(joints={}), dict(joints=[]), dict(joints={"leftEye": point}),
            dict(pose["bodies"][0], face={"name": "person"})]
        invalid = [dict(pose, bodies=[body]) for body in bad_bodies] + [
            dict(pose, photo="ignored"), dict(pose, width=True), dict(pose, height=2561),
            dict(pose, width=0), dict(pose, height=1.5), dict(pose, digest=digest[:-4]),
            dict(pose, digest="!"*44), dict(pose, bodies={}), dict(pose, bodies=pose["bodies"]*33), None]
        submissions = [dict(key, pose=bad) for bad in invalid] + [
            dict(key, pose=pose, path="somewhere"), dict(key, pose=pose, vector="bad"), dict(key, vector="bad")]
        for data in submissions:
            self.assertEqual(worker.call("jobs.submit", data)["state"], "invalid")
        self.assertEqual(pose_queue("status")["active"], 1)
        for _ in range(2):
            self.assertEqual(worker.call("jobs.submit", dict(key, pose=pose))["state"], "accepted")
        self.assertEqual(worker.call("jobs.submit", dict(key, pose=dict(pose, bodies=[])))["state"], "stale")
        self.assertEqual(pose_queue("status")["completed"], 1)
        with database() as db:
            self.assertEqual(jobs.pose_for_revision(db, revision),
                             dict(profile=profile, frame=lease["frame"], pose=pose))
            self.assertIsNone(jobs.pose_for_revision(db, revision+1))

    async def check_semantic_search(self, revision):
        headers = {"Origin": self.origin}
        async def search(**fields):
            return await self.client.post("/api/search", headers=headers, json=dict(fields, profile=jobs.GEMMA_PROFILE))

        seen = []
        async def encode(reader, writer):
            size, = struct.unpack(">I", await reader.readexactly(4))
            seen.append(await reader.readexactly(size))
            writer.write(jobs.GEMMA_PROFILE.encode() + b"\n" + struct.pack("<f", 1.) + bytes(3068))
            await writer.drain()
            writer.close()

        pixels = bytes([255, 0, 0]) * (256 * 256)
        async with await asyncio.start_unix_server(encode, os.environ["LUMA_GEMMA_ENCODER"]):
            for query in (dict(query="red"), dict(screenshot=base64.b64encode(pixels).decode()),
                          dict(reference=str(revision))):
                response = await search(**query)
                self.assertEqual(response.status, 200)
                self.assertEqual((await response.json())["coverage"], 2)
            old = base64.b64encode(bytes(224 * 224 * 3)).decode()
            self.assertEqual((await search(screenshot=old)).status, 400)
        self.assertEqual(seen, [b"red", pixels])

    async def check_mirror(self, worker, owner, profile, revision):
        policy = owner.call("protection.sync")
        self.assertTrue(owner.call("protection.ack", policy)["accepted"])
        inventory = owner.call("library.sync", dict(policy=policy["epoch"]))
        sync = dict(token=policy["token"], inventory=inventory["cursor"], profile=jobs.PROFILE)
        self.assertEqual(owner.call("semantic.sync", dict(sync, profile=profile))["state"], "incompatible")
        with self.assertRaisesRegex(DeviceError, "forbidden"):
            owner.call("jobs.claim", dict(profile=profile, backend="mac"))
        vector = base64.b64encode(struct.pack("<f", 1.0) + bytes(3068)).decode()
        for _ in range(2):
            lease = worker.call("jobs.claim", dict(profile=jobs.PROFILE))
            old = base64.b64encode(struct.pack("<f", 1.) + bytes(4092)).decode()
            self.assertEqual(worker.call("jobs.submit", dict(profile=lease["profile"], lease=lease["lease"], vector=old))["state"], "invalid")
            self.assertEqual(worker.call("jobs.submit", dict(profile=lease["profile"], lease=lease["lease"], vector=vector))["state"], "accepted")
        await self.check_semantic_search(revision)
        self.assertEqual(owner.call("semantic.sync", dict(sync, profile=BASE))["state"], "incompatible")
        first = owner.call("semantic.sync", sync)
        self.assertEqual({r["location"] for r in first["rows"]}, {"one", "two"})
        self.assertTrue(all(set(r) == {"location", "frame", "vector"} and r["vector"] == vector
                            for r in first["rows"]))
        scope = dict(profile=profile, revisions=[str(revision)])
        rebuilt = await self.panel("rebuild", **scope)
        self.assertEqual((rebuilt["waiting"], rebuilt["completed"], rebuilt["resultBytes"]), (1, 0, 0))
        lease = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        empty = dict(width=24, height=16, digest=base64.b64encode(bytes(32)).decode(), bodies=[])
        submit = dict(profile=profile, lease=lease["lease"], pose=empty)
        self.assertEqual(worker.call("jobs.submit", dict(submit, profile=jobs.PROFILE, vector=vector))["state"], "invalid")
        self.assertEqual(worker.call("jobs.submit", submit)["state"], "accepted")
        delta = owner.call("semantic.sync", dict(sync, cursor=first["cursor"]))
        self.assertEqual(delta["rows"], [])
        self.assertFalse(delta["reset"])
        self.assertEqual((await self.panel())["vectorBytes"], 6144)
        clear = await self.panel("clear", **scope)
        self.assertEqual(clear["held"], 1)
        self.assertNotEqual(clear["policy"], rebuilt["policy"])
        self.assertEqual(worker.call("jobs.submit", submit)["state"], "stale")
        with database() as db:
            self.assertIsNone(jobs.pose_for_revision(db, revision))
        self.assertEqual((await self.panel())["completed"], 2)
        self.assertEqual(pose_queue("enqueue", "--experimental")["held"], 1)
        await self.panel("resume", **scope)
        fresh = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        self.assertEqual(worker.call("jobs.submit", dict(submit, lease=fresh["lease"]))["state"], "accepted")
        # The shared archive fence invalidates leases from the other module
        # without dropping its completed work or resetting the scope.
        await self.panel("rebuild", **scope)
        in_flight = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        await self.panel("clear", profile=jobs.PROFILE, revisions=[str(revision)])
        self.assertEqual(worker.call("jobs.input", dict(in_flight, offset=0))["state"], "stale")
        report = await self.panel(module="pose")
        self.assertEqual((report["active"], report["waiting"], report["completed"]), (0, 1, 1))
        resumed = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        self.assertEqual(worker.call("jobs.submit", dict(submit, lease=resumed["lease"]))["state"], "accepted")

    async def check_protection(self, worker, owner, profile, revision):
        original = (root / "one.png").read_bytes()
        photo = base64.b64encode(hashlib.sha256(original).digest()).decode()
        rating = await self.client.post("/api/ratings", headers={"Origin": self.origin},
            json=dict(photo=photo, base=[], id=str(uuid.uuid4()), stars=4))
        self.assertEqual(rating.status, 200)
        (root / "private").mkdir()
        copy = root / "private/copy.png"
        copy.write_bytes(original)
        scan()
        self.assertEqual(pose_queue("enqueue", "--experimental")["completed"], 2)
        records = {row["location"]: row for row in owner.call("library.sync")["groups"]}
        copied = int(records["private/copy"]["revision"])
        with database() as db:
            self.assertIsNotNone(jobs.pose_for_revision(db, copied))
        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", "PRIVATE"], check=True)
        self.assertEqual((await self.panel(module="pose", folder="private"))["total"], 0)
        with database() as db:
            self.assertIsNone(jobs.pose_for_revision(db, copied))
            self.assertIsNotNone(jobs.pose_for_revision(db, revision))
        record = dict(id=str(uuid.uuid4()), action="soft", location="one", files=["one.png"],
                      frame=photo)
        owner.call("protection.sync", dict(records=[record]))
        with database() as db:
            self.assertIsNone(jobs.pose_for_revision(db, revision))
        self.assertEqual(pose_queue("status")["completed"], 1)
        owner.call("protection.sync", dict(records=[dict(record, action="restore")]))
        scan()
        self.assertEqual(pose_queue("enqueue", "--experimental")["completed"], 2)
        copy.unlink()
        scan()
        owner.call("protection.sync", dict(records=[dict(record, id=str(uuid.uuid4()),
                   action="purge", purgedAt=time.time()-31*86400)]))
        (root / "one.png").rename(root / "again.png")
        scan()
        self.assertEqual(pose_queue("enqueue", "--experimental")["waiting"], 1)
        lease = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        self.assertEqual(lease["state"], "leased")
        owner.call("protection.clear", dict(id=str(uuid.uuid4())))
        self.assertEqual(worker.call("jobs.input", dict(lease, offset=0))["state"], "stale")
        queue("enqueue", "--experimental")
        self.assertEqual((await self.panel(module="pose"))["state"], "disabled")
        self.assertEqual(worker.call("jobs.check", dict(profile=profile))["state"], "disabled")
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile, backend="mac"))["state"], "disabled")
        self.assertEqual((root / "again.png").read_bytes(), original)
        page = await (await self.client.get("/api/photos")).json()
        self.assertEqual(next(item["rating"]["stars"] for item in page["items"] if item["photo"] == photo), 4)

    async def check_formats(self, port, worker, owner, profile):
        owner.call("protection.clear", dict(id=str(uuid.uuid4())))
        pose_queue("enqueue", "--experimental")
        self.assertEqual((await self.panel())["state"], "disabled")
        self.assertEqual(jobs.auto_enqueue(), "uninitialized")
        self.assertEqual(worker.call("jobs.check", dict(profile=jobs.PROFILE))["state"], "disabled")
        policy = owner.call("protection.sync")
        self.assertTrue(owner.call("protection.ack", policy)["accepted"])
        self.assertEqual(owner.call("semantic.sync", dict(profile=jobs.PROFILE, token=policy["token"]))["state"],
                         "disabled")
        await self.panel("hold", profile=profile, folder=".")
        raw = root / "raw.nef"
        raw.write_bytes(b"synthetic raw")
        scan()
        self.assertEqual(pose_queue("enqueue", "--experimental")["waiting"], 1)
        claim = dict(profile=profile, backend="mac")
        self.assertEqual(worker.call("jobs.claim", dict(claim, extensions=["nef"]))["state"], "incompatible")
        self.assertEqual(worker.call("jobs.claim", claim)["state"], "waiting")
        report = await self.panel(module="pose")
        self.assertEqual(report["failures"], {})
        self.assertEqual((report["unsupported"], report["waiting"]), (1, 1))
        jpg = root / "raw.jpg"
        Image.new("RGB", (24, 16), "olive").save(jpg)
        scan()
        self.assertEqual(pose_queue("enqueue", "--experimental")["waiting"], 1)
        self.assertEqual((await self.panel(module="pose"))["unsupported"], 0)
        peer = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Transient")
        other = peer.call("status")["id"]
        lease = peer.call("jobs.claim", claim)
        self.assertEqual(lease["state"], "leased")
        chunk = peer.call("jobs.input", dict(lease, offset=0))
        self.assertEqual(base64.b64decode(chunk["data"]), jpg.read_bytes())
        subprocess.run([sys.executable, "devices.py", "revoke", other], check=True)
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            peer.call("jobs.input", dict(lease, offset=0))
        self.assertNotIn(other, [n["id"] for n in (await self.panel(module="pose"))["nodes"]])
        record = next(row for row in owner.call("library.sync")["groups"] if row["location"] == "raw")
        revision = int(record["revision"])
        await self.panel("rebuild", profile=profile, revisions=[str(revision)])
        fresh = worker.call("jobs.claim", claim)
        key = dict(profile=profile, lease=fresh["lease"])
        body = dict(joints=dict(nose=dict(x=.4, y=.2, confidence=1, visibility="visible")))
        result = dict(width=24, height=16, digest=base64.b64encode(bytes(32)).decode(), bodies=[body]*64)
        self.assertEqual(worker.call("jobs.submit", dict(key, pose=result))["state"], "accepted")
        offline = root.rename(root.with_name("detached"))
        root.mkdir()
        try:
            self.assertFalse(ingest.scan(root))
            with database() as db:
                self.assertIsNone(jobs.pose_for_revision(db, revision))
        finally:
            root.rmdir()
            offline.rename(root)
        scan()
        with database() as db:
            self.assertEqual(jobs.pose_for_revision(db, revision)["pose"], result)
        raw.write_bytes(b"replacement")
        with database() as db:
            self.assertIsNone(jobs.pose_for_revision(db, revision))
        self.assertEqual(worker.call("jobs.submit", dict(key, pose=result))["state"], "stale")
        scan()
        self.assertEqual(pose_queue("enqueue", "--experimental")["completed"], 0)

    async def check_browser(self, browser, profile):
        self.assertIn(browser, ("webkit", "chromium"))
        await self.panel("configure", profile=profile, mode="paused", start=0, end=0)
        for target, color in (("current", "yellow"), ("page", "orange")):
            Image.new("RGB", (24, 16), color).save(root / f"zz-{target}.png")
            scan()
            await asyncio.to_thread(subprocess.run, ["node", "test_scope_web.cjs", target, browser],
                                    check=True, timeout=60)
            self.assertEqual((await self.panel())["state"], "disabled")
            self.assertEqual((await self.panel(module="pose"))["schedule"]["mode"], "paused")
        for target in ("current", "page"):
            (root / f"zz-{target}.png").unlink()
        scan()
        await self.panel("unfocus", profile=profile, folder=".")
