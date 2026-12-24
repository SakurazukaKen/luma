"""Bounded worker claims and verified SMB input. No live server, mount or photos."""
import unittest

import devices
import jobs


class ClaimContract(unittest.TestCase):
    def test_malformed_batch_and_smb_options_do_not_reserve_a_frame(self):
        claim = devices.handlers["worker"]["jobs.claim"]
        request = dict(profile=jobs.POSE_V4, backend="cuda", extensions=["png"])
        invalid = [dict(batch=n) for n in (None, False, 1, 2., "3", 5, [])]
        invalid.extend(dict(batch=4, pipeline=n) for n in (0, True, 4, 16.0, "16", 17))
        invalid.extend(dict(direct=d) for d in (True, "smb", None, {"path": "input.jpg"}))
        invalid.extend((dict(direct="smb-v1", skip=[7]), dict(backend="mac", skip=[7])))
        invalid.extend(dict(profile=p, batch=2) for p in (*jobs.POSE_PROFILES[:-1], "face/retired"))
        for extra in invalid:
            with self.subTest(extra=extra):
                self.assertEqual(claim(None, "worker", dict(request, **extra)), dict(state="incompatible"))

    def test_copy_filter_accepts_only_bounded_nas_revision_numbers(self):
        worker = devices.handlers["worker"]
        mac = dict(profile=jobs.GEMMA_PROFILE, backend="mac", extensions=["jpg"])
        for skip in (None, "album", ["album/photo.jpg"], [True], [0], [2**63], list(range(1, 514))):
            with self.subTest(skip=skip):
                self.assertEqual(worker["jobs.demand"](None, "node", dict(capabilities=[mac], skip=skip)),
                                 dict(state="incompatible"))
                self.assertEqual(worker["jobs.claim"](None, "node", dict(mac, direct="smb-v1", skip=skip)),
                                 dict(state="incompatible"))


