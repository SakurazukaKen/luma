"""Single-photo analysis API with a synthetic inventory and in-memory queue."""
import asyncio
import base64
import contextlib
import json
import sqlite3
import unittest
from unittest.mock import AsyncMock, Mock, patch

from aiohttp import web
from aiohttp.test_utils import make_mocked_request

import analysis_admin as admin
import gallery
import jobs
import protection
import scheduler


class SinglePose(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:", check_same_thread=False)
        self.addCleanup(self.db.close)
        self.db.create_function("now", 0, lambda: 10)
        self.db.create_function("to_regclass", 1, lambda _: None)
        self.db.executescript("""
            ATTACH ':memory:' AS public;
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE public.nas_groups(location, revision, state);
            CREATE TABLE luma_ai.pose_inputs(location PRIMARY KEY, parents, revision, frame);
            CREATE TABLE luma_ai.jobs(profile,frame,rerun DEFAULT false,archived DEFAULT false, pose, vector, held DEFAULT false, rated DEFAULT false, expires, lease,
                                      target, device, transferred DEFAULT 0, input_bytes DEFAULT 0,
                                      attempts DEFAULT 0, reason, priority, focus, PRIMARY KEY(profile,frame));
            INSERT INTO public.nas_groups VALUES ('album/a',7,'ready'), ('copy',8,'ready');
            INSERT INTO luma_ai.pose_inputs VALUES ('album/a',NULL,7,'raw.jpg');
        """)
        self.db.execute(f"CREATE TABLE {jobs.INPUTS[jobs.PROFILE]}(location,revision,frame)")
        self.execute("INSERT INTO luma_ai.jobs(profile,frame) VALUES (%s,'raw.jpg')", (jobs.POSE_PROFILE,))
        self.files = [dict(path="album/a.NEF", sha256="raw"), dict(path="album/a.JPEG", sha256="jpg")]
        self.online = True
        self.nodes = []
        self.request = dict(action="enqueue3d", module="pose", profile=jobs.POSE_PROFILE, policy="4", revisions=["7"])

        def replace(module, name, **kwargs):
            return self.enterContext(patch.object(module, name, **kwargs))

        self.database = replace(admin, "database", return_value=contextlib.nullcontext(self))
        self.head = replace(protection, "head", return_value=(4, "token"))
        self.approved = replace(jobs, "approved", return_value=True)
        self.blocked = replace(jobs, "exclusions", return_value=set())
        self.removed = replace(protection, "removed", return_value=set())
        self.source = replace(jobs, "source", return_value=contextlib.nullcontext())
        self.enqueue = replace(jobs, "enqueue_sam3d", wraps=jobs.enqueue_sam3d)
        replace(admin.ingest, "progress", return_value={})
        replace(admin, "progress", side_effect=lambda *_: dict(total=1, completed=0))
        replace(scheduler, "nodes", side_effect=lambda db, p: self.nodes if p == jobs.POSE_V4 else [])
        self.paused = True
        replace(scheduler, "read", side_effect=lambda *_: dict(paused=self.paused, disk=None))

    def cursor(self):
        return contextlib.nullcontext(self)

    def executemany(self, sql, rows):
        return self.db.executemany(sql.replace("%s", "?"),
                                   [(path, json.dumps(parents), rev, frame) for path, parents, rev, frame in rows])

    def execute(self, sql, params=()):
        if sql.startswith("LOCK TABLE"):
            return
        if "SELECT online FROM" in sql:
            return Mock(fetchone=lambda: (self.online,))
        if "SELECT photo,files FROM" in sql:
            return Mock(fetchone=lambda: ("raw", self.files))
        if "revision=ANY" in sql:
            rows = [(path, rev, "raw", self.files) for path, rev in self.db.execute(
                "SELECT location,revision FROM public.nas_groups WHERE state='ready'") if rev in params[0]]
            return Mock(fetchall=lambda: rows)
        return self.db.execute(sql.replace("%s", "?").replace(" FOR UPDATE OF j", "")
                               .replace(" FOR SHARE OF j,i,g", ""), params)

    def status(self, **kwargs):
        return admin.panel(dict(dict(action="status", module="pose", revisions=["7"]), **kwargs))

    def test_bad_request_is_rejected_before_opening_database(self):
        bad = [dict(module="semantic"), dict(profile=jobs.POSE_V4), dict(policy=4), dict(folder="."),
               dict(path="a.jpeg"), dict(frame="raw.jpg"), dict(force=True), dict(extensions=["jpeg"])]
        bad += [dict(revisions=ids) for ids in (None, "7", [], ["7", "7"], ["7", "8"], [7], ["07"],
                                                ["0"], ["７"], ["9" * 19], ["../7"])]
        payloads = [dict(self.request, **change) for change in bad]
        payloads += [{k: v for k, v in self.request.items() if k != key} for key in self.request]
        for action in ("enqueue3d", "start3d"):
            for payload in payloads:
                if "action" in payload:
                    payload = dict(payload, action=action)
                with self.subTest(payload=payload), self.assertRaises(web.HTTPBadRequest):
                    asyncio.run(admin.analysis(Mock(json=AsyncMock(return_value=payload))))
        self.database.assert_not_called()

    def test_only_one_explicit_pose_revision_gets_the_option(self):
        for scope in ({}, dict(folder="."), dict(revisions=["7", "7"]), dict(revisions=["7", "8"])):
            self.assertNotIn("pose3d", admin.panel(dict(action="status", module="pose", **scope)))
        self.assertNotIn("pose3d", self.status(module="gemma"))
        self.assertNotIn("pose3d", admin.panel(dict(action="status", profile=jobs.POSE_PROFILE, revisions=["7"])))
        self.assertEqual(self.status()["pose3d"], dict(state="available", online=False))
        node = dict(online=True, compatible=True, backend="cuda", extensions=["jpeg"])
        for change in [dict(online=False), dict(compatible=None), dict(backend="cpu"), dict(extensions=["png"])]:
            self.nodes.append(dict(node, **change))
        self.assertFalse(self.status()["pose3d"]["online"])
        self.nodes.append(node)
        self.assertTrue(self.status()["pose3d"]["online"])
        self.source.assert_not_called()
        self.enqueue.assert_not_called()

    def test_mac_surface_worker_is_available_until_it_starts_editing(self):
        self.nodes.append(dict(id="apple", online=True, compatible=True, backend="mac",
                               extensions=["jpeg"], surface=True, pressure=""))
        self.assertTrue(self.status()["pose3d"]["online"])
        self.nodes[0]["pressure"] = "editing"
        self.assertFalse(self.status()["pose3d"]["online"])

    def test_new_single_request_can_wait_for_an_offline_worker_without_creating_a_vision_lease(self):
        self.paused = False
        self.execute("DELETE FROM luma_ai.pose_inputs")
        direct = dict(self.request, action="start3d", target=None)
        first = admin.panel(direct)
        self.assertTrue(first["queued3d"])
        self.assertEqual(first["pose3d"], {"state":"waiting", "online":False})
        self.assertEqual(first["tasks"][0]["state"], "waiting")
        self.assertNotIn("queued3d", admin.panel(direct))

    def test_stale_offline_and_disabled_do_not_enqueue(self):
        for fields in (dict(policy="3"), dict(revisions=["9"]), dict(revisions=["8"])):
            self.assertEqual(admin.panel(dict(self.request, **fields))["state"], "stale")
        self.online = False
        self.assertEqual(admin.panel(self.request)["state"], "offline")
        self.online = True
        self.approved.return_value = False
        self.assertEqual(admin.panel(self.request)["state"], "disabled")
        self.enqueue.assert_not_called()

    def test_use_the_actual_companion_even_when_digests_match(self):
        self.files[1]["sha256"] = "raw"
        self.execute("UPDATE luma_ai.pose_inputs SET frame='raw.raw'")
        self.execute("UPDATE luma_ai.jobs SET frame='raw.raw'")
        self.assertEqual(self.status()["pose3d"]["state"], "available")
        self.files[0]["sha256"] = "changed"
        self.assertNotIn("pose3d", self.status())
        self.assertEqual(admin.panel(self.request)["state"], "stale")
        self.source.assert_not_called()

    def test_hidden_incompatible_or_orphaned_variant_cannot_authorize_a_copy(self):
        self.execute("INSERT INTO luma_ai.jobs(profile,frame,pose) VALUES (%s,'raw.jpg','private')", (jobs.POSE_V4,))

        def unavailable(revision="7"):
            report = self.status(revisions=[revision])
            self.assertNotIn("pose3d", report)
            self.assertNotIn("hasPoseResult", report)
            self.assertEqual(admin.panel(dict(self.request, revisions=[revision]))["state"], "stale")

        unavailable("8")  # Same frame, different unreviewed copy.
        self.blocked.return_value = {"album"}
        unavailable()
        self.blocked.return_value = set()
        self.removed.return_value = {("album/a", "raw.jpg")}
        unavailable()
        self.removed.return_value = set()
        self.files[1]["sha256"] = "different"
        unavailable()
        self.files.pop()
        self.execute("UPDATE luma_ai.pose_inputs SET frame='raw'")
        self.execute("UPDATE luma_ai.jobs SET frame='raw'")
        unavailable()
        self.files[0]["path"] = "album/a.png"
        self.execute("DELETE FROM luma_ai.jobs WHERE profile=%s", (jobs.POSE_PROFILE,))
        unavailable()
        self.enqueue.assert_not_called()

    def test_first_approval_creates_one_job_even_when_two_copies_were_offered(self):
        self.paused = False
        self.nodes.append(dict(online=True, compatible=True, backend="cuda", extensions=["jpeg"]))
        self.execute("DELETE FROM luma_ai.pose_inputs")
        first = dict(self.request, action="start3d")
        other = dict(first, revisions=["8"])
        for request in (first, other):
            self.assertIs(self.status(revisions=request["revisions"])["canStart3d"], True)
        self.assertIs(admin.panel(first)["queued3d"], True)
        for request in (other, first, other):
            shared = admin.panel(request)
            self.assertEqual(shared["pose3d"]["state"], "waiting")
            self.assertNotIn("queued3d", shared)
        self.assertNotIn("queued3d", self.status(revisions=["8"]))

    def test_replay_and_retry_preserve_pause_base_and_active_lease(self):
        self.execute("UPDATE luma_ai.jobs SET held=true")
        self.assertEqual(admin.panel(self.request)["pose3d"]["state"], "held")
        self.enqueue.assert_not_called()
        self.execute("UPDATE luma_ai.jobs SET held=false")
        self.head.reset_mock()
        for first in (True, False):
            report = admin.panel(self.request)
            self.assertEqual(report["pose3d"], dict(state="waiting", online=False))
            self.assertIs(report.get("queued3d", False), first)
            self.assertNotIn("queued3d", self.status())
            self.assertTrue(report["schedule"]["paused"])
        self.assertEqual(self.head.call_args_list[0].kwargs, dict(writing=True))
        self.enqueue.assert_called_once_with(self, 7)
        self.execute("UPDATE luma_ai.jobs SET lease='worker',expires=11,attempts=3 WHERE profile=%s", (jobs.POSE_V4,))
        active = admin.panel(self.request)
        self.assertEqual(active["pose3d"]["state"], "active")
        self.assertNotIn("queued3d", active)
        self.execute("UPDATE luma_ai.jobs SET held=true,expires=9 WHERE profile=%s", (jobs.POSE_V4,))
        self.assertEqual(admin.panel(self.request)["pose3d"]["state"], "held")
        self.enqueue.assert_called_once()
        self.execute("UPDATE luma_ai.jobs SET held=false")
        self.assertEqual(self.status()["pose3d"]["state"], "failed")
        retry = admin.panel(self.request)
        self.assertEqual(retry["pose3d"]["state"], "waiting")
        self.assertIs(retry["queued3d"], True)
        self.assertNotIn("queued3d", admin.panel(self.request))
        self.assertEqual(self.enqueue.call_count, 2)
        self.assertEqual(self.execute("SELECT attempts,lease,pose FROM luma_ai.jobs").fetchall(), [(0, None, None)] * 2)

    def test_no_original_or_projection_during_status_and_no_completed_retry(self):
        for profile in (jobs.POSE_V3, jobs.POSE_V4):
            self.execute("INSERT INTO luma_ai.jobs(profile,frame,pose) VALUES (%s,'raw.jpg','private')", (profile,))
            report = self.status()
            self.assertEqual(report["completed"], 0)
            self.assertTrue(report["hasPoseResult"])
            self.assertNotIn("private", str(report))
        completed = admin.panel(self.request)
        self.assertEqual(completed["pose3d"]["state"], "completed")
        self.assertNotIn("queued3d", completed)
        self.execute("UPDATE luma_ai.jobs SET pose='base' WHERE profile=%s", (jobs.POSE_PROFILE,))
        self.assertNotIn("hasPoseResult", self.status())
        self.enqueue.assert_not_called()
        self.source.assert_not_called()

    def test_sam_menu_never_turns_a_vision_result_into_an_available_sam_body(self):
        self.enterContext(patch.object(gallery, "database", return_value=contextlib.nullcontext(self)))
        self.db.create_function("pg_advisory_xact_lock", 1, lambda _: None)
        self.db.create_function("to_regclass", 1, lambda _: None)
        self.db.executescript("""
            CREATE TABLE public.people_events(active, frame, entity, edit);
            CREATE TABLE public.cos_library(id, entry);
        """)
        points = dict(nose=(.5,.1), leftShoulder=(.6,.3), rightShoulder=(.4,.3),
                      leftHip=(.6,.6), rightHip=(.4,.6))
        joints = {k: dict(x=x, y=y, confidence=.9, visibility="visible") for k,(x,y) in points.items()}
        pose = dict(width=640, height=480, bodies=[dict(joints=joints)], digest=base64.b64encode(bytes(32)).decode())
        sparse = dict(pose, bodies=[dict(joints={k: joints[k] for k in ("nose", "leftShoulder", "leftHip")})])
        self.execute("UPDATE luma_ai.jobs SET pose=%s", (json.dumps(pose),))
        self.execute("INSERT INTO luma_ai.jobs(profile,frame) VALUES (%s,'raw.jpg')", (jobs.POSE_V4,))

        def page(query):
            request = make_mocked_request("GET", "/api/people/7" + query, match_info={"revision": "7"})
            request["session"] = "test"
            return json.loads(asyncio.run(gallery.annotations(request)).body)

        for result, count in [(sparse, 0), (pose, 1)]:
            self.execute("UPDATE luma_ai.jobs SET pose=%s WHERE profile=%s", (json.dumps(result), jobs.POSE_V4))
            self.assertEqual(self.status()["pose3d"]["state"], "completed")
            menu = page("?pose=1")
            self.assertEqual(len(menu["detected"]), count)
            self.assertEqual(menu["poseProfile"], jobs.POSE_V4)
        self.assertNotIn("poseProfile", page(""))

    def test_source_changed_after_inventory_scan(self):
        self.source.side_effect = OSError("gone")
        self.assertEqual(admin.panel(self.request)["state"], "stale")
        self.assertEqual(self.execute("SELECT profile FROM luma_ai.jobs").fetchall(), [(jobs.POSE_PROFILE,)])
