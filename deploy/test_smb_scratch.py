"""Private local fixtures. Never mount, list or write a real share."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import smb_scratch


class Scratch(unittest.TestCase):
    def setUp(self):
        self.volumes = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.object(smb_scratch, "VOLUMES", self.volumes))
        self.parent = self.volumes / "Media" / "photos"
        self.parent.mkdir(parents=True)
        self.share = "test.local/media"

    def test_local_directory_is_never_accepted_as_smb(self):
        with self.assertRaises(OSError):
            smb_scratch.prepare(str(self.parent), self.share)
        self.assertEqual(list(self.parent.iterdir()), [])

    def test_prepare_reserves_a_fresh_directory_and_nonce_without_following_links(self):
        link = self.parent.parent / "alias"
        link.symlink_to(self.parent, target_is_directory=True)
        with patch.object(smb_scratch, "check_mount"):
            for unsafe in (str(link), str(self.parent) + "/../photos", str(self.volumes),
                           str(self.parent.parent), str(self.parent).lstrip("/")):
                with self.subTest(path=unsafe), self.assertRaises((ValueError, OSError)):
                    smb_scratch.prepare(unsafe, self.share)
            self.assertEqual(list(self.parent.iterdir()), [])
            path, nonce = smb_scratch.prepare(str(self.parent), self.share)
            self.assertEqual(path.parent, self.parent)
            self.assertRegex(path.name, r"^\.luma-smb-[0-9a-f]{32}$")
            self.assertRegex(nonce, r"^[0-9a-f]{32}$")
            self.assertEqual((path / ".luma-owner").read_bytes(), nonce.encode() + b"\n")
            with patch("secrets.token_hex", return_value=path.name[-32:]), self.assertRaises(FileExistsError):
                smb_scratch.prepare(str(self.parent), self.share)
            self.assertEqual((path / ".luma-owner").read_text(), nonce + "\n")

    def prepare(self):
        self.enterContext(patch.object(smb_scratch, "check_mount"))
        return smb_scratch.prepare(str(self.parent), self.share)

    def test_only_a_matching_owned_marker_authorizes_a_single_run(self):
        scratch, nonce = self.prepare()
        marker = scratch / ".luma-owner"
        run = scratch / "outage-core"

        def reserve():
            return self.enterContext(smb_scratch.reserve(str(scratch), self.share, nonce, "outage-core"))

        with self.assertRaises(ValueError):
            self.enterContext(smb_scratch.reserve(str(self.parent), self.share, nonce, "outage-core"))
        with self.assertRaises(ValueError):
            self.enterContext(smb_scratch.reserve(str(scratch), self.share, nonce, "../other"))
        with patch("os.geteuid", return_value=marker.stat().st_uid + 1), self.assertRaises(OSError):
            reserve()
        original = self.parent / "existing"
        marker.rename(original)
        with self.assertRaises(FileNotFoundError):
            reserve()
        marker.symlink_to(original)
        with self.assertRaises(OSError):
            reserve()
        marker.unlink()
        marker.hardlink_to(original)
        with self.assertRaises(OSError):
            reserve()
        marker.unlink()
        marker.write_text("a" * 33)
        with self.assertRaises(OSError):
            reserve()
        marker.unlink()
        original.rename(marker)
        self.assertFalse(run.exists())
        directory = reserve()
        self.assertEqual(directory.path, run)
        with self.assertRaises(OSError):
            reserve()
        self.assertEqual(list(run.iterdir()), [])
        directory.check()
        run.rename(scratch / "old")
        run.mkdir()
        with self.assertRaises(OSError):
            directory.check()

    def test_cleanup_requires_the_measured_files_and_no_unknown_entries(self):
        scratch, nonce = self.prepare()
        with smb_scratch.reserve(str(scratch), self.share, nonce, "outage-core") as run:
            day = run.path / "2026/2026-01-05"
            day.mkdir(parents=True)
            (run.path / "red.jpg").write_bytes(b"red")
            (day / "blue.jpg").write_bytes(b"blue")
            xmp = day / "blue.xmp"
            xmp.write_bytes(b"<xmp/>")
            (day / ".luma-transfer-16477688c0e00699c6cfa4497a3612d7").write_bytes(b"receipt")
            digest = smb_scratch.outage_proof(run)

        def cleanup():
            smb_scratch.cleanup_outage(str(scratch), self.share, nonce, digest)

        extra = day / "keep"
        extra.write_bytes(b"unrelated")
        with self.assertRaises(OSError):
            cleanup()
        self.assertEqual(extra.read_bytes(), b"unrelated")
        extra.unlink()
        xmp.write_bytes(b"replaced")
        with self.assertRaises(OSError):
            cleanup()
        self.assertEqual(xmp.read_bytes(), b"replaced")
        xmp.write_bytes(b"<xmp/>")
        backup = self.parent / "original"
        xmp.rename(backup)
        xmp.write_bytes(b"<xmp/>")
        with self.assertRaises(OSError):
            cleanup()
        self.assertTrue(xmp.exists())
        xmp.unlink()
        backup.rename(xmp)
        cleanup()
        self.assertFalse(scratch.exists())

    def test_roundtrip_proof_requires_both_groups_and_matched_transfer_receipts(self):
        import base64
        import hashlib
        import json
        scratch, nonce = self.prepare()
        originals = {"A.JPG": b"A" * 10000, "A.xmp": b"<xmp/>", "B.JPG": b"B" * 12000}
        a = ".luma-transfer-ca978112ca1bbdcafac231b39a23dc4d"
        b = ".luma-transfer-3e23e8160039594a33894f6564e1b134"
        with smb_scratch.reserve(str(scratch), self.share, nonce, "roundtrip") as run:
            day = run.path / "2026/2026-01-05"
            day.mkdir(parents=True)
            for name, data in originals.items():
                (day / name).write_bytes(data)
            for name, files in [(a, ["A.JPG", "A.xmp"]), (b, ["B.JPG"])]:
                sums = {f: base64.b64encode(hashlib.sha256(originals[f]).digest()).decode() for f in files}
                (day / name).write_text(json.dumps(dict(files=files, sha256=sums, complete=True)))
            receipt = (day / a).read_bytes()
            (day / a).write_bytes((day / b).read_bytes())
            with self.assertRaises(OSError):
                smb_scratch.roundtrip_proof(run, originals)
            (day / a).write_bytes(receipt)
            with self.assertRaises(OSError):
                smb_scratch.roundtrip_proof(run, {**originals, "B.JPG": b"changed"})
            measured, digest = smb_scratch.roundtrip_proof(run, originals)
            self.assertEqual(measured, {name: hashlib.sha256((day / name).read_bytes()).hexdigest()
                                        for name in [*originals, a, b]})

        def cleanup():
            smb_scratch.cleanup_roundtrip(str(scratch), self.share, nonce, digest)

        with self.assertRaises(OSError):
            smb_scratch.cleanup_outage(str(scratch), self.share, nonce, digest)
        extra = day / "keep"
        extra.touch()
        with self.assertRaises(OSError):
            cleanup()
        extra.unlink()
        original = self.parent / "existing"
        jpg = day / "B.JPG"
        jpg.rename(original)
        jpg.symlink_to(original)
        with self.assertRaises(OSError):
            cleanup()
        jpg.unlink()
        jpg.write_bytes(originals["B.JPG"])
        with self.assertRaises(OSError):
            cleanup()
        jpg.unlink()
        original.rename(jpg)
        (day / a).write_bytes(b"changed")
        with self.assertRaises(OSError):
            cleanup()
        (day / a).write_bytes(receipt)
        cleanup()
        self.assertFalse(scratch.exists())

    def test_cli_rejects_unknown_or_incomplete_mounted_options_before_starting_services(self):
        import os
        import subprocess
        for args in (["roundtrip", "--pwa", "--mounted-smb"],
                     ["roundtrip", "--mounted-smb", "/Volumes/Media/photos", self.share, "a" * 32, "typo"],
                     ["outage-core", "--mounted-smb"], ["outage-core", "typo"],
                     ["outage", "--mounted-smb", "/Volumes/Media/photos", self.share, "a" * 32]):
            with self.subTest(args=args):
                result = subprocess.run(["/bin/sh", "test_web.sh", *args], cwd=Path(__file__).parent,
                                        env=dict(os.environ, PATH="/usr/bin:/bin"), capture_output=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn(b"--mounted-smb", result.stderr)
