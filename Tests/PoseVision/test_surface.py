"""Single-person surface contract. No image, model files or network required by default."""
import base64
import hashlib
import io
import json
import os
import struct
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Semantic"))
import rtmpose
import sam_body
import sam_surface


def guide(offset=0.):
    return {key: [.15 + i*.02 + offset, .1 + i*.04, 1.] for i, key in enumerate(sam_body.MHR)}


class Request(unittest.TestCase):
    def test_bad_header_returns_null_before_opening_models_or_decoding(self):
        command = [sys.executable, "-IB", rtmpose.__file__, "--model", "absent", "--sam3d", "--surface"]
        run = subprocess.run(command, input=b'{"guide":null}\n', capture_output=True, timeout=10)
        self.assertEqual((run.returncode, run.stdout, run.stderr), (0, b"null\n", b""))

    def test_only_one_strict_guide_precedes_the_pixel_stream(self):
        target = guide()
        line = json.dumps({"guide": target}, indent=None).encode()
        stream = io.BytesIO(line + b"\n\x89PNG")
        self.assertEqual(sam_surface.read_request(stream), target)
        self.assertEqual(stream.read(), b"\x89PNG")
        duplicate = b'{"guide":null,' + line[1: ]
        self.assertFalse(sam_surface.read_request(io.BytesIO(duplicate + b"\n")))
        for bad in (line, line + b" " * 8192 + b"\n", b"\xff\n", b'{"guide": []}\n'):
            self.assertIsNone(sam_surface.read_request(io.BytesIO(bad)))
        for value in ({"guide": target, "more": "D523AA17-7D70-4F7E-AF1C-F012BCA06CB5"},
                      {"guide": target, "index": 0}, {"guide": dict(target, root=[1, 1, 1])},
                      {"guide": dict(target, leftHip=[.5, .6, 1.2])}, {"guide": dict(target, nose=[.1, .2, True])},
                      {"guide": dict(target, nose=[.1, .2, float("nan")])}, {"guide": dict(target, nose=[.1, .2, 7])}):
            self.assertIsNone(sam_surface.read_request(io.BytesIO(json.dumps(value).encode()+b"\n")))


class SurfaceSelection(unittest.TestCase):
    # Numerical rays and model outputs only. No photo or subject identifier.
    @staticmethod
    def choose(target, locations, proposals):
        observations = [{k: dict(x=x, y=y, confidence=.8) for k, (x, y, _) in rays.items()}
                        for rays in locations]
        return sam_surface.select(target, observations, [400]*len(observations), (640, 480),
                                  ((index, rays, None, payload) for index, rays, payload in proposals))

    def test_order_is_never_the_selection_key(self):
        a, b = guide(), guide(.42)
        self.assertEqual(self.choose(b, [a, b], [(1, b, "b"), (0, a, "a")]), "b")
        self.assertEqual(self.choose(a, [b, a], [(1, a, "a"), (0, b, "b")]), "a")
        self.assertIsNone(self.choose(b, [a, b], [(0, b, "b"), (1, a, "a")]))
        self.assertIsNone(self.choose(b, [a, b], [(0, a, "a")]))
        self.assertIsNone(self.choose(b, [a, b], [(0, a, "a"), (1, b, "b"), (1, a, "a")]))

    def test_rejected_if_rays_lack_a_unique_mutual_match(self):
        a, b = guide(), guide(.42)
        self.assertIsNone(self.choose(a, [a, a], [(0, a, "a")]))
        self.assertIsNone(self.choose(a, [a, b], [(0, a, "a"), (1, a, "b")]))
        self.assertIsNone(self.choose(a, [a, b], [(0, a, "a"), (1, guide(.001), "b")]))
        for key in a:
            for axis in range(3):
                revised = guide()
                revised[key][axis] += .001
                self.assertIsNone(self.choose(revised, [a], [(0, a, "a")]))
        self.assertIsNone(self.choose({"nose": [.2, .3, 1]}, [a], [(0, a, "a")]))
        self.assertIsNone(self.choose(a, [a], []))


class Modes(unittest.TestCase):
    def test_request_is_opt_in_and_cannot_downgrade_to_a_pose(self):
        with self.assertRaises(ValueError):
            rtmpose.load(Path("absent"), surface=True)

    def test_no_surface_trace_or_cache(self):
        with self.assertRaises(ValueError):
            rtmpose.load(Path("absent"), surface=True, sam=True, trace=Path("absent"))


class Geometry(unittest.TestCase):
    def test_wire_format_is_relative_and_bounded(self):
        vertices = np.zeros((18439, 3), np.float32)
        vertices[:, 2] = 4
        vertices[0] = (2, -1, 6)
        encoded = sam_surface.encode_vertices(vertices)
        raw = base64.b64decode(encoded, validate=True)
        self.assertEqual(len(raw), 18439*12)
        self.assertEqual(raw[:12], struct.pack("<fff", .5, -.25, 1.5))
        self.assertEqual(np.median(np.frombuffer(raw, "<f4")[2::3]), 1.)
        self.assertEqual(sam_surface.encode_vertices(vertices*3), encoded)
        self.assertEqual(vertices[0, 2], 6)
        with self.assertRaises(ValueError):
            sam_surface.encode_vertices(vertices[:-1])
        for point in ((0, 0, -1), (0, 0, 0), (np.nan, 0, 1), (0, np.inf, 1), (65, 0, 4), (0, 0, 65)):
            vertices[0] = point
            with self.assertRaises(ValueError):
                sam_surface.encode_vertices(vertices)


