"""Synthetic wire contract for the selected-person SAM upload. No NAS or credential."""
import unittest

import devices
import jobs


class Publish(unittest.TestCase):
    def test_only_mac_can_publish_and_old_pose_versions_are_refused(self):
        self.assertNotIn("surface.publish", devices.handlers["worker"])
        publish = devices.handlers["mac"]["surface.publish"]
        for profile in (jobs.POSE_PROFILE, jobs.POSE_V2, jobs.POSE_V3, jobs.PROFILE):
            self.assertEqual(publish(None, None, {"profile": profile}), {"state": "incompatible"})

    def test_only_a_unique_exact_guide_identifies_a_reusable_mesh(self):
        from surface_store import unique_guide
        from job_results import JOINTS
        guide = {name: [.5, .3, 1.] for name in JOINTS - {"root"}}
        near = dict(guide, nose=[.500001, .3, 1.])
        def pose(*guides):
            return dict(bodies=[dict(guide=g) for g in guides] + [dict(joints={})])
        self.assertTrue(unique_guide(pose(guide), guide))
        self.assertFalse(unique_guide(pose(near), guide))
        self.assertFalse(unique_guide(pose(guide, near), guide))
        self.assertFalse(unique_guide(pose(guide), dict(guide, nose=[.5, .3, True])))

    def test_camera_and_short_lived_reuse_are_opt_in_v4_fields(self):
        import base64
        from surface_store import worker_submission
        pose = dict(width=64, height=96, digest=base64.b64encode(bytes(32)).decode(), bodies=[])
        job = dict(profile=jobs.POSE_V4, lease="job", pose=pose)
        self.assertEqual(worker_submission(dict(job, focal35=50, retained=True)), job)
        for extra in [dict(focal35=True), dict(focal35=0), dict(focal35=float("nan")),
                      dict(focal35=65536), dict(retained=1), dict(retained=False),
                      dict(profile=jobs.POSE_V2, focal35=24), dict(surface={})]:
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                worker_submission(dict(job, **extra))


class SurfaceReads(unittest.IsolatedAsyncioTestCase):
    async def test_bad_cache_selector_never_opts_into_generation(self):
        import json
        from unittest.mock import AsyncMock
        from aiohttp import web
        from aiohttp.test_utils import make_mocked_request
        import webapp
        for value in [False, 1, "true", None]:
            request = make_mocked_request("POST", "/api/pose-surface", headers={"Content-Type":"application/json"})
            fields = dict(revision="1", binding="a"*64, choice="b"*64, cachedOnly=value)
            request.read = AsyncMock(return_value=json.dumps(fields).encode())
            with self.assertRaises(web.HTTPBadRequest):
                await webapp.pose_surface(request)
