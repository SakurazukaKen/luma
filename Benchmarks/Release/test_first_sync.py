from pathlib import Path
import subprocess
import sys
import unittest


class FirstSync(unittest.TestCase):
    def test_invocation_outside_disposable_library_is_refused(self):
        runner = Path(__file__).with_name("first_sync.py")
        result = subprocess.run([sys.executable, runner, "1000"], env={}, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("deploy/test_web.sh first-sync", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_unsupported_tier_stops_before_starting_postgres(self):
        deploy = Path(__file__).resolve().parents[2] / "deploy"
        result = subprocess.run(["/bin/sh", deploy / "test_web.sh", "first-sync", "2000"],
                                env={"PATH": "/nonexistent"},
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("1000|10000|300000|500000", result.stderr)
