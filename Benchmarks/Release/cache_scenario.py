"""Explicit integration check. No sample input or existing services required."""
import json
import unittest

from test_cache import benchmark


class SyntheticRun(unittest.TestCase):
    def test_disposable_ingest_and_both_renditions(self):
        result = benchmark("--synthetic")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        report = json.loads(result.stdout)
        self.assertTrue(report["synthetic"])
        self.assertEqual(report["verifiedBeforeAndAfter"], 20)
        self.assertEqual(report["withCapture"], 20)
        self.assertEqual((report["groups"], report["copies"]), (20, 20))
        self.assertGreater(report["databaseBytes"], report["emptyBytes"])
        self.assertGreater(report["emptyDumpBytes"], 0)
        self.assertGreater(report["dumpBytes"], report["emptyDumpBytes"])
        for field in ("coldScan", "incrementalScan", "fullScan"):
            self.assertGreater(report[field]["seconds"], 0)
        for kind, edge in (("thumb", 480), ("preview", 2560)):
            cache = report[kind]
            self.assertEqual(cache["longEdge"], edge)
            self.assertEqual(cache["files"], 20)
            self.assertGreater(cache["bytes"], 0)
            for phase in ("cold", "hot"):
                self.assertGreater(cache[phase]["p95Ms"], 0)
                self.assertGreater(cache[phase]["cpuSeconds"], 0)
                self.assertGreater(cache[phase]["peakRSSBytes"], 0)
        self.assertNotRegex(result.stdout, r"(?i)synthetic camera|\.jpg|[a-f0-9]{64}|/private/")


class OwnerFixture(unittest.TestCase):
    def test_separate_copies_and_post_run_verification(self):
        import hashlib
        from pathlib import Path
        import tempfile

        from PIL import Image
        from cache_sample import verified_copies

        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch).resolve()
            source, target = root / "fixture", root / "copies"
            folder = source / "mac" / "private"
            folder.mkdir(parents=True)
            target.mkdir()
            rows = []
            image = Image.new("RGB", (32, 32))
            for i in range(1000):
                item = folder / f"secret-{i}.jpg"
                exif = Image.Exif()
                exif[272] = f"Synthetic camera {i}"
                image.save(item, exif=exif)
                rows.append(dict(path=str(item.relative_to(source)), group=f"S{i}",
                                 sha256=hashlib.sha256(item.read_bytes()).hexdigest(),
                                 authorization="owner-local-only"))
            (source / "manifest.json").write_text(json.dumps(rows))
            verification = dict(verifiedSHA256=1000, unique=dict(group=1000, path=1000, sha256=1000))
            (source / "verification.json").write_text(json.dumps(verification))

            entered = False
            with self.assertRaises(ValueError):
                with verified_copies(source, target):
                    entered = True
                    self.assertEqual(len(list(target.iterdir())), 1000)
                    staged = target / "0999.jpg"
                    self.assertEqual(staged.read_bytes(), item.read_bytes())
                    self.assertFalse(staged.samefile(item))
                    item.write_bytes(b"fixture changed")
            self.assertTrue(entered)
