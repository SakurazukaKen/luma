"""Authenticated analysis of a recently scanned page. Run with test_web.sh scope."""
import asyncio
import base64
import os
from pathlib import Path
import struct
import subprocess
import sys
import uuid

from PIL import Image

import ingest
from device_client import DeviceClient
from job_scenario import queue
from web_scenario import Browser, check_isolation


check_isolation()
root = Path(os.environ["WEB_ORIGINALS"])
if os.environ.get("LUMA_JOB_ORIGINALS") != str(root):
    raise RuntimeError("Run via test_web.sh scope")


def scan():
    assert ingest.scan(root) and ingest.scan(root, settle=0)


class Scope(Browser):
    async def photos(self):
        response = await self.client.get("/api/photos")
        self.assertEqual(response.status, 200)
        return {p["name"]: p for p in (await response.json())["items"]}

    async def test_new_page(self):
        port, _ = await self.start_devices()
        await self.panel("enqueue", status=401, revisions=["1"])
        await self.reset()
        await self.login()
        Image.new("RGB", (64, 48), "green").save(root / "old.jpg")
        scan()
        self.assertEqual((await self.panel("enqueue", revisions=["1"]))["state"], "disabled")
        queue("enqueue", "--experimental")

        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", "Private"], check=True)
        (root / "private/child").mkdir(parents=True)
        Image.new("RGB", (64, 48), "black").save(root / "private/child/secret.jpg")
        Image.new("RGB", (64, 48), "navy").save(root / "new.jpg")
        Image.new("RGB", (64, 48), "orange").save(root / "later.jpg")
        original = (root / "new.jpg").read_bytes()
        scan()
        photos = await self.photos()
        page = [p["revision"] for name, p in photos.items() if name != "later.jpg"]
        self.assertEqual(len(page), 3)  # AI exclusion does not restrict ordinary browsing.
        status = await self.panel(revisions=page)
        self.assertEqual((status["eligible"], status["total"], status["missing"]), (2, 1, 1))
        hidden = await self.panel(revisions=[photos["secret.jpg"]["revision"]])
        self.assertEqual((hidden["eligible"], hidden["total"], hidden["missing"]), (0, 0, 0))
        self.assertNotIn("secret", str(hidden))
        self.assertNotIn(photos["secret.jpg"]["photo"], str(hidden))
        queued = await self.panel()
        self.assertEqual(queued["total"], 1)
        self.assertNotIn("eligible", queued)
        self.assertNotIn("missing", await self.panel(folder="private"))
        photo = photos["new.jpg"]["photo"]
        for edit in (dict(stars=4), dict(field="favorite", present=True)):
            saved = await self.client.post("/api/ratings", headers={"Origin": self.origin},
                json=dict(photo=photo, base=[], id=str(uuid.uuid4()), **edit))
            self.assertEqual(saved.status, 200)

        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Worker")
        profile = status["profile"]
        selected = [photos[name]["revision"] for name in ("new.jpg", "secret.jpg")]
        review = await self.panel(revisions=selected)
        request = dict(profile=profile, revisions=selected, policy=review["policy"])
        foreign = await self.client.post("/api/analysis", headers={"Origin": "https://localhost"},
                                         json=dict(action="enqueue", **request))
        self.assertEqual(foreign.status, 403)
        for invalid in (dict(folder="."), dict(folder=".", revisions=selected), dict(revisions=[]),
                        dict(revisions=selected * 51), dict(revisions=[1]), dict(revisions=["bad"])):
            await self.panel("enqueue", status=400, profile=profile, policy=review["policy"], **invalid)
        await self.panel("enqueue", status=400, **dict(request, profile="incompatible"))
        self.assertEqual((await self.panel("enqueue", profile=profile, revisions=selected))["state"], "stale")
        added = await self.panel("enqueue", **request)
        self.assertEqual((added["total"], added["focused"], added["missing"]), (1, 1, 0))
        self.assertEqual((await self.panel())["total"], 2)
        self.assertEqual((await self.panel(revisions=[photos["later.jpg"]["revision"]]))["missing"], 1)
        lease = worker.call("jobs.claim", dict(profile=profile))
        self.assertEqual(lease["frame"], photos["new.jpg"]["photo"])
        replay = await self.panel("enqueue", **request)
        self.assertEqual((replay["total"], replay["active"]), (1, 1))
        chunk = worker.call("jobs.input", dict(lease, offset=0))
        self.assertEqual(base64.b64decode(chunk["data"]), original)

        old = dict(profile=profile, revisions=[photos["old.jpg"]["revision"]])
        hidden = dict(profile=profile, revisions=[photos["secret.jpg"]["revision"]])
        await self.panel("focus", **old)
        self.assertEqual((await self.panel())["focused"], 2)
        await self.panel("focus", **hidden)
        await self.panel("unfocus", **hidden)
        self.assertEqual((await self.panel())["focused"], 2)
        await self.panel("unfocus", **old)
        self.assertEqual((await self.panel())["focused"], 1)
        self.assertEqual((await self.panel(revisions=selected))["focused"], 1)

        vector = base64.b64encode(struct.pack("<f", 1.0) + bytes(3068)).decode()
        self.assertEqual(worker.call("jobs.submit", dict(profile=lease["profile"], lease=lease["lease"], vector=vector))["state"], "accepted")
        self.assertEqual((await self.panel("enqueue", **request))["completed"], 1)
        gaps = await self.client.post("/api/search", headers={"Origin": self.origin}, json=dict(profile=profile, pending=True))
        self.assertEqual(gaps.status, 200)
        found = await gaps.json()
        self.assertEqual((found["eligible"], found["coverage"]), (3, 1))
        self.assertCountEqual([item["name"] for item in found["items"]], ["old.jpg", "later.jpg"])
        for expected in ("retry", "retry", "failed"):
            current = worker.call("jobs.claim", dict(profile=profile))
            self.assertEqual(worker.call("jobs.fail", dict(current, reason="decode"))["state"], expected)
        failed = await self.panel("enqueue", policy=review["policy"], **old)
        self.assertEqual(failed["failures"], {"decode": 1})
        await self.panel("configure", mode="paused", sample=2, start=0, end=0, profile=profile)
        paused = await self.panel("enqueue", profile=profile, policy=review["policy"],
                                  revisions=[photos["later.jpg"]["revision"]])
        self.assertEqual((paused["schedule"]["mode"], paused["schedule"]["sample"]), ("paused", 2))
        self.assertEqual(worker.call("jobs.claim", dict(profile=profile))["state"], "paused")
        held = await self.panel("clear", profile=profile, revisions=selected)
        self.assertEqual(held["held"], 1)
        self.assertNotEqual(held["policy"], request["policy"])
        self.assertEqual((await self.panel("enqueue", **request))["state"], "stale")
        self.assertEqual((await self.panel("enqueue", **dict(request, policy=held["policy"])))["held"], 1)

        # Each visible revision is one authorized copy. Another copy of the
        # same pixels cannot confer access to a hidden revision, or vice versa.
        owner = DeviceClient.pair(self.ip, port, await self.invite(), "Owner")
        (root / "copy.jpg").write_bytes(original)
        (root / "private/child/also.jpg").write_bytes(original)
        scan()
        revisions = {p["location"]: str(p["revision"]) for p in owner.call("library.sync")["groups"]}
        blocked = revisions["private/child/also"]
        fresh = [revisions["new"], revisions["copy"], blocked]
        copies = await self.panel("enqueue", profile=profile, revisions=fresh, policy=held["policy"])
        self.assertEqual((copies["eligible"], copies["total"], copies["held"]), (1, 1, 1))
        self.assertEqual((await self.panel(revisions=[blocked]))["eligible"], 0)
        self.assertEqual((await self.panel(folder="private"))["total"], 0)
        self.assertEqual((await self.panel("unfocus", profile=profile, revisions=[blocked]))["total"], 0)
        self.assertEqual((await self.panel(revisions=[revisions["copy"]]))["focused"], 1)

        # Declining analysis on a folder after viewing it invalidates even
        # a still-current page. A second action must first recheck its scope.
        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", "another"], check=True)
        self.assertEqual((await self.panel("unfocus", policy=held["policy"], **old))["state"], "stale")
        owner.call("protection.clear", dict(id=str(uuid.uuid4())))
        self.assertEqual((await self.panel("enqueue", **request))["state"], "disabled")
        self.assertEqual((await self.panel())["total"], 0)
        queue("enqueue", "--experimental")
        self.assertEqual((await self.panel("enqueue", **request))["state"], "stale")
        self.assertEqual((await self.panel())["focused"], 0)
        self.assertEqual((await self.panel())["schedule"]["mode"], "paused")
        manual = next(item for item in (await self.photos()).values() if item["photo"] == photo)
        self.assertEqual(manual["rating"]["stars"], 4)
        self.assertTrue(manual["marks"]["favorite"]["present"])
        self.assertEqual((root / "new.jpg").read_bytes(), original)

        if os.environ.get("LUMA_TEST_SCOPE_WEBKIT") == "1":
            for target, color in (("current", "yellow"), ("page", "pink")):
                Image.new("RGB", (64, 48), color).save(root / f"zz-{target}.jpg")
                scan()
                await asyncio.to_thread(subprocess.run, ["node", "test_scope_web.cjs", target],
                                        check=True, timeout=60)
                self.assertEqual((await self.panel())["schedule"]["mode"], "paused")
        await self.check_stale_page(owner, profile)

    async def check_stale_page(self, owner, profile):
        for name, color in (("left", "aqua"), ("right", "purple")):
            Image.new("RGB", (80, 48), color).save(root / f"{name}.jpg")
        scan()
        photos = await self.photos()
        page = [photos[name]["revision"] for name in ("left.jpg", "right.jpg")]
        report = await self.panel(revisions=page)
        request = dict(profile=profile, revisions=page, policy=report["policy"])
        disconnected = root.rename(root.with_name("disconnected"))
        root.mkdir()
        try:
            self.assertFalse(ingest.scan(root))
            self.assertEqual((await self.panel("enqueue", **request))["state"], "offline")
        finally:
            root.rmdir()
            disconnected.rename(root)
        scan()
        self.assertEqual((await self.panel(revisions=page))["missing"], 2)
        Image.new("RGB", (100, 80), "red").save(root / "right.jpg")
        scan()
        self.assertEqual((await self.panel("enqueue", **request))["state"], "stale")
        right = (await self.photos())["right.jpg"]
        self.assertNotEqual(right["revision"], page[1])
        page[1] = right["revision"]
        self.assertEqual((await self.panel(revisions=page))["missing"], 2)
        owner.call("protection.sync", dict(records=[dict(id=str(uuid.uuid4()), location="right",
                   frame=right["photo"], files=["right.jpg"], action="soft")]))
        self.assertEqual((await self.panel("enqueue", **request))["state"], "stale")
        self.assertEqual((await self.panel(revisions=[page[0]]))["missing"], 1)
