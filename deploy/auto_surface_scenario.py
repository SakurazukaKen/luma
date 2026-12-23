"""Run with a fresh, isolated Unix-socket Luma PostgreSQL and a scratch directory."""
import base64
import hashlib
import os
from pathlib import Path
import struct
import sys
from uuid import uuid4

from PIL import Image

import analysis_admin
import devices
import ingest
import jobs
import people
import protection
import rated_jobs
import ratings
from server import database
import surface_store


if len(sys.argv) != 2:
    raise SystemExit("Usage: auto_surface_scenario.py /tmp/test")
tmp = Path(sys.argv[1]).resolve(strict=True)
host = os.getenv("PGHOST", "")
if (not host.startswith("/") or "," in host or os.getenv("PGHOSTADDR") or os.getenv("PGSERVICE")
        or not tmp.is_relative_to(Path("/tmp").resolve()) or tmp == Path("/tmp").resolve()):
    raise RuntimeError("Use a private Unix socket and fresh scratch directory")
root = tmp / "originals"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(tmp / "io"))
os.environ.pop("LUMA_SURFACE_SOCKET", None)


def call(who, op, **payload):
    reply = devices.dispatch(dict(token=who, op=op, payload=payload))
    assert "result" in reply, reply.get("error")
    return reply["result"]


def panel(action="status", **values):
    return analysis_admin.panel(dict(action=action, module="pose", profile=jobs.POSE_PROFILE, **values))


def rated():
    return call("owner", "jobs.rated")


def totals():
    return next(m for m in rated()["modules"] if m["module"] == "pose")


def settle():
    for _ in range(10):
        if not rated_jobs.advance():
            return
    raise AssertionError("unbounded background work")


def rate(key, stars, *base):
    identifier = str(uuid4()).upper()
    data = dict(id=identifier, field="rating", photo=ratings.identity(groups[key]["files"]),
                base=list(base), source="Mac", initial=False, before=dict(choices={}),
                after=dict(choices={"Mac": stars}))
    receipt, = call("owner", "ratings.sync", edits=[data])["receipts"]
    assert receipt["status"] == "accepted"
    return identifier


def person(at):
    guide = {"nose": [at, .1, 1]}
    for side, x in (("left", at+.09), ("right", at-.09)):
        for part, y in zip(("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"), (.2, .35, .55, .5, .7, .9)):
            guide[side + part] = [x, y, 1]
    joints = {k: dict(x=x, y=y, confidence=.9, visibility="visible") for k, (x, y, _) in guide.items()}
    return dict(joints=joints, guide=guide)


def encode(data):
    return base64.b64encode(data).decode()


def pose(key, *bodies):
    with Image.open(root / (key + ".png")) as image:
        return dict(width=image.width, height=image.height, digest=encode(hashlib.sha256(image.tobytes()).digest()),
                    bodies=list(bodies))


def submit_job(key, *bodies, capture=True):
    job = call("win", "jobs.claim", **dict(caps, surface=capture))
    assert job["state"] == "leased" and job["frame"] == ratings.identity(groups[key]["files"]), job
    assert bool(job.get("surfaceSession")) == capture
    ticket = dict(profile=jobs.POSE_V4, lease=job["lease"])
    submission = dict(ticket, pose=pose(key, *bodies))
    if capture:
        submission.update(retained=True, focal35=50)
        assert call("win", "jobs.submit", **submission)["state"] == "stale"
    block = call("win", "jobs.input", offset=0, **ticket)
    assert block["state"] == "ok" and base64.b64decode(block["data"]) == (root / (key + ".png")).read_bytes()
    return ticket, submission


def cached(key, guide):
    revision = int(groups[key]["revision"])
    with database() as db:
        result = jobs.pose_for_revision(db, revision, sam_only=True)
        return result and surface_store.load(db, revision, result, guide)


with database() as db:
    if (db.execute("SELECT inet_server_addr() IS NULL, current_setting('listen_addresses')").fetchone() != (True, "")
            or db.execute("SELECT FROM pg_tables WHERE schemaname IN ('public','luma_ai') LIMIT 1").fetchone()):
        raise RuntimeError("Expected an empty, private test database")
    ingest.install(db)
    ratings.install(db)
    people.install(db)
    db.execute("""
        CREATE TABLE public.devices(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, role text,
            revoked timestamptz, digest text, last_seen timestamptz, worker_seen timestamptz, joined_epoch bigint DEFAULT 0)
    """)
    for who in ("owner", "apple", "win"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (who, "mac" if who == "owner" else "worker", devices.digest(who)))
    jobs.install(db, jobs.POSE_PROFILE)
    surface_store.upgrade(db)
    surface_store.upgrade(db)