class SmbSubmission(unittest.TestCase):
    """Use the normal result encoder and lease checks on an in-memory queue."""
    def setUp(self):
        import base64
        import contextlib
        import sqlite3
        from unittest.mock import patch

        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.create_function("clock_timestamp", 0, lambda: 10)
        self.db.create_function("to_regclass", 1, lambda _: None)
        self.db.executescript("""
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE luma_ai.jobs(profile,frame,rerun DEFAULT false,archived DEFAULT false,location,revision,epoch,device,lease,smb_lease,
                                      expires,input_bytes,transferred,pose,started,seconds,rated,backfill,early,early_by);
        """)
        self.digest = base64.b64encode(b"a"*32).decode()
        self.lease = "00b2587e-a111-413c-ad44-8bd4a0ecfddb"
        self.db.execute("""INSERT INTO luma_ai.jobs VALUES
            (?,?, false,false,'album/raw',7,3,'node',?,?,100,123,0,NULL,1,NULL,false,false,false,NULL)""",
            (jobs.POSE_V4, "primary." + self.digest, self.lease, self.lease))
        self.report = dict(profile=jobs.POSE_V4, lease=self.lease,
                           pose=dict(width=2, height=1, digest=base64.b64encode(bytes(32)).decode(), bodies=[]))
        self.direct = dict(digest=self.digest, size=123)
        self.member = dict(path="album/RAW.jpg", size=123, sha256=self.digest)
        self.enterContext(patch.object(jobs, "approved", return_value=True))
        self.source = self.enterContext(patch.object(jobs, "source", return_value=contextlib.nullcontext((self.member, 0))))

    def execute(self, sql, params=()):
        import uuid
        sql = sql.replace("extract(epoch FROM clock_timestamp()-started)", "0").replace(" FOR UPDATE", "")
        sql = sql.replace("ARRAY[]::text[]", "'[]'")
        sql = sql.replace("least(", "min(").replace(" * interval '1 second'", "")
        return self.db.execute(sql.replace("%s", "?"), tuple(str(p) if isinstance(p, uuid.UUID) else p for p in params))

    def submit(self, direct, device="node"):
        return devices.handlers["worker"]["jobs.submit"](self, device, dict(self.report, direct=direct))["state"]

    def test_worker_can_confirm_the_paired_jpeg_and_retry_the_same_submission(self):
        self.assertEqual(self.submit(self.direct, "peer"), "stale")
        self.assertEqual(self.submit(self.direct), "accepted")
        self.assertEqual(self.submit(self.direct), "accepted")
        self.assertEqual(self.submit(dict(self.direct, digest="primary")), "stale")

    def test_confirmation_requires_the_opted_in_lease_and_an_unchanged_source(self):
        for bad in (None, dict(self.direct, path="input.jpg"), dict(self.direct, size=True)):
            self.assertEqual(self.submit(bad), "invalid")
        self.assertEqual(self.submit(dict(self.direct, size=122)), "stale")
        self.member["size"] = 122
        self.assertEqual(self.submit(self.direct), "stale")
        self.member["size"] = 123
        self.db.execute("UPDATE luma_ai.jobs SET transferred=1")
        self.assertEqual(self.submit(self.direct), "stale")
        self.db.execute("UPDATE luma_ai.jobs SET transferred=0,smb_lease=NULL")
        self.assertEqual(self.submit(self.direct), "stale")
        self.db.execute("UPDATE luma_ai.jobs SET smb_lease=lease")
        self.source.side_effect = OSError("changed")
        self.assertEqual(self.submit(self.direct), "stale")

    def test_direct_lease_requires_confirmation_or_a_complete_tls_read(self):
        import tempfile
        import contextlib
        from unittest.mock import patch
        submit = devices.handlers["worker"]["jobs.submit"]
        self.assertEqual(submit(self, "node", self.report), dict(state="stale"))
        with tempfile.TemporaryFile() as file:
            file.write(b"x" * self.member["size"])
            file.flush()
            self.source.return_value = contextlib.nullcontext((self.member, file.fileno()))
            with patch.object(jobs.scheduler, "available", return_value=True), patch.object(jobs.scheduler, "heartbeat"):
                part = devices.handlers["worker"]["jobs.input"](self, "node", dict(
                    profile=jobs.POSE_V4, lease=self.lease, offset=0, encoding="binary-v1"))
            self.assertEqual(part["data"], b"x" * self.member["size"])
            self.assertEqual(self.submit(self.direct), "stale")
            self.assertEqual(submit(self, "node", self.report), dict(state="accepted"))

    def test_batch_node_finishes_current_work_and_observes_manual_pause_even_on_replay(self):
        self.db.executescript("""
            ATTACH ':memory:' AS public;
            CREATE TABLE public.selection_wait(deadline);
            INSERT INTO public.selection_wait VALUES(0);
            CREATE TABLE luma_ai.schedules(profile,mode);
            CREATE TABLE luma_ai.task_pauses(queue,frame);
            CREATE TABLE luma_ai.rated_queue(paused);
            INSERT INTO luma_ai.rated_queue VALUES(true);
        """)
        self.db.execute("INSERT INTO luma_ai.schedules VALUES(?, 'balanced')", (jobs.POSE_PROFILE,))
        submit = devices.handlers["worker"]["jobs.submit"]
        body = dict(self.report, direct=self.direct)
        self.assertEqual(submit(self, "node", body), dict(state="accepted"))
        body["batch"] = True
        self.assertEqual(submit(self, "node", body), dict(state="accepted", paused=True))
        self.db.execute("UPDATE luma_ai.rated_queue SET paused=false")
        self.assertEqual(submit(self, "node", body), dict(state="accepted"))
        self.db.execute("UPDATE luma_ai.schedules SET mode='paused'")
        self.assertEqual(submit(self, "node", body), dict(state="accepted", paused=True))


class BatchPolicy(unittest.TestCase):
    def test_one_admission_respects_the_sample_and_resource_limits(self):
        from unittest.mock import patch
        import scheduler

        item = dict(profile=jobs.FACE_PROFILE, extensions=["jpg"], backend="cuda", batch=4)
        with patch.object(scheduler, "available", return_value=True), patch.object(scheduler, "report"), \
                patch.object(scheduler, "read") as policy:
            def admit(mode, sample=None, pressure=""):
                policy.return_value = dict(mode=mode, sample=sample, node=None, paused=sample == 0 or mode == "paused")
                return scheduler.admit(None, "node", dict(item, pressure=pressure), jobs.FACE_PROFILE)
            self.assertEqual(admit("full"), dict(delay=0, batch=4))
            self.assertEqual(admit("balanced", 2), dict(delay=.25, batch=2))
            self.assertEqual(admit("balanced", 1), dict(delay=.25, batch=1))
            self.assertEqual(admit("eco"), dict(delay=2, batch=1))
            self.assertEqual(admit("full", pressure="foreground"), dict(delay=3, batch=1))
            for stop in (admit("paused"), admit("balanced", 0), admit("full", pressure="game")):
                self.assertEqual(stop, dict(state="paused"))
            item["pipeline"] = 16
            self.assertEqual(admit("full"), dict(delay=0, pipeline=16, batch=16))
            self.assertEqual(admit("full", 2), dict(delay=0, pipeline=16, batch=2))
            self.assertEqual(admit("balanced"), dict(delay=.25, pipeline=4, batch=4))
            self.assertEqual(admit("eco"), dict(delay=2, batch=1))
            del item["pipeline"]
            del item["batch"]
            self.assertEqual(admit("balanced"), dict(delay=.25))


