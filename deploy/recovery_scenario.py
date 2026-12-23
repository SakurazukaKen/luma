"""Release check using test_recovery.sh, two socket-only clusters and loopback TLS."""
import base64
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import time
import unittest
from unittest.mock import patch
import uuid

from PIL import Image
import psycopg

import archives
from device_client import DeviceClient, DeviceError
from device_scenario import admin
import device_scenario
import gallery
import ingest
import jobs
from pose_fixture import custom_pose
import protection
import restore
from server import database


@contextmanager
def server():
    service = device_scenario.DeviceIsolation()
    try:
        service.setUp()
        yield service
    finally:
        service.doCleanups()


def pair(service, role):
    return DeviceClient.pair(service.host, service.port, admin("invite", role), role)


def identifier():
    return str(uuid.uuid4()).upper()


class Recovery(unittest.TestCase):
    def setUp(self):
        self.root = Path.home()
        temp = Path(subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip())
        if (self.root.parent != temp or not self.root.name.startswith("luma91.")
                or self.root != Path(os.environ["CFFIXED_USER_HOME"])):
            self.fail("Use test_recovery.sh")
        self.photos = self.root / "originals"
        self.data = self.root / "data"
        self.backup = self.root / "backup"
        self.source = self.root / "source"
        self.scratch = self.root / "scratch"
        self.runtime = Path(os.environ["LUMA_TEST_RUNTIME"])
        for folder in (self.backup, self.source, self.scratch, self.data, self.photos):
            folder.mkdir()
        self.archiver = archives.Archives(self.data, self.backup, lambda: None)
        for folder, name, color in [
                ("allowed", "red", "red"), ("private", "copy", "red"),
                ("private", "blue", "blue"), ("old", "gone", "green"),
                ("allowed", "yellow", "yellow"), ("old", "prior", "black")]:
            (self.photos / folder).mkdir(exist_ok=True)
            Image.new("RGB", (64, 64), color).save(self.photos / folder / (name + ".jpg"))
        (self.data / "references").mkdir()
        Image.new("RGB", (32, 32), "red").save(self.root / "hero.jpg")
        self.original = self.fingerprints()
        self.pose = custom_pose()
        self.cos = [dict(id="hero", name="主角", type="角色"), dict(id="other", name="其他", type="角色")]

    def fingerprints(self):
        return {p.relative_to(self.photos): (p.stat().st_ino, p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).digest())
                for p in self.photos.rglob("*") if p.is_file()}

    def mac(self, mode, service=None):
        args = [self.root / "mac", self.root, mode]
        if service:
            args.extend([str(service.port), self.runtime])
        subprocess.run(args, input=admin("invite", "mac") if service else "", text=True, check=True, timeout=120)

    def scan(self):
        for _ in range(2):
            self.assertTrue(ingest.scan(self.photos, full=True, settle=0))

    def build(self, worker, count, interrupt=False):
        with psycopg.connect(user="bootstrap") as db:
            db.execute("CREATE SCHEMA luma_ai AUTHORIZATION luma")
        with database() as db:
            jobs.install(db)
            jobs.enqueue(db)
            self.assertEqual(jobs.status(db)["waiting"], count)
        if interrupt:
            self.lease = worker.call("jobs.claim", dict(profile=jobs.PROFILE))
            self.assertEqual(self.lease["state"], "leased")
            self.assertEqual(worker.call("jobs.input", dict(self.lease, offset=0))["state"], "ok")
            count -= 1
        config = self.root / "worker"
        worker.save(config)
        subprocess.run([self.runtime / ".venv/bin/python", "-I", "-B", "windows_worker.py",
                        "--experimental", "--device", "cpu", "--model", self.runtime / "model",
                        "--config", config], check=True, timeout=120, stdout=subprocess.DEVNULL)
        with database() as db:
            self.assertEqual(jobs.status(db)["completed"], count)

    def seed(self, service):
        self.scan()
        self.owner = pair(service, "mac")
        self.worker = pair(service, "worker")
        rows = self.owner.call("library.sync")["groups"]
        self.groups = {g["location"]: g for g in rows}
        self.red = self.groups["allowed/red"]["files"][0]["sha256"]
        self.rating = dict(photo=self.red, id=identifier(), field="rating", source="Mac", initial=False,
                           base=[], before=dict(choices={}), after=dict(choices=dict(Mac=5)))
        self.assertEqual(self.owner.call("ratings.sync", dict(edits=[self.rating]))["receipts"][0]["status"], "accepted")
        self.assertTrue(self.owner.call("cos.sync", dict(entries=self.cos))["accepted"])
        self.person = dict(id=identifier(), version=identifier(), person=dict(
            frame=self.red, box=[0, 0, 1, 1], model="", role="primary", session="", look="",
            representative=False, cos=dict(work="", character="hero", costume="")))
        self.assertEqual(self.owner.call("people.sync", dict(edits=[self.person]))["receipts"], ["accepted"])
        self.owner.call("poses.sync", dict(edits=[self.pose]))
        self.prior = self.removal("old/prior")
        self.policy = self.owner.call("protection.sync", dict(records=[self.prior]))
        self.build(self.worker, 4, interrupt=True)
        self.mac("seed", service)

    def removal(self, path):
        row = self.groups[path]
        return dict(id=identifier(), frame=row["files"][0]["sha256"], files=[path.split("/")[-1] + ".jpg"],
                    location=path, action="purge", purgedAt=time.time() - 31 * 86400, revision=row["revision"])

    def rotate(self):
        start = datetime(2025, 1, 1, tzinfo=timezone.utc)
        for day in [0, 31, 59, 66, 73, 80, 90, 97, 104, 105, 106, 107, 108, 109, 110]:
            self.assertIsNone(self.archiver.run("scheduled", start + timedelta(days=day))["alert"])
        # Distinct retained daily / weekly / monthly snapshots, not a count of attempts.
        for scope, days in [("core", [31, 80, 90, 97, 104, 105, 106, 107, 108, 109, 110]),
                            ("ai", [31, 80, 90, 97, 104, 110])]:
            retained = [datetime.fromisoformat(archives.verify(p)["created"]) for p in self.backup.glob(scope + "-*")]
            self.assertEqual(sorted(retained), [start + timedelta(days=d) for d in days])
        now = start + timedelta(days=111)
        self.assertIsNone(self.archiver.run("pre-upgrade", now)["alert"])
        self.core = restore.latest(self.backup, "core")
        self.ai = restore.latest(self.backup, "ai")
        kept = set(self.backup.iterdir())
        offline = self.backup.rename(self.root / "missing")
        self.assertTrue(self.archiver.run("manual", now)["alert"])
        self.assertFalse(self.backup.exists())
        offline.rename(self.backup)
        with patch("shutil.disk_usage", return_value=shutil.disk_usage(self.backup)._replace(free=0)):
            self.assertIn("space", self.archiver.run("manual", now)["alert"])
        self.assertEqual(set(self.backup.iterdir()), kept)
        self.assertIsNone(self.archiver.run("manual", now + timedelta(hours=1))["alert"])
        broken = restore.latest(self.backup, "core")
        (broken / "database.dump").write_bytes(b"truncated")
        with patch.dict(os.environ):
            report = restore.run(self.backup, self.scratch, None)
        self.assertIn("Checksum", report["alert"])
        self.assertNotIn("core", report)
        # A complete post-upgrade dump may still require a newer PostgreSQL.
        # Simulate the incompatible version independently of checksum failure.
        self.assertIsNone(self.archiver.run("manual", now + timedelta(hours=2))["alert"])
        upgraded = restore.latest(self.backup, "core")
        manifest = dict(archives.verify(upgraded), postgres=990000)
        raw = json.dumps(manifest).encode()
        (upgraded / "manifest.json").write_bytes(raw)
        upgraded.rename(self.backup / ("core-" + hashlib.sha256(raw).hexdigest()))
        with patch.dict(os.environ):
            report = restore.run(self.backup, self.scratch, None)
        self.assertIn("Incompatible PostgreSQL", report["alert"])
        self.assertNotIn("core", report)
        self.assertTrue(kept.issubset(self.backup.iterdir()))
        self.assertEqual(archives.verify(self.core)["trigger"], "pre-upgrade")
        archives.verify(self.ai)

    def update_policy(self):
        # These decisions postdate the old archive. Retain a trusted copy outside
        # it and require the same outcome from replay before starting TLS.
        self.gone = self.removal("old/gone")
        self.clear = dict(id=identifier())
        self.owner.call("protection.sync", dict(records=[self.gone]))
        with database() as db:
            protection.exclude(db, "private", False)
        self.current = self.owner.call("protection.clear", self.clear)
        self.assertEqual(self.current["folders"], ["private"])
        self.assertGreater(self.current["cleared"], self.policy["epoch"])
        self.assertEqual({d["location"] for d in self.current["deletions"]}, {"old/prior", "old/gone"})
        admin("revoke", self.worker.call("status")["id"])

    def restore_library(self, socket):
        core = restore.recover(self.core, self.scratch, "core", socket)
        with database() as db:
            result = restore.check_core(db, core)
        self.assertEqual(result["stars"], {"5": 1})
        self.assertEqual(result["poses"], 1)
        packages = list((self.scratch / self.core.name / "files/references").glob("*.lumaref"))
        self.assertEqual(len(packages), 1)
        shutil.copyfile(packages[0], self.root / "restored.lumaref")
        self.assertNotIn(str(self.root).encode(), packages[0].read_bytes())
        recovery = restore.recover(self.ai, self.scratch, "ai", socket)
        self.assertEqual(core["policy"], recovery["policy"])
        with database() as db:
            self.assertFalse(jobs.enabled(db))
            self.assertEqual(protection.sync(db, None, {})["deletions"], self.policy["deletions"])
            protection.sync(db, None, dict(records=[self.gone]))
            for folder in self.current["folders"]:
                protection.exclude(db, folder, False)
            restored = protection.clear(db, None, self.clear)
            for field in ("folders", "history", "deletions", "cleared"):
                self.assertEqual(restored[field], self.current[field])
        page = gallery.listing(0, 10)
        self.assertFalse(page["online"])
        self.assertEqual(page["count"], 3)
        item, = [row for row in page["items"] if row["photo"] == self.red]
        self.assertEqual(item["rating"], dict(stars=5, base=[self.rating["id"]]))
        self.seconds["ratings"] = time.monotonic() - self.start
        result = gallery.listing(0, 10, conditions=dict(include=[dict(stars={"_0": 5, "_1": 5})], exclude=[], any=False))
        self.assertEqual([r["photo"] for r in result["items"]], [self.red])
        self.seconds["filtered_query"] = time.monotonic() - self.start

    def reconnect(self, service):
        for old in [self.worker, self.owner]:
            stale = DeviceClient(service.host, service.port, old.pin, old.token)
            with self.assertRaisesRegex(DeviceError, "unauthorized"):
                stale.call("status")
        owner = pair(service, "mac")
        worker = pair(service, "worker")
        self.assertFalse(owner.call("protection.ack", self.policy)["accepted"])
        self.assertEqual(owner.call("semantic.sync", dict(profile=jobs.PROFILE, token=self.policy["token"]))["state"],
                         "changed")
        events = owner.call("ratings.sync")["events"]
        self.assertEqual([e["edit"] for e in events], [self.rating])
        self.assertEqual(owner.call("cos.sync")["entries"], self.cos)
        self.assertEqual(owner.call("people.sync")["events"], [dict(self.person, source="Mac")])
        self.assertEqual(owner.call("poses.sync")["rows"][0]["item"], self.pose)
        self.assertEqual(worker.call("jobs.claim", dict(profile=jobs.PROFILE))["state"], "disabled")
        self.scan()
        self.mac("reconnect", service)
        self.assertEqual((self.root / "new/verified.jpg").read_bytes(), (self.root / "hero.jpg").read_bytes())
        synced = owner.call("ratings.sync")["events"]
        self.pending = len(synced) - len(events)
        self.assertEqual([e["edit"]["after"]["choices"] for e in synced],
                         [{"Mac": 5}, {"Mac": 3}])
        self.build(worker, 2)
        self.assertEqual(worker.call("jobs.input", dict(self.lease, offset=0))["state"], "stale")
        payload = dict(profile=self.lease["profile"], lease=self.lease["lease"], vector=base64.b64encode(b"\0\0\x80?" + bytes(3068)).decode())
        self.assertEqual(worker.call("jobs.submit", payload)["state"], "stale")
        red, = [r for r in owner.call("library.sync")["groups"] if r["location"] == "allowed/red"]
        page = gallery.listing(0, 10, semantic=True, reference=int(red["revision"]))
        self.assertEqual((page["eligible"], page["coverage"]), (2, 2))
        self.assertEqual([item["files"][0]["path"] for item in page["items"]], ["allowed/red.jpg", "allowed/yellow.jpg"])
        self.seconds["rebuilt_semantic_query"] = time.monotonic() - self.start

    def check_isolation(self, socket, root):
        with psycopg.connect(user="bootstrap") as db:
            self.assertEqual((db.info.host, db.info.dbname), (socket, "luma"))
            self.assertTrue(Path(db.execute("SHOW data_directory").fetchone()[0]).samefile(root / "db"))
            self.assertEqual(db.execute("SHOW listen_addresses").fetchone()[0], "")

    def test_recovery(self):
        with restore.cluster(self.source) as source_socket, server() as service:
            self.check_isolation(source_socket, self.source)
            self.seed(service)
            self.rotate()
            self.update_policy()
        self.mac("offline")
        self.seconds = {}
        self.start = time.monotonic()
        with restore.cluster(self.scratch) as socket:
            self.assertNotEqual(socket, source_socket)
            self.check_isolation(socket, self.scratch)
            self.restore_library(socket)
            with server() as service:
                self.reconnect(service)
        self.assertEqual(self.original, self.fingerprints())
        print(json.dumps(dict(release_check="synthetic", pending_at_restore=self.pending, seconds=self.seconds)))


if __name__ == "__main__":
    unittest.main()
