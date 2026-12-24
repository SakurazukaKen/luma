"""Wire contract for the global queue. Real leases run in rated_scenario.py."""
import unittest
from unittest.mock import patch

import analysis_admin
import devices


class Rated(unittest.TestCase):
    def test_only_owner_can_control_pause_without_scope_or_worker_fields(self):
        self.assertNotIn("jobs.rated", devices.handlers["worker"])
        mac = devices.handlers["mac"]["jobs.rated"]
        for bad in (dict(paused=True), dict(policy="1"), dict(paused=1, policy="1"),
                    dict(paused=False, policy=1), dict(paused="false", policy="1"),
                    dict(paused=False, policy=""), dict(revisions=["1"]), dict(folder="."),
                    dict(module="semantic"), dict(inventory="cursor"), dict(target=None)):
            with self.subTest(payload=bad):
                self.assertEqual(mac(None, "mac", bad), dict(state="invalid"))
                self.assertEqual(analysis_admin.panel(dict(action="rated", **bad)), dict(state="invalid"))


class ResourcePolicy(unittest.TestCase):
    """Run the scheduler's read-only policy check with an isolated database."""
    def setUp(self):
        import sqlite3
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.create_function("to_regclass", 1, lambda name: name)
        self.db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE luma_ai.schedules(profile, mode, start_hour, end_hour, node, sample);
            INSERT INTO luma_ai.schedules VALUES ('a','eco',7,7,NULL,3), ('b','paused',0,0,NULL,NULL);
            CREATE TABLE luma_ai.task_pauses(queue,frame);
            CREATE TABLE luma_ai.rated_queue(singleton,paused);
            INSERT INTO luma_ai.rated_queue VALUES(true,false);
        """)

    def execute(self, sql, params=()):
        return self.db.execute(sql.replace("%s", "?").replace("::text", ""), params)

    @patch.dict("os.environ", LUMA_IO_PRESSURE="/dev/null")
    def test_global_pause_stops_new_work_but_preserves_leases_and_user_settings(self):
        import scheduler
        old = scheduler.read(self, "a")
        self.assertFalse(old["paused"])
        self.execute("UPDATE luma_ai.rated_queue SET paused=true")
        self.assertTrue(scheduler.read(self, "a")["paused"])
        self.assertFalse(scheduler.read(self, "a", leased=True)["paused"])
        self.execute("UPDATE luma_ai.rated_queue SET paused=false")
        self.assertEqual(scheduler.read(self, "a"), old)
        self.assertTrue(scheduler.read(self, "b")["paused"])


class RatedOutputs(unittest.TestCase):
    def execute(self, sql, params=()):
        # Adapt the Postgres profile array, cast and boolean aggregate to SQLite.
        if params:
            profiles, = params
            sql = sql.replace("=ANY(%s::text[])", " IN (" + ",".join("?" for _ in profiles) + ")")
            params = profiles
        return self.db.execute(sql.replace("::text", "").replace("bool_or(", "max("), params)

    def test_only_completed_supported_frames_count_once_even_with_multiple_results(self):
        import sqlite3
        import jobs
        import rated_jobs
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.create_function("to_regclass", 1, lambda name: self.db.execute(
            "SELECT name FROM luma_ai.sqlite_master WHERE name=?", (name.split(".")[1],)).fetchone() is not None)
        self.db.create_function("now", 0, lambda: 1)
        self.db.create_function("split_part", 3, lambda value, sep, index: value.split(sep)[index - 1])
        self.db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE luma_ai.rated_inputs(frame,supported);
            INSERT INTO luma_ai.rated_inputs VALUES ('a',1),('a',1),('b',1),('c',1),('d',0);
            CREATE TABLE luma_ai.jobs(profile,frame,pose,faces,rated,device,expires,held,attempts);
        """)
        profiles = {"pose": jobs.POSE_V4, "face": jobs.FACE_PROFILE}
        self.db.executemany("""
            INSERT INTO luma_ai.jobs SELECT DISTINCT ?,frame,1,
                CASE WHEN frame!='c' THEN 1 END,1,NULL,NULL,0,0 FROM luma_ai.rated_inputs
        """, [(model,) for model in profiles.values()])

        def report():
            modules = [dict(module=name, enabled=True, total=0, completed=0, waiting=0) for name in profiles]
            self.assertEqual(rated_jobs.counts(self, profiles, modules), 4)
            return modules

        for row in report():
            self.assertNotIn("outputs", row)
        self.db.executescript("""
            CREATE TABLE luma_ai.surface_cameras(profile,frame,stage,retained_until);
            INSERT INTO luma_ai.surface_cameras SELECT profile,frame,'pending',NULL FROM luma_ai.jobs
                WHERE frame='c' AND profile LIKE 'pose/%';
            CREATE TABLE luma_ai.surface_views(frame,origin);
            INSERT INTO luma_ai.surface_views VALUES ('a','mac'),('a','worker'),('c','worker'),('d','worker');
            CREATE TABLE luma_ai.face_members(frame,slot);
            INSERT INTO luma_ai.face_members VALUES ('a',0),('a',1),('b',NULL),('c',1),('d',0);
        """)
        for row in report():
            self.assertEqual((row["total"], row["completed"], row["waiting"], row["outputs"]), (3, 2, 1, 1))


