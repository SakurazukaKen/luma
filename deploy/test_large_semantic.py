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

    def test_contradictory_profile_metadata_cannot_reconnect(self):
        import jobs
        import mirror
        import analysis_admin
        from unittest.mock import patch
        for fields in ({"version": "v2"}, {"dimensions": 1024}, {"dimensions": 768.0}):
            with patch.object(analysis_admin, "database", side_effect=AssertionError("unexpected access")):
                with self.assertRaises(ValueError):
                    analysis_admin.panel(dict(action="retry", module="gemma", profile=jobs.GEMMA_PROFILE,
                                              folder=".", **fields))
            for call in (jobs.check, jobs.claim, mirror.sync):
                with self.subTest(fields=fields, call=call):
                    request = dict(profile=jobs.GEMMA_PROFILE, **fields)
                    self.assertEqual(call(None, "device", request), {"state": "incompatible"})
