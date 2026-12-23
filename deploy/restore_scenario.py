"""Exercise the operator command against test_archives.sh's synthetic backups."""
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

from archives import Archives
import ingest
import jobs
import people
import restore
import ratings
import protection
import poses
from pose_fixture import custom_pose
from server import database


class Drill(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not os.environ['PGHOST'].startswith('/tmp/luma46.'):
            raise RuntimeError("Run via test_archives.sh")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'image.JPG').write_bytes(b'example')
            for _ in range(2):
                ingest.scan(root, settle=0)
        with database() as db:
            ratings.install(db)
            poses.install(db)
            poses.save(db, custom_pose())
            db.execute("CREATE TABLE public.asset_references(path text, sha256 text)")
            db.execute("INSERT INTO public.asset_references VALUES ('poses/pose.json', %s)",
                       (hashlib.sha256(b'{}').hexdigest(),))
            cls.photo = ingest.page(db)['groups'][0]['files'][0]['sha256']
            cls.first = cls.rate(db, 3)
            cls.second = cls.rate(db, 5, cls.first)

    @classmethod
    def rate(cls, db, stars, *parents):
        edit = dict(photo=cls.photo, id=str(uuid.uuid4()).upper(), field='rating',
                    source='Mac', initial=False, base=list(parents),
                    before=dict(choices={}), after=dict(choices=dict(Mac=stars)))
        assert ratings.submit(db, 'test', edit) == 'accepted'
        return edit['id']

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.backup = self.root / 'backup'
        self.backup.mkdir()
        self.cache = self.root / 'cache'
        self.cache.mkdir()
        (self.root / 'poses').mkdir()
        (self.root / 'poses/pose.json').write_bytes(b'{}')
        self.store = Archives(self.root, self.backup, check_mount=lambda: None)

    def archive(self):
        with database() as db:
            self.rate(db, 1, self.second)
            result = self.store.run('scheduled', datetime.now(timezone.utc))
            db.rollback()
        self.assertIsNone(result['alert'], result)
        self.core, = self.backup.glob('core-*')

    def test_core_recovers_the_last_manual_pose_decision_for_each_person(self):
        def uid():
            return str(uuid.uuid4()).upper()

        with database() as db:
            people.install(db)
            edits = []
            for x, tags in ((0, ["扶帽", "坐姿"]), (.5, [])):
                subject = uid()
                person = dict(frame=self.photo, box=[x, 0, x+.5, 1], model="", role="primary",
                              look="", session="", representative=False)
                base = dict(id=subject, version=uid(), person=person)
                colors = dict(subject=subject, hair=["银", "粉"], clothing=["蓝"], iris=["红", "金"])
                edit = dict(id=subject, base=base["version"], version=uid(),
                            person=dict(person, colors=colors, pose=dict(subject=subject, tags=tags)))
                self.assertEqual(people.submit(db, "Mac", base), "accepted")
                self.assertEqual(people.submit(db, "Web", edit), "accepted")
                edits.append(edit)
                if x:
                    withdrawn = dict(id=subject, base=edit["version"], version=uid(),
                                     person=dict(edit["person"], colors=dict(subject=subject)))
                    self.assertEqual(people.submit(db, "Web", withdrawn), "accepted")
                    edits.append(withdrawn)
        self.archive()
        with patch.dict(os.environ), restore.cluster(self.cache) as socket:
            manifest = restore.recover(self.core, self.cache, 'core', socket)
            with database() as db:
                restore.check_core(db, manifest)
                restored = people.sync(db, None, {})["events"]
                self.assertEqual([e for e in restored if "pose" in e.get("person", {})],
                                 [dict(edit, source="Web") for edit in edits])

    def test_restored_job_snapshot_cannot_be_claimed_or_queried_even_with_matching_policy(self):
        with database() as db:
            for profile in (jobs.PROFILE, jobs.POSE_PROFILE):
                jobs.install(db, profile)
                jobs.enqueue(db, profile)
                self.assertTrue(jobs.enabled(db, profile))
        self.archive()
        ai, = self.backup.glob('ai-*')
        with patch.dict(os.environ), restore.cluster(self.cache) as socket:
            manifest = restore.recover(self.core, self.cache, 'core', socket)
            with database() as db:
                restore.check_core(db, manifest)
            restore.recover(ai, self.cache, 'ai', socket)
            with database() as db:
                for profile in (jobs.PROFILE, jobs.POSE_PROFILE):
                    self.assertFalse(jobs.enabled(db, profile))
                    self.assertEqual(jobs.claim(db, None, dict(profile=profile, backend="mac"))['state'], 'disabled')
                self.assertIsNone(jobs.pose_for_revision(db, 1))
            # A later core backup of this recovered library must not carry
            # the old AI index, grants or interrupted leases along with it.
            result = self.store.run("manual", datetime.now(timezone.utc))
            self.assertIsNone(result["alert"])
            next_core = restore.latest(self.backup, "core")
            self.assertNotEqual(next_core, self.core)
            contents = subprocess.check_output(["pg_restore", "--list", next_core / "database.dump"])
            self.assertNotIn(b"luma_quarantine", contents)

    def test_checksum_alone_cannot_validate_changed_file_references(self):
        (self.root / 'poses/pose.json').write_bytes(b'wrong pose')
        self.archive()
        report = self.command(success=False)
        self.assertIn('reference', report['alert'])
        self.assertNotIn('core', report)

    def test_portable_material_must_match_the_restored_catalog_entry(self):
        hero = dict(id="hero", type="角色", name="主角")
        with database() as db:
            people.install(db)
            self.assertTrue(people.cos_sync(db, None, dict(entries=[hero]))["accepted"])
        # A valid 1-pixel PNG in the Codable CosMaterial format. The external
        # HDD checksum covers the wrong association, so it alone cannot help.
        image = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        digest = base64.b64encode(hashlib.sha256(base64.b64decode(image)).digest()).decode()
        asset = dict(entry=dict(hero, name="他人"), kind="立绘", source="fixture", image=image, digest=digest)
        folder = self.root / "references"
        folder.mkdir()
        (folder / "hero.lumaref").write_text(json.dumps(asset))
        self.archive()
        report = self.command(success=False)
        self.assertIn("lumaref", report["alert"])
        self.assertNotIn("core", report)

    def test_reject_incompatible_versions_and_extensions_even_if_manifest_hash_matches(self):
        self.archive()
        original = json.loads((self.core / 'manifest.json').read_bytes())
        for change, reason in [(dict(postgres=990000), 'PostgreSQL'),
                               (dict(extensions={'plpgsql': 'old'}), 'extensions')]:
            raw = json.dumps(dict(original, **change)).encode()
            (self.core / 'manifest.json').write_bytes(raw)
            self.core = self.core.rename(self.backup / ('core-' + hashlib.sha256(raw).hexdigest()))
            self.assertIn(reason, self.command(success=False)['alert'])

    def test_legacy_authorizations_cannot_pass_the_core_gate(self):
        with database() as db:
            db.execute("INSERT INTO public.ai_receipts VALUES(gen_random_uuid(),gen_random_uuid())")
        self.archive()
        dump = self.core / 'database.dump'
        subprocess.run(['pg_dump', '-Fc', '--exclude-schema=luma_ai', '--exclude-schema=luma_cache',
                        '--exclude-table-data=public.devices','--exclude-table-data=public.device_invites',
                        '--exclude-table-data=public.web_admin','--exclude-table-data=public.web_sessions',
                        '-f', dump], check=True)
        manifest = self.core / 'manifest.json'
        data = json.loads(manifest.read_bytes())
        data['files']['database.dump'] = hashlib.sha256(dump.read_bytes()).hexdigest()
        manifest.write_text(json.dumps(data))
        self.core.rename(self.backup / ('core-' + hashlib.sha256(manifest.read_bytes()).hexdigest()))
        self.assertIn('authorization', self.command(success=False)['alert'])

    def test_corrupt_ai_point_does_not_hide_recovered_ratings(self):
        self.archive()
        ai, = self.backup.glob('ai-*')
        (ai / 'database.dump').write_bytes(b'bad')
        report = self.command(success=False)
        self.assertEqual(report['core']['stars'], {'5': 1})
        self.assertIn('Checksum', report['alert'])
        self.assertEqual(report['ai']['available'], 0)

    def test_last_copy_expiry(self):
        with database() as db:
            db.execute("CREATE TABLE luma_ai.results_v1(path text, sha256 text, version text, result jsonb)")
            db.execute("INSERT INTO luma_ai.results_v1 VALUES ('image.JPG',%s,'v2','{}')", (self.photo,))
            import time
            now = int(time.time()) - 1
            event = dict(id=str(uuid.uuid4()), location="image", frame=self.photo, files=["image.JPG"], action="soft")
            protection.sync(db, None, dict(records=[event]))
            self.assertEqual(protection.expire(db, now + 90*86400), 0)
            protection.sync(db, None, dict(records=[dict(event, action="purge", purgedAt=now)]))
            self.assertEqual(protection.expire(db, now + 30*86400-1), 0)
            self.assertEqual(protection.expire(db, now + 30*86400), 1)
            db.rollback()

    def test_only_reviewed_compatible_results_survive_deletion_and_exclusion(self):
        with database() as db:
            db.execute("""CREATE TABLE luma_ai.results_v1(path text, sha256 text, version text, result jsonb)""")
            folder = "Cafe\u0301"
            path = folder + "/image.JPG"
            db.execute("UPDATE public.nas_groups SET files=jsonb_set(files,'{0,path}',to_jsonb(%s::text))", (path,))
            retired = 'semantic/Siglip2-787800c8-sRGB2560-v1'
            for name, version in [(path, 'v2'), (path, 'v1'), ('missing.JPG', 'v2'), (path, retired)]:
                db.execute("INSERT INTO luma_ai.results_v1 VALUES (%s, %s, %s, '{}')",
                           (name, self.photo, version))
        self.archive()
        ai, = self.backup.glob('ai-*')
        review = self.root / 'review.json'
        with database() as db:
            policy = protection.sync(db, None, {})["token"]
        base = dict(core=self.core.name, ai=ai.name, versions=['v2', retired], deleted=[], aiExcluded=[], currentPolicy=policy)
        for changes, expected in [({}, 1), (dict(deleted=[path]), 0), (dict(aiExcluded=['CAFÉ']), 0), (dict(aiExcluded=['.']), 0)]:
            review.write_text(json.dumps(dict(base, **changes)))
            report = self.command('run', '--review', review)
            self.assertEqual(report['ai']['available'], expected)
        review.write_text(json.dumps(dict(base, core='another')))
        self.assertEqual(self.command('run', '--review', review, success=False)['ai']['available'], 0)
        # A newer hand-authored core backup may be paired with last week's AI backup.
        with database() as db:
            current = protection.clear(db, None, dict(id=str(uuid.uuid4())))
        # Both old points still agree with each other, but a later clear
        # invalidated them. A review with no current evidence also fails.
        for token in (current["token"], None):
            review.write_text(json.dumps(dict(base, currentPolicy=token)))
            report = self.command("run", "--review", review, success=False)
            self.assertEqual(report["ai"]["available"], 0)
            self.assertIn("policy", report["alert"])
        result = self.store.run("manual", datetime.now(timezone.utc))
        self.assertIsNone(result["alert"])
        newer, = (p for p in self.backup.glob("core-*") if p != self.core)
        review.write_text(json.dumps(dict(base, core=newer.name)))
        report = self.command("run", "--review", review)
        self.assertEqual(report["core"]["stars"], {"5": 1})
        self.assertEqual(report["ai"]["available"], 0)
        self.assertEqual(report["ai"]["state"], "quarantined")


    def test_weekly_scheduler_persists_last_verified_gap_even_after_a_failed_drill(self):
        self.archive()
        first = self.command('scheduled')
        self.assertTrue(first['last_success'])
        self.assertEqual(self.command('scheduled')['checked'], first['checked'])
        (self.core / 'files/poses/pose.json').unlink()
        self.command(success=False)
        status = self.command('status', success=False)
        self.assertEqual(status['last_success'], first['last_success'])
        self.assertGreaterEqual(status['gap_seconds'], first['gap_seconds'])
        self.assertEqual(status['ai']['snapshot'], first['ai']['snapshot'])
        self.assertGreaterEqual(status['ai']['gap_seconds'], first['ai']['gap_seconds'])
        self.assertEqual(status['ai']['available'], 0)
        self.assertNotIn('point', status['ai'])  # No AI restore attempted this time.
        self.assertTrue(status['alert'])

    def test_missing_rating_parent_is_reported_as_a_history_gap(self):
        with database() as db:
            db.execute('UPDATE public.rating_events SET id=gen_random_uuid() WHERE id=%s', (self.first,))
        try:
            self.archive()
            self.assertIn('history', self.command(success=False)['alert'])
        finally:
            with database() as db:
                db.execute('UPDATE public.rating_events SET id=%s WHERE NOT active', (self.first,))

    def command(self, action='run', *options, success=True):
        # Even a caller with credentials for the nonempty source must be isolated.
        result = subprocess.run([sys.executable, 'restore.py', action, '--backup', self.backup,
                                 '--scratch', self.cache, *options], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0 if success else 1, result)
        return json.loads(result.stdout)

    def test_only_committed_ratings_and_browse_results_recover_on_a_private_socket(self):
        self.archive()
        report = self.command()
        self.assertEqual(report['ai']['available'], 0)
        self.assertEqual(report['core']['events'], 2)
        self.assertEqual(report['core']['stars'], {'5': 1})
        self.assertEqual(report['core']['groups'], 1)
        self.assertEqual(report['core']['poses'], 1)
        self.assertEqual(report['core']['files'], 1)
        self.assertGreater(report['core']['seconds'], 0)
        self.assertGreaterEqual(report['gap_seconds'], 0)
        with database() as db:
            self.assertEqual(ratings.current(db, [self.photo])[self.photo][0]['id'], self.second)
        self.assertFalse(list(self.cache.rglob('PG_VERSION')))


if __name__ == '__main__':
    unittest.main()