root.mkdir()
for index, key in enumerate(("pair", "clear", "changed", "expiry", "manual", "legacy", "empty", "failure", "held", "ignored", "conflict", "excluded", "pressure", "revoked")):
    Image.new("RGB", (64, 96), (index, 32, 54)).save(root / (key + ".png"))
(root / "copy.png").write_bytes((root / "pair.png").read_bytes())
assert ingest.scan(root) and ingest.scan(root, settle=0)
policy = call("owner", "protection.sync")
assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
groups = {g["location"]: g for g in call("owner", "library.sync")["groups"]}
caps = dict(profile=jobs.POSE_V4, extensions=["png"], backend="cuda", surface=True)
assert call("win", "jobs.demand", capabilities=[caps])["state"] == "waiting"
win = call("win", "status")["id"]
worker, = [n for n in panel()["nodes"] if n["id"] == win]
assert worker["compatible"] and worker["online"] and worker["surface"]
assert panel("configure", mode="balanced", start=0, end=0, node=win)["schedule"]["node"] == win
assert panel("configure", mode="balanced", start=0, end=0, node=None)["schedule"]["node"] is None
assert devices.dispatch(dict(token="owner", op="jobs.mesh", payload={})) == {"error": "forbidden"}
print("PASS worker-only uploads and v4-only pose node display and preference")

# Override only the pinned topology in this isolated process. No model or external inputs.
triangles = struct.pack("<HHH", 0, 1, 2) * 36874
surface_store.TOPOLOGY = hashlib.sha256(triangles).hexdigest()
mesh = dict(format="mhr-lod1-v1", width=64, height=96, faces=encode(triangles),
            vertices=encode(struct.pack("<fff", .2, .1, 1.) * 18439))
other_mesh = dict(mesh, vertices=encode(struct.pack("<fff", -.2, .1, 1.) * 18439))
left, right, near, twin = person(.25), person(.75), person(.5), person(.500001)
a, b = left["guide"], right["guide"]
first = rate("pair", 1)
settle()
ticket, submission = submit_job("pair", right, near, left, twin, dict(joints=near["joints"]))
pause = call("owner", "jobs.rated", paused=True, policy=rated()["policy"])
assert call("win", "jobs.claim", **caps)["state"] == "paused"
assert call("win", "jobs.submit", **dict(submission, pose=pose("pair", *([left]*65))))["state"] == "invalid"
for _ in range(2):
    reply = call("win", "jobs.submit", **submission)
    assert reply["state"] == "accepted" and reply.get("cache") == [b, a], reply.keys()
assert totals()["active"] == 1
assert call("win", "jobs.input", offset=0, **ticket)["state"] == "stale"
assert call("win", "jobs.fail", reason="interrupted", **ticket)["state"] == "stale"
payload = dict(ticket, guide=a, mesh=mesh)
assert call("apple", "jobs.mesh", **payload)["state"] == "stale"
for patch in (dict(lease=str(uuid4())), dict(guide=near["guide"]), dict(guide=dict(a, nose=b["nose"])),
              dict(guide=dict(a, nose=[.250001, .1, 1])), dict(guide=True), dict(index=2),
              dict(mesh=dict(mesh, width=65)), dict(mesh=dict(mesh, vertices=mesh["vertices"] + "AAAA")),
              dict(mesh=dict(mesh, vertices=encode(struct.pack("<fff", float("nan"), 0, 1) * 18439))),
              dict(mesh=dict(mesh, faces=encode(bytes(len(triangles)))))):
    assert call("win", "jobs.mesh", **dict(payload, **patch))["state"] in ("stale", "invalid")
assert cached("pair", a) is None and cached("copy", b) is None
for _ in range(2):
    assert call("win", "jobs.mesh", **payload) == dict(state="accepted")
