"""No models, user photos or service. Compare synthetic inputs with the shipping Windows decoder."""
import base64
from contextlib import nullcontext
import hashlib
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(ROOT / "Semantic"), str(ROOT / "deploy")]
import mac_worker
import windows_worker


class GemmaPipeTests(unittest.TestCase):
    def setUp(self):
        import numpy as np
        from PIL import Image
        self.calls = []
        self.limit = 4

        def images(frames):
            colors = [frame.getpixel((0, 0))[0] for frame in frames]
            self.calls.append(colors)
            if len(frames) > self.limit:
                raise RuntimeError("MPS backend out of memory")
            vectors = np.zeros((len(frames), 768), dtype=np.float32)
            vectors[range(len(frames)), colors] = 1.
            return vectors

        self.model = SimpleNamespace(images=images)
        torch = SimpleNamespace(inference_mode=nullcontext, mps=SimpleNamespace(empty_cache=lambda: None),
                                OutOfMemoryError=type("OutOfMemoryError", (RuntimeError,), {}))
        with patch.dict(sys.modules, torch=torch):
            self.engine = mac_worker.prepare_embeddings(self.model, "gemma")
        self.calls.clear()  # Exclude the startup probe.
        self.frames = []
        for color, fmt in enumerate(("PNG", "TIFF", "PNG", "PNG"), 1):
            data = io.BytesIO()
            Image.new("RGB", (4, 3), (color, 0, 0)).save(data, format=fmt)
            self.frames.append(data.getvalue())

    @staticmethod
    def packet(frames):
        header = json.dumps({"sizes": list(map(len, frames))}).encode()
        data = b"".join(frames)
        return struct.pack(">II", len(header), len(data)) + header + data

    def run_pipe(self, request):
        output = io.BytesIO()
        mac_worker.serve(self.engine, io.BytesIO(request), output)
        output.seek(0)

        def read():
            length, = struct.unpack(">I", output.read(4))
            return json.loads(output.read(length))

        self.assertEqual(read(), {"ready": True})
        replies = []
        while output.tell() < len(output.getvalue()):
            replies.append(read())
        return replies

    @staticmethod
    def vector(index):
        raw = bytearray(768 * 4)
        struct.pack_into("<f", raw, index * 4, 1.)
        return {"vector": base64.b64encode(raw).decode()}

    def test_one_embedding_batch_preserves_slots_across_decode_errors(self):
        first, second, _, fourth = self.frames
        request = self.packet([first, second, b"corrupt", fourth]) + self.packet([b"x", b"y"])
        request += struct.pack(">II", 2, len(second)) + b"{}" + second
        failed = {"error": "decode"}
        self.assertEqual(self.run_pipe(request), [
            {"results": [self.vector(1), self.vector(2), failed, self.vector(4)]},
            {"results": [failed, failed]},
            self.vector(2),
        ])
        self.assertEqual(self.calls, [[1, 2, 4], [2]])

    def test_rejects_invalid_batch_headers_before_reading_originals(self):
        def reject(engine, options, size):
            header = json.dumps(options).encode()
            stream = io.BytesIO(struct.pack(">II", len(header), size) + header + b"xx")
            with self.assertRaises(ValueError):
                mac_worker.serve(engine, stream, io.BytesIO())
            self.assertEqual(stream.read(), b"xx")

        for sizes, n in [(None, 2), ("11", 2), ([], 0), ([2], 2), ([1] * 5, 5), ([True, 1], 2),
                         ([0, 2], 2), ([-1, 3], 2), ([1., 1], 2), ([1, 1], 3),
                         ([(32 << 20) + 1, 1], (32 << 20) + 2), ([32 << 20] * 4, (128 << 20) + 1)]:
            reject(self.engine, {"sizes": sizes}, n)
        for key in ("path", "lease", "camera", "reuse"):
            reject(self.engine, {"sizes": [1, 1], key: True}, 2)
        for mode in ("large", "pose", "face"):
            reject(mac_worker.Engine(None, mode=mode), {"sizes": [1, 1]}, 2)
        with self.assertRaises(ValueError):
            self.run_pipe(self.packet(self.frames)[:-1])
        self.assertEqual(self.calls, [])

    def test_mps_retries_same_images_in_smaller_groups_and_keeps_reduced_limit(self):
        self.limit = 2
        request = self.packet(self.frames) + self.packet(self.frames[1:])
        self.assertEqual(self.run_pipe(request), [
            {"results": [self.vector(i) for i in (1, 2, 3, 4)]},
            {"results": [self.vector(i) for i in (2, 3, 4)]},
        ])
        self.assertEqual(self.calls, [[1, 2, 3, 4], [1, 2], [3, 4], [2, 3], [4]])

    def test_failed_inference_never_returns_partial_or_misaligned_vectors(self):
        request = self.packet(self.frames[:2])
        with patch.object(self.model, "images", side_effect=RuntimeError("invalid input")) as infer:
            with self.assertRaisesRegex(RuntimeError, "invalid input"):
                self.run_pipe(request)
            self.assertEqual(infer.call_count, 1)
        self.limit = 0
        with self.assertRaises(RuntimeError):
            self.run_pipe(request)
        self.assertEqual(self.calls, [[1, 2], [1]])
        self.model.images = lambda images: []
        with self.assertRaises(ValueError):
            self.run_pipe(request)


