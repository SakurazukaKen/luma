"""Cold restore and deterministic index rebuild. Run with test_unraid.sh or 'local'."""
import base64
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import uuid

from PIL import Image, TiffImagePlugin
import psycopg

from analysis_admin import panel
import archives
import comparison
from device_client import DeviceClient, DeviceError
from device_scenario import DeviceIsolation, admin
import gallery
import ingest
import jobs
import people
from pose_fixture import custom_pose
import protection
import restore
from server import database


WORK = dict(id="story", name="故事", type="作品")
HERO = dict(id="hero", name="主角", type="角色", links=["story"], aliases=["橙"])
SCENE = ("tag:机位：仰拍", "tag:背景：枫叶", "tag:背景：月亮", "album:秋景")
FLAGS = dict(personColors=True, sceneMarks=True)
SEMANTIC = dict(profile=jobs.PROFILE, backend="cpu")
POSE = dict(profile=jobs.POSE_PROFILE, backend="mac")


def identifier():
    return str(uuid.uuid4()).upper()


def saved_view():
    rules = [{key: {"_0": value}} for key, value in (
        ("character", "橙"), ("hair", "银"), ("clothing", "白"), ("iris", "金"),
        ("pitch", "仰拍"), ("background", "枫叶"), ("background", "月亮"))]
    rules.extend([{"stars": {"_0": 5, "_1": 5}}, {"focalLength": {"_0": 85, "_1": 85}}])
    return dict(id=identifier(), name="月下枫叶", scope="nas", order="descending", filter=0,
                search=dict(include=rules, exclude=[{"background": {"_0": "雪山"}}],
                            any=False, collection="album:秋景"))


@contextmanager
def listener():
    service = DeviceIsolation()
    try:
        service.setUp()
        yield service
    finally:
        service.doCleanups()


def pair(service, role="mac"):
    return DeviceClient.pair(service.host, service.port, admin("invite", role), "test-" + role)


def vector(axis):
    # A fixed orthogonal unit vector in the Worker wire format. No inference.
    return base64.b64encode(bytes(axis * 4) + b"\x00\x00\x80?" + bytes(jobs.VECTOR.size - (axis + 1) * 4)).decode()


def fixed_pose(data, axis):
    # Two distinct upright subjects. The wrist position changes on rebuild
    # so that an old, resurrected projection cannot pass as a fresh one.
    def point(x, y):
        return dict(x=x, y=y, confidence=.9, visibility="visible")

    with Image.open(io.BytesIO(data)) as image:
        digest = hashlib.sha256(image.convert("RGBA").tobytes()).digest()
        bodies = [dict(joints=dict(nose=point(x, .1), root=point(x, .5),
                                   leftWrist=point(x+.15, .4+axis*.05), rightWrist=point(x-.15, .4),
                                   leftAnkle=point(x+.1, .9), rightAnkle=point(x-.1, .9)))
                  for x in (.25, .75)]
        return dict(width=image.width, height=image.height, digest=base64.b64encode(digest).decode(), bodies=bodies)


def purge(row):
    return dict(id=identifier(), location=row["location"], frame=row["files"][0]["sha256"],
                revision=row["revision"], files=["frame.jpg"], action="purge", purgedAt=time.time() - 31 * 86400)


