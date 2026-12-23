"""Offline contracts for the 560-token semantic profile."""
import base64
import struct
import unittest

import job_results


GEMMA = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
LARGE = "semantic/Siglip2-787800c8-sRGB2560-v1"
LAST = bytes(3068) + struct.pack("<f", 1.)
FIRST = struct.pack("<f", 1.) + bytes(3068)


class Submission(unittest.TestCase):
    def test_gemma_uses_all_768_axes_and_never_accepts_large_or_retired_base(self):
        def submit(raw, profile=GEMMA):
            return job_results.encode(dict(profile=profile, lease="example", vector=base64.b64encode(raw).decode()))

        self.assertEqual(submit(LAST), LAST)
        for invalid in (LAST + bytes(1024), FIRST[:-4], bytes(3072), FIRST + b"x", FIRST + FIRST,
                        bytes(3068) + struct.pack(">f", 1.), struct.pack("<f", 1.2) + bytes(3068),
                        struct.pack("<f", float("nan")) + bytes(3068)):
            with self.assertRaises(ValueError):
                submit(invalid)
        for profile in (LARGE, "semantic/Siglip2-75de2d55-sRGB2560-v1"):
            with self.assertRaises(ValueError):
                submit(LAST, profile)


class EncoderSocket(unittest.IsolatedAsyncioTestCase):
    async def test_gemma_query_is_intact_and_never_falls_back_to_the_large_socket(self):
        import asyncio
        from pathlib import Path
        import tempfile
        from unittest.mock import patch
        from aiohttp import web
        import query_cpu
        import retrieval

        seen = []
        async def respond(reader, writer):
            size, = struct.unpack(">I", await reader.readexactly(4))
            seen.append(await reader.readexactly(size))
            writer.write(profile.encode() + b"\n" + vector)
            await writer.drain()
            writer.close()

        text = ("秋天的校园和红发" * 60).encode()
        with tempfile.TemporaryDirectory(dir="/tmp") as root:
            socket = str(Path(root) / "gemma.sock")
            with patch.object(query_cpu, "GEMMA_SOCKET", socket):
                async with await asyncio.start_unix_server(respond, socket):
                    profile, vector = GEMMA, LAST
                    self.assertEqual((await retrieval.encode(text, GEMMA)).tobytes(), LAST)
                    self.assertEqual(seen, [text])
                    for profile, vector in ((LARGE, LAST), (GEMMA, FIRST + bytes(1024)),
                                            (GEMMA, FIRST[:-4]), (GEMMA, bytes(3072))):
                        with self.assertRaises(web.HTTPServiceUnavailable):
                            await retrieval.encode(text, GEMMA)
                with self.assertRaises(web.HTTPServiceUnavailable) as error:
                    await retrieval.encode(text, GEMMA)
                self.assertIn("Gemma", error.exception.text)


