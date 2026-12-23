import base64
import hashlib
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import windows_worker as worker
import rtmpose as rt


class RTMPosePipeline(unittest.TestCase):
    def test_wire_profile_and_no_synthetic_root(self):
        import job_results as wire
        import sam_body
        self.assertEqual(wire.POSE_V4, sam_body.PROFILE)
        self.assertEqual(wire.POSE_V3, rt.PROFILE)
        point = dict(x=.5, y=.5, confidence=.8, visibility="visible")
        pose = dict(width=1, height=1, digest=base64.b64encode(bytes(32)).decode(),
                    bodies=[dict(joints=dict(root=point))])
        with self.assertRaises(ValueError):
            wire.encode(dict(profile=rt.PROFILE, lease="x", pose=pose))

    def test_new_profile_preserves_the_simcc_peak_above_one(self):
        points = [(0, 0, 0)] * 17
        points[5] = (.8, .2, 1.031)
        self.assertNotIn("leftShoulder", rt.observations(points))
        p = rt.observations(points, retain_peak=True)["leftShoulder"]
        self.assertEqual((p["confidence"], p["rawScore"], p["visibility"]), (1, 1.031, "visible"))

    def test_cannot_attach_a_guide_to_two_overlapping_subjects(self):
        import sam_body
        joints = {k: dict(x=.1+.05*i, y=.2+.04*i, confidence=.8)
                  for i, k in enumerate(sam_body.MHR)}
        guide = {k: [p["x"], p["y"], 1] for k, p in joints.items()}
        self.assertEqual(sam_body.associate([joints], [guide], [540], (640, 480)), [guide])
        self.assertEqual(sam_body.associate([joints, joints], [guide, guide], [540,540], (640, 480)),
                         [None, None])
        self.assertEqual(sam_body.associate([joints, joints], [guide, None], [540,540], (640, 480)),
                         [None, None])
        moved = {k: [p[0]+.2, p[1], 1] for k, p in guide.items()}
        self.assertEqual(sam_body.associate([joints], [moved], [540], (640, 480)), [None])

    def test_a_turn_requires_agreement_with_both_eyes_without_reporting_gaze(self):
        import numpy as np
        import sam_body
        eyes = np.array([[44,55,.8], [60,40,.8], [40,40,.8]])
        camera = np.array([[-.06,0,-.1], [0,0,0], [0,0,0], [.07,0,0], [-.07,0,0]])
        def read():
            return sam_body.head_turn(eyes, eyes[:,:2], camera)
        self.assertEqual(read(), "left")
        camera[0,0] *= -1
        self.assertIsNone(read())
        eyes[0,0] = 56
        self.assertEqual(read(), "right")
        eyes[1,2] = .6
        self.assertIsNone(read())
        eyes[1,2] = .8
        eyes[2,0] = 55
        self.assertIsNone(read())

    def test_alpha_is_composited_before_inference(self):
        import io
        from PIL import Image
        data = io.BytesIO()
        Image.new("RGBA", (1, 1), (255, 0, 0, 0)).save(data, "PNG")
        self.assertEqual(worker.decode(data.getvalue(), pose=True).getpixel((0, 0)), (0, 0, 0))
        data.seek(0)
        with Image.open(data) as image:
            self.assertEqual(rt.rgb_pixels(image).getpixel((0,0)), (0,0,0))

    def test_cuda_must_not_silently_fall_back(self):
        runtime = Mock()
        runtime.InferenceSession.return_value.get_providers.return_value = ["CPUExecutionProvider"]
        with self.assertRaises(RuntimeError):
            rt.session(runtime, b"example", True)

    def test_pose_model_root_gets_the_node_local_directory_check(self):
        with patch.object(worker, "check_local_directory", side_effect=ValueError), patch.object(rt, "load") as load:
            with self.assertRaises(ValueError):
                worker.prepare_pose(Path("models"), sam=True)
            load.assert_not_called()

    def test_windows_retains_delayed_cudnn_dll_search_for_this_process(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, PATH="system"), \
                patch.object(os, "add_dll_directory", create=True) as add:
            site = Path(tmp).resolve()
            runtime = Mock(__file__=str(site / "onnxruntime" / "__init__.py"))
            cudnn = site / "nvidia" / "cudnn" / "bin"
            cudnn.mkdir(parents=True)
            (site / "nvidia" / "unrelated" / "bin").mkdir(parents=True)
            with patch.object(rt, "_dlls", {}):
                rt.prepare_windows_cuda(runtime)
                rt.prepare_windows_cuda(runtime)
                add.assert_called_once_with(str(cudnn))
                self.assertIn(add.return_value, rt._dlls.values())
                self.assertEqual(os.environ["PATH"].split(os.pathsep), [str(cudnn), "system"])
                runtime.preload_dlls.assert_called_with(directory="")

    def test_lease_carries_only_pose_for_verified_frame(self):
        data = b"frame"
        digest = base64.b64encode(hashlib.sha256(data).digest()).decode()
        client = Mock()
        client.call.side_effect = [dict(state="ok", size=len(data), digest=digest, extension="jpg",
                                        encoding="binary-v1", data=data), dict(state="accepted")]
        job = dict(profile=rt.PROFILE, frame=digest, lease="example")
        result = {"bodies": []}
        self.assertEqual(worker.process(client, lambda raw: result, job, lambda: False,
                                        profile=rt.PROFILE), "accepted")
        client.call.assert_called_with("jobs.submit", dict(profile=rt.PROFILE, lease="example", pose=result))

    def test_anatomical_side_and_no_clamping(self):
        points = [(0, 0, .0)] * 17
        points[5:9] = [(.8,.3,.81), (.2,.3,.91), (.9,.5,.6), (-.01,.5,.9)]
        joints = rt.observations(points)
        self.assertEqual(set(joints), {"leftShoulder","rightShoulder","leftElbow"})
        self.assertEqual(joints["leftElbow"]["visibility"], "unknown")
        self.assertEqual(joints["leftShoulder"]["x"], .8)
