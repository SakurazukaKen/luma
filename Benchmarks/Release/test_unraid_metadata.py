from pathlib import Path
import subprocess
import sys
import unittest

from unraid_metadata import row


class MetadataReport(unittest.TestCase):
    def test_unmounted_runner_stops_before_web_or_database_startup(self):
        script = Path(__file__).with_name("unraid_metadata.py")
        result = subprocess.run([sys.executable, script, "1000"], env={}, text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Run via unraid_metadata.sh", result.stderr)

    def test_show_first_warm_and_fresh_in_that_order(self):
        def series(first, warm, fresh):
            return dict(first=first, warm=[1000] + [warm] * 19,
                        freshConnection=[fresh] * 19 + [1000])

        data = dict(identities=1000, seedSeconds=0.1234, databaseBaseBytes=8000, databaseBytes=9000,
                    timingsMs=dict(focal=series(1, 2, 3), stars=series(4, 5, 6), rate=series(7, 8, 9)))
        self.assertEqual(row(data), "1000 0.123 8000 9000 1.00/2.00/3.00 4.00/5.00/6.00 7.00/8.00/9.00")

    def test_missing_sample_does_not_report_a_passing_latency(self):
        series = dict(first=2, warm=[1] * 19, freshConnection=[3] * 20)
        data = dict(identities=1000, seedSeconds=1, databaseBaseBytes=8000, databaseBytes=9000,
                    timingsMs=dict(focal=series, stars=series, rate=series))
        with self.assertRaises(ValueError):
            row(data)