class Drill(unittest.TestCase):
    def setup_paths(self, root, mounted):
        self.mounted = mounted
        self.photos, self.data, self.cache, self.backup = [
            root / name for name in ("originals", "data", "cache", "backup")]
        os.environ.update(LUMA_DEVICE_DIR=str(self.cache / "identity"), LUMA_JOB_ORIGINALS=str(self.photos),
                          LUMA_SCAN_INTERVAL="0")
        for name in ("LUMA_GEMMA_AUTO_ENQUEUE", "LUMA_SHARE_ENCODER", "LUMA_LEASE_SECONDS", "LUMA_IO_PRESSURE"):
            os.environ.pop(name, None)

    def fixtures(self):
        for color in ("red", "blue", "green", "yellow", "black"):
            folder = self.photos / color
            folder.mkdir()
            image = Image.new("RGB", (32, 32), color)
            exif = Image.Exif()
            if color == "red":
                exif[34665] = {37386: TiffImagePlugin.IFDRational(85)}
            image.save(folder / "frame.jpg", exif=exif)
        (self.photos / "blue/sub").mkdir()
        shutil.copyfile(self.photos / "red/frame.jpg", self.photos / "blue/sub/copy.jpg")
        (self.cache / "originals.json").write_text(json.dumps(self.fingerprints()))
        (self.data / "references").mkdir()
        # Match Sources/CosMaterial.swift. Neither the source path nor the
        # Mac's local permission is part of the portable reference package.
        photo = io.BytesIO()
        Image.new("RGB", (16, 16), "orange").save(photo, format="JPEG")
        image = photo.getvalue()
        material = dict(entry=HERO, kind="立绘", source="fixture", image=base64.b64encode(image).decode(),
                        digest=base64.b64encode(hashlib.sha256(image).digest()).decode())
        (self.data / "references/hero.lumaref").write_text(json.dumps(material))
        (self.backup / ".luma-backup").touch(exist_ok=False)

    def fingerprints(self):
        return {str(p.relative_to(self.photos)): [p.stat().st_ino, p.stat().st_mtime_ns,
                hashlib.sha256(p.read_bytes()).hexdigest()] for p in self.photos.rglob("*") if p.is_file()}

    @contextmanager
    def cluster(self, parent):
        with tempfile.TemporaryDirectory(dir=parent) as tmp, restore.cluster(Path(tmp)) as sock:
            with psycopg.connect(user="bootstrap") as db:
                self.assertEqual((db.info.host, db.info.dbname), (sock, "luma"))
                self.assertTrue(Path(db.execute("SHOW data_directory").fetchone()[0]).samefile(Path(tmp) / "db"))
                self.assertEqual(db.execute("SHOW listen_addresses").fetchone()[0], "")
            yield Path(tmp), sock

    def scan(self):
        for _ in range(2):
            self.assertTrue(ingest.scan(self.photos, settle=0, full=True, require_mount=self.mounted))

    def check_mount(self):
        if self.mounted:
            archives.check_pool(self.backup, [self.data, self.cache])
        elif not (self.backup / ".luma-backup").is_file():
            raise OSError("missing HDD")

    def verify_latest(self):
        with patch.dict(os.environ):
            return restore.check(SimpleNamespace(action="run", backup=self.backup, scratch=self.cache, review=None))

    def faults(self, store, point, ai):
        now = datetime.now(timezone.utc)
        good = self.verify_latest()
        self.assertIsNone(good["alert"])
        self.assertEqual(good["core"]["point"], point.name)
        self.assertEqual((good["ai"]["point"], good["ai"]["available"]), (ai.name, 0))
        kept = set(self.backup.iterdir())
        before = store.status(now)["last_success"]
        marker = self.backup / ".luma-backup"
        marker.unlink()
        try:
            self.assertIn("missing HDD", store.run("manual", now)["alert"])
            self.assertEqual(store.status(now)["last_success"], before)
        finally:
            marker.touch(exist_ok=False)
        with patch("shutil.disk_usage", return_value=shutil.disk_usage(self.backup)._replace(free=0)):
            self.assertIn("space", store.run("manual", now)["alert"])
        self.assertEqual(store.status(now)["last_success"], before)
        self.assertEqual(set(self.backup.iterdir()), kept)
        self.assertFalse(list(self.data.glob("**/database.dump")))

        # Truncate a newer AI archive, keeping the selected pre-upgrade pair
        # unchanged. Verified core data remains accessible after AI failure.
        raw = json.dumps(dict(archives.verify(ai), created=now.isoformat())).encode()
        damaged = self.backup / ("ai-" + hashlib.sha256(raw).hexdigest())
        damaged.mkdir()
        (damaged / "manifest.json").write_bytes(raw)
        (damaged / "database.dump").write_bytes(b"truncated")
        report = self.verify_latest()
        self.assertIn("Checksum", report["alert"])
        self.assertEqual(report["core"]["stars"], {"5": 1})
        self.assertEqual(report["ai"]["available"], 0)
        self.assertEqual(report["ai"]["snapshot"], good["ai"]["snapshot"])

        self.assertIsNone(store.run("manual", datetime.now(timezone.utc))["alert"])
        broken = restore.latest(self.backup, "core")
        self.assertNotEqual(broken, point)
        (broken / "database.dump").write_bytes(b"truncated")
        report = self.verify_latest()
        self.assertIn("Checksum", report["alert"])
        self.assertNotIn("core", report)

        # A checksum-valid post-upgrade snapshot can be incompatible, too.
        self.assertIsNone(store.run("manual", datetime.now(timezone.utc))["alert"])
        upgraded = restore.latest(self.backup, "core")
        raw = json.dumps(dict(archives.verify(upgraded), postgres=990000)).encode()
        (upgraded / "manifest.json").write_bytes(raw)
        upgraded.rename(self.backup / ("core-" + hashlib.sha256(raw).hexdigest()))
        report = self.verify_latest()
        self.assertIn("Incompatible PostgreSQL", report["alert"])
        self.assertNotIn("core", report)
        self.assertEqual(report["last_success"], good["last_success"])
        for stage in ("core", "ai"):
            previous, current = (good, report) if stage == "core" else (good["ai"], report["ai"])
            self.assertGreaterEqual(current["gap_seconds"], previous["gap_seconds"])
        self.assertTrue(kept.issubset(self.backup.iterdir()))
        self.assertEqual(archives.verify(point)["trigger"], "pre-upgrade")

    def annotate(self, owner, photo):
        # Bind decisions to existing boxes, as a human would after locating
        # both subjects. [] records a veto, distinct from no decision.
        edits = []
        for role, box, hair, clothing, iris, tags in (
                ("primary", [0, 0, .5, 1], "银", "白", "金", ["持剑", "站姿"]),
                ("secondary", [.5, 0, 1, 1], "黑", "绿", "蓝", [])):
            person = dict(frame=photo, box=box, model="", role=role, session="", look="", representative=False)
            if role == "primary":
                person["cos"] = dict(work="story", character="hero", costume="")
            row = dict(id=identifier(), version=identifier(), person=person)
            colors = dict(subject=row["id"], hair=[hair], clothing=[clothing], iris=[iris])
            decision = dict(person, colors=colors, pose=dict(subject=row["id"], tags=tags))
            edits.extend([row, dict(row, base=row["version"], version=identifier(), person=decision)])
        self.assertEqual(owner.call("people.sync", dict(edits=edits))["receipts"], ["accepted"]*4)
        return edits

    def search(self, owner, view, rating):
        # An older client must not silently widen an unsupported saved view.
        for flag in FLAGS:
            self.assertEqual(owner.call("views.sync", {flag: True})["rows"], [])
        self.assertEqual([r["view"] for r in owner.call("views.sync", FLAGS)["rows"]], [view])
        page = gallery.listing(0, 10, key=view["id"])
        self.assertEqual(page["count"], 1)
        hit, = page["items"]
        self.assertEqual(hit["photo"], rating["photo"])
        self.assertEqual(hit["rating"], dict(stars=5, base=[rating["id"]]))
        self.assertEqual({k for k, v in hit["marks"].items() if v["present"]}, set(SCENE))
        # The second subject wears green. Neither that subject's clothing,
        # an unconfirmed pitch nor a missing backdrop can complete the match.
        for key, old, value in (("clothing", "白", "绿"), ("pitch", "仰拍", "俯拍"), ("background", "月亮", "钟楼")):
            rules = [{key: {"_0": value}} if rule.get(key) == {"_0": old} else rule
                     for rule in view["search"]["include"]]
            query = dict(include=rules, exclude=view["search"]["exclude"], any=False)
            self.assertEqual(gallery.listing(0, 10, key=view["id"], conditions=query)["count"], 0, key)
        return page["count"]

    def empty_queue(self):
        with psycopg.connect(user="bootstrap") as db:
            db.execute("CREATE SCHEMA luma_ai AUTHORIZATION luma")

    def enroll(self, module, count):
        self.assertEqual(panel(dict(action="status", module=module))["state"], "disabled")
        report = json.loads(subprocess.check_output(
            [sys.executable, "jobs.py", "enqueue", "--experimental", "--module", module]))
        self.assertEqual((report["waiting"], report["active"], report["completed"]), (count, 0, 0))

    def batch(self, worker, claim, frames, interrupt=None):
        interrupted = None
        pending = set(frames)
        for _ in frames:
            lease = worker.call("jobs.claim", claim)
            self.assertEqual(lease["state"], "leased")
            self.assertEqual(lease["profile"], claim["profile"])
            frame = lease["frame"]
            self.assertIn(frame, pending)
            pending.remove(frame)
            result = worker.call("jobs.input", dict(lease, offset=0))
            self.assertEqual(result["state"], "ok")
            data = base64.b64decode(result["data"], validate=True)
            self.assertEqual((len(data), result["digest"]), (result["size"], frame))
            self.assertEqual(base64.b64encode(hashlib.sha256(data).digest()).decode(), frame)
            payload = dict(profile=lease["profile"], lease=lease["lease"])
            if claim == POSE:
                payload["pose"] = fixed_pose(data, frames[frame])
            else:
                payload["vector"] = vector(frames[frame])
            if frame == interrupt:
                interrupted = payload
                continue
            self.assertEqual(worker.call("jobs.submit", payload)["state"], "accepted")
        self.assertEqual(worker.call("jobs.claim", claim)["state"], "waiting")
        report = panel(dict(action="status", profile=claim["profile"]))
        self.assertEqual(report["completed"], len(frames) - int(interrupt is not None))
        self.assertEqual(report["active"], int(interrupt is not None))
        self.assertEqual(report["nodes"][0]["backend"], claim["backend"])
        return interrupted

    def reject_replays(self, worker, leases):
        for payload in leases:
            key = dict(profile=payload["profile"], lease=payload["lease"], offset=0)
            self.assertEqual(worker.call("jobs.input", key)["state"], "stale")
            self.assertEqual(worker.call("jobs.submit", payload)["state"], "stale")

    def check_blocked(self, revisions):
        # Includes a copy sharing every byte with the authorized red photo.
        for revision in revisions:
            with self.assertRaises(ValueError):
                gallery.listing(0, 10, semantic=True, reference=revision)
            with database() as db:
                self.assertIsNone(jobs.pose_for_revision(db, revision))

    def check_projections(self, groups, annotations):
        # Use the Web reader's policy and file checks on each exact revision.
        # A result in a dump (or even on a different copy) is insufficient.
        with database() as db:
            projections = {}
            for path, wrist in (("yellow/frame", .45), ("red/frame", .4)):
                group = groups[path]
                result = jobs.pose_for_revision(db, group["revision"])
                self.assertIsNotNone(result, path)
                self.assertEqual(result["frame"], group["files"][0]["sha256"])
                projections[path] = result["pose"]
                bodies = result["pose"]["bodies"]
                self.assertEqual([b["joints"]["leftWrist"]["y"] for b in bodies], [wrist, wrist])
            revision = groups["red/frame"]["revision"]
            current = people.page(db, revision, None, None)
            subjects = current["people"]
            self.assertCountEqual(subjects, annotations[1::2])
            menu = comparison.choices(identifier(), revision, current["frame"], subjects)
            for row in subjects:
                selected = comparison.projection(projections["red/frame"], subjects, menu, menu[row["id"]])
                self.assertIsNotNone(selected)
                nose = .25 if row["person"]["role"] == "primary" else .75
                self.assertEqual(selected["joints"]["nose"]["x"], nose)
            return len(projections), len(menu)

    def seed(self):
        self.check_mount()
        store = archives.Archives(self.data, self.backup, self.check_mount)
        with self.cluster(self.data), listener() as service:
            self.scan()
            owner, worker = pair(service), pair(service, "worker")
            invite = admin("invite", "mac")
            owner.save(self.cache / "owner")
            worker.save(self.cache / "worker")
            groups = {g["location"]: g for g in owner.call("library.sync")["groups"]}
            photo = groups["red/frame"]["files"][0]["sha256"]
            rating = dict(photo=photo, id=identifier(), field="rating", source="Mac", initial=False,
                          base=[], before=dict(choices={}), after=dict(choices=dict(Mac=5)))
            journal = [rating] + [dict(rating, id=identifier(), field=field, after=dict(choices=dict(Mac=1)))
                                  for field in SCENE]
            receipts = owner.call("ratings.sync", dict(edits=journal))["receipts"]
            self.assertEqual(receipts, [dict(id=e["id"], status="accepted") for e in journal])
            pose = custom_pose()
            owner.call("poses.sync", dict(edits=[pose]))
            roles = [WORK, HERO]
            self.assertTrue(owner.call("cos.sync", dict(entries=roles))["accepted"])
            annotations = self.annotate(owner, photo)
            view = saved_view()
            owner.call("views.sync", dict(FLAGS, edits=[view]))
            self.search(owner, view, rating)
            old = owner.call("protection.sync", dict(records=[purge(groups["black/frame"])]))
            self.assertTrue(owner.call("protection.ack", old)["accepted"])
            inventory = owner.call("library.sync")
            frames = {key: row["files"][0]["sha256"] for key, row in groups.items()}
            yellow = frames["yellow/frame"]
            self.empty_queue()
            self.enroll("pose", 4)
            self.assertEqual(worker.call("jobs.claim", SEMANTIC)["state"], "disabled")
            panel(dict(action="configure", profile=jobs.POSE_PROFILE, mode="paused", start=0, end=0))
            self.enroll("gemma", 4)
            axes = {photo: 2, yellow: 3, frames["blue/frame"]: 4, frames["green/frame"]: 5}
            lease = self.batch(worker, SEMANTIC, axes, interrupt=yellow)
            self.assertEqual(worker.call("jobs.claim", POSE)["state"], "paused")
            self.assertEqual(panel(dict(action="status", module="pose"))["waiting"], 4)
            self.assertEqual(worker.call("jobs.check", SEMANTIC)["state"], "ready")
            panel(dict(action="configure", profile=jobs.POSE_PROFILE, mode="balanced", start=0, end=0))
            pose_lease = self.batch(worker, POSE, axes, interrupt=yellow)
            self.assertNotEqual(lease["lease"], pose_lease["lease"])
            self.assertEqual(panel(dict(action="status", module="gemma"))["nodes"][0]["backend"], "cpu")
            mirror = owner.call("semantic.sync", dict(profile=jobs.PROFILE, token=old["token"],
                                                       inventory=inventory["cursor"]))
            self.assertEqual({r["location"] for r in mirror["rows"] if "vector" in r},
                             {"red/frame", "blue/frame", "blue/sub/copy", "green/frame"})
            with database() as db:
                for path in ("red/frame", "blue/frame", "blue/sub/copy", "green/frame"):
                    result = jobs.pose_for_revision(db, groups[path]["revision"])
                    self.assertIsNotNone(result, path)
                    self.assertEqual(result["frame"], frames[path])
                    self.assertEqual(len(result["pose"]["bodies"]), 2)
                self.assertIsNone(jobs.pose_for_revision(db, groups["yellow/frame"]["revision"]))
            # Real dumps on the same volume, controlled archive dates only.
            first = datetime(2025, 1, 1, tzinfo=timezone.utc)
            for day in (0, 31, 59, 66, 73, 80, 90, 97, 104, 105, 106, 107, 108, 109, 110):
                self.assertIsNone(store.run("scheduled", first + timedelta(days=day))["alert"])
            retained = [datetime.fromisoformat(archives.verify(p)["created"]) for p in self.backup.glob("core-*")]
            self.assertEqual(sorted(retained), [first + timedelta(days=d)
                             for d in (31, 80, 90, 97, 104, 105, 106, 107, 108, 109, 110)])
            retained_ai = [datetime.fromisoformat(archives.verify(p)["created"]) for p in self.backup.glob("ai-*")]
            self.assertEqual(sorted(retained_ai), [first + timedelta(days=d) for d in (31, 80, 90, 97, 104, 110)])
            now = datetime.now(timezone.utc)
            self.assertIsNone(store.run("pre-upgrade", now)["alert"])
            point = restore.latest(self.backup, "core")
            ai = restore.latest(self.backup, "ai")
            self.faults(store, point, ai)
            report = restore.status(self.cache / ".restore.json")
            self.assertIn("Incompatible PostgreSQL", report["alert"])
            self.assertTrue(report["last_success"])
            self.assertEqual(report["snapshot"], archives.verify(point)["created"])
            self.assertEqual(report["ai"]["snapshot"], archives.verify(ai)["created"])
            # A timeout alone would also reject replay. Require active leases
            # immediately before the permission change that invalidates them.
            for module in ("gemma", "pose"):
                progress = panel(dict(action="status", module=module))
                self.assertEqual((progress["active"], progress["completed"]), (1, 3))
            owner.call("protection.sync", dict(records=[purge(groups["green/frame"])]))
            with database() as db:
                protection.exclude(db, "blue", False)
            blocked = ("black/frame", "green/frame", "blue/frame", "blue/sub/copy")
            self.check_blocked([groups[p]["revision"] for p in blocked])
            red = groups["red/frame"]["revision"]
            with database() as db:
                self.assertIsNotNone(jobs.pose_for_revision(db, red))
            page = gallery.listing(0, 10, semantic=True, reference=red)
            self.assertEqual([item["photo"] for item in page["items"]], [photo])
            self.reject_replays(worker, [lease, pose_lease])
            clear = dict(id=identifier())
            latest = owner.call("protection.clear", clear)
            self.assertEqual(latest["folders"], ["blue"])
            self.assertEqual({r["location"] for r in latest["deletions"]}, {"black/frame", "green/frame"})
            self.assertGreater(latest["cleared"], old["epoch"])
            for claim in (SEMANTIC, POSE):
                self.assertEqual(worker.call("jobs.check", claim)["state"], "disabled")
                self.assertIn(worker.call("jobs.claim", claim)["state"], ("disabled", "waiting"))
            with database() as db:
                self.assertIsNone(jobs.pose_for_revision(db, red))
            self.reject_replays(worker, [lease, pose_lease])
            admin("revoke", worker.call("status")["id"])
            for payload in (lease, pose_lease):
                with self.assertRaisesRegex(DeviceError, "unauthorized"):
                    worker.call("jobs.submit", payload)
            offline = dict(rating, id=identifier(), photo=groups["blue/frame"]["files"][0]["sha256"],
                           after=dict(choices=dict(Mac=3)))
            state = dict(point=point.name, policy=latest, pose=pose, roles=roles, journal=journal, offline=offline,
                         annotations=annotations, ai=ai.name, old=old, clear=clear, leases=[lease, pose_lease],
                         mirror=mirror["cursor"], invite=invite, view=view,
                         reference=hashlib.sha256((self.data / "references/hero.lumaref").read_bytes()).hexdigest())
            (self.cache / "checkpoint").write_text(json.dumps(state))

    def recover(self):
        state = json.loads((self.cache / "checkpoint").read_text())
        started = time.monotonic()
        with self.cluster(self.cache) as (tmp, sock):
            manifest = restore.recover(self.backup / state["point"], tmp, "core", sock)
            with database() as db:
                stats = restore.check_core(db, manifest)
                self.assertEqual(stats["stars"], {"5": 1})
                self.assertEqual(stats["events"], 5)
                self.assertEqual(stats["poses"], 1)
                self.assertEqual(stats["materials"], 1)
                version = db.info.server_version
            ai = restore.recover(self.backup / state["ai"], tmp, "ai", sock)
            self.assertEqual(ai["policy"], manifest["policy"])
            self.assertEqual(manifest["policy"], state["old"]["token"])
            current = state["policy"]
            with database() as db:
                self.assertFalse(jobs.enabled(db))
                self.assertFalse(jobs.enabled(db, jobs.POSE_PROFILE))
                self.assertEqual(protection.sync(db, None, {})["deletions"], state["old"]["deletions"])
                protection.sync(db, None, dict(records=current["deletions"]))
                for folder in current["folders"]:
                    protection.exclude(db, folder, False)
                replayed = protection.clear(db, None, state["clear"])
                for key in ("deletions", "folders", "history", "cleared"):
                    self.assertEqual(replayed[key], current[key])
            reference = tmp / state["point"] / "files/references/hero.lumaref"
            self.assertEqual(hashlib.sha256(reference.read_bytes()).hexdigest(), state["reference"])
            material = json.loads(reference.read_bytes())
            self.assertEqual(set(material), {"entry", "kind", "source", "image", "digest"})
            self.assertEqual((material["kind"], material["source"]), ("立绘", "fixture"))
            with Image.open(io.BytesIO(base64.b64decode(material["image"], validate=True))) as image:
                image.load()
                self.assertEqual((image.format, image.size), ("JPEG", (16, 16)))
            with listener() as service:
                for role in ("owner", "worker"):
                    old = DeviceClient.load(self.cache / role)
                    with self.assertRaisesRegex(DeviceError, "unauthorized"):
                        DeviceClient(service.host, service.port, old.pin, old.token).call("status")
                with self.assertRaisesRegex(DeviceError, "unauthorized"):
                    DeviceClient.pair(service.host, service.port, state["invite"], "old-invite")
                owner = pair(service)
                worker = pair(service, "worker")
                for claim in (SEMANTIC, POSE):
                    self.assertEqual(worker.call("jobs.claim", claim)["state"], "disabled")
                self.reject_replays(worker, state["leases"])
                self.assertEqual(owner.call("library.sync"), {"online": False})
                self.assertFalse(owner.call("protection.ack", state["old"])["accepted"])
                self.assertEqual(owner.call("ratings.sync", dict(edits=[state["offline"]], protection=state["old"])),
                                 {"changed": True})
                stale = dict(profile=jobs.PROFILE, cursor=state["mirror"], token=state["old"]["token"])
                self.assertEqual(owner.call("semantic.sync", stale)["state"], "changed")
                policy = owner.call("protection.sync", dict(token=state["old"]["token"], epoch=state["old"]["epoch"]))
                for key in ("deletions", "folders", "history", "cleared"):
                    self.assertEqual(policy[key], current[key])
                journal = state["journal"]
                self.assertEqual([e["edit"] for e in owner.call("ratings.sync")["events"]], journal)
                ratings_time = time.monotonic() - started
                self.assertEqual(owner.call("poses.sync")["rows"][0]["item"], state["pose"])
                roles = owner.call("cos.sync")["entries"]
                self.assertEqual(roles, state["roles"])
                self.assertIn(material["entry"], roles)
                annotations = [dict(e, source="Mac") for e in state["annotations"]]
                self.assertEqual(owner.call("people.sync")["events"], annotations)
                hits = self.search(owner, state["view"], journal[0])
                query_time = time.monotonic() - started
                self.scan()
                inventory = owner.call("library.sync")
                groups = {g["location"]: g for g in inventory["groups"]}
                self.assertEqual(set(groups), {"red/frame", "blue/frame", "blue/sub/copy", "yellow/frame"})
                with database() as db:
                    for row in groups.values():
                        self.assertIsNone(jobs.pose_for_revision(db, row["revision"]))
                self.assertTrue(owner.call("protection.ack", policy)["accepted"])
                self.assertEqual(owner.call("semantic.sync", dict(stale, token=policy["token"]))["state"], "disabled")
                for _ in range(2):
                    saved = owner.call("ratings.sync", dict(edits=[state["offline"]], protection=policy))
                    self.assertTrue(saved["protected"])
                    self.assertEqual([e["edit"] for e in saved["events"]], journal + [state["offline"]])
                ratings = {r["photo"]: r["rating"]["stars"] for r in gallery.listing(0, 10)["items"]}
                self.assertEqual(ratings[state["offline"]["photo"]], 3)
                sync_time = time.monotonic() - started
                allowed = {"red/frame": 0, "yellow/frame": 1}
                axes = {groups[key]["files"][0]["sha256"]: axis for key, axis in allowed.items()}
                self.empty_queue()
                self.enroll("gemma", len(allowed))
                self.assertEqual(worker.call("jobs.claim", POSE)["state"], "disabled")
                self.reject_replays(worker, state["leases"])
                self.batch(worker, SEMANTIC, axes)
                # Both old leases were outstanding for the still-eligible yellow
                # frame. Neither can fill the new queue or replace a new result.
                self.reject_replays(worker, state["leases"])
                mirror = owner.call("semantic.sync", dict(stale, token=policy["token"], inventory=inventory["cursor"]))
                self.assertTrue(mirror["reset"] and mirror["complete"])
                self.assertEqual({r["location"]: r["vector"] for r in mirror["rows"]},
                                 {path: vector(axis) for path, axis in allowed.items()})
                for path, second in (("red/frame", "yellow/frame"), ("yellow/frame", "red/frame")):
                    page = gallery.listing(0, 10, semantic=True, reference=groups[path]["revision"])
                    self.assertEqual((page["count"], page["coverage"], page["eligible"]), (2, 2, 2))
                    self.assertEqual([r["files"][0]["path"] for r in page["items"]],
                                     [path + ".jpg", second + ".jpg"])
                semantic_time = time.monotonic() - started
                self.enroll("pose", len(allowed))
                self.reject_replays(worker, state["leases"])
                self.batch(worker, POSE, axes)
                self.reject_replays(worker, state["leases"])
                blocked = [row["revision"] for row in policy["deletions"]]
                blocked.extend(groups[p]["revision"] for p in ("blue/frame", "blue/sub/copy"))
                self.check_blocked(blocked)
                projections, subjects = self.check_projections(groups, annotations)
                delta = owner.call("semantic.sync", dict(stale, token=policy["token"],
                                   inventory=inventory["cursor"], cursor=mirror["cursor"]))
                self.assertEqual((delta["reset"], delta["rows"]), (False, []))
                self.assertEqual(owner.call("poses.sync")["rows"][0]["item"], state["pose"])
                self.search(owner, state["view"], journal[0])
                rebuilt_time = time.monotonic() - started
                self.assertEqual(self.fingerprints(), json.loads((self.cache / "originals.json").read_text()))
                print(json.dumps(dict(postgres=version, two_pool=self.mounted, ratings=ratings_time,
                                      filtered_query=query_time, strict_hits=hits,
                                      pending_at_restore=len(saved["events"])-stats["events"],
                                      verified_rescan_and_sync=sync_time, rebuilt_semantic_query=semantic_time,
                                      rebuilt_pose_query=rebuilt_time, rebuilt_poses=projections,
                                      projected_subjects=subjects, projections="synthetic-fixed",
                                      blocked_revisions=len(blocked), stale_leases=len(state["leases"]),
                                      vectors="synthetic-fixed", rebuilt=len(mirror["rows"]),
                                      eligible=len(allowed), core=stats)), flush=True)


