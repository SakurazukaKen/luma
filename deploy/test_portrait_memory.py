"""Regression tests using synthetic pixels only."""
import base64
import io
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image, ImageOps
import renditions


class PortraitTest(unittest.TestCase):
    def test_orientations_and_decoder_isolation(self):
        source = Image.effect_noise((1300, 900), 80).convert("RGB")
        box = [.07, .22, .24, .46]
        for orientation in range(1, 9):
            with self.subTest(orientation=orientation), tempfile.TemporaryFile() as f:
                exif = Image.Exif()
                exif[274] = orientation
                source.save(f, "JPEG", quality=97, exif=exif)
                f.seek(0)
                with Image.open(f) as image:
                    upright = ImageOps.exif_transpose(image)
                ref = io.BytesIO()
                upright.save(ref, "PNG")
                ref.seek(0)
                expected = renditions.portrait(ref, box)
                f.seek(0)
                with patch.object(Image, "open", side_effect=AssertionError("server decoded original")):
                    actual = renditions.isolated_portrait(f, box)
                self.assertEqual(actual == expected, True)
                with Image.open(io.BytesIO(base64.b64decode(actual))) as result:
                    self.assertEqual(result.size, (384, 384))
                    self.assertFalse(result.getexif())

    def test_bad_input_is_one_missing_tile(self):
        with tempfile.TemporaryFile() as f, self.assertRaises(OSError):
            renditions.isolated_portrait(f, [.1, .1, .2, .2])


if __name__ == "__main__":
    unittest.main()
