"""A delayed, well-formed result from a retired node must be rejected."""
import base64
import struct
import unittest

import job_results


class RetiredModels(unittest.TestCase):
    def test_no_old_result_can_be_submitted_or_retried_at_its_native_width(self):
        for revision, width in (("787800c8", 1024), ("75de2d55", 768), ("3f9f96cb", 768)):
            with self.subTest(revision=revision), self.assertRaises(ValueError):
                raw = bytes(4 * (width - 1)) + struct.pack("<f", 1.)
                job_results.encode(dict(profile=f"semantic/Siglip2-{revision}-sRGB2560-v1",
                                        lease="example", vector=base64.b64encode(raw)))
