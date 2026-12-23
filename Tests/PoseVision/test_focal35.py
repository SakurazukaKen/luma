"""Per-frame SAM camera checks. Synthetic tensors only, no weights or photographs."""
import base64
import io
import json
import math
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import Mock, patch

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Semantic"))
import rtmpose
import sam_body
import sam_surface


class FrameCamera(unittest.TestCase):
    def test_intrinsics_follow_the_upright_frame_not_the_person_crop(self):
        for w, h in ((360, 240), (240, 360), (701, 501)):
            frame = np.zeros((h, w, 3), np.uint8)
            box = (30, 40, 130, 180)
            old = sam_body.inputs(frame, box)
            diagonal = math.hypot(w, h)
            for mm in (None, 1, 50.5, 65535):
                feed = sam_body.inputs(frame, box, focal35=mm)
                f = diagonal if mm is None else diagonal * mm / math.sqrt(1872)
                expected = np.array([[f, 0, w/2], [0, f, h/2], [0, 0, 1]], np.float32)
                np.testing.assert_array_equal(feed["camera"], expected)
                for key in old:
                    if key != "camera" or mm is None:
                        np.testing.assert_array_equal(feed[key], old[key])

    def test_invalid_focal_or_2d_mode_rejected_even_without_a_detection(self):
        with patch.object(rtmpose, "verified", return_value=b""), patch.object(rtmpose, "session") as start:
            frame = np.zeros((32, 32, 3), np.uint8)
            start.return_value.run.return_value = ([[]], [[]])
            plain = rtmpose.load(Path("absent"))
            infer = rtmpose.load(Path("absent"), sam=True)
            with self.assertRaises(ValueError):
                plain(frame, focal35=50)
            for bad in (True, False, "50", [], 0, .99, 65535.1, 10**400, math.inf, -math.inf, math.nan):
                with self.subTest(value=bad), self.assertRaises(ValueError):
                    infer(frame, focal35=bad)
            start.return_value.run.assert_not_called()

    def test_cli_rejects_invalid_options_before_reading_stdin(self):
        cmd = [sys.executable, "-IB", rtmpose.__file__, "--model", "absent", "--surface"]
        for args in (["--focal35", "50"], ["--sam3d", "--focal35", "nan"],
                     ["--sam3d", "--focal35", "65536"], ["--sam3d", "--focal35", "bad-value"]):
            run = subprocess.run(cmd + args, input=b"", capture_output=True, timeout=10)
            self.assertEqual((run.returncode, run.stdout), (2, b""))
            self.assertNotIn(b"bad-value", run.stderr)

    def test_known_projection_and_surface_require_the_same_camera(self):
        # 360 x 240 frame, 60 mm equivalent -> f = 600 px. (5, 2, 0) cm
        # in MHR coordinates maps to (0.05, -0.02, 3) m and pixel (190, 116).
        frame = np.zeros((240, 360, 3), np.uint8)
        detector, estimator, body = Mock(), Mock(), Mock()
        detector.run.return_value = (np.array([[[0, 0, 416, 277, .9]]]), [[0]])
        x, y = np.zeros((1, 17, 384)), np.zeros((1, 17, 512))
        x[:, :, 192] = y[:, :, 256] = .9
        estimator.run.return_value = (x, y)
        tensors = [np.zeros(s, np.float32) for s in sam_surface._SHAPES]
        pixels, xyz, trans, _, state, _, sampled = tensors
        xyz[:] = [.05, -.02, 0]
        trans[:] = [0, 0, 3]
        state[:, :, 7] = 1
        sampled[:] = [5, 2, 0]

        # Stub model weights only. Keep both projection checks, guide matching,
        # the sparse surface checks and actual camera-space serialization.
        def predict(names, feed):
            f = float(feed["camera"][0, 0])
            pixels[:] = [180 + f/60, 120 - f/150]
            return tensors[:len(names)]

        body.run.side_effect = predict
        decoder = object.__new__(sam_surface._Decoder)
        decoder.faces = ""
        decoder.deform = Mock(return_value=np.tile([5., 2., 0.], (18439, 1)))
        decoder.ids = np.arange(468)
        decoder.map_vertices = np.eye(70, 468)
        decoder.map_joints = np.zeros((70, 127))
        sessions = [detector, estimator, body, detector, estimator]
        with patch.object(rtmpose, "verified", return_value=b""), \
                patch.object(rtmpose, "session", side_effect=sessions), \
                patch.object(sam_surface, "prepare", return_value=(b"", decoder)), \
                patch("pose_metal.prepare", return_value=lambda feed: predict(sam_surface.OUTPUTS, feed)):
            infer = rtmpose.load(Path("absent"), sam=True, surface=True)
            metal = rtmpose.load(Path("absent"), sam=True, surface=True, metal=True)

        old = infer(frame)
        pose = infer(frame, focal35=60)
        self.assertEqual(metal(frame, focal35=60), pose)
        guide = pose["bodies"][0]["guide"]
        self.assertEqual(guide["nose"], [190/360, 116/240, 1.])
        self.assertNotEqual(old["bodies"][0]["guide"], guide)
        self.assertEqual(set(pose), {"width", "height", "digest", "bodies"})
        self.assertEqual(set(pose["bodies"][0]), {"guide", "joints"})
        self.assertEqual(old["digest"], pose["digest"])
        self.assertEqual(old["bodies"][0]["joints"], pose["bodies"][0]["joints"])
        self.assertIsNone(sam_body.estimate(tensors, (360, 240), None))
        self.assertIsNone(decoder(tensors, 360, 240))
        self.assertIsNone(infer(frame, guide=guide))
        self.assertIsNone(infer(frame, guide=guide, focal35=50))

        stream = io.BytesIO()
        stream.write(json.dumps({"guide": guide}).encode() + b"\n")
        Image.fromarray(frame).save(stream, "PNG")
        stream.seek(0)
        with patch.object(rtmpose, "load", return_value=metal):
            surface = rtmpose.surface_request(Path("absent"), stream, metal=True, focal35=60)
        self.assertEqual(set(surface), {"format", "width", "height", "vertices", "faces"})
        self.assertEqual(infer(frame, guide=guide, focal35=60), surface)
        # Windows opts in per lease. Detach the current tensors before ORT
        # reuses them, then decode once without another forward or RGB frame.
        retained, select = infer(frame, retain=True, focal35=60)
        self.assertEqual(retained, pose)
        infer(frame, focal35=50)
        self.assertIsNone(select(old["bodies"][0]["guide"]))
        self.assertEqual(select(guide), surface)
        self.assertIsNone(select(guide))
        with self.assertRaises(ValueError):
            infer(frame, guide=guide, retain=True)
        vertices = np.frombuffer(base64.b64decode(surface["vertices"]), "<f4").reshape(18439, 3)
        np.testing.assert_allclose(vertices[0], [1/60, -1/150, 1])
        # A longer focal length must not widen the sparse landmark tolerance.
        decoder.map_vertices[0, 0] += .3
        self.assertIsNone(decoder(tensors, 360, 240, focal35=60))
        self.assertEqual(infer(frame, focal35=None), old)
        self.assertEqual(infer(frame), old)


if __name__ == "__main__":
    unittest.main()
