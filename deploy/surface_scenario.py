"""Single-frame projection requests over the real Web and device TLS listeners."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import struct
import unittest

import ingest
from comparison_scenario import paired, root
from device_client import DeviceClient, DeviceError
from job_scenario import queue
from job_results import POSE_V4
from protection_scenario import exclude
from server import database
from web_scenario import Browser, check_isolation


check_isolation()
URL = "/api/pose-surface"
CAPS = dict(profile=POSE_V4, backend="cuda", extensions=["jpg", "png"])
SOCKET = Path(os.environ["LUMA_SURFACE_SOCKET"])


class Surface(Browser):
    async def prepare(self, public=None, *, padded=False):
        self.device_port, _ = await self.start_devices()
        await self.reset()
        await self.login()
        self.worker = DeviceClient.pair(self.ip, self.device_port, await self.invite("worker"), "Windows")
        folder = root / self._testMethodName
        if public:
            # Optional frozen COCO 785 replay. No images or model assets
            # are part of the tests checked into the repository.
            folder.mkdir()
            self.photo = folder / "upright.png"
            png = (public / "upright.png").read_bytes()
            self.assertEqual(hashlib.sha256(png).hexdigest(),
                             "f56d1aa4085181964916f249bc964487b1155aad9b0f2f3297374f85e8349944")
            self.photo.write_bytes(png)
            self.pose = json.loads((public / "v4.json").read_bytes())
        else:
            self.photo = folder / "group.JPG"
            self.pose = paired(folder)
            if padded:
                with self.photo.open("ab") as output:
                    output.write(b"\x00" * (2*1024*1024))
            (folder / "group.NEF").write_bytes(folder.name.encode())
            for body in self.pose["bodies"]:
                del body["joints"]["root"]
            left = self.pose["bodies"][1]
            left["guide"] = {k: [p["x"], p["y"], 1.] for k, p in left["joints"].items()}
        self.assertTrue(ingest.scan(root) and ingest.scan(root, settle=0))
        images = (await (await self.client.get("/api/photos")).json())["items"]
        self.revision = next(row["revision"] for row in images
                             if row["files"][0]["path"].startswith(folder.name+"/"))
        self.profile = queue("enqueue", "--experimental", "--module", "pose")["profile"]
        report = await self.panel("configure", module="pose", profile=self.profile, mode="balanced", start=0, end=0)
        queue("pose-v4", "--experimental", "--revision", self.revision)
        claim = self.worker.call("jobs.claim", CAPS)
        self.frame = claim["frame"]
        result = self.worker.call("jobs.submit", dict(profile=POSE_V4, lease=claim["lease"], pose=self.pose))
        self.assertEqual(result, {"state": "accepted"})
        page = await self.client.get("/api/people/"+self.revision+"?pose=1")
        menu = await page.json()
        self.assertEqual(menu["policy"], report["policy"])
        first, *others = menu["detected"]
        selected = dict(revision=self.revision, choice=first["choice"])
        image = await self.request(selected, 200, "/api/pose-comparison")
        await image.read()
        self.left = dict(selected, binding=image.headers["X-Luma-Binding"])
        if others:
            self.right = dict(self.left, choice=others[0]["choice"])

    async def request(self, data, status, path=URL):
        response = await self.client.post(path, headers={"Origin": self.origin}, json=data)
        self.assertEqual(response.status, status)
        return response

    async def pending(self, status):
        pending = asyncio.create_task(self.request(self.left, status))
        self.addCleanup(pending.cancel)
        async with asyncio.timeout(3):
            while not SOCKET.is_socket():
                if pending.done():
                    await pending
                    self.fail("request ended before a device could claim it")
                await asyncio.sleep(.02)
        offer = self.worker.call("jobs.claim", dict(CAPS, surface=True))
        self.assertEqual(offer, dict(state="waiting", surface=True))
        return pending

    async def test_only_an_explicit_same_origin_request_with_the_exact_selection_can_start(self):
        fields = dict(revision="1", binding="0"*64, choice="1"*64)
        await self.request(fields, 401)
        await self.reset()
        await self.login()
        self.assertEqual((await self.client.get(URL)).status, 405)
        self.assertEqual((await self.client.post(URL, json=fields)).status, 403)
        for invalid in [dict(fields, revision=1), dict(fields, path="x"),
                        dict(fields, choice=""), dict(revision="1", choice="0"*64)]:
            await self.request(invalid, 400)
        await self.request(fields, 400, URL+"?revision=1")
        await self.request(fields, 409)

    async def test_only_the_current_guided_candidate_of_a_running_profile_is_eligible(self):
        await self.prepare()
        await self.request(self.right, 422)
        await self.request(dict(self.left, binding="0"*64), 409)
        await self.request(dict(self.left, choice="0"*64), 409)
        await self.panel("hold", module="pose", profile=self.profile, revisions=[self.revision])
        await self.request(self.left, 503)
        await self.panel("resume", module="pose", profile=self.profile, revisions=[self.revision])
        await self.panel("configure", module="pose", profile=self.profile, mode="paused", start=0, end=0)
        await self.request(self.left, 503)
        await self.login()
        await self.request(self.left, 409)
        self.assertFalse(SOCKET.exists())

    async def test_one_paired_worker_receives_only_the_selected_guide_and_verified_input(self):
        await self.prepare()
        other = DeviceClient.pair(self.ip, self.device_port, await self.invite("worker"), "Other")
        mac = DeviceClient.pair(self.ip, self.device_port, await self.invite(), "Reader")
        with self.assertRaisesRegex(DeviceError, "forbidden"):
            mac.call("surface.claim", CAPS)
        self.assertEqual(self.worker.call("surface.claim", CAPS), dict(state="waiting"))
        before = queue("status", "--module", "pose")
        response = await self.pending(422)
        await self.request(self.left, 503)
        self.assertEqual(self.worker.call("jobs.claim", CAPS), dict(state="waiting"))
        self.assertEqual(self.worker.call("surface.claim", dict(CAPS, extensions=["png"])), dict(state="waiting"))
        self.assertEqual(self.worker.call("surface.claim", dict(CAPS, backend="cpu")), dict(state="incompatible"))
        job = self.worker.call("surface.claim", CAPS)
        self.assertEqual(job, dict(state="job", lease=job["lease"], profile=POSE_V4, frame=self.frame, delay=.25,
                                   digest=self.pose["digest"], width=900, height=600,
                                   guide=self.pose["bodies"][1]["guide"]))
        self.assertEqual(self.worker.call("surface.claim", CAPS), dict(state="waiting"))
        args = dict(profile=POSE_V4, lease=job["lease"])
        chunk = dict(args, offset=0, encoding="binary-v1")
        self.assertEqual(other.call("surface.input", chunk), dict(state="stale"))
        self.assertEqual(self.worker.call("jobs.input", chunk), dict(state="stale"))
        data = self.photo.read_bytes()
        self.assertEqual(self.worker.call("surface.input", chunk),
                         dict(state="ok", size=len(data), digest=self.frame.split(".")[-1],
                              extension="jpg", data=base64.b64encode(data).decode()))
        failure = dict(args, reason="unmatched")
        self.assertEqual(self.worker.call("surface.fail", failure), dict(state="failed"))
        self.assertEqual(await (await response).read(), b"")
        self.assertFalse(SOCKET.exists())
        self.assertEqual(self.worker.call("surface.fail", failure), dict(state="stale"))
        self.assertEqual(queue("status", "--module", "pose"), before)

    async def test_only_known_worker_failures_disclose_a_reason_to_the_requesting_browser(self):
        await self.prepare()
        for reason in ("decode", "digest", "size", "encode", "interrupted", "unmatched"):
            pending = await self.pending(422 if reason == "unmatched" else 503)
            job = self.worker.call("surface.claim", CAPS)
            lease = dict(profile=POSE_V4, lease=job["lease"])
            self.assertEqual(self.worker.call("surface.fail", dict(lease, reason="private")), dict(state="invalid"))
            self.assertEqual(self.worker.call("surface.fail", dict(lease, reason=reason)), dict(state="failed"))
            response = await pending
            detail = None if reason in ("interrupted", "unmatched") else reason
            self.assertEqual(response.headers.get("X-Luma-Surface-Error"), detail)
            self.assertEqual(await response.read(), b"")

    async def test_only_a_successful_input_refreshes_the_pose_worker_during_a_slow_transfer(self):
        await self.prepare(padded=True)
        pending = await self.pending(422)
        job = self.worker.call("surface.claim", CAPS)
        lease = dict(profile=POSE_V4, lease=job["lease"])
        device = self.worker.call("status")["id"]
        for offset in (0, 2*1024*1024):
            # The per-photo indicator counts any compatible v4 node. Expire
            # reports from prior cases sharing this disposable DB as well.
            with database() as db:
                db.execute("UPDATE public.devices SET worker_seen=now()-interval '1 hour' WHERE id=%s", (device,))
                db.execute("UPDATE luma_ai.capabilities SET seen=now()-interval '1 hour' WHERE profile=%s OR device=%s",
                           (POSE_V4, device))
            self.assertEqual(self.worker.call("surface.input", dict(lease, offset=-1)), dict(state="stale"))
            scope = dict(module="pose", revisions=[self.revision])
            self.assertFalse((await self.panel(**scope))["pose3d"]["online"])
            self.assertEqual(self.worker.call("surface.input", dict(lease, offset=offset))["state"], "ok")
            report = await self.panel(**scope)
            self.assertTrue(report["pose3d"]["online"])
            self.assertFalse(next(n for n in report["nodes"] if n["id"] == device)["online"])
        self.assertEqual(self.worker.call("surface.fail", dict(lease, reason="unmatched")), dict(state="failed"))
        await pending

    async def test_aborting_the_browser_or_revoking_a_silent_worker_releases_the_slot(self):
        await self.prepare()
        response = await self.pending(422)
        job = self.worker.call("surface.claim", CAPS)
        response.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await response
        async with asyncio.timeout(2):
            while SOCKET.exists():
                await asyncio.sleep(.02)
        chunk = dict(profile=POSE_V4, lease=job["lease"], offset=0)
        self.assertEqual(self.worker.call("surface.input", chunk), dict(state="stale"))

        response = await self.pending(503)
        self.assertEqual(self.worker.call("surface.claim", CAPS)["state"], "job")
        headers = {"Origin": self.origin, "X-Luma-Site": "2"}
        devices = await self.client.post("/api/devices", headers=headers, json=dict(action="list"))
        fields = dict(action="revoke", current="password-for-test", id=self.worker.call("status")["id"],
                      challenge=(await devices.json())["challenge"])
        revoked = await self.client.post("/api/devices", headers=headers, json=fields)
        self.assertEqual(await revoked.json(), dict(revoked=True))
        with self.assertRaisesRegex(DeviceError, "unauthorized"):
            self.worker.call("surface.input", chunk)
        await asyncio.wait_for(response, timeout=3)
        self.assertFalse(SOCKET.exists())

    async def test_selecting_another_person_or_stopping_web_invalidates_the_original_lease(self):
        await self.prepare()
        pending = await self.pending(409)
        job = self.worker.call("surface.claim", CAPS)
        await self.request(dict(revision=self.revision, binding=self.left["binding"]), 204, "/api/pose-comparison")
        switched = await self.request(self.right, 200, "/api/pose-comparison")
        await switched.read()
        await asyncio.wait_for(pending, timeout=2)
        chunk = dict(profile=POSE_V4, lease=job["lease"], offset=0)
        self.assertEqual(self.worker.call("surface.input", chunk), dict(state="stale"))
        pending = await self.pending(503)
        self.assertEqual(self.worker.call("surface.claim", CAPS)["state"], "job")
        await asyncio.wait_for(self.stop_web(), timeout=3)
        await pending
        self.assertFalse(SOCKET.exists())
        self.assertEqual(self.worker.call("jobs.claim", dict(CAPS, surface=True)), dict(state="waiting"))
        await self.start_web()
        self.assertEqual((await self.client.get("/api/session")).status, 200)

    async def test_recheck_node_pressure_and_user_permission_before_each_read(self):
        await self.prepare()

        async def active(status):
            pending = await self.pending(status)
            job = self.worker.call("surface.claim", CAPS)
            return pending, dict(profile=POSE_V4, lease=job["lease"], offset=0)

        pending, chunk = await active(503)
        self.assertEqual(self.worker.call("jobs.claim", dict(CAPS, pressure="game")), dict(state="paused"))
        self.assertEqual(self.worker.call("surface.input", chunk), dict(state="stale"))
        await asyncio.wait_for(pending, timeout=2)
        pending, chunk = await active(401)
        await self.client.post("/logout", headers={"Origin": self.origin, "X-Luma-Logout": "1"})
        self.assertEqual(self.worker.call("surface.input", chunk), dict(state="stale"))
        await asyncio.wait_for(pending, timeout=2)
        await self.login()
        page = await self.client.get("/api/people/"+self.revision+"?pose=1")
        choice = (await page.json())["detected"][0]["choice"]
        selected = dict(revision=self.revision, choice=choice)
        image = await self.request(selected, 200, "/api/pose-comparison")
        await image.read()
        self.left = dict(selected, binding=image.headers["X-Luma-Binding"])
        pending, chunk = await active(409)
        exclude(self.photo.parent.name)
        self.assertEqual(self.worker.call("surface.input", chunk), dict(state="stale"))
        await asyncio.wait_for(pending, timeout=2)
        self.assertFalse(SOCKET.exists())

    async def test_only_one_concurrent_claim_wins_and_replacing_a_multichunk_input_stops_transfer(self):
        await self.prepare(padded=True)
        peer = DeviceClient.pair(self.ip, self.device_port, await self.invite("worker"), "Peer")
        pending = await self.pending(409)
        workers = (self.worker, peer)
        claims = await asyncio.gather(*(asyncio.to_thread(w.call, "surface.claim", CAPS) for w in workers))
        self.assertCountEqual([claim["state"] for claim in claims], ["job", "waiting"])
        (worker, job), = [(w, c) for w, c in zip(workers, claims) if c["state"] == "job"]
        lease = dict(profile=POSE_V4, lease=job["lease"])
        first = worker.call("surface.input", dict(lease, offset=0))
        data = self.photo.read_bytes()
        self.assertEqual(first["size"], len(data))
        self.assertEqual(base64.b64decode(first["data"]), data[:2*1024*1024])
        self.photo.write_bytes(data[::-1])
        next_part = worker.call("surface.input", dict(lease, offset=2*1024*1024))
        self.assertEqual(next_part, dict(state="stale"))
        await asyncio.wait_for(pending, timeout=2)
        self.assertFalse(SOCKET.exists())

    @unittest.skipUnless(os.getenv("LUMA_TEST_SURFACE_TIMERS") == "1", "140-second live timeout test")
    async def test_a_missing_worker_and_an_unresponsive_worker_both_expire_without_renewal(self):
        await self.prepare()
        missing = await self.pending(503)
        await asyncio.wait_for(missing, timeout=25)
        self.assertFalse(SOCKET.exists())
        hung = await self.pending(504)
        job = self.worker.call("surface.claim", CAPS)
        chunk = dict(profile=POSE_V4, lease=job["lease"], offset=0)
        self.assertEqual(self.worker.call("surface.input", chunk)["state"], "ok")
        await asyncio.wait_for(hung, timeout=125)
        self.assertFalse(SOCKET.exists())
        self.assertEqual(self.worker.call("surface.input", chunk), dict(state="stale"))

    async def test_only_a_private_unix_socket_can_be_reused_after_an_abrupt_exit(self):
        await self.prepare()
        SOCKET.write_text("unrelated")
        await self.request(self.left, 503)
        self.assertEqual(SOCKET.read_text(), "unrelated")
        SOCKET.unlink()
        SOCKET.parent.chmod(0o755)
        await self.request(self.left, 503)
        self.assertFalse(SOCKET.exists())
        SOCKET.parent.chmod(0o700)
        with socket.socket(socket.AF_UNIX) as sock:
            sock.bind(str(SOCKET))
            SOCKET.chmod(0o660)
            sock.listen()
            await self.request(self.left, 503)
        offer = self.worker.call("jobs.claim", dict(CAPS, surface=True))
        self.assertEqual(offer, dict(state="waiting"))
        stale = SOCKET.lstat()
        response = asyncio.create_task(self.request(self.left, 422))
        self.addCleanup(response.cancel)
        async with asyncio.timeout(2):
            while not SOCKET.exists() or os.path.samestat(stale, SOCKET.lstat()):
                if response.done():
                    await response
                await asyncio.sleep(.02)
        self.assertEqual(stat.S_IMODE(SOCKET.lstat().st_mode), 0o660)
        claim = self.worker.call("surface.claim", CAPS)
        args = dict(profile=POSE_V4, lease=claim["lease"], reason="unmatched")
        self.assertEqual(self.worker.call("surface.fail", args), dict(state="failed"))
        await response
        self.assertFalse(SOCKET.exists())

    async def test_explicit_request_precedes_backlog_and_spends_one_quota_without_bypassing_disk_pause(self):
        await self.prepare()
        backlog = root / "backlog"
        paired(backlog)
        self.assertTrue(ingest.scan(root) and ingest.scan(root, settle=0))
        photos = (await (await self.client.get("/api/photos")).json())["items"]
        revision = next(item["revision"] for item in photos if item["files"][0]["path"].startswith("backlog/"))
        queue("enqueue", "--experimental", "--module", "pose")
        queue("pose-v4", "--experimental", "--revision", revision)
        policy = dict(module="pose", profile=self.profile, mode="eco", start=0, end=0)
        await self.panel("configure", **policy, sample=1)
        pending = await self.pending(503)
        job = self.worker.call("surface.claim", CAPS)
        self.assertEqual(job["frame"], self.frame)
        self.assertEqual(job["delay"], 2)
        self.assertEqual(self.worker.call("jobs.claim", CAPS), dict(state="paused"))
        chunk = dict(profile=POSE_V4, lease=job["lease"], offset=0)
        self.assertEqual(self.worker.call("surface.input", chunk)["state"], "ok")
        pressure = Path(os.environ["LUMA_IO_PRESSURE"])
        try:
            pressure.write_text("some avg10=25.00 avg60=10.00 avg300=1.00 total=5000\n")
            self.assertEqual(self.worker.call("surface.input", chunk)["state"], "stale")
            await asyncio.wait_for(pending, timeout=2)
        finally:
            pressure.unlink()
        await self.request(self.left, 503)
        await self.panel("configure", **policy)
        queued = self.worker.call("jobs.claim", dict(CAPS, surface=True))
        self.assertEqual(queued["state"], "leased")
        self.assertNotEqual(queued["frame"], self.frame)
        result = self.worker.call("jobs.submit", dict(profile=POSE_V4, lease=queued["lease"], pose=self.pose))
        self.assertEqual(result, dict(state="accepted"))

    @unittest.skipUnless(os.getenv("LUMA_TEST_SURFACE_DIR"), "requires public COCO 785 replay")
    async def test_real_projection_is_checked_and_reused_without_metadata(self):
        public = Path(os.environ["LUMA_TEST_SURFACE_DIR"])
        await self.prepare(public)
        mesh = json.loads((public / "surface.json").read_bytes())
        before = queue("status", "--module", "pose")

        async def submit(surface, status, *, transfer=True):
            pending = await self.pending(status)
            job = self.worker.call("surface.claim", CAPS)
            self.assertEqual(job["guide"], self.pose["bodies"][0]["guide"])
            args = dict(profile=POSE_V4, lease=job["lease"])
            if transfer:
                chunk = self.worker.call("surface.input", dict(args, offset=0))
                self.assertEqual(base64.b64decode(chunk["data"]), self.photo.read_bytes())
            request = dict(args, surface=surface)
            state = "accepted" if status == 200 else "stale"
            self.assertEqual(self.worker.call("surface.submit", request), dict(state=state))
            response = await pending
            self.assertEqual(response.headers["Cache-Control"], "no-store")
            self.assertFalse(SOCKET.exists())
            self.assertEqual(self.worker.call("surface.submit", request), dict(state="stale"))
            if status == 200:
                self.assertEqual(await response.json(), mesh)
            else:
                self.assertEqual(await response.read(), b"")

        await submit(mesh, 422, transfer=False)
        for invalid in [dict(mesh, path="x"), dict(mesh, width=True), dict(mesh, height=426),
                        dict(mesh, format="mhr-lod1"), dict(mesh, vertices=mesh["vertices"][:-4]),
                        dict(mesh, faces="!!!!"+mesh["faces"][4:]), dict(mesh, faces=mesh["faces"][::-1])]:
            await submit(invalid, 422)
        vertices = base64.b64decode(mesh["vertices"])
        for xyz in [(float("nan"), 0, 1), (0, -16.1, 1), (0, 0, 0), (0, 0, 17)]:
            corrupt = struct.pack("<3f", *xyz)+vertices[12:]
            await submit(dict(mesh, vertices=base64.b64encode(corrupt).decode()), 422)
        unscaled = base64.b64encode(struct.pack("<3f", 0, 0, 2)*18439).decode()
        await submit(dict(mesh, vertices=unscaled), 422)
        await submit(mesh, 200)
        for fields in (dict(self.left, cachedOnly=True), self.left):
            cached = await self.request(fields, 200)
            self.assertEqual(await cached.json(), mesh)
            self.assertFalse(SOCKET.exists())
        self.assertEqual(queue("status", "--module", "pose"), before)


if __name__ == "__main__":
    unittest.main(verbosity=2)
