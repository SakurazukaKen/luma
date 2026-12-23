"""Local protocol tests for optional, transient SAM meshes. No GPU or network."""
import base64
import hashlib
import io
from pathlib import Path
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
import weakref
from unittest.mock import patch

import windows_worker as worker


POSE = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"
CLAIM = dict(profile=POSE, extensions=["jpg", "jpeg", "png"], backend="cuda", pressure="")


DATA = b"synthetic frame"
DIGEST = base64.b64encode(hashlib.sha256(DATA).digest()).decode()
GUIDE = {"nose": [.5, .2, 1], **{side + name: [x, .15 * i, 1]
                                for side, x in (("left", .6), ("right", .4))
                                for i, name in enumerate(("Shoulder", "Elbow", "Wrist", "Hip",
                                                          "Knee", "Ankle"), 1)}}
VIEW = dict(width=2, height=1, guide=GUIDE,
            digest=base64.b64encode(hashlib.sha256(b"rgbRGB").digest()).decode())
LEASE = dict(profile=POSE, lease="transient")
JOB = dict(LEASE, state="job", frame="frame." + DIGEST, **VIEW)


def mesh():
    return dict(format="mhr-lod1-v1", width=2, height=1,
                vertices=base64.b64encode(struct.pack("<fff", .1, .2, 1.) * 18439).decode(),
                faces=base64.b64encode(struct.pack("<HHH", 0, 1, 2) * 36874).decode())