def main(action):
    drill = Drill()
    if action == "local":
        with tempfile.TemporaryDirectory() as tmp:
            drill.setup_paths(Path(tmp), False)
            for folder in (drill.photos, drill.data, drill.cache, drill.backup):
                folder.mkdir()
            drill.fixtures()
            drill.seed()
            drill.recover()
        return
    if action not in ("fixtures", "seed", "recover"):
        raise SystemExit("Use test_unraid.sh or local")
    # Kernel tunnel placeholders can exist in an isolated namespace. Reject
    # every active non-loopback interface or non-loopback route (IPv4/IPv6).
    active = [name for _, name in socket.if_nameindex()
              if int((Path("/sys/class/net") / name / "flags").read_text(), 16) & 1]
    drill.assertEqual(active, ["lo"])
    for line in Path("/proc/net/route").read_text().splitlines()[1:]:
        drill.assertEqual(line.split()[0], "lo")
    v6 = Path("/proc/net/ipv6_route")
    if v6.exists():
        for line in v6.read_text().splitlines():
            drill.assertEqual(line.split()[-1], "lo")
    drill.setup_paths(Path("/"), True)
    drill.assertEqual((drill.cache / ".drill").read_text().strip(), os.environ["LUMA_DRILL"])
    if action == "fixtures":
        for path in (drill.data, drill.photos, drill.backup):
            drill.assertFalse(any(path.iterdir()))
    else:
        drill.assertTrue(os.statvfs(drill.photos).f_flag & os.ST_RDONLY)
        if action == "recover":
            drill.assertTrue(os.statvfs(drill.backup).f_flag & os.ST_RDONLY)
            drill.assertFalse(drill.data.exists())
    getattr(drill, action)()


if __name__ == "__main__":
    main(*sys.argv[1:])
