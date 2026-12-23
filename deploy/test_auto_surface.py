"""Worker-only extension of the v4 protocol. Lease flow lives in auto_surface_scenario.py."""
import unittest

import devices
import jobs


class AutomaticMesh(unittest.TestCase):
    def test_only_workers_may_send_a_single_exact_v4_mesh(self):
        self.assertNotIn("jobs.mesh", devices.handlers["mac"])
        mesh = devices.handlers["worker"]["jobs.mesh"]
        body = dict(profile=jobs.POSE_V4, lease="f9ffaed6-1457-454d-88a3-0bd8c714aa69", guide={}, mesh={})
        for bad in [dict(body, profile=jobs.POSE_PROFILE), dict(body, profile=jobs.FACE_PROFILE),
                    dict(body, index=0), dict(body, frame="copy"), dict(body, location="elsewhere"),
                    dict(body, mesh=[]), dict(body, guide=[]), dict(body, lease=None), dict(body, lease="bad"),
                    {k: v for k, v in body.items() if k != "guide"}]:
            with self.subTest(fields=list(bad)):
                self.assertEqual(mesh(None, "worker", bad), dict(state="invalid"))


class PosePolicy(unittest.TestCase):
    """A node's consent and compatibility belong to the exact reported engine."""
    def test_shared_pose_setting_accepts_v4_nodes_without_reserving_vision_for_them(self):
        import sqlite3
        from unittest.mock import patch
        import scheduler
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE luma_ai.schedules(profile, mode, start_hour, end_hour, node, sample);
        """)
        db.execute("INSERT INTO luma_ai.schedules (profile) VALUES (?)", (jobs.POSE_PROFILE,))

        class Backend:
            def execute(self, sql, args):
                return db.execute(sql.replace("%s", "?").replace("::uuid", ""), args)

        def nodes(_, profile, device=None):
            return [dict(id="worker", online=True, compatible=True, pressure="", extensions=["png"])] \
                if profile == jobs.POSE_V4 and device in (None, "worker") else []

        policy = dict(mode="balanced", start=0, end=0, node="worker")
        with patch.object(scheduler, "nodes", nodes):
            scheduler.configure(Backend(), jobs.POSE_PROFILE, policy)
            self.assertIsNone(scheduler.preferred(Backend(), "worker", jobs.POSE_PROFILE))
            with self.assertRaises(ValueError):
                scheduler.configure(Backend(), jobs.POSE_PROFILE, dict(policy, node="unreported"))
            with self.assertRaises(ValueError):
                scheduler.configure(Backend(), jobs.FACE_PROFILE, policy)

    def test_pose_panel_shows_one_entry_per_worker_preferring_online_sam_then_vision(self):
        from unittest.mock import patch
        import scheduler
        def nodes(_, profile):
            return [dict(id=key, online=online, compatible=online, backend=profile)
                    for key, online in zip(("sam", "both", "vision"),
                                          (True, True, False) if profile == jobs.POSE_V4 else (False, True, True))]
        with patch.object(scheduler, "nodes", nodes):
            observed = scheduler.module_nodes(None, jobs.POSE_PROFILE)
        self.assertEqual([(n["id"], n["online"], n["backend"]) for n in observed], [
            ("sam", True, jobs.POSE_V4), ("both", True, jobs.POSE_V4), ("vision", True, jobs.POSE_PROFILE)])


class EligibleSubjects(unittest.TestCase):
    def test_cache_guides_ignore_ambiguous_hidden_and_already_stored_people(self):
        import surface_store
        from job_results import JOINTS
        def person(x):
            guide = {name: [x, .3, 1.] for name in JOINTS - {"root"}}
            joints = {side + part: dict(x=x + dx, y=y, confidence=.8, visibility="visible")
                      for side, dx in [("left", .03), ("right", -.03)]
                      for part, y in [("Shoulder", .2), ("Hip", .7)]}
            return dict(joints=joints, guide=guide)

        a, b, c, d, e = [person(x) for x in (.1, .3, .5, .7, .9)]
        pose = dict(width=100, height=100, bodies=[e, c, a, d, b, person(.500001), dict(joints=a["joints"])])
        edits = [dict(id="hidden", person=dict(role="ignored", box=[.02, .15, .18, .75])),
                 dict(id="extra", person=dict(role="background", box=[.62, .15, .78, .75]))]
        self.assertEqual(surface_store.cache_guides(pose, edits), [e["guide"], b["guide"]])
        found = {surface_store.person(e["guide"])}
        self.assertEqual(surface_store.cache_guides(pose, edits, found), [b["guide"]])


class Repair(unittest.TestCase):
    def test_an_old_projection_can_only_be_repaired_with_its_exact_pixels_and_unique_guide(self):
        import base64
        import surface_store
        from job_results import JOINTS
        guide = {k: [.5, .3, 1.] for k in JOINTS - {"root"}}
        joints = {k: dict(x=.5, y=.3, confidence=.8, visibility="visible") for k in guide}
        body = dict(joints=joints, guide=guide)
        old = dict(width=100, height=100, digest=base64.b64encode(bytes(32)).decode(), bodies=[body])
        self.assertTrue(surface_store.repairable(old))
        for patch in (dict(bodies=[]), dict(bodies=[body, body]), dict(bodies=[dict(joints=joints)]),
                      dict(bodies=[dict(body, guide={})]), dict(width=False)):
            self.assertFalse(surface_store.repairable(dict(old, **patch)))