class SurfaceProtocol(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self.invited = False
        self.job = JOB.copy()
        self.result = mesh()
        self.encoded = []

    def reply(self, op, fields):
        self.calls.append((op, fields))
        if op == "jobs.check":
            return dict(state="ready")
        if op == "jobs.claim":
            if self.invited:
                return dict(state="waiting")
            self.invited = True
            return dict(state="waiting", surface=True)
        if op == "surface.claim":
            return self.job
        if op == "surface.input":
            offset = fields["offset"]
            block = DATA[:3] if not offset else DATA[offset:]
            return dict(state="ok", size=len(DATA), digest=DIGEST, extension="png",
                        data=base64.b64encode(block).decode())
        if op == "surface.submit":
            return dict(state="accepted")
        if op == "surface.fail":
            return dict(state="failed")
        self.fail(op)

    def infer(self, data, **view):
        self.encoded.append((data, view))
        return self.result

    def test_explicit_offer_requests_once_then_uses_a_separate_temporary_lease(self):
        self.worker(self.reply)
        self.assertEqual([op for op, _ in self.calls], [
            "jobs.check", "jobs.claim", "surface.claim", "surface.input", "surface.input",
            "surface.submit", "jobs.claim"])
        self.assertEqual(self.calls[2][1], CLAIM)
        for i, offset in ((3, 0), (4, 3)):
            self.assertEqual(self.calls[i][1], dict(LEASE, offset=offset))
        self.assertEqual(self.encoded, [(DATA, VIEW)])
        submit = self.calls[5][1]
        self.assertEqual(set(submit), {"profile", "lease", "surface"})
        self.assertEqual(submit, dict(LEASE, surface=self.result))
        self.assertEqual(self.states, ["starting", "working", "accepted", "waiting"])

    def worker(self, reply, *, encoder=None, profile=POSE, device="cuda", **options):
        client = SimpleNamespace(call=reply)
        args = SimpleNamespace(device=device, check=False, serve=False, poll=1)
        encoder = encoder or SimpleNamespace(surface=self.infer)
        self.states = []
        worker.run(client, args, lambda: encoder, profile=profile, notify=self.states.append,
                   busy=options.pop("busy", lambda: False), sleep=options.pop("sleep", lambda _: None), **options)

    def test_only_a_processed_mesh_observes_the_requested_delay_before_the_next_claim(self):
        for fields, waits in (({"delay": 2}, [2]), ({"delay": .25}, [.25]),
                              ({"delay": 0}, []), ({}, []), ({"state": "waiting", "delay": 2}, [])):
            with self.subTest(fields=fields):
                self.invited = False
                self.job = dict(JOB, **fields)
                actual = []
                self.worker(self.reply, sleep=lambda delay: actual.append((delay, self.calls[-1][0])))
                self.assertEqual(actual, [(delay, "surface.submit") for delay in waits])

    def test_only_capable_cuda_v4_advertises_and_waiting_alone_never_claims_a_mesh(self):
        for profile, device, encoder, available in (
                (POSE, "cuda", None, True),
                (POSE, "cuda", lambda _: None, False),
                (POSE, "cpu", None, False),
                (worker.PROFILE, "cuda", None, False),
                ("pose/YOLOX-tiny-RTMPose-m-RGB2560-v3", "cuda", None, False)):
            calls = []

            def reply(op, fields):
                calls.append((op, fields))
                return dict(state="ready" if op == "jobs.check" else "waiting")

            with self.subTest(profile=profile, device=device, available=available):
                self.worker(reply, profile=profile, device=device, encoder=encoder)
                claim = dict(CLAIM, profile=profile, backend=device)
                if available:
                    claim["surface"] = True
                self.assertEqual(calls, [("jobs.check", {"profile": profile}), ("jobs.claim", claim)])
                self.assertEqual(self.states, ["starting", "waiting"])

    def test_an_unsolicited_or_non_boolean_offer_never_triggers_surface_claim(self):
        for encoder, hint in ((lambda _: None, True), (None, 1), (None, "true"), (None, False)):
            def reply(op, fields):
                if op == "jobs.check":
                    return dict(state="ready")
                self.assertEqual(op, "jobs.claim")
                return dict(state="waiting", surface=hint)

            self.worker(reply, encoder=encoder)
            self.assertEqual(self.states, ["starting", "waiting"])

    def test_pause_exit_or_game_during_inference_discards_even_a_completed_mesh(self):
        self.job["delay"] = 2
        for signal in ("stopped", "cancelled", "busy"):
            with self.subTest(signal=signal):
                self.calls.clear()
                self.encoded.clear()
                self.invited = False
                session = worker.WorkerSession(POSE)
                flags = {signal: lambda: bool(self.encoded)}
                if signal == "busy":
                    flags["stopped"] = lambda: "game" in self.states
                waits = []
                self.worker(self.reply, session=session, sleep=waits.append, **flags)
                self.assertNotIn(2, waits)
                self.assertIsNone(session.interrupted)
                expected = dict(LEASE, reason="interrupted")
                if signal == "busy":
                    expected["pressure"] = "game"
                self.assertEqual([op for op, _ in self.calls][-1], "surface.fail")
                self.assertEqual(self.calls[-1][1], expected)
                self.assertNotIn("accepted", self.states)

    def test_cancel_between_blocks_does_not_read_the_next_part_or_run_inference(self):
        self.worker(self.reply, cancelled=lambda: len(self.calls) >= 4)
        self.assertFalse(self.encoded)
        self.assertEqual(self.calls[4:], [("surface.fail", dict(LEASE, reason="interrupted"))])

    def test_no_matching_candidate_does_not_fail_the_normal_pose_queue(self):
        self.result = None
        self.worker(self.reply)
        self.assertEqual(self.calls[5], ("surface.fail", dict(LEASE, reason="unmatched")))
        self.assertEqual(self.calls[6][0], "jobs.claim")
        self.assertEqual(self.states, ["starting", "working", "failed", "waiting"])

    def test_a_revoked_request_stops_at_claim_input_or_submit_and_never_touches_jobs_fail(self):
        for operation in ("surface.claim", "surface.input", "surface.submit"):
            def reply(op, fields):
                result = self.reply(op, fields)
                return dict(state="stale") if op == operation else result

            with self.subTest(operation=operation):
                self.calls.clear()
                self.encoded.clear()
                self.invited = False
                session = worker.WorkerSession(POSE)
                self.worker(reply, session=session)
                self.assertEqual(self.states[-2:], ["stale", "waiting"])
                self.assertEqual([op for op, _ in self.calls][-2:], [operation, "jobs.claim"])
                self.assertEqual(len(self.encoded), int(operation == "surface.submit"))
                self.assertIsNone(session.interrupted)

    def test_lost_delivery_is_never_replayed_as_a_regular_job_on_resume(self):
        session = worker.WorkerSession(POSE)

        def disconnect(op, fields):
            if op == "surface.submit":
                raise worker.DeviceOffline()
            return self.reply(op, fields)

        with self.assertRaises(worker.DeviceOffline):
            self.worker(disconnect, session=session)
        self.assertIsNone(session.interrupted)
        self.calls.clear()
        self.worker(self.reply, session=session)
        self.assertEqual([op for op, _ in self.calls], ["jobs.check", "jobs.claim"])

    def test_keyboard_interrupt_only_releases_the_current_temporary_request(self):
        def interrupt(op, fields):
            if op == "surface.input":
                raise KeyboardInterrupt
            return self.reply(op, fields)

        session = worker.WorkerSession(POSE)
        with self.assertRaises(KeyboardInterrupt):
            self.worker(interrupt, session=session)
        self.assertEqual(self.calls[-1], ("surface.fail", dict(LEASE, reason="interrupted")))
        self.assertIsNone(session.interrupted)

    def test_surface_server_error_text_cannot_reach_command_line_diagnostics(self):
        def reject(op, fields):
            if op == "surface.submit":
                raise worker.DeviceError("private one-off geometry or lease")
            return self.reply(op, fields)

        with self.assertRaises(worker.DeviceError) as caught:
            self.worker(reject)
        self.assertNotIn("private", str(caught.exception))

    def test_rejects_invalid_selected_subject_or_pixel_identity_before_downloading(self):
        for field, value in (
                ("width", True), ("height", 2561), ("height", 0),
                ("guide", {k: v for k, v in GUIDE.items() if k != "nose"}),
                ("guide", dict(GUIDE, root=[0, 0, 1])),
                ("guide", dict(GUIDE, nose=[1, float("nan"), 1])),
                ("guide", dict(GUIDE, leftHip=[1, .3, 1.5])),
                ("guide", dict(GUIDE, rightHip=[1, .3, True])),
                ("digest", "bad"), ("frame", "frame.bad"), ("frame", None)):
            with self.subTest(key=field):
                self.calls.clear()
                self.encoded.clear()
                self.invited = False
                self.job = dict(JOB, **{field: value})
                self.worker(self.reply)
                self.assertEqual(len(self.encoded), 0)
                self.assertEqual(self.calls[3], ("surface.fail", dict(LEASE, reason="digest")))

    def test_only_contiguous_base64_chunks_of_one_authenticated_original_reach_the_gpu(self):
        for override, reason in (
                (dict(size=worker.LIMIT + 1), "size"), (dict(size=True), "size"),
                (dict(size=len(DATA) + 1), "digest"), (dict(extension="jpg"), "digest"),
                (dict(offset=0), "digest"), (dict(length=1), "digest"), (dict(digest="bad"), "digest"),
                (dict(data="%%%"), "digest"), (dict(data=""), "digest"),
                (dict(data=base64.b64encode(DATA[3:])), "digest"),
                (dict(encoding="binary-v1", data=DATA[3:]), "digest"),
                (dict(data=base64.b64encode(DATA[3:][::-1]).decode()), "digest")):
            def reply(op, fields):
                response = self.reply(op, fields)
                if op == "surface.input" and fields["offset"]:
                    response.update(override)
                return response

            with self.subTest(key=list(override)):
                self.calls.clear()
                self.encoded.clear()
                self.invited = False
                self.worker(reply)
                self.assertEqual(len(self.encoded), 0)
                self.assertEqual(self.calls[5], ("surface.fail", dict(LEASE, reason=reason)))

    def test_rejects_wrong_wire_format_invalid_camera_vertices_and_out_of_range_faces(self):
        valid = self.result

        def replace_head(field, fmt, *values):
            original = base64.b64decode(valid[field])
            head = struct.pack(fmt, *values)
            return base64.b64encode(head + original[len(head):]).decode()

        for patch in (
                {"extra": []}, {"format": "v4"}, {"height": True}, {"width": 3},
                {"vertices": valid["vertices"][4:]}, {"faces": valid["faces"][:-4]},
                {"vertices": replace_head("vertices", "<fff", float("nan"), 0, 1)},
                {"vertices": replace_head("vertices", "<fff", .25, -16.01, 1)},
                {"vertices": replace_head("vertices", "<fff", .25, .25, 0)},
                {"vertices": replace_head("vertices", "<fff", .25, .25, 16.1)},
                {"vertices": base64.b64encode(struct.pack("<fff", 0, .2, 2) * 18439).decode()},
                {"vertices": base64.b64encode(struct.pack("<fff", 0, .2, 1.000001) * 18439).decode()},
                {"faces": replace_head("faces", "<H", 18439)}):
            with self.subTest(field=list(patch)):
                self.calls.clear()
                self.invited = False
                self.result = dict(valid, **patch)
                with self.assertRaises(worker.EncoderStopped):
                    self.worker(self.reply)
                self.assertEqual([op for op, _ in self.calls][-1], "surface.fail")
                self.assertEqual(self.calls[-1][1], dict(LEASE, reason="encode"))

    def test_a_mesh_returned_on_a_regular_v4_lease_cannot_be_submitted_as_a_pose(self):
        def reply(op, fields):
            self.calls.append((op, fields))
            if op == "jobs.input":
                return dict(state="ok", size=len(DATA), digest=DIGEST, extension="png",
                            data=base64.b64encode(DATA).decode())
            return dict(state="failed" if op == "jobs.fail" else "accepted")

        body = dict(joints={}, guide=GUIDE, surface=self.result)
        for value in (self.result, dict(width=2, height=1, digest=VIEW["digest"], bodies=[body])):
            self.calls.clear()
            with self.assertRaises(worker.EncoderStopped):
                worker.process(SimpleNamespace(call=reply), lambda _: value,
                               dict(LEASE, frame=JOB["frame"]), lambda: False, profile=POSE)
            self.assertEqual([op for op, _ in self.calls], ["jobs.input", "jobs.fail"])


class AcceptedPoseCache(unittest.TestCase):
    def setUp(self):
        self.other = dict(GUIDE, nose=[.3, .2, 1])
        self.guides = [GUIDE, self.other]
        self.cache = [self.other, GUIDE]
        self.submissions = []
        self.views = []
        self.events = []
        self.session = worker.WorkerSession(POSE)
        self.job = dict(LEASE, state="leased", frame=JOB["frame"], surfaceSession=True)
        self.surface = mesh()
        self.mesh_reply = lambda: dict(state="accepted")
        self.cancel = False

    def call(self, op, payload):
        self.events.append(op)
        if op == "jobs.input":
            return dict(state="ok", size=len(DATA), digest=DIGEST, extension="png",
                        encoding="binary-v1", data=DATA)
        if op == "jobs.submit":
            self.assertEqual(set(payload), {"profile", "lease", "pose", "retained", "focal35"})
            return dict(state="accepted", cache=self.cache)
        if op == "jobs.mesh":
            self.submissions.append(payload)
            return self.mesh_reply()
        self.fail(op)

    def capture(self, data):
        self.events.append("capture")
        self.assertEqual(data, DATA)
        pose = dict(width=2, height=1, digest=VIEW["digest"],
                    bodies=[dict(joints={}, guide=g) for g in self.guides])
        return dict(pose=pose, retained=True, focal35=85)

    def reuse(self, **view):
        self.views.append(view)
        return dict(surface=self.surface)

    def perform(self):
        encoder = SimpleNamespace(capture=self.capture, reuse=self.reuse,
                                  surface=lambda *a, **kw: self.fail("unexpected inference"),
                                  discard=lambda: self.events.append("discard"))
        return worker.perform_claim(self, self.session, encoder, self.job, busy=lambda: False, notify=None,
                                    sleep=lambda _: None, stopped=lambda: self.cancel, cancelled=lambda: False)

    def test_two_people_reuse_the_accepted_frame_in_requested_order_without_a_second_download(self):
        self.assertEqual(self.perform(), "accepted")
        self.assertEqual(self.events, ["jobs.input", "capture", "jobs.submit", "jobs.mesh", "jobs.mesh", "discard"])
        self.assertEqual(self.views, [dict(VIEW, guide=g, focal35=85) for g in self.cache])
        self.assertEqual(self.submissions, [dict(LEASE, guide=g, mesh=self.surface) for g in self.cache])
        self.assertIsNone(self.session.retained)
        self.assertIsNone(self.session.interrupted)

    def test_cache_rejects_indices_missing_or_ambiguous_guides_and_never_repeats_a_person(self):
        near = dict(GUIDE, nose=[.500001, .2, 1])
        self.guides.append(near)
        self.cache = [0, {}, GUIDE, near, dict(self.other, nose=[.300001, .2, 1]),
                      dict(self.other, leftHip=[.6, .6, True]), self.other, self.other]
        self.assertEqual(self.perform(), "accepted")
        self.assertEqual(self.views, [dict(VIEW, guide=self.other, focal35=85)])
        self.assertEqual(self.submissions, [dict(LEASE, guide=self.other, mesh=self.surface)])
        self.assertEqual(self.events.count("discard"), 1)

    def test_empty_cache_preserves_the_ninety_second_interactive_selection(self):
        self.cache = []
        with patch("time.monotonic", return_value=17.):
            self.assertEqual(self.perform(), "accepted")
        self.assertEqual(self.session.retained.expires, 107.)
        self.assertFalse(self.views)
        self.assertNotIn("discard", self.events)
        self.session.forget()
        self.assertEqual(self.events.count("discard"), 1)

    def test_stale_or_interrupted_mesh_does_not_fail_an_accepted_pose_or_retain_it(self):
        for failure in ("stale", "pause", "offline", "decode", "interrupt"):
            with self.subTest(failure=failure):
                self.events.clear()
                self.views.clear()
                self.cancel = False

                def attempt():
                    if failure == "pause":
                        self.cancel = True
                        return dict(state="accepted")
                    if failure == "offline":
                        raise worker.DeviceOffline()
                    if failure == "interrupt":
                        raise KeyboardInterrupt
                    return dict(state="stale")

                def reuse(**view):
                    self.views.append(view)
                    if failure == "decode":
                        raise RuntimeError("vendor decode failure")
                    return dict(surface=self.surface)

                self.mesh_reply = attempt
                self.reuse = reuse
                if failure == "interrupt":
                    with self.assertRaises(KeyboardInterrupt):
                        self.perform()
                else:
                    self.assertEqual(self.perform(), "accepted")
                self.assertEqual(len(self.views), 1)
                self.assertIsNone(self.session.interrupted)
                self.assertIsNone(self.session.retained)
                self.session.forget()
                self.assertEqual(self.events.count("discard"), 1)
                self.assertNotIn("jobs.fail", self.events)

    def test_expired_or_unmatched_reuse_never_requests_an_original_or_runs_inference(self):
        for response in (None, {"surface": None}, {"surface": dict(self.surface, width=3)}):
            self.events.clear()
            self.reuse = lambda **view: response
            self.assertEqual(self.perform(), "accepted")
            self.assertEqual(self.events, ["jobs.input", "capture", "jobs.submit", "discard"])


class PoseRuntime(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        # macOS TMPDIR can start with the /var symlink. Resolve only the fixture root.
        self.directory = Path(tmp.name).resolve(strict=True)
        self.assets = self.directory / "mhr"
        self.assets.mkdir()
        for name in ("rig.npz", "lod1.npz", "LICENSE.txt"):
            (self.assets / name).write_bytes(b"fixture")
        self.calls = []
        self.images = []
        self.onnx = SimpleNamespace(__version__="1.18.0")
        modules = patch.dict(sys.modules, rtmpose=SimpleNamespace(load=self.load), onnx=self.onnx)
        modules.start()
        self.addCleanup(modules.stop)

    def load(self, path, *, cuda, sam, trace, surface=False):
        self.assertEqual((path, cuda, trace), (self.directory, True, None))
        self.calls.append((sam, surface))

        def infer(image, *, guide=None, focal35=None, retain=False):
            self.images.append((image.mode, image.size, image.tobytes(), guide))
            if retain:
                self.assertTrue(surface)
                self.lens = focal35
                def choose(chosen):
                    return mesh() if chosen == GUIDE else None
                self.choice = weakref.ref(choose)
                return dict(width=2, height=1, digest=VIEW["digest"], bodies=[dict(joints={}, guide=GUIDE)]), choose
            if guide is not None:
                self.assertTrue(sam and surface)
                self.surface_lens = focal35
                return mesh()
            return dict(width=2, height=1, digest=VIEW["digest"], bodies=[])

        return infer

    def encoded_png(self, lens=None):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow required for RGB orientation test")
        data = io.BytesIO()
        exif = Image.Exif()
        exif[274] = 6
        if lens is not None:
            exif[0x8769] = {0xA405: lens, 0x920a: 35}
        Image.frombytes("RGB", (1, 2), b"RGBrgb").save(data, format="PNG", exif=exif)
        return data.getvalue()

    def run_session(self, *, session=True, lens=85, hint=None, on_submit=None, pause=None, on_mesh=None,
                    revoked=False):
        data = self.encoded_png(lens)
        digest = base64.b64encode(hashlib.sha256(data).digest()).decode()
        encoder = worker.prepare_pose(self.directory, sam=True)
        events = []
        request = dict(JOB, frame="frame." + digest, reuse="pose")
        if session is True and lens:
            request["focal35"] = lens
        request.update(hint or {})
        leases = iter([dict(LEASE, state="leased", frame="frame." + digest, lease="pose", surfaceSession=session),
                       *([dict(state=pause)] if pause else []),
                       dict(state="waiting", surface=True), dict(state="waiting")])

        def reply(op, payload):
            events.append((op, payload))
            if op == "jobs.check":
                return dict(state="ready")
            if op == "jobs.claim":
                return next(leases)
            if op == "surface.claim":
                return request
            if op in ("jobs.input", "surface.input"):
                return dict(state="ok", size=len(data), digest=digest, extension="png",
                            data=base64.b64encode(data).decode())
            if op in ("jobs.submit", "surface.submit"):
                if op == "jobs.submit" and on_submit:
                    on_submit()
                if op == "jobs.submit" and revoked:
                    return dict(state="stale")
                if op == "surface.submit" and on_mesh:
                    on_mesh()
                return dict(state="accepted")
            if op in ("jobs.fail", "surface.fail"):
                return dict(state="failed")
            self.fail(op)

        self.waits = []
        args = SimpleNamespace(device="cuda", check=False, serve=bool(pause), poll=15)
        def sleep(delay):
            if revoked:
                self.assertIsNone(self.choice())
            self.waits.append(delay)

        worker.run(SimpleNamespace(call=reply), args, lambda: encoder, profile=POSE,
                   busy=lambda: False, sleep=sleep, notify=lambda _: None,
                   stopped=lambda: bool(pause and any(op == "surface.submit" for op, _ in events)))
        return dict(events)

    def test_negotiated_lease_uses_the_verified_frames_equivalent_lens_and_never_redownloads_on_reuse(self):
        events = self.run_session(on_submit=lambda: self.assertIsNotNone(self.choice()),
                                  on_mesh=lambda: self.assertIsNone(self.choice()))
        self.assertEqual(set(events["jobs.submit"]), {"profile", "lease", "pose", "focal35", "retained"})
        self.assertIs(events["jobs.submit"]["retained"], True)
        self.assertEqual(events["jobs.submit"]["focal35"], 85)
        self.assertEqual(self.lens, 85)
        self.assertNotIn("surface.input", events)
        self.assertEqual(events["surface.submit"], dict(LEASE, surface=mesh(), reuse="pose"))
        self.assertEqual(self.images, [("RGB", (2, 1), b"rgbRGB", None)])

    def test_missing_or_zero_exif_is_not_a_physical_lens_or_a_previous_images_lens(self):
        for lens in (None, 0):
            events = self.run_session(lens=lens)
            self.assertIsNone(self.lens)
            self.assertNotIn("focal35", events["jobs.submit"])
            self.assertNotIn("surface.input", events)

    def test_legacy_and_non_boolean_offers_use_the_old_camera_and_one_authorized_download(self):
        for flag in (False, 1, "true"):
            events = self.run_session(session=flag)
            self.assertEqual(set(events["jobs.submit"]), {"profile", "lease", "pose"})
            self.assertIsNone(self.surface_lens)
            self.assertIn("surface.input", events)
            self.assertNotIn("reuse", events["surface.submit"])

    def test_reuse_requires_the_same_lease_frame_dimensions_digest_and_camera(self):
        for hint in (dict(reuse="other"), dict(focal35=50), dict(width=3), dict(digest=DIGEST)):
            events = self.run_session(hint=hint)
            self.assertIn("surface.input", events)
            if "width" in hint or "digest" in hint:
                self.assertEqual(events["surface.fail"]["reason"], "digest")
            else:
                self.assertEqual(self.surface_lens, hint.get("focal35", 85))
                self.assertNotIn("reuse", events["surface.submit"])

    def test_expired_lease_uses_only_a_fresh_download(self):
        with patch("time.monotonic", return_value=100.) as clock:
            events = self.run_session(on_submit=lambda: setattr(clock, "return_value", 190.))
        self.assertIn("surface.input", events)
        self.assertEqual(self.surface_lens, 85)
        self.assertNotIn("reuse", events["surface.submit"])

    def test_cli_polls_promptly_for_a_retained_selection_and_releases_it_on_scheduler_pause(self):
        events = self.run_session(pause="waiting")
        self.assertIn(2, self.waits)
        self.assertNotIn("surface.input", events)
        events = self.run_session(pause="paused")
        self.assertIn("surface.input", events)
        self.assertNotIn("reuse", events["surface.submit"])

    def test_revoked_pose_drops_choices_before_delay_and_never_reuses_them(self):
        events = self.run_session(revoked=True)
        self.assertIn("surface.input", events)
        self.assertNotIn("reuse", events["surface.submit"])

    def test_unmatched_retained_guide_never_also_requests_original_bytes(self):
        events = self.run_session(hint=dict(guide=dict(GUIDE, nose=[.6, .1, 1])))
        self.assertEqual(events["surface.fail"]["reason"], "unmatched")
        self.assertNotIn("surface.input", events)
        self.assertNotIn("surface.submit", events)

    def test_malformed_lens_cannot_trigger_either_path(self):
        for bad in (True, 0, 65536, None, "50", float("nan")):
            events = self.run_session(hint=dict(focal35=bad))
            self.assertEqual(events["surface.fail"]["reason"], "digest")
            self.assertNotIn("surface.input", events)
            self.assertNotIn("surface.submit", events)

    def test_one_v4_session_reuses_an_upright_rgb_frame_with_or_without_the_selected_guide(self):
        data = self.encoded_png()
        encoder = worker.prepare_pose(self.directory, sam=True)
        self.assertEqual(self.calls, [(True, True)])
        self.assertEqual(encoder(data)["bodies"], [])
        self.assertEqual(encoder.surface(data, **VIEW)["format"], "mhr-lod1-v1")
        self.assertEqual(self.images, [("RGB", (2, 1), b"rgbRGB", None), ("RGB", (2, 1), b"rgbRGB", GUIDE)])

    def test_bad_dimensions_rgb_digest_or_decode_never_reach_the_model(self):
        data = self.encoded_png()
        encoder = worker.prepare_pose(self.directory, sam=True)
        for source, view, reason in ((data, dict(VIEW, width=1), "digest"),
                                     (data, dict(VIEW, digest=DIGEST), "digest"),
                                     (b"invalid", VIEW, "decode")):
            def reply(op, fields):
                if op == "surface.input":
                    return dict(state="ok", size=len(source), digest=sha, extension="png",
                                data=base64.b64encode(source).decode())
                self.assertEqual(op, "surface.fail")
                self.assertEqual(fields, dict(LEASE, reason=reason))
                return dict(state="failed")

            with self.subTest(reason=reason):
                sha = base64.b64encode(hashlib.sha256(source).digest()).decode()
                job = dict(JOB, frame="frame." + sha, **view)
                result = worker.process(SimpleNamespace(call=reply), encoder, job, lambda: False,
                                        profile=POSE, surface=True)
                self.assertEqual(result, "failed")
                self.assertEqual(self.images, [])

    def test_onnx_version_missing_license_or_linked_assets_keep_the_normal_queue_available(self):
        def ordinary():
            self.calls.clear()
            encoder = worker.prepare_pose(self.directory, sam=True)
            self.assertFalse(hasattr(encoder, "surface"))
            self.assertEqual(self.calls, [(True, False)])

        self.assertFalse(hasattr(worker.prepare_pose(self.directory, sam=False), "surface"))
        self.assertEqual(self.calls, [(False, False)])
        self.onnx.__version__ = "1.17.0"
        ordinary()
        self.onnx.__version__ = "1.18.0"
        with patch.dict(sys.modules, onnx=None):
            ordinary()
        license = self.assets / "LICENSE.txt"
        license.rename(self.directory / "license")
        ordinary()
        license.symlink_to(self.directory / "license")
        ordinary()

    def test_failed_optional_load_falls_back_once_with_the_original_arguments(self):
        def load(path, **kwargs):
            if kwargs.get("surface"):
                self.calls.append("optional")
                raise ValueError("asset verification failed")
            self.assertNotIn("surface", kwargs)
            return self.load(path, **kwargs)

        sys.modules["rtmpose"].load = load
        encoder = worker.prepare_pose(self.directory, sam=True)
        self.assertFalse(hasattr(encoder, "surface"))
        self.assertEqual(self.calls, ["optional", (True, False)])
