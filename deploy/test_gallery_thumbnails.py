"""Synthetic camera files. The scheduling case uses a disposable database and loopback only."""
import base64
import hashlib
import io
import os
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image

import gallery
from gallery import jpeg
from ingest import stamp


def encode(image, exif=b""):
    data = io.BytesIO()
    image.save(data, "JPEG", quality=90, exif=exif)
    return data.getvalue()


def camera(preview, orientation=6):
    # JPEGInterchangeFormat offsets start at the TIFF header after Exif/NUL/NUL.
    tiff = (b"II*\0" + struct.pack("<I", 8)
            + struct.pack("<HHHIII", 1, 274, 3, 1, orientation, 26)
            + struct.pack("<H", 3)
            + struct.pack("<HHII", 259, 3, 1, 6)
            + struct.pack("<HHII", 513, 4, 1, 68)
            + struct.pack("<HHII", 514, 4, 1, len(preview))
            + bytes(4))
    return encode(Image.new("RGB", (1800, 1200), "navy"), b"Exif\0\0" + tiff + preview)


def mpo(size=(1616, 1080), kind=0x40010002, orientation=6, gap=3466, primary_type=0xA0030000):
    primary = Image.new("RGB", (2700, 1800), "navy")
    embedded = Image.new("RGB", size, "orange")
    embedded.paste("teal", (0, 0, size[0] // 3, size[1] // 3))
    exif = Image.Exif()
    exif[274] = orientation
    exif[0x8769] = {0xA405: 85}
    data = io.BytesIO()
    primary.save(data, "MPO", save_all=True, append_images=[embedded], exif=exif)
    # Reproduce the camera's MP attributes, a 100 KiB header and an
    # alignment gap. MP offsets are relative to the index, not the file.
    encoded = data.getvalue()
    header = 2 * (b"\xff\xfe" + struct.pack(">H", 51202) + bytes(51200))
    second = encoded.rindex(b"\xff\xd8\xff")
    offset = second - (encoded.index(b"MPF\0") + 4)
    length = len(encoded) - second
    encoded = encoded.replace(struct.pack("<II", 0x030000, second),
                              struct.pack("<II", primary_type, second + len(header)), 1)
    encoded = encoded.replace(struct.pack("<III", 0, length, offset),
                              struct.pack("<III", kind, length, offset + gap), 1)
    return encoded[:2] + header + encoded[2:second] + bytes(gap) + encoded[second:]


class CameraPrimary(unittest.TestCase):
    def comparison(self, raw, size):
        import comparison
        member = dict(path="camera.jpg", sha256=base64.b64encode(hashlib.sha256(raw).digest()).decode())
        with tempfile.TemporaryFile() as file:
            file.write(raw)
            file.seek(0)
            return comparison.upright(member, file.fileno(), *size)

    def test_verified_web_comparison_uses_the_same_primary_and_strips_metadata(self):
        raw = mpo(orientation=8)
        jpeg = self.comparison(raw, (1707, 2560))
        with Image.open(io.BytesIO(jpeg)) as image:
            self.assertEqual((image.format, image.size), ("JPEG", (1707, 2560)))
            self.assertLess(image.getpixel((10, 10))[0], 20)
            self.assertFalse(image.getexif())
        with self.assertRaises(ValueError):
            self.comparison(raw, (1080, 1616))

    def test_sam_uses_the_upright_primary_with_its_own_lens_on_both_workers(self):
        import windows_worker
        import mac_worker

        raw = mpo(orientation=8)
        for name, read in (("Windows", lambda: windows_worker.decode(raw, pose=True, with_focal=True)),
                           ("Mac", lambda: mac_worker.decode(raw, pose=True, camera=True))):
            with self.subTest(worker=name):
                pixels, lens = read()
                self.assertEqual((pixels.size, pixels.mode, lens), ((1707, 2560), "RGB", 85))
                self.assertLess(pixels.getpixel((10, 10))[0], 20)  # navy primary, never the orange grid preview


class ReadMeter(io.BytesIO):
    consumed = 0

    def read(self, *args):
        data = super().read(*args)
        self.consumed += len(data)
        return data


class CameraThumbnail(unittest.TestCase):
    def test_grid_reads_only_the_camera_header_and_applies_the_main_orientation(self):
        embedded = Image.new("RGB", (600, 400), "navy")
        encoded = camera(encode(embedded))
        source = ReadMeter(encoded)
        with Image.open(io.BytesIO(jpeg(source, "jpg", "thumb"))) as result:
            self.assertEqual(result.size, (320, 480))
            self.assertFalse(result.getexif())
        self.assertLess(source.consumed, len(encoded) // 2)

    def test_mpo_uses_the_large_thumbnail_with_the_primary_orientation_only_for_the_grid(self):
        encoded = mpo()
        source = ReadMeter(encoded)
        with Image.open(io.BytesIO(jpeg(source, "jpg", "thumb"))) as result:
            self.assertEqual(result.size, (320, 480))
            self.assertGreater(result.getpixel((10, 10))[0], 220)
            self.assertLess(result.getpixel((310, 10))[0], 20)
            self.assertFalse(result.getexif())
            self.assertNotIn("comment", result.info)
        self.assertLess(source.consumed, len(encoded) - 60000)
        for kind in ("preview", "full"):
            with Image.open(io.BytesIO(jpeg(io.BytesIO(encoded), "jpg", kind))) as result:
                self.assertLess(result.getpixel((10, 10))[0], 20)
                self.assertGreater(result.height, result.width)

    def test_landscape_camera_frame_preserves_its_orientation(self):
        with Image.open(io.BytesIO(jpeg(io.BytesIO(mpo(orientation=1, gap=1407)), "jpg", "thumb"))) as result:
            self.assertEqual(result.size, (480, 320))
            self.assertLess(result.getpixel((10, 10))[0], 20)
            self.assertGreater(result.getpixel((470, 10))[0], 220)

    def test_other_views_and_small_damaged_or_cropped_previews_fall_back_to_the_primary(self):
        for label, encoded in (
            ("stereo", mpo(kind=0x020002)),
            ("other primary", mpo(primary_type=0x020002)),
            ("cropped", mpo(size=(1600, 900))),
            ("truncated", mpo()[:-10000]),
            ("small IFD1", camera(encode(Image.new("RGB", (160, 120), "orange")))),
            ("bad IFD1", camera(b"invalid preview")),
        ):
            with self.subTest(label=label), Image.open(io.BytesIO(jpeg(io.BytesIO(encoded), "jpeg", "thumb"))) as result:
                self.assertEqual(result.size, (320, 480))
                self.assertLess(result.getpixel((10, 10))[0], 20)


class CandidateCache(unittest.TestCase):
    def test_cached_thumbnail_is_bound_to_the_observed_file_even_after_same_name_replacement(self):
        with tempfile.TemporaryDirectory() as scratch:
            root, cache = Path(scratch) / "originals", Path(scratch) / "previews"
            root.mkdir()
            cache.mkdir()
            volume = (root.stat().st_dev, root.stat().st_ino)
            path = root / "A.JPG"
            member = dict(path=path.name)
            with patch.object(gallery, "ROOT", root), patch.object(gallery, "CACHE", cache):
                path.write_bytes(encode(Image.new("RGB", (96, 64), "navy")))
                seen = {path.name: stamp(path.stat())}
                first = gallery.rendition(volume, member, seen, "thumb")
                cached, = cache.glob("*.jpg")
                before = cached.stat()
                self.assertEqual(gallery.rendition(volume, member, seen, "thumb"), first)
                self.assertTrue(os.path.samestat(cached.stat(), before))
                # Once confirmed, a second verified copy can use the same
                # cached bytes without leaving the provisional entry behind.
                digest = base64.b64encode(hashlib.sha256(path.read_bytes()).digest()).decode()
                self.assertEqual(gallery.rendition(volume, dict(member, sha256=digest), seen, "thumb"), first)
                alias = root / "copy.JPG"
                alias.write_bytes(path.read_bytes())
                verified = dict(path=alias.name, sha256=digest)
                self.assertEqual(gallery.rendition(volume, verified, {alias.name: stamp(alias.stat())}, "thumb"), first)
                shared, = cache.glob("*.jpg")
                self.assertTrue(os.path.samestat(shared.stat(), before))
                replacement = root / "B.JPG"
                replacement.write_bytes(encode(Image.new("RGB", (96, 64), "orange")))
                replacement.replace(path)
                os.utime(path, ns=(seen[path.name][3], seen[path.name][3]))
                with self.assertRaises(OSError):
                    gallery.rendition(volume, member, seen, "thumb")
                current = {path.name: stamp(path.stat())}
                self.assertNotEqual(gallery.rendition(volume, member, current, "thumb"), first)


@unittest.skipUnless(os.getenv("PGHOST", "").startswith("/tmp/luma48-test."), "needs isolated Web fixture")
class ThumbnailScheduling(unittest.IsolatedAsyncioTestCase):
    async def test_two_grid_reads_can_overlap_and_still_let_the_viewer_bypass_the_queue(self):
        import asyncio
        import threading
        from aiohttp import web
        from aiohttp.test_utils import TestClient, TestServer
        import ingest
        from server import database
        from web_scenario import check_isolation

        check_isolation()
        root = Path(os.environ["WEB_ORIGINALS"])
        for i, name in enumerate("ABCD"):
            Image.new("RGB", (96 + i, 64), "navy").save(root / (name + ".jpg"))
        for _ in range(2):
            self.assertTrue(await asyncio.to_thread(ingest.scan, root, settle=0))
        with database() as db:
            revisions = {group["location"]: group["revision"] for group in ingest.page(db)["groups"]}

        app = web.Application()
        app.add_routes(gallery.routes)
        entered = {name + ".jpg": threading.Event() for name in "ABC"}
        release = threading.Event()
        open_file = os.open

        def slow_disk(name, *args, **kwargs):
            if name in entered:
                entered[name].set()
                release.wait(5)
            return open_file(name, *args, **kwargs)

        async with TestClient(TestServer(app)) as client:
            async def fetch(name, kind):
                response = await client.get(f"/api/photos/{revisions[name]}/{kind}")
                self.assertEqual(response.status, 200)
                await response.read()

            with patch("os.open", slow_disk):
                thumbs = [asyncio.create_task(fetch(name, "thumb")) for name in "ab"]
                try:
                    for name in ("A.jpg", "B.jpg"):
                        self.assertTrue(await asyncio.to_thread(entered[name].wait, 1))
                    thumbs.append(asyncio.create_task(fetch("c", "thumb")))
                    await asyncio.wait_for(fetch("d", "preview"), 1)
                    self.assertFalse(entered["C.jpg"].is_set())
                finally:
                    release.set()
                    await asyncio.gather(*thumbs)
