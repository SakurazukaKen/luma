"""Synthetic face task wire contracts. The accepted device flow runs in face_scenario.py."""
import base64
import json
from pathlib import Path
import subprocess
import sys
import unittest

import devices
import dispatch_jobs
import job_results
import jobs
import scheduler


OLD_FACE = "face/YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
FACE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
EMPTY = dict(width=2560, height=1920, digest=base64.b64encode(bytes(32)).decode(), detections=[])
DETECTION = dict(box=[.1, .2, .5, .6], eyes=[[.25, .32], [.35, .32]], confidence=.97,
                 vector=[-.6, .8] + [0.] * 510)


class FaceSubmission(unittest.TestCase):
    def test_completed_empty_frame_keeps_its_upright_pixel_identity(self):
        payload = dict(profile=FACE, lease="lease", faces=EMPTY)
        self.assertEqual(json.loads(job_results.encode(payload)), EMPTY)
        with self.assertRaises(ValueError):
            job_results.encode(dict(payload, profile=OLD_FACE))
        for changes in (dict(width=True), dict(height=2561), dict(digest="0"*44), dict(identity="model")):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                job_results.encode(dict(payload, faces=dict(EMPTY, **changes)))

    def test_only_normalized_observations_and_unit_descriptors_survive(self):
        def encode(rows):
            return job_results.encode(dict(profile=FACE, lease="lease", faces=dict(EMPTY, detections=rows)))

        valid = [DETECTION, dict(DETECTION, eyes=[])] * 32
        self.assertEqual(json.loads(encode(valid))["detections"], valid)
        for bad in (valid + [DETECTION], None, [None], [{}]):
            with self.assertRaises(ValueError):
                encode(bad)
        for key, values in {
            "box": ([], [0, 0, True, 1], [-1, 0, 1, 1], [1, 0, 0, 1], [0, .5, 1, .5]),
            "eyes": (None, [[0, 1]], [[0, 1], .1], [[0, 1], [2, 3]], [[0, 1], [0, True]]),
            "confidence": (-.1, 1.1, False, float("nan")),
            "vector": ("abc", [1.] + [0.] * 127, [0.] * 512, [1.] + [0.] * 512, [True] + [0.] * 511,
                       [1.01] + [0.] * 511, [float("inf")] * 512, [10**400] * 512),
            "identity": ("manual",),
        }.items():
            for value in values:
                with self.subTest(key=key), self.assertRaises(ValueError):
                    encode([DETECTION, {**DETECTION, key: value}])

    def test_face_results_cannot_cross_the_semantic_mirror_boundary(self):
        vector = base64.b64encode(b"\0\0\x80?" + bytes(3068)).decode()
        for profile in (job_results.GEMMA_PROFILE, FACE):
            with self.assertRaises(ValueError):
                job_results.encode(dict(profile=profile, lease="lease", vector=vector, faces=EMPTY))
        with self.assertRaises(ValueError):
            job_results.decode_vector(FACE, vector)


