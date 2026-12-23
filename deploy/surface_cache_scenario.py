"""sh deploy/test_pose_pg.sh --surface-cache. Synthetic inputs and Unix PostgreSQL only."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
from unittest.mock import AsyncMock, Mock
from uuid import uuid4

from aiohttp import web
from aiohttp.test_utils import make_mocked_request
from PIL import Image

import analysis_admin
import comparison
import devices
import gallery
import ingest
import jobs
import people
import protection
import ratings
import surface
from server import database
import surface_store
import webapp


def encode(data):
    return base64.b64encode(data).decode()


def person(at):
    guide = {"nose": [at, .1, 1]}
    for side, x in (("left", at+.09), ("right", at-.09)):
        for part, y in zip(("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"), (.2, .35, .55, .5, .7, .9)):
            guide[side + part] = [x, y, 1]
    joints = {k: dict(x=x, y=y, confidence=.9, visibility="visible") for k, (x, y, _) in guide.items()}
    return dict(joints=joints, guide=guide)


def device(role, op, **payload):
    answer = devices.dispatch(dict(token=role, op=op, payload=payload))
    assert "result" in answer, answer.get("error")
    return answer["result"]


def menu(revision):
    request = make_mocked_request("GET", f"/api/people/{revision}?pose=1", match_info={"revision": revision})
    request["session"] = "current"
    return json.loads(asyncio.run(gallery.annotations(request)).body)


def assert_no_menu(revision):
    try:
        menu(revision)
    except web.HTTPNotFound:
        return
    raise AssertionError("An unapproved copy exposed a SAM menu")


def retrieve(data):
    request = make_mocked_request("POST", "/api/pose-surface", headers={"Content-Type":"application/json"})
    request["session"] = "current"
    request.read = AsyncMock(return_value=json.dumps(data).encode())
    response = asyncio.run(webapp.pose_surface(request))
    assert response.status == 200 and response.headers["Cache-Control"] == "no-store"
    return json.loads(response.body)


scratch = Path(sys.argv[1] if len(sys.argv) == 2 else os.environ.get("PGHOST", "")).resolve(strict=True)
if (not os.environ.get("PGHOST", "").startswith("/") or not scratch.is_relative_to(Path("/tmp").resolve())
        or scratch.stat().st_mode & 0o077):
    raise RuntimeError("Use an isolated Unix socket and a private temporary directory")
root = scratch / "originals"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(scratch / "io"))
with database() as db:
    assert db.execute("SELECT inet_server_addr() IS NULL, current_setting('listen_addresses')").fetchone() == (True, "")
    if db.execute("SELECT FROM pg_tables WHERE schemaname IN ('public','luma_ai') LIMIT 1").fetchone():
        raise RuntimeError("The temporary database must be empty")
    ingest.install(db)
    ratings.install(db)
    people.install(db)
    db.execute("""
        CREATE TABLE public.devices(id uuid DEFAULT gen_random_uuid(), name text, role text,
            revoked timestamptz, digest text, last_seen timestamptz, worker_seen timestamptz, joined_epoch bigint DEFAULT 0);
        CREATE TABLE public.web_sessions(digest text, expires timestamptz);
        INSERT INTO public.web_sessions VALUES ('current',now()+interval '1 hour')
    """)
    for role in ("worker", "mac", "apple"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (role, "worker" if role == "apple" else role, devices.digest(role)))
root.mkdir()
image = Image.new("RGB", (64, 96), "navy")
image.save(root / "portrait.png")
assert ingest.scan(root) and ingest.scan(root, settle=0)
policy = device("mac", "protection.sync")
assert device("mac", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
assert device("mac", "protection.check", token=policy["token"]) == dict(current=True)


def check_approvals(pose, gemma):
    permissions = device("mac", "protection.check", token=policy["token"], capabilities=True)
    assert permissions["surfaceApproved"] is pose and permissions["gemmaApproved"] is gemma
    assert (permissions.get("surfacePublish") == 1) is pose
    assert (permissions.get("gemmaPublish") == 1) is gemma


check_approvals(False, False)
with database() as db:
    jobs.install(db, jobs.POSE_PROFILE)
check_approvals(True, False)
print("PASS upload preflight requires separate current approvals even on a capable server")
inventory = device("mac", "library.sync")
assert inventory["complete"]
copy, = inventory["groups"]
revision = str(copy["revision"])
left, right = person(.25), person(.75)
pose = dict(width=64, height=96, digest=encode(hashlib.sha256(image.convert("RGBA").tobytes()).digest()),
            bodies=[right, left])
# Replace only the pinned model topology for this isolated test process.
faces = struct.pack("<HHH", 0, 1, 2)*36874
surface_store.TOPOLOGY = hashlib.sha256(faces).hexdigest()
mesh = dict(format="mhr-lod1-v1", width=64, height=96,
            vertices=encode(struct.pack("<fff", .2, .1, 1)*18439), faces=encode(faces))
payload = dict(token=policy["token"], inventory=inventory["cursor"], profile=jobs.POSE_V4,
               location=copy["location"], frame=copy["files"][0]["sha256"], pose=pose,
               guide=left["guide"], mesh=mesh, focal35=85)
for _ in range(2):
    assert device("mac", "surface.publish", **payload) == dict(state="accepted")
report = analysis_admin.panel(dict(module="pose", action="status", revisions=[revision]))
assert report["pose3d"]["state"] == "completed" and not report["pose3d"]["online"]
page = menu(revision)
assert page["poseProfile"] == jobs.POSE_V4
first, second = page["detected"]
selection = dict(revision=revision, choice=first["choice"])
with database() as db:
    binding, chosen, photo = comparison.read(db, selection, "current")
    assert chosen["surfaceCached"] and chosen["focal35"] == 85 and chosen["guide"] == left["guide"] and photo
assert retrieve(dict(selection, binding=binding, cachedOnly=True)) == mesh
print("PASS local SAM publish and replay, Web reads selected cached mesh with no Windows worker or relay")

other = dict(revision=revision, choice=second["choice"], binding=binding)
with database() as db:
    _, chosen, _ = comparison.read(db, other, "current")
    assert not chosen["surfaceCached"] and chosen["surfaceUnavailable"] == "mac"
try:
    retrieve(dict(other, cachedOnly=True))
except web.HTTPNotFound:
    pass
else:
    raise AssertionError("A different person's mesh must never be returned")
another_mesh = dict(mesh, vertices=encode(struct.pack("<fff", -.2, .1, 1)*18439))
assert device("mac", "surface.publish", **dict(payload, guide=right["guide"], mesh=another_mesh))["state"] == "accepted"
assert retrieve(dict(other, cachedOnly=True)) == another_mesh
assert retrieve(dict(selection, binding=binding, cachedOnly=True)) == mesh
for patch, expected in [
    (dict(token="stale"), "changed"), (dict(inventory="stale"), "inventory"),
    (dict(frame="old"), "stale"), (dict(location="other"), "stale"),
    (dict(mesh=another_mesh), "stale"), (dict(focal35=50), "stale"), (dict(pose=dict(pose, digest=encode(bytes(32)))), "stale"),
    (dict(profile=jobs.POSE_V2), "incompatible"), (dict(photo="forbidden"), "invalid"),
    (dict(guide=dict(left["guide"], nose=right["guide"]["nose"])), "invalid"),
    (dict(pose=dict(pose, bodies=[left, left])), "invalid"),
    (dict(mesh=dict(mesh, faces=encode(bytes(len(faces))))), "invalid"),
]:
    assert device("mac", "surface.publish", **dict(payload, **patch))["state"] == expected, expected
print("PASS selected subjects isolated, stale copy, mismatched guide, topology, visual and lens rejected")

Image.new("RGB", image.size, "red").save(root / "worker.png")
assert ingest.scan(root) and ingest.scan(root, settle=0)
group = next(g for g in device("mac", "library.sync")["groups"] if g["location"] == "worker")
worker_revision = str(group["revision"])
caps = dict(profile=jobs.POSE_V4, extensions=["png"], backend="cuda")
assert device("worker", "jobs.claim", **caps)["state"] == "waiting"
start = dict(action="start3d", module="pose", profile=jobs.POSE_PROFILE,
             policy=report["policy"], revisions=[worker_revision])
assert analysis_admin.panel(start)["queued3d"]
job = device("worker", "jobs.claim", **caps, surface=True)
assert job["state"] == "leased" and job["surfaceSession"]
ticket = dict(profile=jobs.POSE_V4, lease=job["lease"])
with Image.open(root / "worker.png") as stamp:
    worker_pose = dict(pose, digest=encode(hashlib.sha256(stamp.tobytes()).digest()))
entry = dict(ticket, pose=worker_pose, focal35=50, retained=True)
assert device("worker", "jobs.submit", **entry)["state"] == "stale"
assert device("worker", "jobs.input", **ticket, offset=0)["state"] == "ok"
for _ in range(2):
    assert device("worker", "jobs.submit", **entry)["state"] == "accepted"
assert device("worker", "jobs.submit", **dict(entry, focal35=85))["state"] == "stale"
a, b = menu(worker_revision)["detected"]
apple_caps = dict(caps, backend="mac")
assert device("apple", "jobs.demand", capabilities=[dict(apple_caps, surface=True)]) == dict(state="waiting")
apple_id = device("apple", "status")["id"]


async def generate(choice, *, reuse):
    selected = dict(revision=worker_revision, choice=choice["choice"])
    with database() as db:
        signed, projection, _ = comparison.read(db, selected, "current")
        assert not projection["surfaceCached"] and projection["focal35"] == 50
    source = dict(selected, binding=signed)
    path = root.parent / "relay.sock"
    os.environ["LUMA_SURFACE_SOCKET"] = str(path)
    app = web.Application()
    app[comparison.SURFACE] = surface.Relay(path)
    transport = Mock()
    transport.is_closing.return_value = False
    request = make_mocked_request("POST", "/api/pose-surface", app=app, transport=transport,
                                  headers={"Content-Type": "application/json"})
    request["session"] = "current"
    # Automatic first offers go to the previous matching worker. An
    # explicit second selection can request a different compatible node.
    request.read = AsyncMock(return_value=json.dumps(source if reuse else dict(source, target=apple_id)).encode())
    response = asyncio.create_task(webapp.pose_surface(request))
    async with asyncio.timeout(5):
        while not path.is_socket():
            if response.done():
                await response
                raise AssertionError("Expected a new relay request")
            await asyncio.sleep(.01)
        who, requested = ("worker", caps) if reuse else ("apple", apple_caps)
        peer, ignored = ("apple", apple_caps) if reuse else ("worker", caps)
        async def run(op, **fields):
            return await asyncio.to_thread(device, who, op, **fields)
        assert await asyncio.to_thread(device, peer, "jobs.demand",
                                       capabilities=[dict(ignored, surface=True)]) == dict(state="waiting")
        assert await asyncio.to_thread(device, peer, "surface.claim", **ignored) == dict(state="waiting")
        assert await run("jobs.demand", capabilities=[dict(requested, surface=True)]) == dict(
            state="ready", profile=jobs.POSE_V4, surface=True)
        claim = await run("surface.claim", **requested)
        assert claim["guide"] == projection["guide"] and claim["focal35"] == 50
        submit = dict(profile=jobs.POSE_V4, lease=claim["lease"])
        if reuse:
            assert claim["reuse"] == ticket["lease"]
            submit["reuse"] = claim["reuse"]
        else:
            assert "reuse" not in claim
            assert (await run("surface.input", **submit, offset=0))["state"] == "ok"
        expected = mesh if reuse else another_mesh
        assert (await run("surface.submit", **submit, surface=expected))["state"] == "accepted"
        result = await response
        assert result.status == 200 and json.loads(result.body) == expected
    return source


worker_a = asyncio.run(generate(a, reuse=True))
worker_b = asyncio.run(generate(b, reuse=False))
assert retrieve(dict(worker_a, cachedOnly=True)) == mesh
assert retrieve(dict(worker_b, cachedOnly=True)) == another_mesh
print("PASS authenticated Unix relay with retained v4 inference or ordinary download, then no-worker cache reads")


def gone(data):
    try:
        retrieve(dict(data, cachedOnly=True))
    except (web.HTTPConflict, web.HTTPNotFound):
        return
    raise AssertionError("The obsolete mesh was returned")


# A service upgrade with current permissions never re-enrolls copies or erases a live result.
with database() as db:
    surface_store.upgrade(db)
    surface_store.upgrade(db)
assert retrieve(dict(worker_a, cachedOnly=True)) == mesh
assert analysis_admin.panel(dict(start, action="clear"))["held"] == 1
gone(worker_a)
gone(worker_b)
assert device("mac", "surface.publish", **payload)["state"] == "changed"
gone(dict(selection, binding=binding))
fresh = menu(revision)["detected"][0]
with database() as db:
    fresh_binding, chosen, _ = comparison.read(db, dict(revision=revision, choice=fresh["choice"]), "current")
    assert chosen["surfaceCached"] and chosen["focal35"] == 85
saved = dict(revision=revision, choice=fresh["choice"], binding=fresh_binding)
assert retrieve(dict(saved, cachedOnly=True)) == mesh
print("PASS service restart and scoped clear invalidate old handles, other permitted bodies still reopen")

# A Mac result for one copy must neither enroll another copy nor prevent an
# explicit Windows request there. The retained lease proves which copy was read.
for folder in ("approved", "unreviewed"):
    (root / folder).mkdir()
    (root / folder / "same.png").write_bytes((root / "portrait.png").read_bytes())
assert ingest.scan(root) and ingest.scan(root, settle=0)
duplicates = {g["location"]: str(g["revision"]) for g in device("mac", "library.sync")["groups"]}
worker_revision = duplicates["approved/same"]
untouched = duplicates["unreviewed/same"]
assert device("worker", "jobs.claim", **caps)["state"] == "waiting"
other_status = dict(action="status", module="pose", revisions=[worker_revision])
offer = analysis_admin.panel(other_status)
assert offer["canStart3d"] and "pose3d" not in offer
assert_no_menu(worker_revision)
confirmed = dict(start, policy=offer["policy"], revisions=[worker_revision])
begun = analysis_admin.panel(confirmed)
assert begun.get("queued3d") and begun["pose3d"]["state"] == "waiting", begun
assert "queued3d" not in analysis_admin.panel(confirmed)
assert analysis_admin.panel(dict(other_status, revisions=[revision]))["pose3d"]["state"] == "completed"
assert retrieve(dict(saved, cachedOnly=True)) == mesh
lease = device("worker", "jobs.claim", **caps, surface=True)
ticket = dict(profile=jobs.POSE_V4, lease=lease["lease"])
assert device("worker", "jobs.input", **ticket, offset=0)["state"] == "ok"
duplicate_pose = dict(pose, bodies=[person(.5)], digest=encode(hashlib.sha256(image.tobytes()).digest()))
assert device("worker", "jobs.submit", **ticket, pose=duplicate_pose, focal35=50, retained=True)["state"] == "accepted"
only, = menu(worker_revision)["detected"]
duplicate_mesh = asyncio.run(generate(only, reuse=True))
assert retrieve(dict(duplicate_mesh, cachedOnly=True)) == mesh
assert retrieve(dict(saved, cachedOnly=True)) == mesh
assert_no_menu(untouched)
assert "pose3d" not in analysis_admin.panel(dict(other_status, revisions=[untouched]))
with database() as db:
    protection.exclude(db, "approved", False)
gone(duplicate_mesh)
fresh = menu(revision)["detected"][0]
with database() as db:
    fresh_binding, chosen, _ = comparison.read(db, dict(revision=revision, choice=fresh["choice"]), "current")
    assert chosen["surfaceCached"] and chosen["focal35"] == 85
saved = dict(revision=revision, choice=fresh["choice"], binding=fresh_binding)
assert retrieve(dict(saved, cachedOnly=True)) == mesh
print("PASS Mac and Windows copies coexist, unreviewed copies stay hidden, excluding one retains the other")

# A Mac-only RAW without a matching JPEG has a mesh but no browser-decodable frame.
(root / "scene.nef").write_bytes(b"synthetic RAW")
assert ingest.scan(root) and ingest.scan(root, settle=0)
policy = device("mac", "protection.sync")
assert device("mac", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
latest = device("mac", "library.sync")
raw = next(r for r in latest["groups"] if r["location"] == "scene")
new = dict(payload, token=policy["token"], inventory=latest["cursor"])
assert device("mac", "surface.publish", **dict(new, location="worker", frame=job["frame"]))["state"] == "stale"
raw_payload = dict(new, location="scene", frame=raw["files"][0]["sha256"])
assert device("mac", "surface.publish", **raw_payload)["state"] == "accepted"
raw_revision = str(raw["revision"])
assert analysis_admin.panel(dict(action="status", module="pose", revisions=[raw_revision]))["pose3d"]["state"] == "completed"
raw_selection = dict(revision=raw_revision, choice=menu(raw_revision)["detected"][0]["choice"])
with database() as db:
    token, projection, photo = comparison.read(db, raw_selection, "current")
    assert projection["photoUnavailable"] and projection["surfaceCached"] and photo is None
raw_selection["binding"] = token
assert retrieve(dict(raw_selection, cachedOnly=True)) == mesh
print("PASS no RAW or substitute image bytes for a mesh-only comparison")

# Verify the file copy on read as well as after a scan updates the inventory.
Image.new("RGB", image.size, "green").save(root / "portrait.png")
gone(saved)
assert device("mac", "surface.publish", **new)["state"] == "stale"
assert ingest.scan(root) and ingest.scan(root, settle=0)
gone(saved)
assert device("mac", "surface.publish", **new)["state"] == "inventory"
assert retrieve(dict(raw_selection, cachedOnly=True)) == mesh
recycle = dict(id=str(uuid4()), location="scene", revision=raw["revision"], files=["scene.nef"],
               frame=raw_payload["frame"], action="soft")
device("mac", "protection.sync", records=[recycle])
gone(raw_selection)
with database() as db:
    protection.exclude(db, ".", False)
assert device("mac", "surface.publish", **raw_payload)["state"] == "changed"
device("mac", "protection.clear", id=str(uuid4()))
assert analysis_admin.panel(dict(action="status", module="pose", revisions=[revision]))["state"] == "disabled"
policy = device("mac", "protection.sync")
assert device("mac", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
check_approvals(False, False)
with database() as db:
    jobs.install(db, jobs.GEMMA_PROFILE)
check_approvals(False, True)
latest = device("mac", "library.sync")
assert device("mac", "surface.publish", **dict(payload, token=policy["token"], inventory=latest["cursor"]))["state"] == "disabled"
print("PASS original replaced, stale cursor, recycle, exclusion and full clear block reuse")
