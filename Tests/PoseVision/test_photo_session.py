"""Single-frame photo protocol. Synthetic model responses only, no weights or pictures."""
import base64
import io
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import threading
import unittest
from unittest.mock import Mock, patch

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Semantic"))
import rtmpose
import sam_body
import sam_surface


def frame():
    data = io.BytesIO()
    Image.new("RGB", (416, 416)).save(data, "PNG")
    png = data.getvalue()
    return len(png).to_bytes(4, "big") + png


def guide(x):
    return {name: [x, .5, 1] for name in sam_body.MHR}


def choice(rays, **extra):
    return json.dumps({"guide": rays, **extra}).encode("ascii") + b"\n"


class CommandLine(unittest.TestCase):
    command = [sys.executable, "-IB", rtmpose.__file__, "--model", "absent", "--photo-session"]

    def test_session_requires_exclusive_metal_sam_mode_and_bounded_frame(self):
        for flags in ([], ["--metal"], ["--sam3d"], ["--metal", "--sam3d", "--surface"]):
            run = subprocess.run(self.command + flags, input=b"", capture_output=True, timeout=10)
            self.assertEqual((run.returncode, run.stdout), (2, b""))
        for data in (b"", bytes(4), (33554433).to_bytes(4, "big"), b"\x00\x00\x00\x04PNG"):
            run = subprocess.run(self.command + ["--sam3d", "--metal"], input=data,
                                 capture_output=True, timeout=10)
            self.assertEqual((run.returncode, run.stdout, run.stderr), (0, b"null\n", b""))


