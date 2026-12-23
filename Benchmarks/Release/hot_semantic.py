"""Authenticated HTTPS search with HotSemantic.swift's dense synthetic vectors."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import struct
import sys
from time import perf_counter
import unittest
import uuid

import numpy as np

import jobs
import protection
from server import database
from web import size
from web_scenario import Browser, check_isolation


def isolated():
    root = Path(os.environ["PGHOST"])
    check_isolation(str(root.parent / "luma48-test."))
    if (not re.fullmatch(r"luma48-test\.[A-Za-z0-9]{6}", root.name) or not root.is_absolute()
            or root.is_symlink() or root.stat().st_mode & 0o077 or root.stat().st_uid != os.getuid()
            or os.getenv("HOME") != str(root) or os.getenv("CFFIXED_USER_HOME") != str(root)
            or os.getenv("LUMA_ENCODER") != str(root / "query.sock")
            or Path(os.environ["TMPDIR"]) != root / "tmp"
            or any(os.getenv(k) for k in ("PGHOSTADDR", "PGSERVICE", "PGPORT"))):
        raise SystemExit("Use sh deploy/test_web.sh hot-semantic")
    return root


WEIGHTS = np.array([104, 82, 12, 16, 36, 20, 48, 108, 47, 111, 30, 40, 57, 76, 66, 39], dtype=np.int32)


def signs(seeds):
    values = np.asarray(seeds, dtype=np.uint64)[:, None]
    bits = values + np.arange(1, len(WEIGHTS) + 1, dtype=np.uint64) * 0x9e3779b97f4a7c15
    bits = (bits ^ (bits >> 30)) * 0xbf58476d1ce4e5b9
    bits = (bits ^ (bits >> 27)) * 0x94d049bb133111eb
    return bits ^ (bits >> 31)


def vectors(bits):
    negative = np.unpackbits(bits.astype("<u8", copy=False).view("u1"), axis=1, bitorder="little")
    scale = np.repeat(WEIGHTS, 64).astype("<f4") / 2048
    return np.where(negative, -scale, scale).astype("<f4", copy=False)


def digest(text):
    return base64.b64encode(hashlib.sha256(text.encode()).digest()).decode()


def seed(n):
    isolated()
    with database() as db:
        db.execute("INSERT INTO public.nas_volume VALUES(true,0,0,true)")
        protection.exclude(db, "C", False)
        jobs.install(db)
        for start in range(0, n, 5000):
            end = min(n, start + 5000)
            db.execute("""
                INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo,capture)
                SELECT path,CASE WHEN removed THEN 'removed' ELSE 'ready' END,'{}',0,
                    CASE WHEN removed THEN '[]'::jsonb ELSE
                        (CASE WHEN paired THEN jsonb_build_array(
                            jsonb_build_object('path',path||'.arw','size',1,'sha256',photo))
                         ELSE '[]'::jsonb END) || jsonb_build_array(jsonb_build_object(
                            'path',path||'.jpg','size',1,'sha256',CASE WHEN paired THEN jpg ELSE photo END))
                    END, CASE WHEN NOT removed THEN photo END,
                    CASE WHEN NOT removed AND i %% 5<>2 THEN
                        jsonb_build_object('focalLength',CASE WHEN i %% 5 IN (0,3) THEN 85 ELSE 35 END) END
                FROM (
                    SELECT i,folder||'/'||lpad(i::text,6,'0') AS path,
                        folder='a' AND i %% 40=20 AS paired,folder='b' AND i %% 101=50 AS removed,
                        encode(sha256(convert_to(i::text,'UTF8')),'base64') AS photo,
                        encode(sha256(convert_to(lpad(i::text,6,'0')||'.jpg','UTF8')),'base64') AS jpg
                    FROM generate_series(%s::int,%s::int) i CROSS JOIN (VALUES ('a'),('b'),('c')) copies(folder)
                    WHERE folder='b' OR folder='a' AND i %% 20=0 OR folder='c' AND i %% 20=10
                ) inventory
            """, (start, end - 1))
            for folder in "ab":
                db.execute(f"""
                    INSERT INTO {jobs.SEMANTIC_INPUTS}(location,parents,revision,frame)
                    SELECT location,ARRAY['.',left(location,1)],revision,
                           photo || coalesce('.'||(files->1->>'sha256'),'')
                    FROM public.nas_groups WHERE location >= %s AND location < %s AND state='ready'
                """, (f"{folder}/{start:06}", f"{folder}/{end:06}"))
            frames, seeds = [], []
            for i in range(start, end):
                photo = digest(str(i))
                if i % 17 and (i % 101 != 50 or i % 40 == 0):
                    frames.append(photo)
                    seeds.append(i)
                if i % 40 == 20:
                    frames.append(photo + "." + digest(f"{i:06}.jpg"))
                    seeds.append(i + n)
            with db.cursor().copy("COPY luma_ai.jobs(profile,frame,vector) FROM STDIN (FORMAT BINARY)") as copy:
                copy.set_types(["text", "text", "bytea"])
                for frame, vector in zip(frames, vectors(signs(seeds))):
                    copy.write_row((jobs.PROFILE, frame, vector.tobytes()))
            db.commit()
        for table in ("public.nas_groups", "public.nas_exclusions", jobs.SEMANTIC_INPUTS, "luma_ai.jobs"):
            db.execute("ANALYZE " + table)


async def encoder(reader, writer, *, paused=None):
    try:
        length, = struct.unpack(">I", await reader.readexactly(4))
        query = int(await reader.readexactly(length))
        if query == 9_000_000 and paused:
            paused[0].set()
            await paused[1].wait()
        writer.write(jobs.PROFILE.encode() + b"\n" + vectors(signs([query])).tobytes())
        await writer.drain()
    finally:
        writer.close()


def oracle(n, query, strict, pending, offset):
    # Independent integer Hamming distances. Prefer b/ on ties, then order
    # by descending path within each distance, including pending-only pages.
    i = np.arange(n)
    main, other = i % 101 != 50, i % 20 == 0
    eligible = main | other
    if strict:
        eligible &= np.isin(i % 5, (0, 3))
    pair = i % 40 == 20
    a, b = other & (pair | (i % 17 != 0)), main & (i % 17 != 0)
    covered = eligible & (a | b)
    if pending:
        rows = i[eligible & ~covered]
        winner = np.where(main[rows], rows + n, rows)
        distance = np.zeros(len(rows), dtype=int)
    else:
        rows = i[covered]

        def distances(seeds):
            bits = signs(seeds) ^ signs([query])
            if hasattr(np, "bitwise_count"):
                counts = np.bitwise_count(bits)
            else:
                table = np.unpackbits(np.arange(256, dtype="u1")[:, None], axis=1).sum(axis=1, dtype="u1")
                counts = table[bits.view("u1")].reshape(*bits.shape, 8).sum(axis=2, dtype="u1")
            return counts.astype(np.int32) @ (WEIGHTS ** 2)

        distance = distances(rows)
        distance[~b[rows]] = 2**30
        idx = np.flatnonzero(a[rows])
        left = distances(rows[idx] + n * pair[rows[idx]])
        winner = rows + n
        winner[idx[left < distance[idx]]] -= n
        distance[idx] = np.minimum(distance[idx], left)
    chosen = winner[np.lexsort((-winner, distance))[offset:offset + 72]]
    return int(eligible.sum()), int(covered.sum()), len(rows), [
        f"{'a' if x < n else 'b'}/{x % n:06}" for x in chosen]


def counters():
    with database() as db:
        counts = dict(db.execute("""
            SELECT relname,seq_tup_read+idx_tup_fetch FROM pg_stat_user_tables
            WHERE relname IN ('nas_groups','jobs',%s)
        """, (jobs.SEMANTIC_INPUTS.split('.')[-1],)))
        counts["temporaryBytes"], = db.execute("""
            SELECT temp_bytes FROM pg_stat_database WHERE datname=current_database()
        """).fetchone()
        return counts


class HotSemantic(Browser):
    async def start_web(self):
        # Measure the serving process alone, including NumPy storage.
        self.stop_web = await self.start(sys.executable, "-c", """