class RatedProfiles(unittest.TestCase):
    def test_job_profiles_stay_opt_in_and_never_use_large_or_vision(self):
        import jobs
        import rated_jobs
        self.assertEqual(rated_jobs.profiles({"semantic/Siglip2-787800c8-sRGB2560-v1"}), {})
        self.assertEqual(rated_jobs.profiles({jobs.POSE_PROFILE, jobs.GEMMA_PROFILE}),
                         {"pose": jobs.POSE_V4, "gemma": jobs.GEMMA_PROFILE})
        with patch.dict(jobs.PROFILES, face="faces/test"):
            self.assertEqual(rated_jobs.profiles({"faces/test"}), {"face": "faces/test"})

    def test_only_verified_primary_or_paired_jpeg_can_supply_a_supported_frame(self):
        import rated_jobs
        raw = dict(path="A.NEF", sha256="raw")
        jpg = dict(path="A.JPG", sha256="jpeg")
        self.assertEqual(rated_jobs.frame_format("raw", [raw, jpg]), "jpg")
        self.assertEqual(rated_jobs.frame_format("raw", [raw]), "nef")
        self.assertIsNone(rated_jobs.frame_format("jpeg", [raw, jpg]))
        self.assertIsNone(rated_jobs.frame_format("missing", []))


class WorkerChoice(unittest.TestCase):
    def test_interactive_first_then_finish_the_loaded_backlog(self):
        import jobs
        from rated_jobs import choose
        # Each probe reports focus, priority, arrival order and automatic enrollment.
        automatic = {jobs.POSE_V4: (False, 0, 1, True), jobs.GEMMA_PROFILE: (False, 0, 2, True)}
        self.assertEqual(choose(automatic, None), jobs.POSE_V4)
        self.assertEqual(choose(automatic, jobs.GEMMA_PROFILE), jobs.GEMMA_PROFILE)
        automatic[jobs.PROFILE] = (True, 2, 4, False)
        self.assertEqual(choose(automatic, jobs.GEMMA_PROFILE), jobs.PROFILE)
        automatic[jobs.POSE_V4] = (True, 2, 6, False)
        self.assertEqual(choose(automatic, jobs.PROFILE), jobs.POSE_V4)
        automatic[jobs.FACE_PROFILE] = (True, jobs.scheduler.SINGLE_SHOT, 7, False)
        self.assertEqual(choose(automatic, jobs.POSE_V4), jobs.FACE_PROFILE)


class TiffInputs(unittest.TestCase):
    def test_tiff_is_opt_in_for_sam_faces_and_gemma_only(self):
        import jobs
        import scheduler
        self.assertEqual(jobs.POSE_FORMATS, ("jpg", "jpeg", "png"))
        for profile in (jobs.POSE_V4, jobs.FACE_PROFILE, jobs.GEMMA_PROFILE):
            node = dict(profile=profile, backend="mac", extensions=["jpg", "jpeg", "png", "tif", "tiff"])
            self.assertEqual(scheduler.capabilities(dict(capabilities=[node])), {profile: dict(node, pressure="")})
        for profile in (jobs.POSE_PROFILE, jobs.POSE_V2, jobs.POSE_V3):
            self.assertFalse(scheduler.valid_extensions(profile, ["tiff"]))

    def test_web_projection_uses_the_verified_upright_tiff_and_rejects_multiple_pages(self):
        import base64
        import hashlib
        import io
        import tempfile
        import comparison
        from PIL import Image

        source = Image.new("RGB", (7, 4), "skyblue")
        with tempfile.TemporaryFile() as photo:
            source.save(photo, "TIFF", tiffinfo={274: 6})
            photo.seek(0)
            member = dict(path="photo.TIF", sha256=base64.b64encode(hashlib.file_digest(photo, "sha256").digest()).decode())
            photo.seek(0)
            actual = comparison.upright(member, photo.fileno(), 4, 7)
            with Image.open(io.BytesIO(actual)) as render:
                self.assertEqual(render.size, (4, 7))
        with tempfile.TemporaryFile() as photo:
            source.save(photo, "TIFF", save_all=True, append_images=[source])
            photo.seek(0)
            member = dict(path="photo.tiff", sha256=base64.b64encode(hashlib.file_digest(photo, "sha256").digest()).decode())
            photo.seek(0)
            with self.assertRaises(ValueError):
                comparison.upright(member, photo.fileno(), 7, 4)
