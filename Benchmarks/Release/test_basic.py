"""The public launcher accepts fixed modes only and never echoes private inputs."""
import os
from pathlib import Path
import subprocess
import sys
import unittest


def launch(*args):
    env = dict(os.environ, SAMPLE="/private/unsupported", LUMA_TEST_MODEL="/private/unsupported")
    return subprocess.run([sys.executable, "-IB", Path(__file__).with_name("basic.py"), *args],
                          env=env, capture_output=True, text=True)


class BasicCLI(unittest.TestCase):
    def test_requires_one_explicit_mode_and_never_accepts_paths(self):
        for args in ((), ("--owner",), ("--synthetic", "--owner-local-only"),
                     ("--check-runtime", "private-input"), ("--synthetic-runtime", "private-input"), ("--owner-local-only", "private-input")):
            with self.subTest(args=args):
                result = launch(*args)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, "")
                self.assertEqual(result.stderr, "usage: basic.py --synthetic | --synthetic-runtime | --owner-local-only | --check-synthetic | --check-runtime\n")


    def test_unsafe_invocation_has_only_a_fixed_failure_category(self):
        result = subprocess.run([sys.executable, "-B", Path(__file__).with_name("basic.py"), "--synthetic"],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "Basic benchmark failed (isolation).\n")


@unittest.skipUnless(sys.platform == "darwin", "Requires APFS file clones")
class InputSnapshot(unittest.TestCase):
    def test_only_pinned_regular_files_are_cloned_and_post_run_changes_abort(self):
        from basic import verified_models
        import hashlib
        import tempfile

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root / "models"
            source.mkdir()
            private = root / "secret"
            private.write_bytes(b"synthetic")
            item = source / "weight"
            pinned = {"weight": hashlib.sha256(b"synthetic").hexdigest()}
            for kind in ("link", "hardlink", "wrong-digest"):
                if kind == "link":
                    item.symlink_to(private)
                elif kind == "hardlink":
                    os.link(private, item)
                else:
                    item.write_bytes(b"changed")
                target = root / kind
                target.mkdir()
                with self.subTest(kind=kind), self.assertRaises(ValueError):
                    with verified_models(source, target, pinned):
                        self.fail("Accepted unsafe weights")
                item.unlink()

            item.write_bytes(b"synthetic")
            for kind in ("clean", "swapped-source", "swapped-stage"):
                target = root / kind
                target.mkdir()
                stale = False
                try:
                    with verified_models(source, target, pinned) as size:
                        clone = target / "weight"
                        self.assertEqual(size, 9)
                        self.assertFalse(item.samefile(clone))
                        self.assertEqual(clone.read_bytes(), b"synthetic")
                        if kind != "clean":
                            replacement = root / "replacement"
                            replacement.write_bytes(b"synthetic")
                            replacement.replace(item if kind == "swapped-source" else clone)
                except ValueError:
                    stale = True
                self.assertEqual(stale, kind != "clean")
            self.assertEqual(private.read_bytes(), b"synthetic")


