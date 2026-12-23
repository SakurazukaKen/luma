"""Disposable, local TLS and PostgreSQL only. Run via deploy/test_web.sh scale."""
import asyncio
import json
import os
from pathlib import Path
import sys
from time import perf_counter
import unittest

from PIL import Image

import ingest
from server import database
from web_scenario import Browser, check_isolation


def size():
    with database() as db:
        return db.execute("SELECT pg_database_size(current_database())").fetchone()[0]


class WebScale(Browser):
    async def test_scale(self):
        check_isolation()
        await self.reset()
        self.assertEqual((await self.login()).status, 303)
        root = Path(os.environ["WEB_ORIGINALS"])
        folder = root / "synthetic"
        folder.mkdir()
        for i in range(count):
            exif = Image.Exif()
            exif[272] = f"Synthetic {i}"
            exif[34665] = {37386: 85 if i % 5 >= 3 else 35}
            image = Image.new("RGB", (32, 32), (i % 256, i // 256 % 256, i // 65536))
            if i == 3:
                image = Image.linear_gradient("L").resize((3200, 1600)).convert("RGB")
            image.save(folder / f"p{i}.jpg", exif=exif)
        before = size()
        start = perf_counter()
        for _ in range(2):
            self.assertTrue(await asyncio.to_thread(ingest.scan, root, settle=0))
        seconds = perf_counter() - start
        measurements = []
        for i in range(21):
            start = perf_counter()
            response = await self.client.post("/api/search", headers={"Origin": self.origin}, json={
                "strictOnly": True, "conditions": {"include": [{"focalLength": {"_0": 85, "_1": 85}}],
                                                   "exclude": [], "any": False}})
            self.assertEqual(response.status, 200)
            page = await response.json()
            if i:
                measurements.append(1000 * (perf_counter() - start))
            self.assertEqual(page["count"], count * 2 // 5)
            self.assertEqual(len(page["items"]), 72)
            for item in page["items"]:
                self.assertIn(int(item["name"][1:-4]) % 5, (3, 4))

        page = await (await self.client.post("/api/search", headers={"Origin": self.origin}, json={
            "strictOnly": True, "conditions": {"include": [{"filename": {"_0": "p3.jpg"}}],
                                               "exclude": [], "any": False}})).json()
        self.assertEqual(page["count"], 1)
        media = {}
        for kind in ("thumb", "preview"):
            response = await self.client.get(f"/api/photos/{page['items'][0]['revision']}/{kind}")
            self.assertEqual(response.status, 200)
            self.assertEqual(response.content_type, "image/jpeg")
            media[kind] = len(await response.read())
        print(json.dumps(dict(synthetic=count, metadataSeconds=seconds, databaseBaseBytes=before,
                              databaseBytes=size(), loopbackP95Ms=sorted(measurements)[18],
                              sampleBytes=media)))


if __name__ == "__main__":
    check_isolation()
    count = int(sys.argv.pop())
    if count not in (1000, 10000, 300000, 500000):
        raise SystemExit("Use 1000, 10000, 300000 or 500000")
    unittest.main()