assert call("win", "jobs.mesh", **dict(payload, mesh=other_mesh))["state"] == "stale"
assert call("win", "jobs.submit", **submission) == dict(state="accepted", cache=[b])
assert totals()["active"] == 1 and cached("pair", b) is None
assert call("win", "jobs.mesh", **ticket, guide=b, mesh=other_mesh)["state"] == "accepted"
assert not call("win", "jobs.submit", **submission).get("cache")
for key in ("pair", "copy"):
    assert cached(key, a) == mesh and cached(key, b) == other_mesh
assert totals()["completed"] == 1
assert not call("owner", "jobs.rated", paused=False, policy=pause["policy"])["paused"]
rate("pair", 5, first)
settle()
assert call("win", "jobs.claim", **caps)["state"] == "waiting"
print("PASS unique subjects, no second input, fixed leases, idempotency, integrity, authorized duplicates, paused finish")


def manual(key, *bodies, capture=True):
    review = panel("status", revisions=[str(groups[key]["revision"])])
    assert panel("start3d", policy=review["policy"], revisions=[str(groups[key]["revision"])])["queued3d"]
    ticket, submission = submit_job(key, *bodies, capture=capture)
    assert call("win", "jobs.submit", **submission) == dict(state="accepted")
    return ticket, submission


ticket, submission = manual("manual", left)
assert call("win", "jobs.mesh", **ticket, guide=a, mesh=mesh)["state"] == "stale"
event = rate("manual", 3)
# A rating arriving later must not retroactively authorize a blind push.
assert not call("win", "jobs.submit", **submission).get("cache")
assert call("win", "jobs.mesh", **ticket, guide=a, mesh=mesh)["state"] == "stale"
settle()
assert call("win", "jobs.claim", **dict(caps, surface=False))["state"] == "waiting"
assert call("win", "jobs.demand", capabilities=[caps])["state"] == "ready"
repair, repeat = submit_job("manual", left)
assert repair != ticket
assert call("win", "jobs.submit", **repeat) == dict(state="accepted", cache=[a])
assert call("win", "jobs.mesh", **repair, guide=a, mesh=mesh)["state"] == "accepted"
rate("manual", 5, event)
settle()
assert cached("manual", a) == mesh and call("win", "jobs.claim", **caps)["state"] == "waiting"
print("PASS unrated manual job cannot push, rating later authorizes one separate repair")

# An older worker can return a projection without a detached session.
manual("legacy", left, capture=False)
manual("empty", capture=False)
rate("legacy", 4)
rate("empty", 3)
settle()
assert call("win", "jobs.claim", **dict(caps, surface=False))["state"] == "waiting"
repair, repeat = submit_job("legacy", left)
assert call("win", "jobs.submit", **repeat) == dict(state="accepted", cache=[a])
assert call("win", "jobs.mesh", **repair, guide=a, mesh=mesh)["state"] == "accepted"
assert cached("legacy", a) == mesh and call("win", "jobs.claim", **caps)["state"] == "waiting"
manual("failure", left, right, capture=False)
change = rate("failure", 5)
settle()
repair, repeat = submit_job("failure", left, right)
assert call("win", "jobs.fail", **repair, reason="encode")["state"] == "failed"
rate("failure", 1, change)
settle()
with database() as db:
    original = jobs.pose_for_revision(db, int(groups["failure"]["revision"]), sam_only=True)
    assert original["pose"] == pose("failure", left, right)
assert call("win", "jobs.claim", **caps)["state"] == "waiting" and totals()["failed"] == 1
scope = dict(revisions=[str(groups["failure"]["revision"])])
failed = panel(**scope)
assert failed["failures"] == {"mesh": 1} and failed["failed"][0]["reason"] == "mesh"
assert failed["tasks"][0]["state"] == "failed" and failed["pose3d"]["state"] == "completed"
assert panel("retry", **scope)["waiting"] == 1
repair, repeat = submit_job("failure", left, right)
assert panel("retry", **scope)["active"] == 1
assert call("win", "jobs.submit", **repeat) == dict(state="accepted", cache=[a, b])
assert call("win", "jobs.mesh", **repair, guide=a, mesh=mesh)["state"] == "accepted"
with database() as db:
    db.execute("UPDATE luma_ai.surface_cameras SET retained_until=now() WHERE lease=%s", (repair["lease"],))
