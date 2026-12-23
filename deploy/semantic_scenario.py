"""test_web.sh semantic only. Real local encoder, private CA, disposable NAS."""
import asyncio
import base64
import os
from pathlib import Path
import subprocess
import sys
import uuid

from PIL import Image

import device_scenario
from device_client import DeviceClient
from job_scenario import queue
import ingest
from web_scenario import Browser


class Search(Browser):
    async def test_query(self):
        headers = {"Origin": self.origin}
        path = "/api/search"
        async def search(**extra):
            return await self.client.post(path, headers=headers, json=dict(query="红色画面", **extra))
        self.assertEqual((await search()).status, 401)
        await self.reset()
        await self.login()
        self.assertEqual((await self.client.post(path)).status, 403)
        self.assertEqual((await search()).status, 503)

        root = Path(os.environ["WEB_ORIGINALS"])
        runtime = Path(os.environ["LUMA_TEST_RUNTIME"])
        os.environ["LUMA_SHARE_ENCODER"] = str(runtime / "model")
        service = device_scenario.DeviceIsolation()
        service.setUp()
        self.addCleanup(service.doCleanups)
        for folder in ["allowed", "alias", "private"]:
            (root / folder).mkdir()
            Image.new("RGB", (32, 32), "red").save(root / folder / "a.jpg")
        exif = Image.Exif()
        exif[272] = "Studio A"
        exif[34665] = {36867: "2024:02:29 11:00:00", 37386: 85}
        Image.new("RGB", (32, 32), "blue").save(root / "allowed" / "c.jpg", exif=exif)
        for _ in range(2):
            self.assertTrue(ingest.scan(root, settle=0))
        worker = DeviceClient.pair(service.host, service.port, device_scenario.admin("invite", "worker"), "node")
        profile = queue("enqueue", "--experimental")["profile"]
        config = Path(os.environ["PGHOST"]) / "worker"
        worker.save(config)
        await asyncio.to_thread(subprocess.run, [runtime / ".venv/bin/python", "-I", "-B", "windows_worker.py",
            "--experimental", "--device", "cpu", "--config", config, "--model", runtime / "model"],
            check=True, timeout=120)
        self.assertEqual(queue("status")["completed"], 2)
        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", "PRIVATE"], check=True)
        Image.new("RGB", (32, 32), "green").save(root / "allowed" / "b.jpg")
        for _ in range(2):
            self.assertTrue(ingest.scan(root, settle=0))
        self.assertEqual(queue("enqueue", "--experimental")["waiting"], 1)

        stop = await self.start("sandbox-exec", "-p", "(version 1)(allow default)(deny network* (remote ip))",
                                str(runtime / ".venv/bin/python"), "-B", "query_cpu.py", str(runtime / "model"))
        async with asyncio.timeout(60):
            while not Path(os.environ["LUMA_ENCODER"]).is_socket():
                await asyncio.sleep(.1)
        response = await search()
        self.assertEqual(response.headers["Cache-Control"], "no-store")
        page = await response.json()
        self.assertEqual((page["count"], page["eligible"], page["coverage"]), (2, 3, 2))
        self.assertEqual([item["name"] for item in page["items"]], ["a.jpg", "c.jpg"])
        next_page = await (await search(unrated=True, limit=1, offset=1)).json()
        self.assertEqual([item["name"] for item in next_page["items"]], ["c.jpg"])
        self.assertEqual([f["path"] for f in page["items"][0]["files"]], ["allowed/a.jpg"])
        missing = await (await search(pending=True)).json()
        self.assertEqual([p["name"] for p in missing["items"]], ["b.jpg"])
        key = str(uuid.uuid4()).upper()
        view = dict(id=key, scope="nas", name="筛选", order="descending", filter=0,
                    search={"include": [{"filename": {"_0": "b.jpg"}}], "exclude": [], "any": False})
        self.assertEqual((await self.client.post("/api/views", headers=headers, json=view)).status, 200)
        limited = await (await search(view=key)).json()
        self.assertEqual((limited["count"], limited["eligible"]), (0, 1))
        # The most similar red picture lacks EXIF, including for the exclusion.
        metadata = dict(include=[dict(day={"_0": "2024-02-01", "_1": "2024-02-29"}),
                                 dict(focalLength={"_0": 35, "_1": 85}), dict(stars={"_0": 0, "_1": 0})],
                        exclude=[dict(camera={"_0": "Nikon"})], any=False)
        filtered = await (await search(conditions=metadata)).json()
        self.assertEqual([p["name"] for p in filtered["items"]], ["c.jpg"])
        self.assertEqual((filtered["count"], filtered["coverage"], filtered["eligible"]), (1, 1, 1))

        async def similar(**options):
            return await self.client.post(path, headers=headers, json=options)

        reference = page["items"][1]["revision"]
        hit = await similar(reference=reference)
        self.assertEqual(hit.status, 200)
        self.assertEqual([p["name"] for p in (await hit.json())["items"]], ["c.jpg", "a.jpg"])
        rules = dict(include=[dict(filename={"_0": "a.jpg"}), dict(filename={"_0": "b.jpg"})],
                     exclude=[], any=True)
        restricted = await (await similar(reference=reference, conditions=rules)).json()
        self.assertEqual([p["name"] for p in restricted["items"]], ["a.jpg"])
        self.assertEqual((restricted["count"], restricted["coverage"], restricted["eligible"]), (1, 1, 2))
        self.assertEqual((await similar(reference=missing["items"][0]["revision"])).status, 400)
        hidden = await (await similar(strictOnly=True, conditions=dict(
            include=[dict(path={"_0": "private"})], exclude=[], any=False))).json()
        self.assertEqual((await similar(reference=hidden["items"][0]["revision"])).status, 400)
        screenshot = Image.new("RGB", (256, 256), "blue")
        payload = base64.b64encode(screenshot.tobytes()).decode()
        response = await similar(screenshot=payload)
        self.assertEqual(response.status, 200)
        self.assertEqual(response.headers["Cache-Control"], "no-store")
        self.assertEqual([p["name"] for p in (await response.json())["items"]], ["c.jpg", "a.jpg"])
        self.assertEqual((await similar(screenshot=payload[:-4])).status, 400)
        self.assertEqual((await similar(screenshot=payload, reference=reference)).status, 400)
        self.assertEqual((await (await self.client.get("/api/photos")).json())["count"], 3)
        self.assertEqual(len((await (await self.client.get("/api/views")).json())["views"]), 1)
        screenshot.save(Path(os.environ["PGHOST"]) / "external.png")
        await stop()
        self.assertEqual((await search()).status, 503)
        self.assertEqual((await self.client.get("/api/photos")).status, 200)

        reader = DeviceClient.pair(service.host, service.port, device_scenario.admin("invite", "mac"), "model")
        config = reader.call("semantic.model", dict(profile=profile, name="config.json", offset=0))
        self.assertEqual(base64.b64decode(config["data"]), (runtime / "model/config.json").read_bytes())
        size = 3_526_204_360
        for offset in (2**31, size - 31):
            chunk = reader.call("semantic.model", dict(profile=profile, name="model.safetensors", offset=offset))
            self.assertEqual((chunk["state"], chunk["size"]), ("ok", size))
            with (runtime / "model/model.safetensors").open("rb") as weights:
                weights.seek(offset)
                self.assertEqual(base64.b64decode(chunk["data"]), weights.read(2 * 1024 * 1024))
        for name in ["../encoder.py", "README.md", "model.safetensors/../encoder.py"]:
            result = reader.call("semantic.model", dict(profile=profile, name=name, offset=0))
            self.assertNotIn("data", result)
        await self.stop_caddy()
        base = os.environ["PGHOST"]
        binary = os.path.join(base, "offline")
        await asyncio.to_thread(subprocess.run, [binary, base, str(service.port), runtime],
                                input=device_scenario.admin("invite", "mac"), text=True, check=True)
        service.doCleanups()
        await asyncio.to_thread(subprocess.run, [binary, base], check=True)