class PhotoSession(unittest.TestCase):
    def setUp(self):
        # Image coordinates match the detector's native 416-pixel input.
        self.centers = [312, 104]
        self.detector, self.estimator = Mock(), Mock()
        x, y = np.zeros((1, 17, 384)), np.zeros((1, 17, 512))
        x[:, :, 192] = y[:, :, 256] = .91
        self.estimator.run.return_value = x, y
        self.forwards = []
        self.shapes = []
        self.camera = None

    def infer(self, request, *, stream=None, timeout=90):
        boxes = [[cx - 24, 110, cx + 24, 306, .9] for cx in self.centers]
        self.detector.run.return_value = np.array([boxes]), [[0] * len(boxes)]
        # A backend may reuse all its output buffers between calls.
        tensors = [np.zeros(shape, np.float32) for shape in sam_surface._SHAPES]
        pixels, _, trans, _, state, _, _ = tensors
        state[:, :, 7] = 1

        def forward(feed):
            x, y = feed["bbox_center"][0]
            self.forwards.append(int(x))
            self.camera = float(feed["camera"][0, 0])
            pixels[:] = [x, y]
            trans[:] = [(x - 208) / self.camera, 0, 1]
            return tensors

        # Only the large model adapters are synthetic. Keep association, projection,
        # sparse verification, serialization and the stream protocol in production code.
        decoder = object.__new__(sam_surface._Decoder)
        decoder.faces = base64.b64encode(bytes(36874 * 6)).decode("ascii")
        decoder.bind = Mock()
        decoder.ids = np.arange(468)
        decoder.map_vertices = np.eye(70, 468)
        decoder.map_joints = np.zeros((70, 127))

        def deform(*args):
            self.shapes.append(len(self.forwards))
            return np.zeros((18439, 3))

        decoder.deform = deform
        result = io.BytesIO()
        with patch.object(rtmpose, "verified", return_value=b""), \
                patch.object(rtmpose, "session", side_effect=[self.detector, self.estimator]), \
                patch("onnx.load_model_from_string") as graph, \
                patch("pose_metal.prepare_model", return_value=forward), \
                patch.object(sam_surface, "_Decoder", return_value=decoder):
            rtmpose.photo_session(Path("absent"), stream or io.BytesIO(frame() + request), result,
                                  focal35=85, choice_timeout=timeout)
        self.assertEqual(graph.call_count, 1)
        return [json.loads(line) for line in result.getvalue().splitlines()]

    def test_one_forward_per_person_and_one_mesh_for_the_selected_guide(self):
        pose, mesh = self.infer(choice(guide(.75)))
        self.assertEqual(self.detector.run.call_count, 1)
        self.assertEqual(self.estimator.run.call_count, 2)
        self.assertEqual(self.forwards, [312, 104])
        self.assertEqual(self.shapes, [2])
        self.assertEqual(set(pose), {"width", "height", "bodies", "digest"})
        self.assertEqual([b["guide"] for b in pose["bodies"]], [guide(.75), guide(.25)])
        self.assertEqual(set(mesh), {"format", "width", "height", "vertices", "faces"})
        f = math.hypot(416, 416) * 85 / math.hypot(36, 24)
        self.assertAlmostEqual(self.camera, f, places=4)
        points = np.frombuffer(base64.b64decode(mesh["vertices"]), "<f4").reshape(18439, 3)
        np.testing.assert_allclose(points[0], [104 / f, 0, 1])

    def test_selecting_both_people_in_reverse_order_only_runs_the_models_once(self):
        token = "D523AA17-7D70-4F7E-AF1C-F012BCA06CB5"
        pose, first, last = self.infer(choice(guide(.25), more=token) + choice(guide(.75)))
        self.assertEqual(len(pose["bodies"]), 2)
        self.assertEqual(self.detector.run.call_count, 1)
        self.assertEqual(self.estimator.run.call_count, 2)
        self.assertEqual(self.forwards, [312, 104])
        self.assertEqual(self.shapes, [2, 2])
        self.assertEqual(set(first), {"more", "surface"})
        self.assertEqual(first["more"], token)
        for response, x in ((first["surface"], -104), (last, 104)):
            self.assertEqual(set(response), {"format", "width", "height", "vertices", "faces"})
            point = np.frombuffer(base64.b64decode(response["vertices"]), "<f4")[:3]
            np.testing.assert_allclose(point, [x / self.camera, 0, 1])

    def test_consumed_subject_or_token_cannot_be_replayed(self):
        self.centers = [104, 208, 312]
        token = "D523AA17-7D70-4F7E-AF1C-F012BCA06CB5"
        for retry in (choice(guide(.25)), choice(guide(.250001)), choice(guide(.5), more=token),
                      choice(guide(.5), more=True), choice(guide(.125))):
            with self.subTest(retry=retry):
                self.forwards.clear()
                self.shapes.clear()
                _, first, rejected = self.infer(choice(guide(.25), more=token) + retry)
                self.assertEqual(first["more"], token)
                self.assertTrue(rejected is None)
                self.assertEqual(self.forwards, [104, 208, 312])
                self.assertEqual(self.shapes, [3])

    def test_next_person_shares_the_original_deadline(self):
        token = "D523AA17-7D70-4F7E-AF1C-F012BCA06CB5"
        clock = 0

        class LateSwitch(io.BytesIO):
            def readline(self, size=-1):
                nonlocal clock
                line = super().readline(size)
                clock += 91
                return line

        incoming = LateSwitch(frame() + choice(guide(.25), more=token) + choice(guide(.75)))
        with patch("time.monotonic", side_effect=lambda: clock):
            _, first, expired = self.infer(b"", stream=incoming)
        self.assertEqual(first["more"], token)
        self.assertIsNone(expired)
        self.assertEqual(self.shapes, [2])

    def test_late_choice_after_partial_line_cannot_decode(self):
        read, write = os.pipe()
        data = choice(guide(.75))
        with os.fdopen(read, "rb") as incoming, os.fdopen(write, "wb", buffering=0) as outgoing:
            outgoing.write(frame() + data[:4])
            def finish():
                outgoing.write(data[4:])
                outgoing.close()
            late = threading.Timer(.5, finish)
            late.start()
            try:
                pose, surface = self.infer(b"", stream=incoming, timeout=.05)
                self.assertTrue(pose["bodies"])
                self.assertIsNone(surface)
                self.assertFalse(self.shapes)
            finally:
                late.cancel()
                late.join()

    def test_seventh_detection_keeps_2d_only(self):
        self.centers = [32, 88, 144, 200, 256, 312, 368]
        pose, mesh = self.infer(choice(guide(368 / 416)))
        self.assertEqual(self.forwards, [32, 88, 144, 200, 256, 312])
        self.assertEqual(len(pose["bodies"]), 7)
        self.assertEqual(set(pose["bodies"][-1]), {"joints"})
        self.assertIsNone(mesh)
        self.assertFalse(self.shapes)

    def test_each_of_the_39_values_is_checked_against_this_frame(self):
        for key in sam_body.MHR:
            for axis in range(3):
                stale = guide(.25)
                stale[key][axis] += .001
                with self.subTest(joint=key, axis=axis):
                    _, mesh = self.infer(choice(stale))
                    self.assertIsNone(mesh)
        self.assertFalse(self.shapes)

    def test_ambiguous_subjects_never_decode_even_if_sent_the_exact_rays(self):
        self.centers = [104, 104, 312]
        pose, mesh = self.infer(choice(guide(.25)))
        self.assertEqual(["guide" in b for b in pose["bodies"]], [False, False, True])
        self.assertIsNone(mesh)
        self.assertFalse(self.shapes)

    def test_no_unique_guide_ends_session_after_first_response(self):
        self.centers = [104, 104]
        pose, = self.infer(b"")
        self.assertTrue(all("guide" not in b for b in pose["bodies"]))
        self.assertFalse(self.shapes)

    def test_eof_duplicate_overlong_or_incomplete_request_does_not_decode(self):
        valid = choice(guide(.25))
        for invalid in (b"", valid[:-1], valid + valid, b" " * 8192 + valid, b'{"guide":null}\n'):
            _, mesh = self.infer(invalid)
            self.assertIsNone(mesh)
        self.assertFalse(self.shapes)


if __name__ == "__main__":
    unittest.main()