assert panel(**scope)["tasks"][0]["state"] == "failed"
assert panel("retry", **scope)["waiting"] == 1
repair, repeat = submit_job("failure", left, right)
assert call("win", "jobs.submit", **repeat) == dict(state="accepted", cache=[b])
assert call("win", "jobs.mesh", **repair, guide=b, mesh=other_mesh)["state"] == "accepted"
assert cached("failure", a) == mesh and cached("failure", b) == other_mesh
assert panel(**scope)["completed"] == 1 and totals()["failed"] == 0
assert call("win", "jobs.claim", **caps)["state"] == "waiting"
print("PASS old skeleton repair, empty detection skipped, failed repair needs explicit retry and keeps original")


def offered(key):
    edit = rate(key, 3)
    settle()
    ticket, submission = submit_job(key, left)
    reply = call("win", "jobs.submit", **submission)
    assert reply == dict(state="accepted", cache=[a]), (key, reply.keys())
    return edit, submission, dict(ticket, guide=a, mesh=mesh)


edit, submission, payload = offered("clear")
rate("clear", 0, edit)
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
assert call("win", "jobs.submit", **submission) == dict(state="accepted")
assert cached("clear", a) is None
edit, submission, payload = offered("conflict")
rate("conflict", 4)
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
assert cached("conflict", a) is None
print("PASS immediate clear and active rating conflict block a retained upload before enrollment advances")

edit, submission, payload = offered("held")
panel("hold", revisions=[str(groups["held"]["revision"])])
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
assert cached("held", a) is None
edit, submission, payload = offered("ignored")
edit = dict(id=str(uuid4()).upper(), version=str(uuid4()).upper(),
            person=dict(frame=ratings.identity(groups["ignored"]["files"]),
                        box=[.05, .02, .45, .98], role="ignored", model="", look="", session="", representative=False))
assert call("owner", "people.sync", edits=[edit])["receipts"] == ["accepted"]
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
assert not call("win", "jobs.submit", **submission).get("cache")
assert cached("ignored", a) is None
edit, submission, payload = offered("pressure")
assert call("win", "jobs.demand", capabilities=[caps], pressure="manual")["state"] == "paused"
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
assert cached("pressure", a) is None
print("PASS live scope hold, worker withdrawal and new ignored-person annotation respected")

edit, submission, payload = offered("expiry")
# Move the database clock boundary for just this test lease rather than sleep.
with database() as db:
    db.execute("""
        UPDATE luma_ai.surface_cameras SET retained_until=clock_timestamp()-interval '1 second' WHERE lease=%s
    """, (payload["lease"],))
assert call("win", "jobs.submit", **submission) == dict(state="accepted")
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
rate("expiry", 4, edit)
settle()
assert call("win", "jobs.claim", **caps)["state"] == "waiting"
assert cached("expiry", a) is None
revision = int(groups["expiry"]["revision"])
with database() as db:
    result = jobs.pose_for_revision(db, revision, sam_only=True)
    assert surface_store.save(db, revision, result, a, mesh)
assert panel(revisions=[str(revision)])["tasks"][0]["state"] == "completed"
assert cached("expiry", a) == mesh
edit, submission, payload = offered("changed")
Image.new("RGB", (64, 96), "green").save(root / "changed.png")
assert call("win", "jobs.mesh", **payload)["state"] == "stale"
assert cached("changed", a) is None
print("PASS retention deadline not renewed on replay, replacement blocked before inventory scan")

edit, submission, payload = offered("revoked")
with database() as db:
    db.execute("UPDATE public.devices SET revoked=now() WHERE name='win'")
assert devices.dispatch(dict(token="win", op="jobs.mesh", payload=payload)) == {"error": "unauthorized"}
assert cached("revoked", a) is None
rate("excluded", 4)
settle()
job = call("apple", "jobs.claim", **dict(caps, backend="mac"))
ticket = dict(profile=jobs.POSE_V4, lease=job["lease"])
assert call("apple", "jobs.input", offset=0, **ticket)["state"] == "ok"
assert call("apple", "jobs.submit", **ticket, pose=pose("excluded", left), retained=True)["cache"] == [a]
with database() as db:
    protection.exclude(db, ".", False)
assert call("apple", "jobs.mesh", **ticket, guide=a, mesh=mesh)["state"] == "stale"
assert cached("pair", a) is None and cached("copy", b) is None
print("PASS device revocation and full exclusion refuse uploads and invalidate cached views")
