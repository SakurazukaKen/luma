"""Synthetic Mac pipe contract. Optional local face runtime, no photo directory."""
import io
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import encoder
import faces


def frame(kind, payload):
    return struct.pack(">cI", kind, len(payload)) + payload


class PipeTests(unittest.TestCase):
    def test_mac_gemma_starts_with_only_its_own_scripts(self):
        if sys.version_info[:2] != (3, 11):
            self.skipTest("macOS encoder requires Python 3.11")
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            for name in ("encoder.py", "embedding_gemma.py"):
                shutil.copyfile(Path(__file__).with_name(name), folder / name)
            model = folder / "model"
            model.mkdir()
            (model / "model.safetensors").write_bytes(b"wrong checkpoint")
            result = subprocess.run([sys.executable, "-IBS", str(folder / "encoder.py"),
                                     str(model), encoder.GEMMA_560, "--bgr24"],
                                    capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout[4:], b"SHA-256 mismatch: model.safetensors")

    def test_existing_workers_can_check_their_own_profiles_without_loading_gemma(self):
        from encoder import MODELS, semantic
        self.assertIs(MODELS, encoder.MODELS)
        self.assertIn(encoder.LARGE_256, MODELS)
        self.assertIs(semantic.FILES, MODELS[encoder.BASE])
        self.assertNotIn(encoder.GEMMA_560, MODELS)

    def test_gemma_560_rejects_wrong_local_checkpoint_before_inference(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            (folder / "model.safetensors").write_bytes(b"unreviewed weights")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch: model.safetensors"):
                encoder.load(folder, profile="EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1")

    def test_mac_large_profile_verifies_weights_before_loading(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            (folder / "model.safetensors").write_bytes(b"wrong checkpoint")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch: model.safetensors"):
                encoder.load(folder, profile="Siglip2-787800c8-sRGB2560-v1")
            with self.assertRaises(KeyError):
                encoder.load(folder, profile="unknown")
            self.assertEqual(encoder.BASE, "Siglip2-75de2d55-sRGB2560-v1")

    def test_new_workers_only_offer_bgr_to_new_clients(self):
        self.assertEqual(encoder.greeting(["encoder.py", "dir", "profile"]), b"ready")
        self.assertEqual(encoder.greeting(["faces.py", "dir", "--bgr24"]), b"ready:BGR24")

    def test_semantic_receives_upright_rgb_from_packed_bgr(self):
        # A red, green, blue top row and three grays below it.
        pixels = bytes.fromhex("0000ff 00ff00 ff0000 000000 818181 ffffff")
        stream = io.BytesIO(frame(b"B", struct.pack(">HH", 3, 2) + pixels))
        image = encoder.read_input(stream)
        self.assertEqual(image.mode, "RGB")
        self.assertEqual(image.size, (3, 2))
        self.assertEqual(image.tobytes(), bytes.fromhex("ff0000 00ff00 0000ff 000000 818181 ffffff"))
        self.assertIsNone(encoder.read_input(stream))

    def test_faces_receive_the_same_rows_in_opencv_channel_order(self):
        stream = io.BytesIO(frame(b"B", bytes.fromhex("0001 0002 030201 fcfdfe")))
        image = faces.read_image(stream)
        self.assertEqual(image.tolist(), [[[3, 2, 1]], [[252, 253, 254]]])
        self.assertIsNone(faces.read_image(stream))

    @unittest.skipUnless(os.getenv("LUMA_FACE_MODELS"), "requires verified local face environment")
    def test_face_pipe_accepts_multiple_empty_frames_only_after_both_models_are_ready(self):
        from PIL import Image
        png = io.BytesIO()
        Image.new("RGB", (80, 120)).save(png, format="PNG")
        request = (frame(b"B", struct.pack(">HH", 160, 80) + bytes(160 * 80 * 3))
                   + frame(b"I", png.getvalue()))
        result = subprocess.run([sys.executable, "-IB", str(Path(__file__).with_name("faces.py")),
                                 os.environ["LUMA_FACE_MODELS"], "--bgr24"], input=request,
                                capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, b"\0\0\0\x0bready:BGR24" + b"\0\0\0\x02[]" * 2)

    def test_malformed_messages_are_rejected_before_inference(self):
        with self.assertRaises(ValueError):
            encoder.read_input(io.BytesIO(b"B\0"))
        with self.assertRaises(ValueError):
            faces.read_image(io.BytesIO(frame(b"B", bytes.fromhex("0000 0001"))))
        with self.assertRaises(ValueError):
            encoder.read_input(io.BytesIO(frame(b"B", bytes.fromhex("0a01 0001 000102"))))
        with self.assertRaises(ValueError):
            faces.read_image(io.BytesIO(frame(b"B", bytes.fromhex("0001 0001 000102 ff"))))
        with self.assertRaises(ValueError):
            encoder.read_input(io.BytesIO(frame(b"B", bytes.fromhex("0001 0001 000102"))[:-1]))
        with self.assertRaises(ValueError):
            faces.read_image(io.BytesIO(frame(b"T", b"query")))
        with self.assertRaises(ValueError):
            encoder.read_input(io.BytesIO(frame(b"?", b"unknown")))
        with self.assertRaises(ValueError):
            encoder.read_input(io.BytesIO(b"T\0\0\x10\x01"))
        with self.assertRaises(ValueError):
            faces.read_image(io.BytesIO(b"I\x02\0\0\x01"))
        with self.assertRaises(ValueError):
            encoder.read_input(io.BytesIO(frame(b"I", b"\x89PNG\r\n\x1a\n")))

    def test_legacy_png_discards_alpha_and_preserves_following_text(self):
        from PIL import Image
        buf = io.BytesIO()
        Image.new("RGBA", (1, 1), (40, 22, 1, 128)).save(buf, "PNG")
        stream = io.BytesIO(frame(b"I", buf.getvalue()) + frame(b"T", "蓝".encode()))
        self.assertEqual(encoder.read_input(stream).getpixel((0, 0)), (40, 22, 1))
        self.assertEqual(encoder.read_input(stream), "蓝")


if __name__ == "__main__":
    unittest.main()
