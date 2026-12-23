"""Small, offline checks for the NAS semantic wire format."""
import base64
import struct
import unittest

import job_results


LARGE = "semantic/Siglip2-787800c8-sRGB2560-v1"
BASE = "semantic/Siglip2-75de2d55-sRGB2560-v1"


class Vector(unittest.TestCase):
    def test_large_profile_round_trips_the_last_axis_and_refuses_wrong_lengths(self):
        self.assertEqual(job_results.PROFILES["semantic"], LARGE)

        def submit(vector):
            return job_results.encode(dict(profile=LARGE, lease="example", vector=base64.b64encode(vector)))

        last = bytes(4092) + struct.pack("<f", 1.)
        self.assertEqual(submit(last), last)
        for malformed in (bytes(3068) + struct.pack("<f", 1.), last + bytes(4),
                          bytes(4096), bytes(4092) + struct.pack(">f", 1.),
                          bytes(4092) + struct.pack("<f", float("nan"))):
            with self.assertRaises(ValueError):
                submit(malformed)


    def test_wrong_profile_cannot_relabel_a_correctly_sized_vector(self):
        data = base64.b64encode(bytes(4092) + struct.pack("<f", 1.)).decode()
        for profile in (BASE, None, "semantic/Siglip2-3f9f96cb-sRGB2560-v1"):
            with self.assertRaises(ValueError):
                job_results.encode(dict(profile=profile, lease="example", vector=data))


class LocalModel(unittest.TestCase):
    def test_nas_uses_the_same_pinned_large_files_as_the_workers(self):
        from pathlib import Path
        import importlib.util
        import query_cpu
        spec = importlib.util.spec_from_file_location("offline_encoder", Path(__file__).resolve().parents[1] / "Semantic/encoder.py")
        shared = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(shared)
        self.assertEqual(query_cpu.FILES, shared.MODELS[LARGE.split("/")[1]])
        self.assertEqual(len(query_cpu.FILES), 6)


class EncoderSocket(unittest.IsolatedAsyncioTestCase):
    async def test_web_requires_an_exact_large_vector_from_its_private_socket(self):
        import asyncio
        from pathlib import Path
        import tempfile
        from unittest.mock import patch
        from aiohttp import web
        import query_cpu
        import retrieval

        last = bytes(4092) + struct.pack("<f", 1.)
        old = struct.pack("<f", 1.) + bytes(3068)

        async def respond(reader, writer):
            try:
                size, = struct.unpack(">I", await reader.readexactly(4))
                await reader.readexactly(size)
                writer.write(profile.encode() + b"\n" + data)
                await writer.drain()
            finally:
                writer.close()

        with tempfile.TemporaryDirectory(dir="/tmp") as root:
            path = str(Path(root) / "query.sock")
            with patch.object(query_cpu, "SOCKET", path):
                async with await asyncio.start_unix_server(respond, path):
                    profile, data = LARGE, last
                    query = await retrieval.encode(b"red")
                    self.assertEqual(query.tobytes(), last)
                    for profile, data in ((BASE, last), (LARGE, old), (LARGE, last + bytes(4)), (LARGE, bytes(4096))):
                        with self.assertRaises(web.HTTPServiceUnavailable):
                            await retrieval.encode(b"red")
