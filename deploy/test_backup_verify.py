import base64
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid

import backup_verify


class BackupReadback(unittest.TestCase):
    def setUp(self):
        space = tempfile.TemporaryDirectory()
        self.addCleanup(space.cleanup)
        self.root = Path(space.name)
        self.day = self.root / "2025" / "2025-12-31"
        self.day.mkdir(parents=True)
        self.files = {"A.ARW": b"a" * 2_200_000, "A.jpg": b"jpg", "A.xmp": b"edits"}
        for name, body in self.files.items():
            (self.day / name).write_bytes(body)
        marker = ".luma-transfer-" + hashlib.sha256(b"a").hexdigest()[:32]
        self.marker = self.day / marker
        self.record = dict(complete=False, files=list(self.files), attempt=str(uuid.uuid4()))
        self.payload = dict(day=self.day.name, marker=marker,
                            files={name: base64.b64encode(hashlib.sha256(body).digest()).decode()
                                   for name, body in self.files.items()})
        self.write_marker()

    def write_marker(self):
        data = json.dumps(self.record).encode()
        self.marker.write_bytes(data)
        self.payload["challenge"] = hashlib.sha256(data).hexdigest()

    def readback(self):
        return backup_verify._verify(self.root, self.payload, {"arw", "jpg", "xmp"})

    def test_read_all_members_even_for_unchanged_size(self):
        self.assertTrue(self.readback())
        (self.day / "A.jpg").write_bytes(b"bad")
        self.assertFalse(self.readback())

    def test_batch_sequential_partial_success_and_volume_offline(self):
        identity = self.root.stat()
        class Database:
            online = True
            commits = 0
            def execute(self, sql, args=None):
                self.volume = "nas_volume" in sql
                return self
            def fetchone(self):
                return ((identity.st_dev, identity.st_ino) if self.volume else (1,)) if self.online else None
            def commit(self):
                self.commits += 1
        db = Database()
        payload = {"groups": [dict(self.payload, challenge="stale"), self.payload]}
        with patch.object(backup_verify, "Path", return_value=self.root), \
             patch.object(backup_verify.os, "statvfs") as volume:
            volume.return_value.f_flag = backup_verify.os.ST_RDONLY
            def request():
                return backup_verify.verify_batch(db, "mac", payload, {"arw", "jpg", "xmp"})
            result = request()
            self.assertEqual(db.commits, 1)
            self.assertEqual(result["groups"][0]["state"], "fallback")
            self.assertEqual(result["groups"][1]["challenge"], self.payload["challenge"])
            db.online = False
            self.assertEqual(request()["reason"], "offline")
            payload["groups"] *= 5
            self.assertEqual(request()["reason"], "invalid")

    def test_require_current_pending_attempt_and_whole_group(self):
        self.payload["challenge"] = "stale"
        self.assertFalse(self.readback())
        self.record["complete"] = True
        self.write_marker()
        self.assertFalse(self.readback())
        self.record["complete"] = False
        self.write_marker()
        del self.payload["files"]["A.xmp"]
        self.assertFalse(self.readback())

    def test_decline_links_and_large_groups(self):
        with patch.object(backup_verify, "_MAX_BYTES", 1024):
            self.assertFalse(self.readback())
        path = self.day / "A.jpg"
        path.rename(self.root / "outside")
        path.symlink_to(self.root / "outside")
        with self.assertRaises(OSError):
            self.readback()

    def test_release_device_lock_before_read_and_recheck_authorization(self):
        events = []
        identity = self.root.stat()

        class Database:
            def execute(self, sql, args=None):
                events.append("volume" if "nas_volume" in sql else "authorized")
                return self

            def fetchone(self):
                return (identity.st_dev, identity.st_ino) if events[-1] == "volume" else None

            def commit(self):
                events.append("commit")

        def verify(*args):
            events.append("read")
            return True

        with patch.object(backup_verify, "Path", return_value=self.root), \
             patch.object(backup_verify.os, "statvfs") as volume, \
             patch.object(backup_verify, "_verify", side_effect=verify):
            volume.return_value.f_flag = backup_verify.os.ST_RDONLY
            result = backup_verify.verify(Database(), "mac", self.payload, set())
        self.assertEqual(result, {"state": "fallback"})
        self.assertEqual(events, ["volume", "commit", "read", "authorized"])


    def test_sample_offsets_and_short_boundary(self):
        data = bytes(range(251)) * 4200
        path = self.day / "A.ARW"
        path.write_bytes(data[:1048577])
        with path.open("rb") as f:
            self.assertEqual(backup_verify._sample(f.fileno(), 1048577),
                             "9VQ4eRS/HBZYgklPv5Tn9guHVkFRPjPIsE0FQ0rFYN8=")
            size = 3 * 65536
            self.assertEqual(backup_verify._sample(f.fileno(), size),
                             base64.b64encode(hashlib.sha256(data[:size]).digest()).decode())
            with self.assertRaises(OSError):
                backup_verify._sample(f.fileno(), 2000000)

    def test_cache_lookup_reads_only_database(self):
        location = "2025/2025-12-31/a"
        class DB:
            calls = 0
            rows = []
            def execute(self, query, args):
                assert args == ([location],)
                self.calls += 1
                return self.rows
        db = DB()
        stamps = {name: list(backup_verify._stamp((self.day / name).stat())) for name in self.files}
        for name, stamp in stamps.items():
            digest = self.payload["files"][name]
            db.rows.append([location, stamps, 3, location[:-1]+name, digest, stamp[2], stamp, digest])
        def query():
            with patch.object(backup_verify, "Path", side_effect=AssertionError), \
                 patch.object(backup_verify, "os", spec=[]):
                return backup_verify.cached_samples(db, "mac", {"locations": [location]})
        hit = query()
        self.assertEqual(db.calls, 1)
        self.assertEqual(len(hit["groups"][location]), 3)
        self.assertEqual(hit["missing"], [])
        db.rows[-1][-2] = None
        self.assertEqual(query(), {"state":"ok", "groups":{}, "missing":[location]})
        db.rows.pop()
        self.assertEqual(query(), {"state":"ok", "groups":{}, "missing":[]})
        self.assertEqual(backup_verify.cached_samples(db, "mac", {"locations":[location]*129})["state"], "invalid")

    def test_archive_samples_are_lazy_versioned_and_scoped(self):
        location = "2025/2025-12-31/a"
        items = [dict(path=location[:-1] + name, sha256=self.payload["files"][name], size=len(body))
                 for name, body in self.files.items()]
        stamps = {name: list(backup_verify._stamp((self.day / name).stat())) for name in self.files}
        volume = self.root.stat()

        class Database:
            cache = {}
            authorized = True
            online = True
            writes = 0

            def execute(self, sql, args=None):
                if "nas_volume" in sql:
                    self.row = (volume.st_dev, volume.st_ino) if self.online else None
                elif "nas_groups" in sql:
                    assert args == ([location],)
                elif "devices" in sql:
                    self.row = (1,) if self.authorized else None
                elif "file_samples_v1" in sql:
                    self.paths, = args
                    return [(key, *self.cache[key]) for key in self.paths if key in self.cache]
                else:
                    raise AssertionError(sql)
                return self

            def fetchone(self):
                return self.row

            def fetchall(self):
                return [(location, items, stamps)]

            def commit(self):
                pass

            def cursor(self):
                from contextlib import nullcontext
                return nullcontext(self)

            def executemany(self, sql, updates):
                self.writes += 1
                for path, digest, stamp, value in updates:
                    self.cache[path] = (digest, json.loads(stamp), value)

        db = Database()
        with patch.object(backup_verify, "Path", return_value=self.root), \
             patch.object(backup_verify.os, "statvfs") as fs, \
             patch.object(backup_verify.os, "pread", wraps=os.pread) as read:
            fs.return_value.f_flag = os.ST_RDONLY
            def request(n=1):
                return backup_verify.samples(db, "mac", {"locations": [location] * n})
            self.assertEqual(request(17)["state"], "invalid")
            cold = request()
            self.assertEqual(len(cold["groups"][location]), 3)
            self.assertEqual(sum(call.args[1] for call in read.call_args_list), 196608 + 3 + 5)
            read.reset_mock()
            self.assertEqual(request(), cold)
            self.assertEqual(db.writes, 1)
            read.assert_not_called()
            db.authorized = False
            self.assertEqual(request()["state"], "changed")
            db.authorized = True
            old = self.day / "A.jpg"
            before = old.stat()
            old.write_bytes(b"bad")
            os.utime(old, ns=(before.st_atime_ns, before.st_mtime_ns))
            self.assertFalse(request()["groups"])
            old.unlink()
            old.symlink_to(self.day / "A.xmp")
            self.assertFalse(request()["groups"])
            read.assert_not_called()
            db.online = False
            self.assertEqual(request()["state"], "offline")


if __name__ == "__main__":
    unittest.main()
