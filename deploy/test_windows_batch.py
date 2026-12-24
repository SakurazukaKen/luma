"""Small local lease groups with synthetic files. Never use a real share, model or network."""
import base64
import hashlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Event
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import windows_worker as worker
from nv_engine import isolated_encoder


def digest(data):
    return base64.b64encode(hashlib.sha256(data).digest()).decode()


class VectorRuntime(unittest.TestCase):
    def test_decoder_count_tracks_available_physical_memory(self):
        import ctypes

        def memory(pointer):
            status = pointer._obj
            status.available = free << 30
            return free is not None and free > 0

        api = SimpleNamespace(kernel32=SimpleNamespace(GlobalMemoryStatusEx=memory))
        with patch.object(ctypes, "windll", api, create=True), patch.object(
                sys, "platform", "win32"), patch.object(os, "cpu_count", return_value=8):
            for free, expected in ((0, 1), (3, 1), (6, 2), (8, 3), (32, 4)):
                self.assertEqual(worker._jpeg_workers(), expected)

    def test_jpeg_decode_overlaps_pipe_and_preserves_failed_slots(self):
        first, second = Event(), Event()
        jpeg = b"\xff\xd8\xff"

        def feed():
            yield jpeg + b"1"
            self.assertTrue(first.wait(3))
            yield jpeg + b"2"
            yield b"png"
            yield jpeg + b"4"

        def decode(data, *, tiff):
            if data.endswith(b"1"):
                first.set()
                if not second.wait(3):
                    return b"serialized"
            if data.endswith(b"2"):
                second.set()
                raise ValueError("bad photo")
            return data if tiff else b"wrong format"

        with patch.object(worker, "_jpeg_workers", return_value=2), patch.object(worker, "decode", decode):
            self.assertEqual(worker._decode_group(feed(), tiff=True), [jpeg + b"1", None, b"png", jpeg + b"4"])
            with self.assertRaises(ValueError):
                worker._decode_group([jpeg] * 5, tiff=True)

    def test_large_jpeg_and_low_memory_use_serial_decoder(self):
        from threading import current_thread
        owner = current_thread()
        with patch.object(worker, "decode", lambda *a, **kw: current_thread()):
            for workers, limit in ((4, 2), (1, 64)):
                with patch.object(worker, "_jpeg_workers", return_value=workers), patch.object(
                        worker, "PREFETCH_LIMIT", limit):
                    self.assertEqual(worker._decode_group([b"\xff\xd8\xff", b"png"], tiff=True), [owner, owner])

    def test_parallel_jpeg_matches_serial_pixels(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow required")
        inputs = []
        for orientation in (1, 3, 6, 8):
            stream = io.BytesIO()
            exif = Image.Exif()
            exif[274] = orientation
            Image.linear_gradient("L").resize((120, 48)).convert("RGB").save(stream, "JPEG", exif=exif)
            inputs.append(stream.getvalue())
        with patch.object(worker, "_jpeg_workers", return_value=4):
            images = worker._decode_group(inputs, tiff=True)
        for raw, image in zip(inputs, images):
            expected = worker.decode(raw, tiff=True)
            self.assertEqual((image.size, image.tobytes()), (expected.size, expected.tobytes()))

    def test_semantic_child_decodes_separately_and_runs_one_forward_with_only_valid_images(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow required for isolated RGB decode")
        spawn = subprocess.Popen
        inputs = []
        for red in (11, 22, 33):
            stream = io.BytesIO()
            Image.new("RGB", (3, 2), (red, 0, 0)).save(stream, "PNG")
            inputs.append(stream.getvalue())
        inputs.insert(1, b"corrupt")
        for profile, dimensions, limit in ((worker.GEMMA_PROFILE, 768, 4),
                                           (worker.GEMMA_PROFILE, 768, 2)):
            with self.subTest(profile=profile, limit=limit), tempfile.TemporaryDirectory() as directory:
                fixture = f"""
import runpy, struct, sys
from contextlib import nullcontext
from types import SimpleNamespace as NS
sys.argv.pop(0)
from PIL import Image, ImageCms, ImageOps
sys.version_info = (3,11,9,'final',0)
def vector(i):
    data = struct.pack('<{dimensions}f', *(float(k == i) for k in range({dimensions})))
    return NS(astype=lambda fmt: NS(tobytes=lambda: data))
class InsufficientVRAM(RuntimeError): pass
groups = iter([[11,22,33]] if {limit} == 4 else [[11,22,33], [11,22], [33], [11,22], [33]])
def images(batch):
    if batch[0].size == (256,256):
        return [vector(0)]
    reds = [image.getpixel((0,0))[0] for image in batch]
    assert reds == next(groups)
    if len(reds) > {limit}:
        raise InsufficientVRAM
    return [vector(i) for i in reds]
sys.modules["torch"] = NS(inference_mode=nullcontext, cuda=NS(OutOfMemoryError=InsufficientVRAM))
sys.modules["encoder"] = NS(load=lambda *a, **kw: NS(images=images))
sys.modules["embedding_gemma"] = NS(FILES=())
runpy.run_path(sys.argv[0], run_name="__main__")
"""
                def launch(command, **options):
                    self.assertNotIn("LUMA_SMB_ROOT", options["env"])
                    return spawn([sys.executable, "-IB", "-c", fixture, *command[3:]], **options)

                with patch("subprocess.Popen", side_effect=launch), isolated_encoder(
                        Path(sys.executable), Path(directory).resolve(), profile=profile) as encode:
                    rows = encode.batch(iter(inputs))
                    if limit < 4:
                        self.assertEqual(encode.batch(iter(inputs)), rows)
                self.assertEqual([None if raw is None else worker.VECTORS[profile].unpack(raw).index(1.0)
                                  for raw in rows], [11, None, 22, 33])


class AutomaticNode(unittest.TestCase):
    host = "192.168.10.10"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        override = patch.dict(os.environ, LUMA_SMB_ROOT=str(self.root))
        override.start()
        self.addCleanup(override.stop)
        self.session = worker.WorkerSession(worker.SAM_PROFILE)
        self.calls, self.reported, self.encodes = [], [], []
        self.stopped, self.closed, self.gaming = Event(), Event(), Event()
        self.items = []
        for i in range(4):
            data = bytes([i + 1])
            path = f"{i}.jpg"
            (self.root / path).write_bytes(data)
            self.items.append(dict(state="leased", profile=self.session.profile, frame="raw." + digest(data),
                                   lease=str(i), delay=0, direct=dict(path=path, size=len(data))))
        self.claim = dict(self.items[0], batch=self.items[1:])

    def call(self, op, fields):
        self.calls.append((op, fields))
        if op == "jobs.input":
            data = bytes([1 + int(fields["lease"])])
            return dict(state="ok", data=data, size=len(data), encoding="binary-v1", extension="jpg",
                        digest=digest(data))
        if op == "jobs.fail":
            return dict(state="retry")
        self.assertEqual(op, "jobs.submit")
        return dict(state="accepted")

    def encode(self, data):
        self.encodes.append(bytes(data))
        return dict(width=1, height=1, digest=digest(data), bodies=[])

    def perform(self, claim=None, encoder=None):
        return worker.perform_claim(self, self.session, encoder or self.encode, claim or self.claim,
                                    busy=self.gaming.is_set, stopped=self.stopped.is_set,
                                    cancelled=self.closed.is_set, notify=self.reported.append,
                                    sleep=lambda _: None, automatic=True)

    def test_invalid_windows_member_names_and_linked_ancestors_only_use_authorized_blocks(self):
        (self.root / "jpg").write_bytes(b"\1")
        if os.name != "nt":
            (self.root / "con.jpg").write_bytes(b"\1")
            (self.root / "link").symlink_to(self.root, target_is_directory=True)
        for name in ("jpg", "con.jpg", "./0.jpg", "link/0.jpg", "link/../0.jpg", "abc//0.jpg", "/0.jpg",
                     "../0.jpg", r"\\other\media\0.jpg", "C:/0.jpg", "0.jpg:other.jpg", "0.jpg "):
            with self.subTest(name=name):
                self.calls.clear()
                self.perform(dict(self.items[0], direct=dict(path=name, size=1)))
                self.assertEqual([op for op, _ in self.calls], ["jobs.input", "jobs.submit"])
                self.assertNotIn("direct", self.calls[-1][1])

    def test_only_one_next_original_can_overlap_inference_and_receipts_match_each_lease(self):
        next_read = Event()
        later_read = Event()
        original = Path.open

        def opened(path, *args, **kwargs):
            if path.name == "1.jpg":
                next_read.set()
            if path.name == "2.jpg":
                later_read.set()
            return original(path, *args, **kwargs)

        def encode(data):
            if data == b"\1":
                self.assertTrue(next_read.wait(1))
                self.assertFalse(later_read.is_set())
            return self.encode(data)

        with patch.object(Path, "open", opened):
            self.assertEqual(self.perform(encoder=encode), "accepted")
        self.assertEqual(self.encodes, [b"\1", b"\2", b"\3", b"\4"])
        self.assertEqual([body["lease"] for _, body in self.calls], ["0", "1", "2", "3"])
        for item, (op, payload) in zip(self.items, self.calls):
            self.assertEqual(op, "jobs.submit")
            self.assertEqual(payload["direct"], dict(digest=item["frame"].split(".")[1], size=1))
            self.assertEqual(payload["pose"]["digest"], payload["direct"]["digest"])

    def test_one_vector_forward_covers_verified_direct_and_tls_members_with_no_shift_on_a_bad_row(self):
        for profile in worker.VECTORS:
            with self.subTest(profile=profile):
                self.session = worker.WorkerSession(profile)
                self.calls.clear()
                forwarded = []
                items = [dict(item, profile=profile) for item in self.items]
                items[2].pop("direct")

                def batch(originals):
                    forwarded.append([bytes(raw) for raw in originals])
                    return [worker.VECTORS[profile].pack(*(float(i == byte[0]) for i in
                             range(worker.VECTORS[profile].size // 4))) if byte != b"\2" else None
                            for byte in forwarded[-1]]

                group = dict(items[0], batch=items[1:])
                self.assertEqual(self.perform(group, SimpleNamespace(batch=batch)), "accepted")
                self.assertEqual(forwarded, [[b"\1", b"\2", b"\3", b"\4"]])
                self.assertEqual([(op, fields["lease"]) for op, fields in self.calls],
                                 [("jobs.input", "2"), ("jobs.submit", "0"), ("jobs.fail", "1"),
                                  ("jobs.submit", "2"), ("jobs.submit", "3")])
                self.assertEqual(self.calls[2][1]["reason"], "decode")
                for op, fields in self.calls:
                    if op == "jobs.submit":
                        actual = worker.VECTORS[profile].unpack(base64.b64decode(fields["vector"])).index(1.0)
                        self.assertEqual(actual, int(fields["lease"]) + 1)
                        self.assertEqual("direct" in fields, fields["lease"] != "2")

    def test_after_the_first_accept_pause_game_exit_or_nas_pause_returns_the_other_leases(self):
        for kind, event in (("game", self.gaming), ("manual", self.stopped), ("exit", self.closed), ("nas", None)):
            with self.subTest(kind=kind):
                self.reported.clear()
                self.calls.clear()
                self.encodes.clear()
                call = self.call

                def reply(op, fields):
                    result = call(op, fields)
                    if op == "jobs.submit":
                        if event:
                            event.set()
                        else:
                            result["paused"] = True
                    return result

                with patch.object(self, "call", reply):
                    outcome = self.perform()
                if event:
                    event.clear()
                self.assertEqual(outcome, {"game": "game", "nas": "paused"}.get(kind, "stopping"))
                self.assertEqual(self.encodes, [b"\1"])
                self.assertEqual(self.reported, ["working", "accepted"])
                self.assertEqual(self.calls[1:], [("jobs.fail", dict(profile=self.session.profile, lease=str(i),
                                  reason="interrupted", pressure="game" if kind == "game" else "manual"))
                                                  for i in range(1, 4)])
                self.assertIsNone(self.session.interrupted)

    def stream(self, items, encoder, **kwargs):
        return worker.perform_claim(self, worker.WorkerSession(items[0]["profile"]), encoder,
                                    dict(items[0], pipeline=16, batch=items[1:]), automatic=True,
                                    busy=self.gaming.is_set, stopped=self.stopped.is_set,
                                    cancelled=self.closed.is_set, notify=self.reported.append,
                                    sleep=lambda _: None, **kwargs)

    def test_stream_overlaps_read_encode_write_and_refills_before_drain(self):
        profile = worker.GEMMA_PROFILE
        items = [dict(self.items[i % 4], profile=profile, lease=str(i)) for i in range(20)]
        refilled, writing, computing = Event(), Event(), Event()
        writes, groups = [], []
        vector = worker.GEMMA_VECTOR.pack(1, *([0] * 767))

        def refill():
            refilled.set()
            return dict(items[16], batch=items[17:], pipeline=16)

        def batch(originals):
            groups.append([bytes(b) for b in originals])
            if len(groups) == 2:
                self.assertTrue(writing.wait(2))
                computing.set()
            if len(groups) == 3:
                self.assertTrue(refilled.wait(2))
            return [vector] * 4

        def submit(op, fields):
            self.assertEqual(op, "jobs.submit")
            writes.append(fields["lease"])
            if len(writes) == 1:
                writing.set()
                self.assertTrue(computing.wait(2))
            return dict(state="accepted")

        with patch.object(self, "call", submit):
            self.assertEqual(self.stream(items[:16], SimpleNamespace(batch=batch), refill=refill), "accepted")
        self.assertEqual(writes, [str(i) for i in range(20)])
        self.assertEqual(groups, [[b"\1", b"\2", b"\3", b"\4"]] * 5)
        self.assertEqual(self.reported.count("accepted"), 19)  # caller reports final state

    def test_stream_reuses_tls_bytes_only_for_a_fresh_matching_grant(self):
        cache = worker.OriginalCache()
        def faces(data):
            return dict(width=1, height=1, digest=digest(data), detections=[])
        for profile, epoch, reads in [(worker.SAM_PROFILE, 1, 4), (worker.FACE_PROFILE, 1, 0),
                                      (worker.FACE_PROFILE, 2, 4)]:
            self.calls.clear()
            items = [dict(item, profile=profile, copyKey=f"{epoch}/{i}") for i, item in enumerate(self.items)]
            with patch.object(worker, "_read_direct", return_value=None):
                self.assertEqual(self.stream(items, self.encode if profile == worker.SAM_PROFILE else faces,
                                             cache=cache), "accepted")
            self.assertEqual(sum(op == "jobs.input" for op, _ in self.calls), reads)
            submissions = [fields for op, fields in self.calls if op == "jobs.submit"]
            self.assertEqual(len(submissions), 4)
            self.assertTrue(all(("direct" in fields) == (not reads) for fields in submissions))

    def test_stream_pause_releases_the_tail_without_submitting_it(self):
        items = [dict(item, profile=worker.FACE_PROFILE) for item in self.items]
        def faces(data):
            return dict(width=1, height=1, digest=digest(data), detections=[])
        call = self.call
        def pause(op, fields):
            return dict(call(op, fields), paused=True)
        with patch.object(self, "call", pause):
            self.assertEqual(self.stream(items, faces), "paused")
        self.assertEqual([op for op, _ in self.calls], ["jobs.submit"] + ["jobs.fail"] * 3)
        self.assertCountEqual([fields["lease"] for _, fields in self.calls], ["0", "1", "2", "3"])

    def test_malformed_vector_batch_never_publishes_a_partial_result(self):
        self.session = worker.WorkerSession(worker.GEMMA_PROFILE)
        group = [dict(job, profile=self.session.profile) for job in self.items]
        good = worker.GEMMA_VECTOR.pack(1., *([0.] * 767))
        for invalid in ([good] * 3, [good] * 3 + [b"wrong profile"]):
            with self.subTest(count=len(invalid)):
                self.calls.clear()

                def batch(originals):
                    for _ in originals:
                        pass
                    return invalid

                with self.assertRaises(worker.EncoderStopped):
                    self.perform(dict(group[0], batch=group[1:]), SimpleNamespace(batch=batch))
                self.assertEqual([(op, row["lease"]) for op, row in self.calls],
                                 [("jobs.fail", str(i)) for i in range(4)])

    def test_game_during_vector_download_yields_even_if_it_ends_before_the_child_replies(self):
        self.session = worker.WorkerSession(worker.PROFILE)
        group = [dict(job, profile=self.session.profile) for job in self.items]
        good = worker.VECTOR.pack(1., *([0.] * 767))

        def batch(originals):
            first = next(originals)
            self.assertEqual(first, b"\1")
            self.gaming.set()
            self.assertFalse(list(originals))
            self.gaming.clear()
            return [good]

        result = self.perform(dict(group[0], batch=group[1:]), SimpleNamespace(batch=batch))
        self.assertEqual(result, "game")
        self.assertEqual([(op, row["lease"], row["pressure"]) for op, row in self.calls],
                         [("jobs.fail", str(i), "game") for i in range(4)])

    def test_failed_encoder_releases_unused_leases_and_only_unconfirmed_returns_retry(self):
        def encoder(data):
            if data == b"\2":
                raise RuntimeError
            return self.encode(data)

        call = self.call

        def reply(op, fields):
            result = call(op, fields)
            if op == "jobs.fail" and fields["lease"] == "2":
                raise worker.DeviceOffline
            return result

        with patch.object(self, "call", reply), self.assertRaises(worker.EncoderStopped) as error:
            self.perform(encoder=encoder)
        self.assertEqual(error.exception.outcome, "retry")
        self.assertIsNone(self.session.interrupted)
        self.session.return_unused(self)
        self.assertEqual([(op, row["lease"]) for op, row in self.calls],
                         [("jobs.submit", "0"), ("jobs.fail", "1"), ("jobs.fail", "2"),
                          ("jobs.fail", "3"), ("jobs.fail", "2")])

    def test_warmup_failure_returns_all_before_withdrawing_the_model(self):
        worker.defer_claim(self, self.session, self.claim, "unavailable")
        self.assertEqual([(op, row["lease"], row["pressure"]) for op, row in self.calls], [
            ("jobs.fail", "0", "manual"), ("jobs.fail", "1", "manual"),
            ("jobs.fail", "2", "manual"), ("jobs.fail", "3", "unavailable")])

    def test_mesh_reuse_ends_before_the_next_capture_and_never_crosses_a_lease(self):
        from test_windows_surface import GUIDE, mesh
        held, events = [], []
        guides = [dict(GUIDE, nose=[i / 10, .2, 1]) for i in range(2)]

        def capture(data):
            self.assertFalse(held)
            held.append(data[0] - 1)
            events.append(("capture", held[0]))
            return dict(retained=True, pose=dict(width=2, height=1, digest=digest(data),
                                                  bodies=[dict(joints={}, guide=guides[held[0]])]))

        def reuse(**view):
            self.assertEqual(view["guide"], guides[held[0]])
            self.assertEqual(view["digest"], digest(bytes([held[0] + 1])))
            return dict(surface=mesh())

        def send(op, payload):
            i = int(payload["lease"])
            events.append((op, i))
            if op == "jobs.submit":
                self.assertTrue(payload["retained"])
                return dict(state="accepted", cache=guides)
            self.assertEqual(op, "jobs.mesh")
            self.assertEqual(payload["guide"], guides[i])
            self.assertEqual(set(payload), {"profile", "lease", "guide", "mesh"})
            return dict(state="accepted")

        encoder = SimpleNamespace(capture=capture, reuse=reuse, surface=None,
                                  discard=lambda: events.append(("discard", held.pop())))
        group = [dict(job, surfaceSession=True) for job in self.items[:2]]
        with patch.object(self, "call", send):
            self.perform(dict(group[0], batch=group[1:]), encoder)
        self.assertEqual(events, [(name, i) for i in range(2)
                                  for name in ("capture", "jobs.submit", "jobs.mesh", "discard")])

    def test_invalid_groups_never_enter_encoder_or_read_a_member_and_return_distinct_matching_leases(self):
        for extra, leases in (([self.items[0]], ["0"]),
                              ([self.items[1], dict(self.items[2], profile="semantic/Siglip2-787800c8-sRGB2560-v1")], ["0", "1"]),
                              ([dict(self.items[1], batch=[])], ["0", "1"])):
            with self.subTest(leases=leases):
                self.calls.clear()
                call = self.call

                def reply(op, fields):
                    if op == "jobs.claim":
                        return dict(self.items[0], batch=extra)
                    return call(op, fields)

                with patch.object(self, "call", reply), self.assertRaises(worker.DeviceError):
                    worker.claim_next(self, self.session.profile, device="cuda", playing=False,
                                      surface=True, automatic=True, stopped=lambda: False)
                self.assertEqual([(op, row["lease"]) for op, row in self.calls],
                                 [("jobs.fail", lease) for lease in leases])
