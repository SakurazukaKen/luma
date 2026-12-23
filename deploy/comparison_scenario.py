"""Opt-in shared pose results on loopback TLS. Synthetic data only, no model."""
import asyncio
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import unittest
import uuid

import aiohttp
from PIL import Image, ImageDraw, ImageOps

from device_client import DeviceClient
import ingest
from job_results import POSE_V4
from job_scenario import queue
from pose_fixture import custom_pose
from protection_scenario import exclude
from web_scenario import Browser, check_isolation

check_isolation()
root = Path(os.environ["WEB_ORIGINALS"])
if os.environ.get("LUMA_JOB_ORIGINALS") != str(root):
    raise RuntimeError("Run via test_web.sh comparison")

path = "/api/pose-comparison"


def uid():
    return str(uuid.uuid4()).upper()


def subject(x, raised):
    points = dict(nose=(x, .17), root=(x, .50))
    for side, sign in (("left", 1), ("right", -1)):
        up = raised == side
        points.update({
            side+"Shoulder": (x+sign*.06, .27),
            side+"Elbow": (x+sign*.14, .26 if up else .38),
            side+"Wrist": (x+sign*.13, .13 if up else .5),
            side+"Hip": (x+sign*.034, .5),
            side+"Knee": (x+sign*.045, .68),
            side+"Ankle": (x+sign*.06, .86),
        })
    return dict(joints={name: dict(x=u, y=v, confidence=.94, visibility="visible")
                        for name, (u, v) in points.items()})


def paired(folder):
    folder.mkdir()
    (folder / "group.NEF").write_bytes(b"synthetic RAW")
    # Reverse detection order. The two subjects raise opposite hands.
    bodies = [subject(.75, "right"), subject(.25, "left")]
    image = Image.new("RGB", (900, 600), "#345963")
    draw = ImageDraw.Draw(image)
    draw.rectangle((450, 0, 899, 599), fill="#693e51")
    for body in bodies:
        for point in body["joints"].values():
            x, y = point["x"]*900, point["y"]*600
            draw.rectangle((x-6, y-6, x+6, y+6), fill="#ffad22")
    exif = Image.Exif()
    exif[274], exif[315] = 6, "private artist"
    file = folder / "group.JPG"
    image.transpose(Image.Transpose.ROTATE_90).save(file, exif=exif, quality=96)
    with Image.open(file) as src:
        pixels = ImageOps.exif_transpose(src).convert("RGBA").tobytes()
    return dict(width=900, height=600, digest=base64.b64encode(hashlib.sha256(pixels).digest()).decode(),
                bodies=bodies)


