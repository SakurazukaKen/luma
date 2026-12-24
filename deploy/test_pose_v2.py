"""Small offline queue test. SQLite stands in for PostgreSQL without locks or real files."""
import base64
import contextlib
import importlib.util
import json
from pathlib import Path
import sqlite3
import sys
import unittest
from unittest.mock import Mock, patch

import job_results as wire
import scheduler


def load(name, **deps):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, deps):
        spec.loader.exec_module(module)
    return module


class Queue(unittest.TestCase):
    def execute(self, sql, params=()):
        sql = sql.replace("extract(epoch FROM clock_timestamp()-started)", "0").replace(" FOR UPDATE\n", "\n")
        sql = sql.replace("ARRAY[]::text[]", "'[]'")
        return self.db.execute(sql.replace("%s", "?").replace(" FOR SHARE OF j,i,g", "")
                               .replace(" FOR UPDATE OF j", ""), params)

    def setUp(self):
        self.jobs = load("jobs", server=Mock(), protection=Mock(), ingest=Mock(), mirror=Mock(),
                         job_input=Mock(source=Mock(return_value=contextlib.nullcontext())))
        self.jobs.approved = Mock(return_value=True)
        self.db = sqlite3.connect(":memory:")
        sqlite3.register_adapter(self.jobs.uuid.UUID, str)
        self.db.create_function("clock_timestamp", 0, lambda: 1)
        self.db.create_function("now", 0, lambda: 1)
        self.db.create_function("to_regclass", 1, lambda _: None)
        self.addCleanup(self.db.close)
        self.db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            ATTACH ':memory:' AS public;
            CREATE TABLE public.nas_groups(location, revision, state);
            CREATE TABLE luma_ai.pose_inputs(location, revision, frame);
            CREATE TABLE luma_ai.jobs(profile,frame,rerun DEFAULT false,archived DEFAULT false, pose, held DEFAULT false, rated DEFAULT false, backfill DEFAULT false, early DEFAULT false, attempts DEFAULT 0,
                lease, expires, device, started, seconds, location, revision, epoch, transferred,
                input_bytes, reason, focus, priority DEFAULT 0, early_by, PRIMARY KEY(profile,frame));
            INSERT INTO public.nas_groups VALUES ('a',7,'ready'),('b',8,'ready');
            INSERT INTO luma_ai.pose_inputs VALUES ('a',7,'one'),('b',8,'two');
        """)
        self.pose = dict(width=20, height=30, digest=base64.b64encode(bytes(32)).decode(), bodies=[])
        for frame in ('one', 'two'):
            self.execute("INSERT INTO luma_ai.jobs(profile,frame,pose) VALUES(%s,%s,%s)",
                         (wire.POSE_PROFILE, frame, json.dumps(self.pose)))

    def test_guides_are_versioned_and_never_replace_raw_points(self):
        j = self.jobs
        self.assertTrue(j.enqueue_sam3d(self, 7))
        pt = dict(x=.45, y=.54, confidence=1., rawScore=1.03, visibility="visible")
        points = {k: pt for k in ("nose","leftShoulder","rightShoulder","leftHip")}
        guide = {k: [.45,.54,1.] for k in wire.JOINTS - {"root"}}
        pose = dict(self.pose, bodies=[dict(joints=points, guide=guide)])
        blob = wire.encode(dict(profile=wire.POSE_V4, lease="x", pose=pose))
        self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (blob, wire.POSE_V4))
        actual = j.pose_for_revision(self, 7)
        self.assertEqual(actual["profile"], wire.POSE_V4)
        self.assertNotIn("leftWrist", actual["pose"]["bodies"][0]["joints"])
        turn = dict(joints=points, guide=guide, turn="left")
        wire.validate_pose(dict(self.pose, bodies=[turn]), wire.POSE_V4)
        for bad in (dict(turn, gaze="left"), dict(turn, turn="maybe"), dict(turn, turn=1),
                    dict(joints=points, turn="center"), dict(turn, joints={"rightHip":pt})):
            with self.assertRaises(ValueError):
                wire.validate_pose(dict(self.pose, bodies=[bad]), wire.POSE_V4)
        for keys in (["leftHip"], ["nose","leftShoulder","leftElbow"],
                     ["nose","leftWrist","rightWrist","rightElbow"]):
            with self.assertRaises(ValueError):
                wire.validate_pose(dict(self.pose, bodies=[dict(guide=guide, joints={k:pt for k in keys})]),
                                   wire.POSE_V4)
        for old in (wire.POSE_PROFILE, wire.POSE_V2, wire.POSE_V3):
            with self.assertRaises(ValueError):
                wire.encode(dict(profile=old, lease="x", pose=pose))
        for bad in (dict(guide, root=[0,0,1]), dict(guide, nose=[0,0,0]),
                    dict(guide, nose=[0,float("nan"),1]), dict(guide, nose=[0,False,1]), {}):
            with self.assertRaises(ValueError):
                wire.encode(dict(profile=wire.POSE_V4, lease="x",
                                 pose=dict(self.pose, bodies=[dict(joints=points, guide=bad)])))
        self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (b"{}", wire.POSE_V4))
        self.assertEqual(j.pose_for_revision(self, 7)["profile"], wire.POSE_PROFILE)

    def test_rtmpose_without_vision_completion(self):
        j = self.jobs
        self.execute("UPDATE luma_ai.jobs SET pose=NULL")
        self.assertTrue(j.enqueue_rtmpose(self, 7))
        self.assertFalse(j.enqueue_rtmpose(self, 7))
        self.assertIsNone(j.pose_for_revision(self, 7))
        data = wire.encode(dict(profile=wire.POSE_V3, lease="x", pose=self.pose))
        self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (data, wire.POSE_V3))
        self.assertEqual(j.pose_for_revision(self, 7)["profile"], wire.POSE_V3)
        j.approved.return_value = False
        self.assertIsNone(j.pose_for_revision(self, 7))

    def test_unprojectable_cuda_observations_do_not_hide_a_reviewed_result(self):
        j = self.jobs
        self.assertTrue(j.enqueue_pose_v2(self, 7))
        self.assertTrue(j.enqueue_sam3d(self, 7))
        self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (json.dumps(self.pose),wire.POSE_V2))
        point = dict(x=.5,y=.2,confidence=.4,visibility="unknown")
        weak = dict(self.pose, bodies=[dict(joints={k: point for k in ("nose","leftElbow","rightShoulder")})])
        self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (json.dumps(weak),wire.POSE_V4))
        self.assertEqual(j.pose_for_revision(self, 7)["profile"],wire.POSE_V4)
        self.assertEqual(j.pose_for_revision(self, 7, selectable=lambda p: False)["profile"],wire.POSE_V2)
        self.assertEqual(j.pose_for_revision(self, 7, selectable=lambda p: True)["profile"],wire.POSE_V4)

    def test_one_opt_in_and_verified_web_fallback(self):
        j = self.jobs
        self.assertEqual(j.pose_for_revision(self, 7)["profile"], wire.POSE_PROFILE)
        self.assertTrue(j.enqueue_pose_v2(self, 7))
        self.assertFalse(j.enqueue_pose_v2(self, 7))
        self.assertEqual(self.execute("SELECT count(*) FROM luma_ai.jobs").fetchone(), (3,))
        self.assertEqual(j.pose_for_revision(self, 7)["profile"], wire.POSE_PROFILE)
        for width, expected in [(19, wire.POSE_PROFILE), (20, wire.POSE_V2)]:
            data = wire.encode(dict(profile=wire.POSE_V2, lease="x", pose=dict(self.pose, width=width)))
            self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (data, wire.POSE_V2))
            self.assertEqual(j.pose_for_revision(self, 7)["profile"], expected)
        self.assertEqual(j.pose_for_revision(self, 8)["profile"], wire.POSE_PROFILE)
        self.execute("UPDATE public.nas_groups SET revision=9 WHERE revision=7")
        self.assertIsNone(j.pose_for_revision(self, 7))
        self.assertIsNone(j.pose_for_revision(self, 9))

    def test_no_new_scope(self):
        self.jobs.approved.return_value = False
        self.assertFalse(self.jobs.enqueue_pose_v2(self, 7))
        self.assertIsNone(self.jobs.pose_for_revision(self, 7))
        self.jobs.approved.return_value = True
        self.execute("UPDATE luma_ai.jobs SET held=true")
        self.assertFalse(self.jobs.enqueue_pose_v2(self, 7))
        self.execute("UPDATE luma_ai.jobs SET held=false,pose=NULL")
        self.assertFalse(self.jobs.enqueue_pose_v2(self, 7))

    def test_scoped_clear_removes_only_selected_upgrade(self):
        admin = load("analysis_admin", jobs=self.jobs, aiohttp=Mock(), ingest=Mock(),
                     server=Mock(), protection=Mock())
        for revision in (7, 8):
            self.jobs.enqueue_pose_v2(self, revision)
        frames = "SELECT frame FROM luma_ai.jobs WHERE profile=%s AND frame=%s"
        admin.update(self, "clear", frames, (wire.POSE_PROFILE, "one"))
        self.assertEqual(self.execute("SELECT frame FROM luma_ai.jobs WHERE profile=%s",
                                      (wire.POSE_V2,)).fetchall(), [("two",)])

    def test_v2_mac_only_and_shared_pause(self):
        with patch.object(scheduler, "available", return_value=True), patch.object(scheduler, "report"), \
                patch.object(scheduler, "read", return_value=dict(paused=True)) as read:
            for backend, state in [("cpu", "incompatible"), ("mac", "paused")]:
                payload = dict(profile=wire.POSE_V2, backend=backend, extensions=["jpg"])
                self.assertEqual(scheduler.admit(self, "node", payload, wire.POSE_V2)["state"], state)
            read.assert_called_once_with(self, wire.POSE_PROFILE, dispatch=True, worker="node")

    def test_only_exhausted_unheld_single_task_can_restart(self):
        j = self.jobs
        self.assertTrue(j.enqueue_pose_v2(self, 7))
        self.execute("UPDATE luma_ai.jobs SET attempts=3,held=true WHERE profile=%s", (wire.POSE_V2,))
        self.assertFalse(j.enqueue_pose_v2(self, 7))
        self.execute("UPDATE luma_ai.jobs SET held=false WHERE profile=%s", (wire.POSE_V2,))
        self.assertTrue(j.enqueue_pose_v2(self, 7))
        self.assertFalse(j.enqueue_pose_v2(self, 7))

    def test_lease_cannot_cross_profiles_or_accept_other_pixels(self):
        j = self.jobs
        j.enqueue_pose_v2(self, 7)
        lease = str(j.uuid.uuid4())
        self.execute("UPDATE luma_ai.jobs SET device='mac',lease=%s,expires=100 WHERE profile=%s",
                     (lease, wire.POSE_V2))
        payload = dict(profile=wire.POSE_PROFILE, pose=self.pose, lease=lease)
        self.assertEqual(j.submit(self, "mac", payload)["state"], "stale")
        payload.update(profile=wire.POSE_V2, pose=dict(self.pose, digest=base64.b64encode(b'x'*32).decode()))
        self.assertEqual(j.submit(self, "mac", payload)["state"], "invalid")
        payload.update(pose=self.pose)
        self.assertEqual(j.submit(self, "mac", payload)["state"], "accepted")
        self.assertEqual(j.submit(self, "mac", payload)["state"], "accepted")

    def test_revoked_source_blocks_enqueue_and_read(self):
        j = self.jobs
        j.source.side_effect = OSError("source changed")
        self.assertFalse(j.enqueue_pose_v2(self, 7))
        self.assertIsNone(j.pose_for_revision(self, 7))
        self.assertNotIn(wire.POSE_V2, j.PROFILES.values())

    def test_claim_keeps_profiles_separate_under_one_policy(self):
        j = self.jobs
        with patch.object(scheduler, "admit", return_value={"state": "paused"}) as admit:
            for profile in (wire.POSE_PROFILE, wire.POSE_V2):
                self.assertEqual(j.claim(self, "mac", dict(profile=profile))["state"], "paused")
                self.assertEqual(admit.call_args.args[-1], profile)
                j.approved.assert_called_with(self, wire.POSE_PROFILE)