import os, resource, runpy, sys
from pathlib import Path
try:
    sys.argv = ['webapp.py', 'serve']
    runpy.run_path('webapp.py', run_name='__main__')
finally:
    Path(os.environ['PGHOST'], 'rss').write_text(
        str(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss))
""")
        async with asyncio.timeout(8):
            while not Path(os.environ["WEB_SOCKET"]).is_socket():
                await asyncio.sleep(.1)

    async def check_page(self, count, query, strict, pending, offset):
        payload = dict(pending=True) if pending else dict(query=str(query))
        rules = [dict(focalLength={"_0": 85, "_1": 85})] if strict else []
        payload["conditions"] = dict(include=rules, exclude=[], any=False)
        start = perf_counter()
        response = await self.client.post("/api/search", headers={"Origin": self.origin},
                                          json=dict(payload, offset=offset))
        self.assertEqual(response.status, 200)
        page = await response.json()
        ms = 1000 * (perf_counter() - start)
        expected = await asyncio.to_thread(oracle, count, query, strict, pending, offset)
        self.assertEqual((page["eligible"], page["coverage"], page["count"]), expected[:3])
        self.assertEqual([item["files"][0]["path"].rsplit(".", 1)[0] for item in page["items"]], expected[3])
        return ms, expected[:2]

    async def measure(self, count, reads=None):
        """Use the same authenticated request sequence on loopback and LAN."""
        timings, totals = {"all": [], "strict": []}, {}
        for iteration in range(21):
            for strict, key in enumerate(timings):
                query = 2_000_000 + iteration * 2 + strict
                ms, totals[key] = await self.check_page(count, query, strict, False, 0)
                timings[key].append(ms)
            if not iteration and reads:
                initial = reads()
        hot = {k: v - initial[k] for k, v in reads().items()} if reads else None
        for strict, key in enumerate(timings):
            await self.check_page(count, 0, strict, True, 0)
            await self.check_page(count, 2_000_000 + strict, strict, False, totals[key][1] - 72)
        samples = {k: dict(first=v[0], warm=v[1:], p95=sorted(v[1:])[18]) for k, v in timings.items()}
        return dict(eligibleAndCovered=totals, timingsMs=samples, hotReads=hot)

    async def check_changes(self):
        async def search(status=200, **payload):
            response = await self.client.post("/api/search", headers={"Origin": self.origin}, json=payload)
            self.assertEqual(response.status, status)
            if status == 200:
                return await response.json()

        def path(page):
            return page["items"][0]["files"][0]["path"]

        # Walk all results for both initial queries, including the first
        # out-of-range page. Measure only the fixed 20 hot requests above.
        for strict, total in enumerate((932, 374)):
            for offset in range(72, total + 72, 72):
                await self.check_page(1000, 2_000_000 + strict, strict, False, offset)

        # Revoke a session while the private encoder is working. The in-flight
        # request must not be allowed to read a warm index after logout.
        waiting = asyncio.create_task(search(401, query="9000000"))
        try:
            await asyncio.wait_for(self.paused[0].wait(), timeout=4)
            logout = await self.client.post("/logout", headers={"Origin": self.origin, "X-Luma-Logout": "1"})
            self.assertEqual(logout.status, 204)
        finally:
            self.paused[1].set()
        await waiting
        await search(401, pending=True)
        self.assertEqual((await self.login()).status, 303)
        first = await search(query="1")
        self.assertEqual(path(first), "b/000001.jpg")
        revision = first["items"][0]["revision"]
        self.assertEqual(path(await search(reference=revision)), "b/000001.jpg")
        self.assertEqual((await search(pending=True))["count"], 58)

        # Reapply the same strict filter immediately after each committed edit.
        high = dict(include=[dict(stars={"_0": 4})], exclude=[], any=False)
        self.assertEqual((await search(query="1", conditions=high))["count"], 0)
        target = first["items"][0]
        base = target["rating"]["base"]
        for stars, expected in ((4, 1), (0, 0)):
            edit = dict(id=str(uuid.uuid4()).upper(), photo=target["photo"], stars=stars, base=base)
            response = await self.client.post("/api/ratings", headers={"Origin": self.origin}, json=edit)
            self.assertEqual(response.status, 200)
            base = (await response.json())["rating"]["base"]
            page = await search(query="1", conditions=high)
            self.assertEqual(page["count"], expected)
            self.assertEqual((await search(strictOnly=True, conditions=high))["count"], expected)
            if expected:
                self.assertEqual(path(page), "b/000001.jpg")

        # This transaction started earlier than a later rating exclusion.
        # Its commit changes neither the inventory nor the permission token.
        with database() as earlier:
            earlier.execute("UPDATE luma_ai.jobs SET profile='retired' WHERE frame=%s", (digest("1"),))
            with database() as db:
                db.execute("INSERT INTO public.nas_exclusions VALUES('b',false)")
            self.assertEqual((await search(query="1"))["coverage"], 932)
            self.assertEqual((await search(query="1", unrated=True))["eligible"], 50)
        self.assertEqual((await search(query="1"))["coverage"], 931)
        self.assertEqual((await search(pending=True))["count"], 59)
        await search(400, reference=revision)
        with database() as db:
            db.execute("UPDATE luma_ai.jobs SET profile=%s WHERE frame=%s", (jobs.PROFILE, digest("1")))
        self.assertEqual(path(await search(query="1")), "b/000001.jpg")
        with database() as db:
            db.execute("UPDATE public.nas_groups SET revision=DEFAULT WHERE location='b/000001'")
        await search(400, reference=revision)
        self.assertEqual((await search(pending=True))["count"], 59)
        self.assertEqual((await search(query="1"))["coverage"], 931)

        # The sole copy was permanently deleted more than 30 days ago.
        # Even if identical bytes reappear, the expired vector cannot return.
        item = (await search(query="2"))["items"][0]
        self.assertEqual(item["name"], "000002.jpg")
        record = dict(id=str(uuid.uuid4()), location="b/000002", frame=item["photo"],
                      files=[item["name"]], action="purge", purgedAt=1)
        with database() as db:
            protection.sync(db, None, dict(records=[record]))
        self.assertEqual((await search(query="2"))["eligible"], 989)
        with database() as db:
            restored, = db.execute("""
                UPDATE public.nas_groups SET state='ready',photo=%s,files=%s::jsonb,revision=DEFAULT
                WHERE location=%s RETURNING revision
            """, (item["photo"], json.dumps(item["files"]), record["location"])).fetchone()
            jobs.register_inputs(db, [(record["location"], [".", "b"], restored, item["photo"])])
        self.assertEqual((await search(pending=True))["count"], 60)
        await search(400, reference=str(restored))

        # The same vector survives on the other copy. The old reference must
        # still be refused after excluding the selected revision's folder.
        tied = await search(query="40")
        self.assertEqual(path(tied), "b/000040.jpg")
        with database() as db:
            protection.exclude(db, "B", False)
        await search(400, reference=tied["items"][0]["revision"])
        allowed = await search(query="40")
        self.assertEqual(path(allowed), "a/000040.jpg")
        self.assertEqual((allowed["eligible"], allowed["coverage"]), (50, 48))

        # Clearing while the encoder is busy must prevent even an already
        # authorized request from accessing the previous snapshot.
        for event in self.paused:
            event.clear()
        waiting = asyncio.create_task(search(503, query="9000000"))
        try:
            await asyncio.wait_for(self.paused[0].wait(), timeout=4)
            with database() as db:
                protection.clear(db, None, dict(id=str(uuid.uuid4())))
        finally:
            self.paused[1].set()
        await waiting
        await search(503, query="40")
        await search(503, pending=True)
        with database() as db:
            jobs.install(db)
        self.assertEqual((await search(query="40"))["count"], 0)
        self.assertEqual((await search(pending=True))["count"], 50)

    async def test_search(self):
        root = isolated()
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        before = size()
        start = perf_counter()
        await asyncio.to_thread(seed, count)
        seconds = perf_counter() - start
        self.paused = asyncio.Event(), asyncio.Event()

        async def serve(reader, writer):
            await encoder(reader, writer, paused=self.paused)

        async with await asyncio.start_unix_server(serve, os.environ["LUMA_ENCODER"]):
            report = await self.measure(count, counters)
            populated = size()
            if count == 1000:
                await self.check_changes()
        await self.stop_web()
        units = 1 if sys.platform == "darwin" else 1024
        print(json.dumps(dict(identities=count, seedSeconds=seconds, databaseBaseBytes=before,
            databaseBytes=populated, maxRSSBytes=int((root / "rss").read_text()) * units,
            clientMaxRSSBytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * units,
            **report)), flush=True)
        for key, sample in report["timingsMs"].items():
            with self.subTest(scope=key):
                self.assertLessEqual(sample["p95"], 800)


if __name__ == "__main__":
    isolated()
    count = int(sys.argv.pop())
    if count not in (1000, 10000, 300000, 500000):
        raise SystemExit("Use 1000, 10000, 300000 or 500000")
    unittest.main()
