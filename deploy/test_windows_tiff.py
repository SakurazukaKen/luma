"""Pillow fixtures only. No photographs, models or devices."""
import io
import unittest
from unittest.mock import patch

import windows_worker as worker


class SinglePageTIFF(unittest.TestCase):
    def setUp(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow required for TIFF fixtures")
        self.Image = Image
        self.image = Image.frombytes("RGB", (3, 2), b"AAABBBCCCDDDEEEFFF")

    def tiff(self, **options):
        buffer = io.BytesIO()
        self.image.save(buffer, format="TIFF", **options)
        return buffer.getvalue()

    def test_all_orientation_tags_are_applied_once_for_sam_face_and_gemma(self):
        for direction, expected in enumerate([b"ABCDEF", b"CBAFED", b"FEDCBA", b"DEFABC",
                                              b"ADBECF", b"DAEBFC", b"FCEBDA", b"CFBEAD"], 1):
            data = self.tiff(tiffinfo={274: direction})
            for settings in ({"pose": True}, {"tiff": True}):
                with self.subTest(direction=direction, settings=settings):
                    decoded = worker.decode(data, **settings)
                    self.assertEqual(decoded.mode, "RGB")
                    self.assertEqual(decoded.size, (3, 2) if direction < 5 else (2, 3))
                    self.assertEqual(decoded.tobytes()[::3], expected)

    def test_only_static_single_page_tiff_is_allowed_and_original_pixel_limits_still_apply(self):
        pages = self.tiff(save_all=True, append_images=[self.image.copy()])
        for options in ({"pose": True}, {"tiff": True}):
            with self.assertRaises(ValueError):
                worker.decode(pages, **options)
            with self.assertRaises(ValueError):
                worker.decode(self.tiff(tiffinfo={274: 9}), **options)
            with patch.object(self.Image, "MAX_IMAGE_PIXELS", 5):
                with self.assertWarns(self.Image.DecompressionBombWarning), self.assertRaises(ValueError):
                    worker.decode(self.tiff(), **options)
        with self.assertRaises(self.Image.UnidentifiedImageError):
            worker.decode(self.tiff())

    def test_long_side_limit_and_black_transparency_match_the_upright_rgb_frame(self):
        self.image = self.Image.new("RGBA", (3000, 30), (255, 64, 128, 0))
        data = self.tiff(tiffinfo={274: 6})
        for options in ({"pose": True}, {"tiff": True}):
            result = worker.decode(data, **options)
            self.assertEqual(result.size, (26, 2560))
            self.assertEqual(result.tobytes(), bytes(26 * 2560 * 3))