class AggregateReport(unittest.TestCase):
    def test_only_complete_owner_coverage_with_both_models_can_supply_basic_seconds(self):
        from basic import aggregate

        def complete(groups):
            return dict(groups=groups, coverage=dict(metadata=groups, semantic=groups, face=groups, pose=groups),
                        stages={name: dict(seconds=1, peakRSSBytes=10, cpuSeconds=.2, childCPUSeconds=.1,
                                           childPeakRSSBytes=3, indexBytes=size)
                                for name, size in zip(("metadata", "semantic", "face", "pose", "query"),
                                                      (1, 2, 3, 4, 4))},
                        elapsedSeconds=5.1, inputBytes=555, databaseBytes=18, indexBytes=4,
                        withCapture=groups, withFaces=3, faces=4, withBodies=2, withJoints=2, bodies=2, joints=20)

        weights = {"semantic": 12, "face": 7}
        for mode, n, sizes, seconds in (("--synthetic", 20, {}, None), ("--synthetic-runtime", 20, weights, None),
                                        ("--owner-local-only", 1000, weights, 5.1)):
            report = aggregate(complete(n), mode, n, sizes)
            self.assertEqual(report["basicSeconds"], seconds)
            self.assertEqual(report["modelBytes"], sizes)
            self.assertFalse(report["target"])
        cases = [dict(complete(1000), private="private"), dict(complete(1000), faces="private"),
                 dict(complete(1000), elapsedSeconds=float("inf")), complete(20), complete(1000), complete(1000)]
        cases[-2]["coverage"]["pose"] = 999
        cases[-1]["stages"]["pose"]["photo"] = "private"
        for incomplete in cases:
            with self.assertRaises(ValueError):
                aggregate(incomplete, "--owner-local-only", 1000, weights)
        for sizes, verified in (({}, 1000), ({"semantic": 12}, 1000), (weights, 999)):
            with self.assertRaises(ValueError):
                aggregate(complete(1000), "--owner-local-only", verified, sizes)


@unittest.skipUnless(sys.platform == "darwin", "Requires APFS file clones")
class GuardedInputs(unittest.TestCase):
    def setUp(self):
        import hashlib
        import json
        import tempfile

        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.copies = self.root / "copies"
        self.copies.mkdir()
        mac = self.root / "mac"
        mac.mkdir()
        rows = []
        for i in range(20):
            data = str(i).encode()
            (mac / f"{i}.jpg").write_bytes(data)
            rows.append(dict(authorization="synthetic-v1", group=f"G{i}", path=f"mac/{i}.jpg",
                             sha256=hashlib.sha256(data).hexdigest()))
        (self.root / "manifest.json").write_text(json.dumps(rows))
        (self.root / "verification.json").write_text(json.dumps(
            dict(verifiedSHA256=20, unique=dict(group=20, sha256=20, path=20))))

    def test_file_access_time_can_advance_while_checksums_are_verified(self):
        from basic import checked_inputs

        # Real runtime verification takes long enough for a subsequent read to
        # update atime. Reproduce that condition without a sleep or a model.
        for path in self.root.rglob("*"):
            if path.is_file():
                os.utime(path, ns=(1_000_000_000, path.stat().st_mtime_ns))
        with checked_inputs(self.root, self.copies, synthetic=True) as expected:
            self.assertEqual(len(expected), 20)
            self.assertEqual((self.copies / "0019.jpg").read_bytes(), b"19")

    def test_replacement_of_an_anonymous_clone_invalidates_an_otherwise_valid_run(self):
        from basic import checked_inputs

        entered = False
        with self.assertRaises(ValueError):
            with checked_inputs(self.root, self.copies, synthetic=True) as expected:
                entered = True
                self.assertEqual(len(expected), 20)
                replacement = self.root / "replacement"
                replacement.write_bytes(b"0")
                replacement.replace(self.copies / "0000.jpg")
        self.assertTrue(entered)


@unittest.skipUnless(sys.platform == "darwin", "Requires the Mac uv layout")
class RuntimeInterpreter(unittest.TestCase):
    def test_the_virtualenv_python_link_cannot_redirect_to_an_unrelated_executable(self):
        from basic import runtime_python
        import tempfile

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            venv = root / "env/.venv"
            python = venv / "bin/python"
            python.parent.mkdir(parents=True)
            target = root / "uv/cpython-3.11.13-macos-aarch64-none/bin/python3.11"
            target.parent.mkdir(parents=True)
            target.write_bytes(b"synthetic")
            target.chmod(0o700)
            link = root / "uv/cpython-3.11-macos-aarch64-none"
            link.symlink_to(target.parents[1])
            python.symlink_to(link / "bin/python3.11")
            self.assertEqual(runtime_python(venv, target.parents[1]), python)
            python.unlink()
            python.symlink_to("/usr/bin/true")
            with self.assertRaises(ValueError):
                runtime_python(venv, target.parents[1])