class FaceDispatch(unittest.TestCase):
    def test_independent_face_consent_and_revision_scoped_dispatch(self):
        command = [sys.executable, "-B", "-s", str(Path(__file__).with_name("jobs.py"))]
        help_text = subprocess.check_output([*command, "--help"], text=True)
        self.assertIn("init-face", help_text)
        action = dict(module="face", profile=FACE, policy="7", target=None, revisions=["5"])
        self.assertTrue(dispatch_jobs.valid_request(action, mac=False, write=True))
        self.assertTrue(dispatch_jobs.valid_request(dict(action, inventory="cursor", token="policy"),
                                                    mac=True, write=True))
        self.assertFalse(dispatch_jobs.valid_request(dict(action, profile=jobs.GEMMA_PROFILE), mac=False, write=True))
        self.assertEqual(jobs.FACE_PROFILE, FACE)
        self.assertEqual(jobs.policy_profile(FACE), FACE)

    def test_face_coexists_with_gemma_and_pose_but_not_retired_recipes(self):
        for backend in ("mac", "cuda"):
            face = dict(profile=FACE, backend=backend, extensions=["jpg", "jpeg", "png"])
            old = [dict(face, profile=profile) for profile in (jobs.GEMMA_PROFILE, jobs.POSE_V4)]
            self.assertIsNone(scheduler.capabilities(dict(capabilities=[dict(face, profile="semantic/Siglip2-787800c8-sRGB2560-v1")])))
            for reports in (old, [*old, face], [face]):
                self.assertEqual(scheduler.capabilities(dict(capabilities=reports)),
                                 {item["profile"]: dict(item, pressure="") for item in reports})
            self.assertIsNone(scheduler.capabilities(dict(capabilities=[*old, dict(face, profile=OLD_FACE)])))
            for extra in (dict(surface=True), dict(backend="cpu"), dict(extensions=["jpg", "nef"])):
                self.assertIsNone(scheduler.capabilities(dict(capabilities=[dict(face, **extra)])))

    def test_only_mac_can_request_a_bounded_page_of_explicit_revisions(self):
        self.assertNotIn("faces.read", devices.handlers["worker"])
        read = devices.handlers["mac"]["faces.read"]
        page = dict(profile=FACE, token="policy", inventory="cursor", revisions=["1"])
        for revisions in ([], [1], ["0"], ["01"], ["１"], ["1", "1"], [str(i) for i in range(1, 6)]):
            self.assertEqual(read(None, None, dict(page, revisions=revisions)), dict(state="invalid"))
        for extra in (dict(token=[]), dict(inventory=""), dict(folder="."), dict(target=None), dict(frame="id")):
            self.assertEqual(read(None, None, dict(page, **extra)), dict(state="invalid"))
        for profile in (jobs.GEMMA_PROFILE, OLD_FACE):
            self.assertEqual(read(None, None, dict(page, profile=profile)), dict(state="incompatible"))

    def test_full_face_page_fits_native_wire_even_for_long_float_representations(self):
        vector = [1.] + [-1.2345678912345678e-200] * 511
        faces = dict(EMPTY, detections=[dict(DETECTION, vector=vector)] * 64)
        rows = [dict(revision=str(i), frame="a" * 89, faces=faces) for i in range(1, 5)]
        payload = dict(result=dict(state="ok", token="policy", profile=FACE, rows=rows))
        self.assertLessEqual(len(json.dumps(payload).encode()) + 1, devices.LIMIT)


class RetiredQueue(unittest.TestCase):
    def test_upgrade_keeps_only_pending_manual_requests_and_holds_without_authorizing_v2(self):
        import sqlite3
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE luma_ai.schedules(profile PRIMARY KEY, mode, start_hour, end_hour, node, sample, approved_epoch);
            CREATE TABLE luma_ai.jobs(profile, frame, faces, lease, priority, focus, target, held, rated, added,
                                      PRIMARY KEY(profile,frame));
            CREATE TABLE luma_ai.capabilities(profile);
            CREATE TABLE luma_ai.face_inputs(frame);
        """)
        for profile in (OLD_FACE, jobs.GEMMA_PROFILE):
            db.execute("INSERT INTO luma_ai.schedules VALUES (?, 'paused', 9, 15, 'win', 2, 7)", (profile,))
            db.execute("INSERT INTO luma_ai.capabilities VALUES (?)", (profile,))
        for frame, result, held, rated in [("pending", None, 0, 0), ("done", b"old", 0, 0),
                                           ("automatic", None, 0, 1), ("cleared", None, 1, 0)]:
            db.execute("INSERT INTO luma_ai.face_inputs VALUES (?)", (frame,))
            db.execute("INSERT INTO luma_ai.jobs VALUES (?,?,?,'stale',1,1,'win',?,?,0)",
                       (OLD_FACE, frame, result, held, rated))

        class Queue:
            def execute(self, sql, args=()):
                return db.execute(sql.replace("%s", "?"), args)

        for _ in range(2):
            scheduler.retire_faces(Queue())
        self.assertEqual(db.execute("SELECT * FROM luma_ai.capabilities").fetchall(), [(jobs.GEMMA_PROFILE,)])
        self.assertEqual(db.execute("SELECT * FROM luma_ai.schedules ORDER BY profile").fetchall(), [
            (FACE, "paused", 9, 15, "win", 2, None), (jobs.GEMMA_PROFILE, "paused", 9, 15, "win", 2, 7)])
        self.assertEqual(db.execute("SELECT frame FROM luma_ai.face_inputs ORDER BY frame").fetchall(),
                         [("cleared",), ("pending",)])
        self.assertEqual(db.execute("SELECT profile,frame,faces,lease,target,held FROM luma_ai.jobs ORDER BY frame")
                         .fetchall(), [(FACE, "cleared", None, None, "win", 1), (FACE, "pending", None, None, "win", 0)])