class Comparison(Browser):
    async def post(self, url, data, status=200):
        response = await self.client.post(url, headers={"Origin": self.origin}, json=data)
        self.assertEqual(response.status, status)
        return response

    async def test_comparison(self):
        port, _ = await self.start_devices()
        await self.reset()
        await self.login()
        worker = DeviceClient.pair(self.ip, port, await self.invite("worker"), "Mac")
        folder = root / "day"
        pose = paired(folder)
        self.assertTrue(ingest.scan(root) and ingest.scan(root, settle=0))
        photo, = (await (await self.client.get("/api/photos")).json())["items"]
        revision = photo["revision"]
        people = "/api/people/" + revision
        frame = (await (await self.client.get(people)).json())["frame"]
        left, right = sorted([uid(), uid()])

        async def annotate(identifier, role, box):
            row = dict(id=identifier, version=uid(), person=dict(frame=frame, box=box,
                       model="", role=role, session="private session", look="", representative=False))
            await self.post(people, row)

        async def choices():
            page = await (await self.client.get(people)).json()
            return {key: dict(revision=revision, choice=choice)
                    for key, choice in page.get("comparison", {}).items()}

        await annotate(left, "primary", [.055, .05, .445, .95])
        await annotate(right, "secondary", [.555, .05, .945, .95])
        self.assertFalse(await choices())
        first = dict(revision=revision, choice="0"*64)
        await self.post(path, first, 404)  # No implicit opt-in or enqueue.
        self.assertEqual((await self.client.get(path)).status, 405)
        self.assertEqual((await self.client.post(path, json=first)).status, 403)
        profile = queue("enqueue", "--experimental", "--module", "pose")["profile"]
        available = await choices()
        self.assertEqual(set(available), {left, right})
        first, second = available[left], available[right]
        await self.post(path, first, 404)  # Enabled but no result yet.
        lease = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
        self.assertNotEqual(frame, lease["frame"])  # metadata-free annotation vs. exact job input
        job = dict(lease=lease["lease"], profile=profile)
        chunk = worker.call("jobs.input", dict(job, offset=0))
        self.assertEqual(base64.b64decode(chunk["data"]), (folder / "group.JPG").read_bytes())
        self.assertEqual(worker.call("jobs.submit", dict(job, pose=pose))["state"], "accepted")

        response = await self.post(path, first)
        self.assertEqual(response.headers["Cache-Control"], "no-store")
        form = aiohttp.MultipartReader.from_response(response)
        part = await form.next()
        self.assertEqual(part.name, "projection")
        self.assertEqual(json.loads(await part.read()), dict(width=900, height=600, joints=pose["bodies"][1]["joints"]))
        part = await form.next()
        self.assertEqual((part.name, part.headers["Content-Type"]), ("photo", "image/jpeg"))
        photo = await part.read()
        self.assertIsNone(await form.next())
        self.assertNotIn(b"private artist", photo)
        with Image.open(io.BytesIO(photo)) as image:
            self.assertEqual(image.size, (900, 600))
            self.assertFalse(image.getexif())
            self.assertGreater(image.getpixel((60, 450))[2], image.getpixel((60, 450))[0])
            self.assertLess(image.getpixel((800, 450))[2], image.getpixel((800, 450))[0])

        # A check contains no subject information or image. Reuse the same
        # binding for a switch, but never across edits or login sessions.
        check = dict(revision=revision, binding=response.headers["X-Luma-Binding"])
        self.assertEqual(await (await self.post(path, check, 204)).read(), b"")

        # Legacy annotation projections stay compatible with saved work.
        # No legacy result can open the new SAM picker or read a mesh.
        self.assertEqual((await self.client.get(people + "?pose=1")).status, 404)
        await self.post("/api/pose-surface", dict(first, **check, cachedOnly=True), 409)

        async def save(guard, value, status):
            headers = {"Origin": self.origin, "X-Luma-Comparison": json.dumps(guard)}
            result = await self.client.post("/api/poses", json=value, headers=headers)
            self.assertEqual(result.status, status)

        saved = custom_pose()
        await save(check, saved, 200)
        await save(dict(check, binding="1"*64), custom_pose(), 409)
        await save(dict(check, choice="2"*64), custom_pose(), 400)
        self.assertEqual((await (await self.client.get("/api/poses")).json())["poses"], [saved])
        await self.post(path, dict(first, frame=lease["frame"]), 400)
        await self.post(path, dict(first, choice="0"*64), 409)
        await self.post(path, dict(first, binding="0"*64), 409)
        await self.post(path, dict(first, path="x"), 400)
        await self.post(path, dict(first, revision=True), 400)
        response = await self.post(path, dict(second, **check))
        form = aiohttp.MultipartReader.from_response(response)
        self.assertEqual(json.loads(await (await form.next()).read())["joints"], pose["bodies"][0]["joints"])
        await response.read()
        if os.getenv("WEB_TEST_BROWSER"):
            # Neither subject is ignored. The tiny unrelated box must never
            # offer a comparison or change the numbering in the SAM picker.
            await annotate(uid(), "ignored", [.46, .01, .54, .1])
            await self.panel("configure", module="pose", profile=profile, mode="balanced", start=0, end=0)
            queue("pose-v4", "--experimental", "--revision", revision)
            lease = worker.call("jobs.claim", dict(profile=POSE_V4, backend="cuda", extensions=["jpg", "png"],
                                                   surface=True))
            self.assertEqual(lease["state"], "leased")
            job = dict(lease=lease["lease"], profile=POSE_V4)
            chunk = worker.call("jobs.input", dict(job, offset=0))
            self.assertEqual(base64.b64decode(chunk["data"]), (folder / "group.JPG").read_bytes())
            for body in pose["bodies"]:
                del body["joints"]["root"]
                body["guide"] = {k: [p["x"], p["y"], 1.] for k, p in body["joints"].items()}
            result = worker.call("jobs.submit", dict(job, pose=pose, focal35=50))
            self.assertEqual(result["state"], "accepted")
            menu = await (await self.client.get(people + "?pose=1")).json()
            self.assertEqual(menu["poseProfile"], POSE_V4)
            self.assertEqual([row["choice"] for row in menu["detected"]],
                             [menu["comparison"][left], menu["comparison"][right]])
            await asyncio.to_thread(subprocess.run, ["node", "test_comparison_web.cjs", self.origin],
                                    timeout=150, check=True)
            return
        extra = uid()
        await annotate(uid(), "ignored", [.055, .05, .445, .95])
        await annotate(uid(), "background", [.555, .05, .945, .95])
        await annotate(extra, "secondary", [.055, .05, .445, .95])
        await self.post(path, check, 409)
        await self.post(path, second, 409)
        available = await choices()
        self.assertEqual(set(available), {left, right, extra})
        await self.post(path, dict(available[right], **check), 409)
        for identifier in (left, extra):
            unavailable = await self.post(path, available[identifier], 422)
            self.assertEqual(await unavailable.read(), b"")
            await self.post(path, dict(revision=revision, binding=unavailable.headers["X-Luma-Binding"]), 204)
        response = await self.post(path, available[right])
        await response.read()
        check["binding"] = response.headers["X-Luma-Binding"]
        await self.login()
        await self.post(path, check, 409)
        await self.post(path, available[right], 409)
        second = (await choices())[right]
        response = await self.post(path, second)
        await response.read()
        check["binding"] = response.headers["X-Luma-Binding"]
        exclude("DAY")
        await self.post(path, second, 404)
        await self.post(path, check, 404)
        await save(check, custom_pose(), 404)
        self.assertEqual((await (await self.client.get("/api/poses")).json())["poses"], [saved])
        owner = DeviceClient.pair(self.ip, port, await self.invite(), "Mac reader")
        await self.check_inputs(worker, profile, owner)
        await self.reset()
        await self.post(path, second, 401)

    async def check_inputs(self, worker, profile, owner):
        # The source pixels below are stored mirrored. An independent green
        # patch is completely transparent and must not reappear in the JPEG.
        image = Image.new("RGBA", (900, 600), "#3980b4")
        draw = ImageDraw.Draw(image)
        draw.rectangle((450, 0, 899, 599), fill="#ba2223")
        draw.rectangle((80, 80, 120, 120), fill=(0, 255, 0, 0))
        exif = Image.Exif()
        exif[274] = 2
        folder = root / "edges"
        folder.mkdir()

        async def submit(name, bodies, size=(900, 600)):
            file = folder / (name + ".png")
            image.putpixel((0, 0), (len(name), 30, 30, 255))
            image.transpose(Image.Transpose.FLIP_LEFT_RIGHT).save(file, exif=exif)
            self.assertTrue(ingest.scan(root) and ingest.scan(root, settle=0))
            page = await (await self.client.get("/api/photos")).json()
            item = next(row for row in page["items"] if row["name"] == file.name)
            revision = item["revision"]
            people = "/api/people/" + revision
            frame = (await (await self.client.get(people)).json())["frame"]
            person = dict(frame=frame, box=[.055, .05, .445, .95], model="", role="primary",
                          session="", look="", representative=False)
            selected = uid()
            await self.post(people, dict(id=selected, version=uid(), person=person))
            choice = (await (await self.client.get(people)).json())["comparison"][selected]
            queue("enqueue", "--experimental", "--module", "pose")
            lease = worker.call("jobs.claim", dict(profile=profile, backend="mac"))
            self.assertEqual(lease["frame"], frame)
            raw = image.convert("RGBa").tobytes()
            pose = dict(width=size[0], height=size[1], digest=base64.b64encode(hashlib.sha256(raw).digest()).decode(),
                        bodies=bodies)
            result = worker.call("jobs.submit", dict(lease=lease["lease"], profile=profile, pose=pose))
            self.assertEqual(result["state"], "accepted")
            return dict(revision=revision, choice=choice), file, frame

        body = subject(.25, "left")
        data, file, _ = await submit("flip", [body])
        response = await self.post(path, data)
        form = aiohttp.MultipartReader.from_response(response)
        await form.next()
        with Image.open(io.BytesIO(await (await form.next()).read())) as jpg:
            self.assertEqual(jpg.size, (900, 600))
            self.assertGreater(jpg.getpixel((44, 300))[2], 145)
            self.assertGreater(jpg.getpixel((850, 300))[0], 145)
            self.assertLess(max(jpg.getpixel((100, 100))), 12)
        self.assertIsNone(await form.next())
        check = dict(revision=data["revision"], binding=response.headers["X-Luma-Binding"])
        portrait = await self.client.get("/api/photos/" + data["revision"] + "/portrait")
        self.assertEqual(portrait.status, 200)
        await portrait.read()
        file.unlink()
        await self.post(path, data, 404)
        await self.post(path, check, 404)
        duplicate, _, _ = await submit("twins", [body, body])
        await self.post(path, duplicate, 422)
        rotated, _, _ = await submit("wrong-size", [body], size=(600, 900))
        await self.post(path, rotated, 409)
        deleted, file, frame = await submit("gone-away", [body])
        await (await self.post(path, deleted)).read()
        owner.call("protection.sync", dict(records=[dict(id=uid(), action="soft",
                   location="edges/gone-away", files=[file.name], frame=frame)]))
        await self.post(path, deleted, 404)
        # Same path and dimensions, opposite horizontal orientation. A
        # pending inventory refresh must not keep the previous pose alive.
        choice, file, _ = await submit("replace", [body])
        response = await self.post(path, choice)
        await response.read()
        exif[274] = 1
        image.transpose(Image.Transpose.FLIP_LEFT_RIGHT).save(file, exif=exif)
        await self.post(path, choice, 404)
        await self.post(path, dict(revision=choice["revision"], binding=response.headers["X-Luma-Binding"]), 404)


if __name__ == "__main__":
    unittest.main(verbosity=2)