class EngineTests(unittest.TestCase):
    def test_face_engine_requires_verified_models_and_scores_upright_bgr_only(self):
        from PIL import Image
        source = io.BytesIO()
        Image.frombytes("RGB", (1, 2), b"RGBrgb").save(source, format="TIFF", tiffinfo={274: 6})
        raw = source.getvalue()
        frames, rows = [], []

        def verify(root):
            if not (root / "fixture").is_file():
                raise ValueError

        def detect(bgr, detector, encoder):
            self.assertEqual((detector, encoder), ("detector", "encoder"))
            self.assertTrue(bgr.flags.c_contiguous)
            frames.append(bgr.tobytes())
            return rows

        # Replace only the unavailable offline models at their shared API.
        sdk = SimpleNamespace(verify=verify, load=lambda root: ("detector", "encoder"), detect_normalized=detect)
        with tempfile.TemporaryDirectory() as tmp, patch.dict(sys.modules, detector=sdk):
            root = Path(tmp)
            (root / "fixture").touch()
            with self.assertRaises(ValueError):
                mac_worker.prepare_faces(root)  # Old detector, even if its own assets would verify.
            sdk.FACE_PROFILE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
            (root / "fixture").unlink()
            with self.assertRaises(ValueError):
                mac_worker.prepare_faces(root)
            (root / "fixture").touch()
            engine = mac_worker.prepare_faces(root)
            self.assertEqual(engine.encode(b"invalid", {}), dict(error="decode"))
            self.assertEqual(engine.encode(raw, {"camera": True}), dict(error="digest"))
            output = engine.encode(raw, {})
            self.assertEqual(frames, [b"bgrBGR"])
            self.assertEqual(output, dict(faces=dict(width=2, height=1, detections=[],
                             digest=base64.b64encode(hashlib.sha256(b"rgbRGB").digest()).decode())))
            # A 64-person frame of 512-dimensional JSON vectors exceeds the mesh limit.
            rows.extend([dict(box=[0., 0., 1., 1.], eyes=[], confidence=.93,
                              vector=[512 ** -.5] * 512)] * 64)
            message = struct.pack(">II", 2, len(raw)) + b"{}" + raw
            out = io.BytesIO()
            mac_worker.serve(engine, io.BytesIO(message), out)
            out.seek(0)
            out.read(4 + struct.unpack(">I", out.getvalue()[:4])[0])
            size, = struct.unpack(">I", out.read(4))
            self.assertGreater(size, 600 << 10)
            self.assertEqual(json.loads(out.read(size))["faces"]["detections"], rows)

    def test_single_page_tiff_is_upright_with_the_same_rgb_as_windows(self):
        from PIL import Image
        page = Image.frombytes("RGB", (3, 2), b"AAABBBCCCDDDEEEFFF")

        def tiff(image=page, orientation=6, **kwargs):
            out = io.BytesIO()
            image.save(out, format="TIFF", tiffinfo={274: orientation}, **kwargs)
            return out.getvalue()

        for pose in (True, False):
            for raw in [tiff(orientation=n) for n in range(1, 9)] + [
                    tiff(Image.new("RGBA", (3000, 30), (27, 71, 75, 0)))]:
                expected = windows_worker.decode(raw, pose=pose, tiff=not pose)
                result, _ = mac_worker.decode(raw, pose=pose, camera=False, tiff=not pose)
                self.assertEqual((result.size, result.tobytes()), (expected.size, expected.tobytes()))
            for raw in (tiff(orientation=9), tiff(save_all=True, append_images=[page])):
                with self.assertRaises(ValueError):
                    mac_worker.decode(raw, pose=pose, camera=False, tiff=not pose)
        with self.assertRaises(Image.UnidentifiedImageError):
            mac_worker.decode(tiff(), pose=False, camera=False)

    def test_color_orientation_transparency_and_focal_match_windows(self):
        from PIL import Image, ImageCms
        icc = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
        exif = Image.Exif()
        exif[274] = 6
        exif[0x8769] = {0xA405: 35}
        for fmt, mode, color in (("JPEG", "RGB", (15, 90, 60)), ("PNG", "RGBA", (8, 9, 3, 77))):
            data = io.BytesIO()
            image = Image.new(mode, (2700, 76), color)
            image.putpixel((17, 14), (242, 144, 10))
            image.save(data, format=fmt, exif=exif, icc_profile=icc)
            raw = data.getvalue()
            for pose in (True, False):
                with self.subTest(fmt=fmt, pose=pose):
                    expected, focal = windows_worker.decode(raw, pose=pose, with_focal=True)
                    result, lens = mac_worker.decode(raw, pose=pose, camera=True)
                    self.assertEqual(result.size, expected.size)
                    self.assertEqual((lens, focal), (35, 35))
                    self.assertEqual(result.tobytes(), expected.tobytes())


    def test_approved_selection_needs_no_second_upload_and_refuses_another_person(self):
        from PIL import Image
        raw = io.BytesIO()
        image = Image.new("RGB", (8, 9), (15, 77, 9))
        image.save(raw, format="PNG")
        digest = base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode()
        guide = {name: [.3, .5, 1.] for name in windows_worker.GUIDE_POINTS}
        view = dict(width=8, height=9, digest=digest, guide=guide, reuse=True)
        pose = dict(width=8, height=9, digest=digest, bodies=[dict(guide=guide)])
        selections = []

        def infer(pixels, *, focal35, retain):
            self.assertTrue(retain)
            self.assertIsNone(focal35)

            def choose(target):
                selections.append(target)
                return "surface" if target == guide else None
            return pose, choose

        engine = mac_worker.Engine(infer, mode="pose", surface=True)
        self.assertEqual(engine.encode(raw.getvalue(), dict(camera=True)), dict(pose=pose, retained=True))
        self.assertEqual(engine.encode(b"", dict(view, focal35=85)), dict(error="unmatched"))
        self.assertEqual(engine.encode(b"", dict(view, digest="not-a-valid-digest")), dict(error="unmatched"))
        self.assertEqual(engine.encode(b"", dict(view, guide=dict(guide, nose=[0, 0, 1]))), dict(error="unmatched"))
        self.assertEqual(engine.encode(b"", view), dict(surface="surface"))
        self.assertEqual(engine.encode(b"", view), dict(error="expired"))
        self.assertEqual(len(selections), 2)


    def test_partial_cache_can_forget_all_unselected_people_without_another_frame(self):
        from PIL import Image
        raw = io.BytesIO()
        Image.new("RGB", (3, 2)).save(raw, format="PNG")
        guide = {name: [.3, .5, 1.] for name in windows_worker.GUIDE_POINTS}
        view = dict(width=3, height=2, digest="a", guide=guide, reuse=True)
        pose = dict(width=3, height=2, digest="a", bodies=[dict(guide=guide), dict(guide=guide)])

        def infer(pixels, **options):
            self.assertTrue(options["retain"])
            return pose, lambda _: self.fail("discarded selector was invoked")

        def request(options, data=b""):
            header = json.dumps(options).encode()
            return struct.pack(">II", len(header), len(data)) + header + data

        engine = mac_worker.Engine(infer, mode="pose", surface=True)
        for invalid in [request({"discard": 1}), request({"discard": True, "path": "x"}),
                        request({"discard": True}, raw.getvalue())]:
            with self.assertRaises(ValueError):
                mac_worker.serve(engine, io.BytesIO(invalid), io.BytesIO())
        stream = request({"camera": True}, raw.getvalue()) + request({"discard": True}) + request(view)
        reply = io.BytesIO()
        mac_worker.serve(engine, io.BytesIO(stream), reply)
        self.assertIn(b'{"discarded":true}', reply.getvalue())
        self.assertTrue(reply.getvalue().endswith(b'{"error":"expired"}'))

    def test_frame_and_guide_must_match_before_mesh_generation(self):
        from PIL import Image
        raw = io.BytesIO()
        image = Image.new("RGB", (11, 9), (7, 23, 80))
        image.save(raw, format="PNG")
        digest = base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode()
        guide = {name: [.3, .5, 1.] for name in windows_worker.GUIDE_POINTS}
        fields = dict(width=11, height=9, digest=digest, guide=guide, focal35=24)
        calls = []

        def infer(pixels, **request):
            calls.append(request)
            return "selected" if request else "projection"

        engine = mac_worker.Engine(infer, mode="pose", surface=True)
        for change in [dict(width=12), dict(height=10), dict(digest="bad"), dict(focal35=True), dict(guide={})]:
            self.assertEqual(engine.encode(raw.getvalue(), dict(fields, **change)), dict(error="digest"))
        self.assertEqual(engine.encode(b"corrupt", {}), dict(error="decode"))
        self.assertEqual(calls, [])
        self.assertEqual(engine.encode(raw.getvalue(), fields), dict(surface="selected"))
        self.assertEqual(calls, [dict(guide=guide, focal35=24)])
        self.assertEqual(engine.encode(raw.getvalue(), {}), dict(pose="projection"))


    def test_large_and_gemma_pipe_serve_bounded_originals_and_release_after_each_reply(self):
        from PIL import Image
        image = io.BytesIO()
        Image.new("RGB", (4, 7)).save(image, format="PNG")
        raw = image.getvalue()
        request = struct.pack(">II", 2, len(raw)) + b"{}" + raw
        for size in (1024, 768):
            vector = struct.pack("<f", 1.) + bytes(4 * (size - 1))
            engine = mac_worker.Engine(lambda frame: vector, mode="gemma" if size == 768 else "large")
            output = io.BytesIO()
            mac_worker.serve(engine, io.BytesIO(request * 2), output)
            output.seek(0)

            def read():
                n, = struct.unpack(">I", output.read(4))
                return json.loads(output.read(n))

            self.assertEqual(read(), {"ready": True})
            for _ in range(2):
                self.assertEqual(read(), dict(vector=base64.b64encode(vector).decode()))
            self.assertEqual(output.read(), b"")
            for broken in [request[:-2], request[:4], struct.pack(">II", 8193, 0), struct.pack(">II", 2, (512 << 20) + 1)]:
                with self.assertRaises(ValueError):
                    mac_worker.serve(engine, io.BytesIO(broken), io.BytesIO())


    def test_unknown_recipe_and_semantic_mesh_never_load_any_runtime(self):
        for profile, surface in [("pose/Vision-body1-sRGB2560-v1", "0"), ("other", "0"),
                                 (windows_worker.PROFILE, "1"), (windows_worker.GEMMA_PROFILE, "1"),
                                 ("face/YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1", "0"),
                                 (mac_worker.FACE_PROFILE, "1"), (windows_worker.SAM_PROFILE, "true")]:
            with self.assertRaises(ValueError):
                mac_worker.prepare(profile, Path("unused"), surface)


if __name__ == "__main__":
    unittest.main()