class GemmaService(unittest.TestCase):
    def test_gemma_service_refuses_missing_weights_without_falling_back_to_siglip(self):
        from pathlib import Path
        import subprocess
        import sys
        import tempfile

        with tempfile.TemporaryDirectory(dir="/tmp") as root:
            result = subprocess.run([sys.executable, "-IB", str(Path(__file__).with_name("query_cpu.py")),
                                     root, "--gemma"], capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("EmbeddingGemma 2", result.stderr.decode())
            self.assertNotIn("Traceback", result.stderr.decode())


class Search(unittest.IsolatedAsyncioTestCase):
    async def test_unknown_profile_is_a_bad_request_even_without_an_encoder(self):
        from unittest.mock import AsyncMock, Mock
        from aiohttp import web
        import retrieval

        request = Mock(content_type="application/json", transport=None)
        for extra in ({}, {"profile": LARGE}, {"profile": GEMMA.replace("-v1", "-v2")},
                      {"profile": GEMMA, "dimensions": 1024}, {"profile": GEMMA, "version": "v2"}):
            request.clone.return_value.json = AsyncMock(return_value=dict(extra, pending=True))
            with self.subTest(extra=extra), self.assertRaises(web.HTTPBadRequest):
                await retrieval.search(request)


class Ranking(unittest.TestCase):
    def test_legacy_only_and_unpublished_frames_are_missing(self):
        import retrieval

        db = SearchFixture()
        self.addCleanup(db.connection.close)
        self.addCleanup(retrieval.discard)
        candidates = "SELECT photo, location, revision FROM public.nas_groups"
        db.connection.execute("DELETE FROM luma_ai.jobs WHERE profile=? AND frame='c'", (GEMMA,))
        future = GEMMA.replace("-v1", "-v2")
        db.connection.execute("INSERT INTO luma_ai.jobs VALUES (?, 'c', ?)", (future, LAST))
        with self.assertRaises(ValueError):
            retrieval.ranked(db, candidates, (), None, 0, 5, reference=1, profile=future)
        rows, count, coverage = retrieval.ranked(db, candidates, (), None, 0, 5, reference=1, profile=GEMMA)
        self.assertEqual(([item[1] for item in rows], count, coverage["coverage"]), ([1, 2], 2, 2))
        rows, count, _ = retrieval.ranked(db, candidates, (), None, 0, 5, profile=GEMMA)
        self.assertEqual(([item[1] for item in rows], count), ([3], 1))

    def test_cached_and_streaming_image_search_keep_opposite_rankings_and_all_pages(self):
        import os
        from unittest.mock import patch
        import retrieval

        db = SearchFixture()
        self.addCleanup(db.connection.close)
        self.addCleanup(retrieval.discard)
        candidates = "SELECT photo, location, revision FROM public.nas_groups"

        def page(profile, offset=0, reference=None):
            rows, count, coverage = retrieval.ranked(db, candidates, (), None, offset, 1,
                                                      reference=reference, profile=profile, full=True)
            return [row[1] for row in rows], count, coverage["coverage"]

        for budget in ("16", "0"):
            retrieval.discard()
            with patch.dict(os.environ, LUMA_WEB_VECTOR_CACHE_MIB=budget):
                self.assertEqual(page(GEMMA, 0, 1), ([1], 3, 3))
                self.assertEqual(page(GEMMA, 1, 1), ([2], 3, 3))
                self.assertEqual(page(GEMMA, 2, 1), ([3], 3, 3))
                with self.assertRaises(ValueError):
                    page(LARGE, 1, 1)
                with self.assertRaises(ValueError):
                    page(LARGE)
                self.assertEqual(page(GEMMA), ([], 0, 3))
                with self.assertRaises(ValueError):
                    page(LARGE, 0, 2)


class SearchFixture:
    """SQLite holds reviewed copies. Adapt only Postgres' snapshot and ordered array transport."""
    def __init__(self):
        import sqlite3
        from types import SimpleNamespace

        self.info = SimpleNamespace(host="/tmp", port=5432)
        self.connection = sqlite3.connect(":memory:")
        self.connection.create_function("octet_length", 1, len)
        self.connection.executescript("""
            ATTACH ':memory:' AS public;
            ATTACH ':memory:' AS luma_ai;
            CREATE TABLE public.nas_exclusions(folder, ai);
            CREATE TABLE public.nas_groups(photo, location, revision, state, files);
            CREATE TABLE luma_ai.jobs(profile, frame, vector);
            CREATE TABLE luma_ai.inputs_787800c8(location,revision,frame);
            CREATE TABLE luma_ai.inputs_eg2_f9972ac2_560(location,revision,frame);
            INSERT INTO public.nas_groups VALUES ('a','a',1,'ready','[]'),('b','b',2,'ready','[]'),('c','c',3,'ready','[]');
            INSERT INTO luma_ai.inputs_787800c8 VALUES ('a',1,'a'),('c',3,'c');
            INSERT INTO luma_ai.inputs_eg2_f9972ac2_560 VALUES ('a',1,'a'),('b',2,'b'),('c',3,'c');
        """)
        self.connection.executemany("INSERT INTO luma_ai.jobs VALUES (?,?,?)", [
            (GEMMA, 'a', LAST), (GEMMA, 'b', FIRST), (GEMMA, 'c', bytes(3068) + struct.pack('<f', -1.)),
            (LARGE, 'a', FIRST + bytes(1024)), (LARGE, 'c', bytes(4092) + struct.pack('<f', 1.))])

    def execute(self, sql, params=()):
        if "pg_current_snapshot()" in sql:
            return self.connection.execute("SELECT 'snapshot'")
        if "WITH ORDINALITY" in sql:
            return [(None, revision, None) for revision in params[0]]
        self.rows = self.connection.execute(sql.replace("%s", "?"), params)
        return self.rows

    def cursor(self, **kwargs):
        from contextlib import nullcontext
        return nullcontext(self)

    def fetchmany(self, count):
        return self.rows.fetchmany(count)


class Publish(unittest.TestCase):
    def test_legacy_or_malformed_uploads_cannot_change_a_single_row(self):
        import devices
        self.assertNotIn("semantic.publish", devices.handlers["worker"])
        upload = devices.handlers["mac"]["semantic.publish"]
        row = dict(location="x", frame=base64.b64encode(b"x" * 32).decode(), vector=base64.b64encode(FIRST).decode())
        payload = dict(profile=GEMMA, token="token", inventory="inventory", rows=[row])
        self.assertEqual(upload(None, None, dict(payload, profile=LARGE)), dict(state="incompatible"))
        for rows in ([], None, [None], [row, row], [row] * 201, [dict(row, cpu=True)],
                     [dict(row, location="../x")], [dict(row, frame="bad")],
                     [dict(row, vector=base64.b64encode(bytes(3072)).decode())],
                     [dict(row, vector=base64.b64encode(FIRST + bytes(1024)).decode())]):
            self.assertEqual(upload(None, None, dict(payload, rows=rows)), dict(state="invalid"))
