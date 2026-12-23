"""Offline synthetic SCRFD-10GF/LVFace-B frames and authenticated task wire fixtures."""
import base64
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import windows_worker as worker

WEIGHTS = ("det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md")

FACE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
FRAME = dict(width=200, height=100, digest=base64.b64encode(bytes(32)).decode())
ROW = dict(box=[0., .1, .5, 1.], eyes=[[.2, .3], [.6, .3]], confidence=.9, vector=[1.] + [0.] * 511)


class FaceProtocol(unittest.TestCase):
    def test_old_face_profile_cannot_read_an_input_even_when_the_lease_claims_it(self):
        retired = "face/YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
        client = SimpleNamespace(call=lambda *args: self.fail("no request for obsolete tasks"))
        with self.assertRaises(worker.DeviceError):
            worker.process(client, None, dict(lease="old", profile=retired), lambda: False, profile=retired)

    def test_only_frame_observations_are_submitted_including_successful_no_detection(self):
        sent = []
        lease = dict(lease="frame-lease", profile=FACE)
        image = b"synthetic"
        digest = base64.b64encode(hashlib.sha256(image).digest()).decode()

        def call(op, fields):
            if op == "jobs.input":
                return dict(state="ok", size=len(image), extension="png", encoding="binary-v1",
                            digest=digest, data=image)
            sent.append((op, fields))
            return dict(state="accepted" if op == "jobs.submit" else "failed")

        def submit(faces):
            return worker.process(SimpleNamespace(call=call), lambda _: faces, dict(lease, frame=digest),
                                  lambda: False, profile=FACE)

        for detections in ([], [ROW, dict(ROW, eyes=[])], [ROW] * 64):
            faces = dict(FRAME, detections=detections)
            self.assertEqual(submit(faces), "accepted")
            self.assertEqual(sent.pop(), ("jobs.submit", dict(lease, faces=faces)))
        self.assertEqual(submit(None), "failed")
        self.assertEqual(sent.pop(), ("jobs.fail", dict(lease, reason="decode")))
        for bad in (dict(FRAME, detections=[], path="private"), dict(FRAME, detections=[ROW] * 65),
                    dict(FRAME, detections=[dict(ROW, identity="unconfirmed")]),
                    dict(FRAME, detections=[dict(ROW, vector=[0.] * 512)]),
                    dict(FRAME, detections=[dict(ROW, vector=[1.] + [0.] * 127)]),
                    dict(FRAME, detections=[dict(ROW, vector=[1.])]),
                    dict(FRAME, detections=[dict(ROW, box=[0, .1, .2, .1])]),
                    dict(FRAME, detections=[dict(ROW, confidence=True)]),
                    dict(FRAME, detections=[dict(ROW, eyes=[[.1, float("nan")], [.1, .2]])]),
                    dict(FRAME, width=2561, detections=[]), dict(FRAME, digest="", detections=[])):
            with self.assertRaises(worker.EncoderStopped):
                submit(bad)
            self.assertEqual(sent.pop(), ("jobs.fail", dict(lease, reason="encode")))


class FaceRuntime(unittest.TestCase):
    def test_cpu_is_never_an_option_even_for_the_offline_model_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run([sys.executable, "-IBS", worker.__file__, "--face", "--check-model",
                                     "--model", tmp, "--device", "cpu"], capture_output=True, timeout=10, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("CUDA", result.stderr)

    def test_offline_face_check_reports_only_cuda_candidate_capability_without_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run([sys.executable, "-IBS", worker.__file__, "--face", "--check-model",
                                     "--model", tmp], capture_output=True, timeout=10, text=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual((report["profile"], report["device"], report["dimensions"]), (FACE, "cuda", 512))
        self.assertFalse(report["ready"])
        self.assertIn("CUDA", str(report["actions"]))
        self.assertNotIn(tmp, result.stdout + result.stderr)

    def test_cuda_preflight_precedes_upright_rgb_digest_and_bgr_detection(self):
        try:
            from PIL import Image
            import numpy
        except ImportError:
            self.skipTest("Pillow and NumPy required for upright image checks")
        source = io.BytesIO()
        exif = Image.Exif()
        exif[274] = 6
        Image.frombytes("RGB", (1, 2), b"RGBrgb").save(source, format="PNG", exif=exif)
        frames, backends = [], []
        engine = object(), object()

        def load(directory, backend="cpu"):
            self.assertEqual(directory, root)
            backends.append(backend)
            return engine

        def detect(frame, detector, encoder):
            self.assertEqual((detector, encoder), engine)
            frames.append(frame.tobytes())
            return [ROW]

        sdk = SimpleNamespace(FACE_PROFILE=FACE, WEIGHTS=dict.fromkeys(WEIGHTS), load=load, detect_normalized=detect)
        with tempfile.TemporaryDirectory() as tmp, patch.dict(sys.modules, detector=sdk):
            root = Path(tmp).resolve()
            for name in WEIGHTS:
                with self.assertRaises(ValueError):
                    worker.prepare_faces(root)
                (root / name).write_bytes(b"asset")
            with patch.object(sdk, "FACE_PROFILE", "wrong"):
                with self.assertRaises(ValueError):
                    worker.prepare_faces(root)
            self.assertFalse(backends)
            encode = worker.prepare_faces(root)
            self.assertEqual(backends, ["cuda"])
            self.assertIsNone(encode(b"invalid"))
            result = encode(source.getvalue())
        self.assertEqual(frames, [b"bgrBGR"])
        self.assertEqual(result, dict(width=2, height=1, detections=[ROW],
                         digest=base64.b64encode(hashlib.sha256(b"rgbRGB").digest()).decode()))

    def test_failed_cuda_preflight_never_retries_on_cpu_or_reports_ready(self):
        try:
            import numpy
        except ImportError:
            self.skipTest("NumPy required for the encoder")
        backends = []

        def load(directory, backend="cpu"):
            backends.append(backend)
            raise RuntimeError("private provider failure")

        sdk = SimpleNamespace(FACE_PROFILE=FACE, WEIGHTS=dict.fromkeys(WEIGHTS), load=load)
        with tempfile.TemporaryDirectory() as tmp, patch.dict(sys.modules, detector=sdk):
            root = Path(tmp).resolve()
            for name in WEIGHTS:
                (root / name).write_bytes(b"asset")
            report = worker.model_report(SimpleNamespace(face=True, model=root, device="cuda"))
        self.assertEqual(backends, ["cuda"])
        self.assertFalse(report["ready"])
        self.assertIn("CUDA", str(report["actions"]))
        self.assertNotIn("private", str(report))
