"""Only run via test_archives.sh, in its isolated temporary cluster."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
import os
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from archives import Archives, verify, check_pool
from server import database


class Backup(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not os.environ["PGHOST"].startswith("/tmp/luma46."):
            raise RuntimeError("Run via test_archives.sh")
        with database() as db:
            db.execute("""
                CREATE TABLE public.devices(token text);
                INSERT INTO public.devices VALUES ('untrusted-old-token');
                CREATE TABLE public.device_identity(pin text);
                INSERT INTO public.device_identity VALUES ('previous-listener-fingerprint');
                CREATE TABLE public.journal(event text);
                INSERT INTO public.journal VALUES ('rating-5'), ('purge-42');
                CREATE TABLE luma_ai.results(model text);
                INSERT INTO luma_ai.results VALUES ('expensive-feature');
                CREATE TABLE luma_cache.preview(name text);
                INSERT INTO luma_cache.preview VALUES ('temporary-preview');
            """)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.data = root / 'ssd'
        self.hdd = root / 'hdd'
        self.hdd.mkdir()
        for name in ('references/角色.jpg', 'poses/pose.json', 'config/library.json',
                     'cache/preview.jpg', 'devices/identity.pem'):
            file = self.data / name
            file.parent.mkdir(parents=True)
            file.write_bytes(b'example')
        self.now = datetime(2026, 1, 4, 1, tzinfo=timezone.utc)
        self.store = Archives(self.data, self.hdd, check_mount=lambda: None)

    def test_daily_core_snapshot_has_only_committed_work_and_selected_assets(self):
        with database() as db:
            db.execute("INSERT INTO public.journal VALUES ('pending-change')")
            report = self.store.run('manual', self.now)
        self.assertIsNone(report['alert'], report)
        point, = self.hdd.glob("core-*")
        manifest = verify(point)
        self.assertEqual(set(manifest['files']), {'database.dump', 'files/references/角色.jpg',
                                                  'files/poses/pose.json', 'files/config/library.json'})
        self.assertEqual((point / 'files/references/角色.jpg').read_bytes(), b'example')
        sql = subprocess.check_output(['pg_restore', '-f', '-', point/'database.dump'])
        self.assertIn(b'rating-5', sql)
        self.assertIn(b'purge-42', sql)
        for excluded in (b'expensive-feature', b'temporary-preview', b'pending-change', b'untrusted-old-token',
                         b'previous-listener-fingerprint'):
            self.assertNotIn(excluded, sql)

    def test_scheduler_catches_up_once_per_utc_day_and_iso_week(self):
        for days in [0, 0, 1, 2, 2]:
            report = self.store.run('scheduled', self.now + timedelta(days=days))
            self.assertIsNone(report['alert'], report)
        self.assertEqual(len(list(self.hdd.glob('core-*'))), 3)
        ai = list(self.hdd.glob('ai-*'))
        self.assertEqual(len(ai), 2)  # Sunday, Monday
        self.assertEqual(set(verify(ai[0])['files']), {'database.dump'})
        sql = subprocess.check_output(['pg_restore', '-f', '-', ai[0]/'database.dump'])
        self.assertIn(b'expensive-feature', sql)
        self.assertNotIn(b'rating-5', sql)
        self.assertNotIn(b'temporary-preview', sql)

    def test_four_months_share_retention_slots_and_bound_extra_snapshots(self):
        for month, day in [(1, 5), (2, 2), (3, 2), (3, 23), (3, 30), (4, 6), (4, 12),
                           (4, 13), (4, 14), (4, 15), (4, 16), (4, 17), (4, 18), (4, 19)]:
            now = self.now.replace(month=month, day=day)
            self.store.run('scheduled', now)
        for trigger in ('manual', 'pre-upgrade'):
            for n in range(4):
                self.store.run(trigger, now + timedelta(hours=n))
        dates = {}
        for point in self.hdd.iterdir():
            m = verify(point)
            dates.setdefault((m['scope'], m['trigger']), []).append(m['created'][5:10])
        self.assertEqual(sorted(dates['core', 'scheduled']),
                         ['02-02', '03-23', '03-30', '04-12', '04-13', '04-14',
                          '04-15', '04-16', '04-17', '04-18', '04-19'])
        self.assertEqual(sorted(dates['ai', 'scheduled']),
                         ['02-02', '03-23', '03-30', '04-06', '04-13'])
        self.assertEqual(len(dates['core', 'manual']), 2)
        self.assertEqual(len(dates['core', 'pre-upgrade']), 2)

    def test_failed_backup_preserves_both_good_points_and_reports_gap_after_restart(self):
        for h in (0, 1):
            self.store.run('manual', self.now + timedelta(hours=h))
        original = set(self.hdd.iterdir())
        self.assertEqual(len(original), 2)
        later = self.now + timedelta(hours=27)

        def failure():
            result = self.store.run('manual', later)
            self.assertTrue(result['alert'])
            status = Archives(self.data, self.hdd, check_mount=lambda: None).status(later)
            self.assertEqual(status['alert'], result['alert'])
            self.assertEqual(status['gap_seconds']['core'], 26 * 3600)
            self.assertEqual(set(self.hdd.iterdir()), original)
            for point in original:
                verify(point)
            return result['alert']

        offline = self.hdd.rename(self.hdd.with_suffix('.offline'))
        self.assertTrue(self.store.run('manual', later)['alert'])
        self.assertFalse(self.hdd.exists())
        self.assertFalse(list(self.data.rglob('*.dump')))
        offline.rename(self.hdd)
        with patch('shutil.disk_usage', return_value=type('Disk', (), {'free': 0})):
            self.assertIn('space', failure())
        self.hdd.chmod(0o500)
        try:
            self.assertIn('Permission', failure())
        finally:
            self.hdd.chmod(0o700)
        tool = self.data / 'pg_dump'
        tool.write_text('#!/bin/sh\nprintf truncated')
        tool.chmod(0o700)
        with patch.dict(os.environ, PATH=str(self.data) + ':' + os.environ['PATH']):
            self.assertIn('pg_restore', failure())

    def test_damaged_or_linked_assets_cannot_replace_good_points(self):
        self.store.run('manual', self.now)
        good, = self.hdd.iterdir()
        self.assertEqual(good.stat().st_mode & 0o077, 0)
        source = self.data / 'references/角色.jpg'
        source.unlink()
        source.symlink_to(self.data / 'devices/identity.pem')
        self.assertIn('link', self.store.run('manual', self.now + timedelta(hours=1))['alert'])
        self.assertEqual(list(self.hdd.iterdir()), [good])
        verify(good)
        (good / 'files/poses/pose.json').write_bytes(b'damaged')
        with self.assertRaisesRegex(ValueError, 'Checksum mismatch'):
            verify(good)

    def test_an_existing_directory_on_the_ssd_is_never_a_backup_pool(self):
        marker = self.hdd / '.luma-backup'
        marker.touch()
        with self.assertRaisesRegex(OSError, 'separate HDD'):
            check_pool(self.hdd, [self.data])
        self.assertEqual(list(self.hdd.iterdir()), [marker])

    def test_stopped_schedule_alerts_even_if_last_export_succeeded(self):
        self.store.run('scheduled', self.now)
        report = self.store.status(self.now + timedelta(hours=25))
        self.assertIn('stale', report['alert'])


if __name__ == '__main__':
    unittest.main()
