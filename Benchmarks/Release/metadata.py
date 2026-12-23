"""Synthetic inventory only. Run via deploy/test_web.sh metadata."""
import asyncio
import json
import sys
from time import perf_counter
import unittest
import uuid

import aiohttp

from server import database
from web_scenario import Browser, check_isolation
from web import size


def seed(count):
    check_isolation()
    with database() as db:
        db.execute("INSERT INTO public.nas_volume VALUES(true,0,0,true)")
        # Zero-padded names sort by number. A second, earlier location for
        # every tenth photo straddles page boundaries before deduplication.
        for start in range(0, count, 10000):
            db.execute("""
                INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo,capture)
                SELECT path,'ready','{}',0,
                       jsonb_build_array(jsonb_build_object('path',path||'.jpg','size',1,'sha256',photo)),
                       photo,jsonb_build_object('focalLength',CASE WHEN i %% 5 IN (0,3) THEN 85 ELSE 35 END)
                FROM (
                    SELECT i, folder||'/'||lpad(i::text,6,'0') AS path,
                           encode(sha256(convert_to(i::text,'UTF8')),'base64') AS photo
                    FROM generate_series(%s::int,%s::int) i CROSS JOIN (VALUES ('a'),('b')) copies(folder)
                    WHERE folder='b' OR i %% 10=0
                ) AS inventory
            """, (start, min(start + 10000, count) - 1))
            db.commit()
        db.execute("""
            INSERT INTO public.rating_events(id,photo,field,actor,edit,active,accepted)
            SELECT id,photo,'rating','Web',
                jsonb_build_object('id',upper(id::text),'photo',photo,'field','rating','source','Web',
                    'initial',false,'base','[]'::jsonb,'before','{"choices":{}}'::jsonb,
                    'after',jsonb_build_object('choices',jsonb_build_object('Web',stars))),
                true,true
            FROM (
                SELECT gen_random_uuid() AS id,photo,
                       CASE right(location,1) WHEN '0' THEN 4 WHEN '5' THEN 5 ELSE 2 END AS stars
                FROM public.nas_groups WHERE starts_with(location,'b/') AND right(location,1) IN ('0','5','3')
            ) AS edits
        """)
        db.commit()
        for table in ("public.nas_groups", "public.rating_events", "public.nas_exclusions"):
            db.execute("ANALYZE " + table)


def timings(values):
    warm, fresh = values[1:21], values[21:]
    return dict(first=values[0], warm=warm, warmP95=sorted(warm)[18],
                freshConnection=fresh, freshConnectionP95=sorted(fresh)[18])


class Metadata(Browser):
    async def post(self, route, payload):
        start = perf_counter()
        response = await self.client.post(route, headers={"Origin": self.origin}, json=payload)
        self.assertEqual(response.status, 200)
        result = await response.json()
        return result, 1000 * (perf_counter() - start)

    async def page(self, rules, offset, count, expected):
        page, ms = await self.post("/api/search", dict(strictOnly=True, offset=offset,
            conditions=dict(include=rules, exclude=[], any=False)))
        self.assertEqual((page["online"], page["count"], page["offset"]), (True, count, offset))
        self.assertEqual([i["name"] for i in page["items"]], [f"{n:06}.jpg" for n in expected])
        for n, item in zip(expected, page["items"]):
            self.assertEqual([f["path"] for f in item["files"]],
                             [f"{folder}/{n:06}.jpg" for folder in ("ba" if n % 10 == 0 else "b")])
        return page["items"], ms

    async def test_metadata(self):
        check_isolation()
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        before = size()
        start = perf_counter()
        await asyncio.to_thread(seed, count)
        seconds = perf_counter() - start
        samples = await self.measure(count)
        print(json.dumps(dict(identities=count, seedSeconds=seconds, databaseBaseBytes=before,
            databaseBytes=size(), timingsMs=samples)))

    def fresh_client(self, cookies):
        return aiohttp.ClientSession(self.origin, cookie_jar=cookies,
            connector=aiohttp.TCPConnector(ssl=self.context, force_close=True))

    async def measure(self, count):
        focal = [{"focalLength": {"_0": 85, "_1": 85}}]
        high = [{"stars": {"_0": 4}}]
        samples = dict(focal=[], stars=[], rate=[])
        first = [n for top in range(count, count - 180, -5) for n in (top - 2, top - 5)]
        for run in range(41):
            if run == 21:
                # New TCP/TLS connection for each request, same login and database.
                cookies = self.client.cookie_jar
                await self.client.close()
                self.client = self.fresh_client(cookies)
                self.addAsyncCleanup(self.client.close)
            _, ms = await self.page(focal, 0, 2 * count // 5, first)
            samples["focal"].append(ms)
            visible = count // 5 - run % 2
            # Toggling the last photo across the threshold shifts the whole tail.
            last = range(360, 0, -5) if run % 2 else range(355, -1, -5)
            items, ms = await self.page(high, visible - 72, visible, last)
            samples["stars"].append(ms)
            self.assertTrue(all(i["rating"]["stars"] >= 4 for i in items))
            if not run:
                target = items[-1]
                base = target["rating"]["base"]
            stars = 4 if run % 2 else 1
            edit = dict(id=str(uuid.uuid4()).upper(), photo=target["photo"], stars=stars, base=base)
            result, ms = await self.post("/api/ratings", edit)
            samples["rate"].append(ms)
            base = [edit["id"]]
            self.assertEqual(result["status"], "accepted")
            self.assertEqual(result["rating"], dict(stars=stars, base=base))
        await self.page(high, count // 5, count // 5 - 1, [])
        return {key: timings(v) for key, v in samples.items()}


if __name__ == "__main__":
    check_isolation()
    count = int(sys.argv.pop())
    if count not in (1000, 10000, 300000, 500000):
        raise SystemExit("Use 1000, 10000, 300000 or 500000")
    unittest.main()