@unittest.skipUnless(os.environ.get("LUMA_MHR_TEST_MODEL"), "requires the pinned local SAM and MHR assets")
class Assets(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = Path(os.environ["LUMA_MHR_TEST_MODEL"])
        cls.payload = rtmpose.verified(cls.root, sam_body.MODEL, sam_body.CHECKSUM)

    def test_wrong_license_or_untrusted_asset_path_never_opens_a_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            with self.assertRaises(FileNotFoundError):
                sam_surface.prepare(self.payload, base, metal=True)
            (base / "LICENSE.txt").write_bytes(bytes(11358))
            with self.assertRaisesRegex(ValueError, "digest"):
                sam_surface.prepare(self.payload, base, metal=True)
            if os.name != "nt":
                # An empty symlink destination distinguishes early refusal of
                # the directory from consulting a file inside the redirection.
                path = base / "linked"
                (base / "empty").mkdir()
                path.symlink_to(base / "empty", target_is_directory=True)
                with self.assertRaisesRegex(ValueError, "asset path"):
                    sam_surface.prepare(self.payload, path, metal=True)

    def test_expanded_onnx_only_declares_preexisting_outputs(self):
        import onnx
        data, _ = sam_surface.prepare(self.payload, self.root / "mhr", metal=False)
        graph = onnx.load_model_from_string(data)
        self.assertEqual([v.name for v in graph.graph.output[-4:]], sam_surface.OUTPUTS[3:])
        del graph.graph.output[-4:]
        del data
        self.assertEqual(hashlib.sha256(graph.SerializeToString()).hexdigest(), sam_body.CHECKSUM)

    def test_one_onnx_session_requests_mesh_outputs_only_for_an_explicit_selection(self):
        # Replace only the provider. Exercise the checked graph and a
        # synthetic crop without needing a GPU or a real photograph.
        detector, estimator, body = Mock(), Mock(), Mock()
        for model in (detector, estimator, body):
            model.get_providers.return_value = ["CPUExecutionProvider"]
        detector.run.return_value = (np.array([[[0, 0, 416, 416, .9]]]), [[0]])
        x, y = np.zeros((1, 17, 384)), np.zeros((1, 17, 512))
        x[:, :, 192] = y[:, :, 256] = .9
        estimator.run.return_value = (x, y)
        # Zero depth makes this a rejected candidate in either mode.
        shapes = [(1, 70, 2), (1, 70, 3), (1, 3), (1, 45), (1, 127, 8), (1, 3000), (1, 468, 3)]
        body.run.side_effect = lambda names, feed: [np.zeros(s, np.float32) for s in shapes[:len(names)]]
        with patch("onnxruntime.InferenceSession", side_effect=[detector, estimator, body]):
            infer = rtmpose.load(self.root, sam=True, surface=True)
            image = np.zeros((96, 96, 3), np.uint8)
            pose = infer(image)
            self.assertIsNone(infer(image, guide=guide()))
            self.assertEqual(infer(image), pose)
        ordinary = ["keypoints_2d", "keypoints_3d", "cam_t"]
        self.assertEqual([call.args[0] for call in body.run.call_args_list],
                         [ordinary, sam_surface.OUTPUTS, ordinary])

    def test_release_geometry_agrees_with_its_sparse_decoder(self):
        # Reference pose from the pinned head only. No photo, inference on a test image or user data.
        import onnx
        import onnxruntime as ort
        root, payload = self.root, self.payload
        data, decoder = sam_surface.prepare(payload, root / "mhr", metal=True)
        self.assertIs(data, payload)
        graph = onnx.load_model_from_string(payload)
        head = onnx.utils.Extractor(graph).extract_model(
            ["cat_108", "slice_477"], ["keypoints_3d", "index_put_228", "relu_26", "index_put_229"])
        options = ort.SessionOptions()
        options.intra_op_num_threads = 1
        session = ort.InferenceSession(head.SerializeToString(), options, providers=["CPUExecutionProvider"])
        shape = np.zeros((1, 45), np.float32)
        xyz, state, activations, sparse = session.run(None, {"cat_108": np.zeros((1, 204), np.float32), "slice_477": shape})
        trans = np.array([[0, .8, 3]], np.float32)
        camera = xyz+trans
        image = camera[:, :, :2]*1000/camera[:, :, 2:]+[300, 400]
        output = [image, xyz, trans, shape, state, activations, sparse]
        surface = decoder(output, 600, 800)
        self.assertEqual(set(surface), {"format", "width", "height", "vertices", "faces"})
        self.assertEqual((surface["format"], surface["width"], surface["height"]), ("mhr-lod1-v1", 600, 800))
        faces = base64.b64decode(surface["faces"], validate=True)
        self.assertEqual(len(faces), 36874*6)
        self.assertEqual(hashlib.sha256(faces).hexdigest(),
                         "f2ac1f031a34dc4fd475b5d735904a65c2cd1b76a37c77ff2c44cb77597a5c36")
        vertices = np.frombuffer(base64.b64decode(surface["vertices"], validate=True), "<f4").reshape(18439, 3)
        self.assertTrue(np.isfinite(vertices).all())
        self.assertEqual(np.median(vertices[:, 2]), 1.)
        self.assertLessEqual(np.max(np.abs(vertices)), 16.)
        self.assertGreater(vertices[:, 2].min(), 0.)
        self.assertIsNone(decoder(output, 800, 600))
        self.assertIsNone(decoder(output[:3], 600, 800))
        self.assertIsNone(decoder(output, 0, 800))
        self.assertIsNone(decoder(output, 600, True))
        self.assertIsNone(decoder(output, 600, 2561))
        sparse[0, 1, 1] += 5
        self.assertIsNone(decoder(output, 600, 800))


if __name__ == "__main__":
    unittest.main()
