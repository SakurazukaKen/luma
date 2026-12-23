import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


def benchmark(*args, **overrides):
    # An inherited libpq service, host or port must never select a database.
    env = dict(os.environ, PGSERVICE="do-not-use", PGPORT="invalid", PGHOSTADDR="invalid", **overrides)
    return subprocess.run([sys.executable, "-IB", Path(__file__).with_name("cache.py"), *args],
                          env=env, capture_output=True, text=True)


class Cache(unittest.TestCase):
    def test_requires_explicit_mode_and_never_accepts_a_source_path(self):
        for args in ((), ("--owner",), ("--owner-local-only", "private-input")):
            with self.subTest(args=args):
                result = benchmark(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("--synthetic", result.stderr)
                self.assertNotIn("private-input", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_dependency_error_never_echoes_paths_or_private_data(self):
        result = benchmark("--synthetic", PATH="/private/missing")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertNotIn("Traceback", result.stderr)
        self.assertNotIn("/private", result.stderr)


class AcceptanceManifest(unittest.TestCase):
    def setUp(self):
        self.rows = [dict(path=f"mac/p{i}.jpg", authorization="owner-local-only",
                          sha256=f"{i:064x}", group=f"G{i}") for i in range(1000)]
        self.verification = dict(verifiedSHA256=1000, unique=dict(group=1000, path=1000, sha256=1000))

    def test_only_the_verified_local_jpeg_set_is_eligible(self):
        from cache_sample import validate

        validate(self.rows, self.verification)
        for invalid in ({"authorization": "synthetic-v1"}, {"path": "other/a.jpg"},
                        {"path": "mac/../secret.jpg"}, {"path": "/mac/a.jpg"},
                        {"path": "mac//a.jpg"}, {"path": "mac/./a.jpg"},
                        {"path": "mac/a.nef"}, {"path": "mac/p1.jpg"},
                        {"sha256": "z" * 64}, {"sha256": self.rows[1]["sha256"]},
                        {"group": self.rows[1]["group"]}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                validate([dict(self.rows[0], **invalid), *self.rows[1:]], self.verification)
        with self.assertRaises(ValueError):
            validate(self.rows[:-1], self.verification)
        with self.assertRaises(ValueError):
            validate(self.rows, dict(self.verification, verifiedSHA256=999))

    def test_refuses_linked_or_substituted_input(self):
        from cache_sample import verified_copies

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            mac, target = root / "mac", root / "staged"
            mac.mkdir()
            target.mkdir()
            # Link targets match the manifest. A digest check alone cannot reject them.
            self.rows[0]["sha256"] = hashlib.sha256(b"private").hexdigest()
            (root / "manifest.json").write_text(json.dumps(self.rows))
            (root / "verification.json").write_text(json.dumps(self.verification))
            original = root / "input"
            original.write_bytes(b"private")
            sample = mac / "p0.jpg"
            for link in ("symlink", "hardlink", "substituted"):
                if link == "symlink":
                    sample.symlink_to(original)
                elif link == "hardlink":
                    os.link(original, sample)
                else:
                    sample.write_bytes(b"substituted")
                with self.subTest(link=link), self.assertRaises(ValueError):
                    with verified_copies(root, target):
                        self.fail("Unverified input was accepted")
                self.assertEqual(list(target.iterdir()), [])
                sample.unlink()
            self.assertEqual(original.read_bytes(), b"private")

    def test_conflicting_authorization_keys_cannot_override_each_other(self):
        from cache_sample import verified_copies

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            destination = root / "copies"
            destination.mkdir()
            rows = json.dumps(self.rows).replace('"authorization"', '"authorization":"denied","authorization"', 1)
            (root / "manifest.json").write_text(rows)
            (root / "verification.json").write_text(json.dumps(self.verification))
            with self.assertRaises(ValueError):
                with verified_copies(root, destination):
                    self.fail("Ambiguous manifest was accepted")
