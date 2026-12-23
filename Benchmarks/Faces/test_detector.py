"""Shared detector contracts. Synthetic tensors only, optional verified local models."""
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import detector

try:
    import cv2
    import numpy as np
    import onnxruntime as ort
except ImportError:
    ort = None


def blank_output():
    return [np.zeros((rows, channels), np.float32)
            for channels in (1, 4, 10) for rows in (28800, 7200, 1800)]


@unittest.skipUnless(ort, "local ORT runtime required")
class Detection(unittest.TestCase):
    def setUp(self):
        self.scrfd, self.lvface = Mock(), Mock()
        self.scrfd.run.return_value = blank_output()
        self.lvface.run.return_value = [np.array([[3., 4.] + [0.] * 510], np.float32)]

    def test_second_anchor_recovers_a_rotated_crop_and_true_frame_coordinates(self):
        # 480x240 doubles into the top half of SCRFD's canvas. A rotated face
        # maps template pixel (x,y) to frame pixel (200-y,40+x).
        image = np.zeros((240, 480, 3), np.uint8)
        image[95, 130] = [0, 127, 255]
        image[40, 200] = [255, 0, 0]
        outputs = self.scrfd.run.return_value
        anchor = (12 * 60 + 16) * 2 + 1  # stride 16, center (256,192)
        outputs[1][anchor] = .875
        outputs[4][anchor] = [6, 9, 10, 8]
        outputs[7][anchor] = [
            2.5379625, -2.213175, 2.562325, 2.191475, .032925, .00315,
            -2.5456875, -1.8063125, -2.5255125, 1.8412375]
        faces = detector.detect_normalized(image, self.scrfd, self.lvface)
        self.assertEqual(len(faces), 1)
        self.assertEqual(set(faces[0]), {"box", "eyes", "confidence", "vector"})
        self.assertEqual(faces[0]["confidence"], .875)
        np.testing.assert_allclose(faces[0]["box"], [80/480, 24/240, 208/480, 160/240], atol=1e-6)
        np.testing.assert_allclose(faces[0]["eyes"], [[148.3037/480, 78.2946/240],
                                                      [148.4986/480, 113.5318/240]], atol=1e-6)
        np.testing.assert_allclose(faces[0]["vector"], [.6, .8] + [0.] * 510)
        blob = self.scrfd.run.call_args.args[1]["input.1"]
        self.assertEqual(blob.shape, (1, 3, 960, 960))
        self.assertEqual(blob.dtype, np.float32)
        np.testing.assert_allclose(blob[0, :, 500, 200], [-.99609375] * 3)
        aligned = self.lvface.run.call_args.args[1]["data"]
        self.assertEqual(aligned.shape, (1, 3, 112, 112))
        self.assertEqual(aligned.dtype, np.float32)
        np.testing.assert_allclose(aligned[0, :, 70, 55], [1., -1/255, -1.], atol=1e-7)
        np.testing.assert_allclose(aligned[0, :, 0, 0], [-1., -1., 1.])
        row, = detector.detect(image, self.scrfd, self.lvface)
        np.testing.assert_allclose(row["box"], [80/480, 24/240, 128/480, 136/240], atol=1e-6)

    def test_cross_level_nms_and_clipping_run_before_any_recognition(self):
        outputs = self.scrfd.run.return_value

        def face(level, center, radius, confidence):
            step = (8, 16, 32)[level]
            index = (center[1] // step * (960 // step) + center[0] // step) * 2
            outputs[level][index] = confidence
            outputs[3 + level][index] = radius / step
            outputs[6 + level][index] = [-1, -.5, 1, -.5, 0, 0, -.5, 1, .5, 1]

        face(0, (192, 192), 80, .625)
        face(2, (192, 192), 64, .875)  # wins over the overlapping stride-8 box
        face(0, (416, 448), 96, .5)
        face(2, (0, 0), 64, .75)  # one eye off the left edge
        face(1, (192, 640), 32, .99)  # padding
        face(2, (768, 192), 32, .499)
        image = np.full((480, 960, 3), [0, 51, 255], np.uint8)
        rows = detector.detect_normalized(image, self.scrfd, self.lvface)
        self.assertEqual([row["confidence"] for row in rows], [.875, .75, .5])
        self.assertEqual(self.lvface.run.call_count, 3)
        np.testing.assert_allclose(rows[0]["box"], [128/960, 128/480, 256/960, 256/480])
        np.testing.assert_allclose(rows[1]["box"], [0, 0, 64/960, 64/480])
        self.assertEqual(rows[1]["eyes"], [])
        self.assertEqual(rows[2]["box"][3], 1.)
        blob = self.scrfd.run.call_args.args[1]["input.1"]
        np.testing.assert_allclose(blob[0, :, 0, 0], [.99609375, -.59765625, -.99609375])

    def test_invalid_source_or_network_output_cannot_masquerade_as_an_empty_frame(self):
        for image in (np.zeros((2561, 2, 3), np.uint8), np.zeros((2, 2, 3), np.float32),
                      np.zeros((0, 2, 3), np.uint8), np.zeros((2, 2), np.uint8)):
            with self.assertRaises(ValueError):
                detector.detect_normalized(image, self.scrfd, self.lvface)
        image = np.zeros((480, 640, 3), np.uint8)
        self.assertEqual(detector.detect_normalized(image, self.scrfd, self.lvface), [])
        for malformed in (np.zeros((12800, 1)), np.full((28800, 1), np.nan),
                          np.full((28800, 1), -.1), np.full((28800, 1), 1.1)):
            self.scrfd.run.return_value[0] = malformed.astype(np.float32)
            with self.assertRaises(ValueError):
                detector.detect_normalized(image, self.scrfd, self.lvface)
        self.lvface.run.assert_not_called()

    def test_crowd_is_capped_before_alignment_and_weak_vectors_never_escape_unnormalized(self):
        outputs = self.scrfd.run.return_value
        for i in range(72):
            index = ((i // 9 + 1) * 120 + i % 9 + 1) * 2
            outputs[0][index] = .75
            outputs[3][index] = .4
            outputs[6][index] = [-.1, -.1, .1, -.1, 0, 0, -.1, .1, .1, .1]
        # Squaring this value in float32 loses too much precision for a unit vector.
        self.lvface.run.return_value = [np.array([[4e-23] + [0.] * 511], np.float32)]
        image = np.zeros((960, 960, 3), np.uint8)
        rows = detector.detect_normalized(image, self.scrfd, self.lvface)
        self.assertEqual(len(rows), 64)
        self.assertEqual(self.lvface.run.call_count, 64)
        self.assertTrue(all(row["vector"][0] == 1. for row in rows))


class Runtime(unittest.TestCase):
    def test_profile_and_required_assets_move_together(self):
        self.assertEqual(detector.FACE_PROFILE, "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2")
        self.assertEqual(set(detector.WEIGHTS), {
            "det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"})
        self.assertEqual(detector.PROTOCOL["profile"], detector.FACE_PROFILE)
        self.assertEqual(detector.PROTOCOL["dimensions"], 512)
        self.assertEqual(detector.PROTOCOL["longSide"], 960)
        if os.getenv("LUMA_FACE_MODELS"):
            detector.verify(Path(os.environ["LUMA_FACE_MODELS"]))

    def test_permission_text_must_be_present_and_unchanged_before_starting_ort(self):
        with tempfile.TemporaryDirectory() as tmp:
            models = Path(tmp)
            for name in detector.WEIGHTS:
                (models / name).write_bytes(b"abc")
            pin = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            with patch.dict(detector.WEIGHTS, dict.fromkeys(detector.WEIGHTS, pin)):
                detector.verify(models)
                (models / "LVFace-README.md").write_bytes(b"changed")
                for action in (detector.verify, detector.load):
                    with self.assertRaisesRegex(ValueError, "LVFace-README.md"):
                        action(models)
                (models / "SCRFD-README.md").unlink()
                with self.assertRaisesRegex(ValueError, "SCRFD-README.md"):
                    detector.verify(models)

    @unittest.skipUnless(ort, "local ORT runtime required")
    def test_load_probes_both_networks_and_rejects_cpu_substitution(self):
        with tempfile.TemporaryDirectory() as tmp:
            models = Path(tmp)
            for name in detector.WEIGHTS:
                (models / name).write_bytes(b"abc")
            pin = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            with patch.dict(detector.WEIGHTS, dict.fromkeys(detector.WEIGHTS, pin)):
                scrfd, lvface = Mock(), Mock()
                scrfd.get_providers.return_value = lvface.get_providers.return_value = ["CPUExecutionProvider"]
                scrfd.run.return_value = blank_output()
                lvface.run.return_value = [np.ones((1, 512), np.float32)]
                with patch.object(ort, "InferenceSession", side_effect=[scrfd, lvface]):
                    self.assertEqual(detector.load(models, "mac"), (scrfd, lvface))
                for model in (scrfd, lvface):
                    model.disable_fallback.assert_called_once()
                    model.run.assert_called_once()
                for bad in (np.ones((1, 128)), np.zeros((1, 512)), np.full((1, 512), np.nan)):
                    lvface.run.return_value = [bad.astype(np.float32)]
                    with patch.object(ort, "InferenceSession", side_effect=[scrfd, lvface]), \
                            self.assertRaises(ValueError):
                        detector.load(models)
                with patch.object(ort, "InferenceSession", return_value=scrfd), self.assertRaises(RuntimeError):
                    detector.load(models, "cuda")
                scrfd.get_providers.return_value = ["CUDAExecutionProvider", "CPUExecutionProvider"]
                with patch.object(ort, "InferenceSession", side_effect=[scrfd, lvface]), \
                        self.assertRaises(RuntimeError):
                    detector.load(models, "cuda")
                lvface.get_providers.return_value = ["CUDAExecutionProvider", "CPUExecutionProvider"]
                lvface.run.return_value = [np.ones((1, 512), np.float32)]
                with patch.object(ort, "InferenceSession", side_effect=[scrfd, lvface]) as start:
                    self.assertEqual(detector.load(models, "cuda"), (scrfd, lvface))
                    for call in start.call_args_list:
                        self.assertEqual(call.kwargs["providers"], [("CUDAExecutionProvider", {"use_tf32": "0"})])
                with self.assertRaises(ValueError):
                    detector.load(models, "unknown")