class ClaimReply(unittest.TestCase):
    """Small NAS transaction fixture. The SQL selection itself runs in rated_scenario."""
    def setUp(self):
        import contextlib
        import uuid
        from unittest.mock import Mock, patch
        import scheduler

        self.rows = [("a", "one/a", 10, True, False), ("b", "two/b", 20, True, False), ("c", "three/c", 30, True, False)]
        self.members = {loc: dict(path=loc+".jpg", size=64, sha256=frame) for frame, loc, *_ in self.rows}
        self.db = Mock()

        def execute(sql, args=()):
            if "selection_wait" in sql:
                return Mock(fetchone=lambda: (0,))
            if "SKIP LOCKED" in sql:
                return Mock(fetchall=lambda: self.rows, fetchone=lambda: self.rows[0][:3])
            if "RETURNING attempts" in sql:
                return Mock(fetchone=lambda: (3,))
            return Mock(fetchone=lambda: (uuid.uuid4(),))

        def source(db, location, *args):
            if location not in self.members:
                raise OSError("input unavailable")
            return contextlib.nullcontext((self.members[location], 0))

        self.db.execute.side_effect = execute
        self.enterContext(patch.object(jobs, "source", side_effect=source))
        self.enterContext(patch.object(jobs.protection, "epoch", return_value=3))
        self.enterContext(patch.object(jobs, "approved", return_value=True))
        self.enterContext(patch.object(scheduler, "report"))
        self.enterContext(patch.object(scheduler, "available", return_value=True))
        self.enterContext(patch.object(scheduler, "read", return_value=dict(
            mode="balanced", sample=None, paused=False, node=None)))

    def claim(self, **request):
        return devices.handlers["worker"]["jobs.claim"](self.db, "node", dict(
            profile=jobs.FACE_PROFILE, backend="cuda", extensions=["jpg"], **request))

    def test_one_delay_distinct_leases_and_only_opted_in_relative_paths(self):
        legacy = self.claim()
        self.assertEqual(legacy.keys(), {"state", "lease", "frame", "profile", "delay"})
        lead = self.claim(batch=3, direct="smb-v1")
        jobs_in_batch = [lead, *lead["batch"]]
        self.assertEqual([j["frame"] for j in jobs_in_batch], ["a", "b", "c"])
        self.assertEqual([j["delay"] for j in jobs_in_batch], [.25, 0, 0])
        self.assertEqual(len({j["lease"] for j in jobs_in_batch}), 3)
        for j, name in zip(jobs_in_batch, ("one/a.jpg", "two/b.jpg", "three/c.jpg")):
            self.assertEqual(j["direct"], dict(path=name, size=64))
            self.assertEqual((j["profile"], j["state"]), (jobs.FACE_PROFILE, "leased"))
            self.assertEqual("batch" in j, j is lead)

    def test_bad_copy_and_ambiguous_smb_name_do_not_discard_other_leases(self):
        del self.members["two/b"]
        self.members["three/c"]["path"] = "three/..\\outside.jpg"
        lead = self.claim(batch=4, direct="smb-v1")
        tail, = lead["batch"]
        self.assertEqual((lead["frame"], tail["frame"]), ("a", "c"))
        self.assertNotIn("direct", tail)

    def test_explicit_work_never_preclaims_its_neighbors(self):
        self.rows[0] = ("a", "one/a", 10, False, True)
        lead = self.claim(batch=4)
        self.assertEqual((lead["frame"], lead["batch"]), ("a", []))
        self.assertNotIn("direct", lead)

    def test_pipeline_groups_by_assignment_and_keeps_single_shot_priority(self):
        self.rows = [(*row[:3], False, True, True, False, False, 2, "node") for row in self.rows]
        self.rows[-1] = (*self.rows[-1][:-1], None)
        lead = self.claim(batch=4, pipeline=16, direct="smb-v1")
        self.assertEqual(lead["pipeline"], 4)
        self.assertEqual([lead["copyKey"], lead["batch"][0]["copyKey"]], ["3/10", "3/20"])
        self.assertEqual(len(lead["batch"]), 1)
        self.rows = [(*row[:-2], jobs.scheduler.SINGLE_SHOT, "node") for row in self.rows]
        self.assertEqual(self.claim(batch=4, pipeline=16)["batch"], [])

    def test_pending_surface_is_offered_alone_and_has_no_input_path(self):
        reply = jobs.claim(self.db, "node", dict(profile=jobs.POSE_V4, backend="cuda", extensions=["jpg"],
                           surface=True, batch=4, direct="smb-v1"), offer=lambda _: True)
        self.assertEqual(reply, dict(state="waiting", surface=True))
