"""Explicit, isolated Mac integration check. No external model or private input."""
import json
import unittest

from test_basic import launch


class SyntheticRun(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.result = launch("--synthetic")

    def test_reopens_the_same_twenty_groups_in_all_four_indexes(self):
        result = self.result
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        report = json.loads(result.stdout)
        self.assertTrue(report["synthetic"])
        self.assertFalse(report["externalModels"])
        self.assertFalse(report["target"])
        self.assertIsNone(report["basicSeconds"])
        self.assertEqual(report["verifiedBeforeAndAfter"], 20)
        self.assertEqual(report["groups"], 20)
        self.assertEqual(report["coverage"], dict(metadata=20, semantic=20, face=20, pose=20))
        self.assertEqual(report["withCapture"], 20)
        self.assertEqual(report["faces"], 0)
        self.assertEqual(report["bodies"], 0)
        self.assertEqual(report["joints"], 0)
        self.assertNotRegex(result.stdout, r"(?i)synthetic camera|\.jpg|[a-f0-9]{64}|/private/")

    def test_serial_measurement_accounts_for_both_workers_and_persistent_storage(self):
        report = json.loads(self.result.stdout)
        self.assertGreater(report["inputBytes"], 0)
        self.assertGreater(report["databaseBytes"], 0)
        self.assertLess(report["stages"]["metadata"]["indexBytes"], report["stages"]["semantic"]["indexBytes"])
        self.assertEqual(report["indexBytes"], report["stages"]["query"]["indexBytes"])
        self.assertGreater(report["indexBytes"], report["stages"]["semantic"]["indexBytes"])
        phases = report["stages"]
        self.assertEqual(set(phases), {"metadata", "semantic", "face", "pose", "query"})
        seconds = sum(stage["seconds"] for stage in phases.values())
        self.assertGreaterEqual(report["elapsedSeconds"], seconds)
        for name, phase in phases.items():
            self.assertGreater(phase["seconds"], 0)
            self.assertGreater(phase["cpuSeconds"], 0)
            self.assertGreater(phase["peakRSSBytes"], 0)
            if name in ("semantic", "face"):
                self.assertGreater(phase["childCPUSeconds"], 0)
                self.assertGreater(phase["childPeakRSSBytes"], 0)


class ArchiveStartup(unittest.TestCase):
    def test_synthetic_preflight_validates_the_archive_without_timing_or_private_data(self):
        result = launch("--check-synthetic")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(json.loads(result.stdout), dict(verifiedBeforeAndAfter=20, synthetic=True,
                                                         externalModels=False, preflight=True))

    def test_a_partial_archive_reports_the_missing_dependency_instead_of_a_private_path(self):
        from pathlib import Path
        import shutil
        import subprocess
        import sys
        import tempfile

        here = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as directory:
            release = Path(directory) / "src/Benchmarks/Release"
            release.mkdir(parents=True)
            for name in ("basic.py", "cache.py", "basic_fixture.py"):
                shutil.copyfile(here / name, release / name)
            result = subprocess.run([sys.executable, "-IB", "basic.py", "--check-synthetic"],
                                    cwd=release, capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout, "")
            self.assertEqual(result.stderr, "Basic benchmark failed (python-dependencies).\n")
