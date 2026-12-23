"""Authenticated loopback HTTPS over a disposable synthetic photography catalog."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import sys
from time import perf_counter
import unittest

from server import database
from web import size
from web_scenario import Browser, check_isolation


def isolated():
    root = Path(os.environ["PGHOST"])
    check_isolation(str(root.parent / "luma48-test."))
    if (not re.fullmatch(r"luma48-test\.[A-Za-z0-9]{6}", root.name) or not root.is_absolute()
            or root.is_symlink() or root.stat().st_mode & 0o077 or root.stat().st_uid != os.getuid()
            or os.getenv("HOME") != str(root) or os.getenv("CFFIXED_USER_HOME") != str(root)
            or os.getenv("WEB_SOCKET") != str(root / "web.sock") or Path(os.environ["TMPDIR"]) != root / "tmp"
            or any(os.getenv(k) for k in ("PGHOSTADDR", "PGSERVICE", "PGPORT", "LUMA_ENCODER",
                                          "LUMA_SHARE_ENCODER", "LUMA_JOB_ORIGINALS", "LUMA_TEST_RUNTIME"))):
        raise SystemExit("Use sh deploy/test_web.sh web-cos")


def seed(n):
    isolated()
    with database() as db:
        db.execute("INSERT INTO public.nas_volume VALUES(true,0,0,true)")
        for start in range(0, n, 5000):
            end = min(start + 5000, n)
            db.execute("""
                INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo,capture)
                SELECT path,'ready','{}',0,jsonb_build_array(jsonb_build_object(
                    'path',path||'.jpg','size',1,'sha256',photo)),photo,'{}'
                FROM (
                    SELECT 'b/'||lpad(i::text,6,'0') AS path,
                           encode(sha256(convert_to(i::text,'UTF8')),'base64') AS photo
                    FROM generate_series(%s::int,%s::int) i
                ) inventory
            """, (start, end - 1))
            # A box must exist before the color decision. Keep its superseded
            # version so withdrawn and active annotations share the same journal.
            db.execute("""
                WITH subjects AS (
                    SELECT photo,right(location,1) AS digit,secondary,
                           gen_random_uuid() AS id,gen_random_uuid() AS base,gen_random_uuid() AS version
                    FROM public.nas_groups CROSS JOIN (VALUES(false),(true)) roles(secondary)
                    WHERE location >= %s AND location < %s AND right(location,1) IN ('0','1','2','3','4')
                      AND (NOT secondary OR right(location,1)='3')
                ), edits AS (
                    SELECT *,jsonb_build_object('id',upper(id::text),'source','Web') AS header,
                        jsonb_build_object('frame',photo,'model','','look','','session','','representative',false,
                            'role',CASE WHEN secondary THEN 'secondary' ELSE 'primary' END,
                            'box',CASE WHEN secondary THEN '[0.5,0,1,1]' ELSE '[0,0,0.5,1]' END::jsonb) AS person,
                        jsonb_build_object('subject',upper(id::text),
                            'hair',jsonb_build_array(CASE WHEN secondary THEN '黑' ELSE '银' END),
                            'clothing',jsonb_build_array(CASE WHEN secondary THEN '黑' ELSE '白' END),
                            'iris',CASE WHEN digit='4' THEN '[]'::jsonb ELSE
                                jsonb_build_array(CASE WHEN digit='3' AND NOT secondary THEN '蓝' ELSE '金' END) END
                        ) AS colors
                    FROM subjects
                )
                INSERT INTO public.people_events(version,entity,frame,edit,active)
                SELECT base,id,photo,header||jsonb_build_object(
                    'version',upper(base::text),'person',person),false FROM edits
                UNION ALL
                SELECT version,id,photo,header||jsonb_build_object(
                    'version',upper(version::text),'base',upper(base::text),
                    'person',person||jsonb_build_object('colors',colors)),true FROM edits
            """, (f"b/{start:06}", f"b/{end:06}"))
            db.execute("""
                INSERT INTO public.rating_events(id,photo,field,actor,edit,active,accepted)
                SELECT id,photo,field,'Web',
                    jsonb_build_object('id',upper(id::text),'photo',photo,'field',field,'source','Web',
                        'initial',false,'base','[]'::jsonb,'before','{"choices":{}}'::jsonb,
                        'after','{"choices":{"Web":1}}'::jsonb),true,true
                FROM (
                    SELECT gen_random_uuid() AS id,photo,'tag:背景：'||name AS field
                    FROM public.nas_groups CROSS JOIN (VALUES
                        ('枫叶','01345'),('月亮','02346'),('花朵','123')) tags(name,digits)
                    WHERE location >= %s AND location < %s AND strpos(digits,right(location,1)) > 0
                ) marks
            """, (f"b/{start:06}", f"b/{end:06}"))
            db.commit()
        for table in ("nas_groups", "people_events", "rating_events", "nas_exclusions"):
            db.execute("ANALYZE public." + table)


COLORS = [("hair", "银"), ("clothing", "白"), ("iris", "金")]
CASES = {
    "colors": (COLORS, (2, 1, 0)),
    "colorsLeafMoon": ([*COLORS, ("background", "枫叶"), ("background", "月亮")], (0,)),
    "flowerIris": ([("background", "花朵"), ("iris", "金")], (3, 2, 1)),
}


class WebCos(Browser):
    async def page(self, case, offset):
        rules, digits = CASES[case]
        total = count // 10 * len(digits)
        conditions = dict(include=[{field: {"_0": value}} for field, value in rules], exclude=[], any=False)
        start = perf_counter()
        response = await self.client.post("/api/search", headers={"Origin": self.origin},
            json=dict(strictOnly=True, conditions=conditions, offset=offset))
        self.assertEqual(response.status, 200)
        page = await response.json()
        ms = (perf_counter() - start) * 1000
        self.assertEqual((page["online"], page["count"], page["offset"]), (True, total, offset))
        expected = []
        for rank in range(offset, min(total, offset + 72)):
            group, index = divmod(rank, len(digits))
            i = count - (group + 1) * 10 + digits[index]
            identity = base64.b64encode(hashlib.sha256(str(i).encode()).digest()).decode()
            expected.append((identity, [f"b/{i:06}.jpg"]))
        self.assertEqual([(item["photo"], [f["path"] for f in item["files"]]) for item in page["items"]],
                         expected)
        return ms

    async def test_cos(self):
        isolated()
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        before = size()
        start = perf_counter()
        await asyncio.to_thread(seed, count)
        seconds = perf_counter() - start
        timings = {}
        for case, (_, digits) in CASES.items():
            # Cold Web process, not a flushed OS cache. The browser login and DB persist.
            await self.stop_web()
            await self.start_web()
            total = count // 10 * len(digits)
            offsets = [0, total // 2 - 36, total - 72]
            timings[case] = dict(matches=total, offsets=offsets, first=await self.page(case, 0), warm=[])
        for run in range(20):
            for case, result in timings.items():
                result["warm"].append(await self.page(case, result["offsets"][run % 3]))
        for result in timings.values():
            result["warmP95"] = sorted(result["warm"])[18]
        print(json.dumps(dict(identities=count, seedSeconds=seconds, databaseBaseBytes=before,
                              databaseBytes=size(), timingsMs=timings)))


if __name__ == "__main__":
    isolated()
    count = int(sys.argv.pop())
    if count not in (1000, 10000, 300000, 500000):
        raise SystemExit("Use 1000, 10000, 300000 or 500000")
    unittest.main()
