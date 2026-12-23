"""Run only with a new, empty Luma PG cluster on a private Unix socket."""
import base64
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
import time
import uuid
from unittest.mock import patch
import zlib

from PIL import Image

import analysis_admin
import devices
import ingest
import jobs
import protection
import rated_jobs
import ratings
from server import database

if len(sys.argv) != 2:
    raise SystemExit("Usage: rated_scenario.py /tmp/test")
tmp = Path(sys.argv[1]).resolve(strict=True)
host = os.getenv("PGHOST", "")
if (not host.startswith("/") or "," in host or os.getenv("PGHOSTADDR") or os.getenv("PGSERVICE") or
        not tmp.is_relative_to(Path("/tmp").resolve()) or tmp == Path("/tmp").resolve()):
    raise RuntimeError("Use a private Unix socket and fresh scratch directory")
root = tmp / "originals"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(tmp / "io"))
os.environ.pop("LUMA_SURFACE_SOCKET", None)


def call(who, op, **payload):
    reply = devices.dispatch(dict(token=who, op=op, payload=payload))
    assert "result" in reply, reply
    return reply["result"]


def panel(**payload):
    return analysis_admin.panel(dict(action="rated", **payload))


def module(name, status=None):
    return next(row for row in (status or panel())["modules"] if row["module"] == name)


def pixel(n):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes((0, n, 42, 255)))) + chunk(b"IEND", b""))


def inventory():
    policy = call("owner", "protection.sync")
    assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
    page = call("owner", "library.sync", policy=policy["epoch"])
    assert page["complete"]
    return {item["location"]: item for item in page["groups"]}


def rate(key, stars, *base):
    identifier = str(uuid.uuid4()).upper()
    data = dict(id=identifier, field="rating", photo=ratings.identity(groups[key]["files"]),
                base=list(base), source="Mac", initial=False, before=dict(choices={}),
                after=dict(choices={"Mac": stars}))
    receipt, = call("owner", "ratings.sync", edits=[data])["receipts"]
    assert receipt["status"] == "accepted"
    return identifier


with database() as db:
    if (db.execute("SELECT inet_server_addr() IS NULL, current_setting('listen_addresses')").fetchone() != (True, "")
            or db.execute("SELECT FROM pg_tables WHERE schemaname IN ('public','luma_ai') LIMIT 1").fetchone()):
        raise RuntimeError("Expected an empty, private test database")
    ingest.install(db)
    ratings.install(db)
    db.execute("""
        CREATE TABLE public.devices(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, role text,
            revoked timestamptz, digest text, last_seen timestamptz, worker_seen timestamptz, joined_epoch bigint DEFAULT 0)
    """)
    for who in ("owner", "second", "apple", "win"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (who, "mac" if who in ("owner", "second") else "worker", devices.digest(who)))

assert panel() == dict(state="disabled")
assert devices.dispatch(dict(token="win", op="jobs.rated", payload={})) == {"error": "forbidden"}
root.mkdir()
(root / "blocked").mkdir()
for n, key in enumerate(("a", "b", "c", "blocked/other", "unrated", "conflict", "late", "retry", "historical", "fresh", "overlap")):
    (root / (key + ".png")).write_bytes(pixel(n))
(root / "copy.png").write_bytes(pixel(0))
(root / "duplicate.png").write_bytes(pixel(2))
(root / "blocked" / "a.png").write_bytes(pixel(0))
for n, ext in enumerate(("tif", "tiff")):
    Image.new("RGB", (1, 1), (n, 120, 220)).save(root / f"image{n}.{ext.upper()}")
assert ingest.scan(root) and ingest.scan(root, settle=0)
groups = inventory()
a = rate("a", 1)
b = rate("b", 5)
c = rate("c", 0)
rate("blocked/other", 3)
first = rate("conflict", 3)
second = rate("conflict", 2)
with database() as db:
    protection.exclude(db, "blocked", False)
    for name, profile in jobs.PROFILES.items():
        if name != "face":
            jobs.install(db, profile)

start = call("owner", "jobs.rated")
assert start == panel() and start["state"] == "ok" and not start["paused"]
assert set(start) == {"state", "paused", "policy", "rated", "modules"}
assert [m["module"] for m in start["modules"]] == ["pose", "gemma", "face"]
for row in start["modules"]:
    assert set(row) == {"module", "enabled", "total", "waiting", "active", "completed", "held", "failed", "workers"}
    assert row["enabled"] == (row["module"] != "face")
    assert all(set(n) == {"id", "name", "online", "pressure", "active", "compatible"} for n in row["workers"])
pause = panel(paused=True, policy=start["policy"])
assert pause["paused"] and pause == call("owner", "jobs.rated")
assert call("owner", "jobs.rated", paused=False, policy=start["policy"]) == dict(state="stale")
assert not call("owner", "jobs.rated", paused=False, policy=pause["policy"])["paused"]
print("PASS shared owner-only queue, stale pause rejected, no paths or model data")


def settle():
    for _ in range(10):
        if not rated_jobs.advance():
            return
    raise AssertionError("A settled inventory must not keep the background task busy")


settle()
assert panel()["rated"] == 2
for row in panel()["modules"]:
    assert row["total"] == row["waiting"] == (2 if row["enabled"] else 0)
assert not module("face")["enabled"]
with database() as db:
    jobs.install(db, jobs.FACE_PROFILE)
settle()
assert module("face")["waiting"] == 2
assert inventory() == groups
overview = call("owner", "jobs.overview")
assert overview["state"] == "ok"
assert devices.dispatch(dict(token="win", op="jobs.overview", payload={})) == {"error": "forbidden"}
assert len(overview["tasks"]) == 6
for key in ("a", "b"):
    identity = ratings.identity(groups[key]["files"])
    rows = [task for task in overview["tasks"] if task["frame"].split(".")[0] == identity]
    assert sorted(task["queue"] for task in rows) == ["face", "gemma", "pose"]
assert analysis_admin.panel(dict(action="status", module="gemma"))["total"] == 2
assert call("apple", "jobs.claim", profile=jobs.POSE_PROFILE, backend="mac", extensions=["png"])["state"] == "waiting"
print("PASS initial backlog by photo and frame, duplicate and exclusion, no Large or Vision")


def capability(profile):
    return dict(profile=profile, backend="cuda", extensions=["jpg", "png"])


def claim(profile, worker="win"):
    return call(worker, "jobs.claim", **capability(profile))


def demand(*profiles):
    return call("win", "jobs.demand", capabilities=[capability(p) for p in profiles])


gemma, sam, face = jobs.GEMMA_PROFILE, jobs.POSE_V4, jobs.FACE_PROFILE
unit = struct.pack("<f", 1.) + bytes(jobs.VECTORS[gemma].size - 4)

# Time is controlled at the NAS. Clients send neither timestamps nor a
# library selector. Reading either panel and syncing data must not extend it.
with patch("time.time", return_value=time.time() - 300) as clock:
    assert demand(face)["state"] == "ready"
    scope = call("owner", "ratings.sync")["library"]
    assert call("owner", "jobs.selection", active=True, library=str(uuid.uuid4()))["state"] == "wrong-library"
    assert call("owner", "jobs.selection")["remaining"] == 0
    assert call("owner", "jobs.selection", active=True, library=scope)["remaining"] == 120
    assert claim(face)["state"] == demand(face)["state"] == "waiting"
    clock.return_value += 95
    assert analysis_admin.selection_activity({})["remaining"] == 25
    assert analysis_admin.selection_activity(dict(active=True))["remaining"] == 120
    clock.return_value += 119.99
    assert call("owner", "jobs.selection")["remaining"] == 1
    assert inventory() == groups
    assert panel()["rated"] == 2 and panel()["selectionWait"] == 1
    assert claim(gemma, "apple")["state"] == claim(sam)["state"] == "waiting"
    clock.return_value += 0.01
    assert call("owner", "jobs.selection")["remaining"] == 0
    assert demand(face)["state"] == "ready"
print("PASS alternating Mac and Web activity holds all automatic models for exactly 120 seconds")

with patch("time.time", return_value=time.time() - 165):
    analysis_admin.selection_activity(dict(active=True))
    token = call("owner", "protection.sync")["token"]
    frames = [ratings.identity(groups[k]["files"]) for k in ("a", "b")]
    expedite = dict(module="face", frames=frames, token=token)
    blocked = ratings.identity(groups["blocked/other"]["files"])
    assert call("owner", "jobs.early", **dict(expedite, frames=[blocked]))["state"] == "unavailable"
    assert call("owner", "protection.check", token=token, early=True)["early"] == []
    assert call("owner", "jobs.early", **expedite)["state"] == "ok"
    assert demand(face)["state"] == "ready" and demand(gemma, sam)["state"] == "waiting"
    assert call("owner", "jobs.early", **expedite, cancel=True)["state"] == "ok"
    assert demand(face)["state"] == "waiting" and module("face")["waiting"] == 2
    def hold(action):
        result = call("owner", "jobs.control", action=action, queue="gemma", frames=frames,
                      policy=call("owner", "jobs.overview")["policy"])
        assert result["state"] == "ok", result
    hold("pause")
    assert analysis_admin.panel(dict(action="early", module="gemma"))["state"] == "ok"
    hold("resume")
    assert demand(gemma)["state"] == "waiting", "a held frame must not inherit an earlier module promotion"
    assert analysis_admin.panel(dict(action="early", module="gemma"))["state"] == "ok"
    assert demand(gemma)["state"] == "ready" and demand(face, sam)["state"] == "waiting"
    assert analysis_admin.panel(dict(action="early", module="all"))["state"] == "ok"
    assert all(demand(m)["state"] == "ready" for m in (sam, face, gemma))
    for name in ("pose", "gemma", "face"):
        assert call("owner", "jobs.early", module=name, frames=frames, token=token, cancel=True)["state"] == "ok"
    assert all(demand(m)["state"] == "ready" for m in (sam, face, gemma)), "Mac cannot withdraw Web requests"
    assert analysis_admin.panel(dict(action="early", module="all", cancel=True))["state"] == "ok"
    assert demand(face, sam)["state"] == "waiting" and demand(gemma)["state"] == "ready"
    assert analysis_admin.panel(dict(action="early", module="gemma", cancel=True))["state"] == "ok"
    assert demand(gemma, face, sam)["state"] == "waiting"
print("PASS multiple frames, one Web module, all waiting, withdrawal keeps the rating")

# One Mac may decline each copy independently. The duplicate of a is still
# eligible after its sibling is returned, and another worker never inherits it.
mac = dict(capability(face), backend="mac")
skipped = []
for _ in range(3):
    lease = call("apple", "jobs.claim", **mac, direct="smb-v1", skip=skipped)
    key = lease["direct"]["path"].removesuffix(".png")
    reply = call("apple", "jobs.fail", profile=face, lease=lease["lease"],
                 reason="interrupted", pressure="manual", restricted=True)
    assert reply == dict(state="retry", revision=groups[key]["revision"])
    assert reply["revision"] not in skipped
    skipped.append(reply["revision"])
    assert next(n for n in module("face")["workers"] if n["name"] == "apple")["pressure"] == ""
assert set(skipped) == {groups[k]["revision"] for k in ("a", "copy", "b")}
assert call("apple", "jobs.demand", capabilities=[mac], skip=skipped)["state"] == "waiting"
assert call("apple", "jobs.claim", **mac, direct="smb-v1", skip=skipped)["state"] == "waiting"
assert demand(face)["state"] == "ready" and module("face")["waiting"] == 2
assert call("apple", "jobs.demand", capabilities=[mac])["state"] == "ready"
print("PASS Mac copy restrictions do not pause the module or suppress other copies or nodes")

a0 = rate("a", 0, a)
other = rate("b", 2)
assert claim(sam)["state"] == claim(gemma)["state"] == "waiting"
assert demand(sam, gemma)["state"] == "waiting"
settle()
assert panel()["rated"] == 0

# One protected Mac can rate an identified local group before NAS readback.
# Ordinary edits still need a verified primary in the NAS inventory.
policy = call("owner", "protection.sync")
assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
stamp = dict(epoch=policy["epoch"], token=policy["token"])
local = base64.b64encode(hashlib.sha256(pixel(90)).digest()).decode()
one = dict(id=str(uuid.uuid4()).upper(), field="rating", photo=local, base=[], initial=False,
           source="Mac", before=dict(choices={}), after=dict(choices={"Mac": 1}))
four = dict(one, id=str(uuid.uuid4()).upper(), base=[one["id"]], before=one["after"], after=dict(choices={"Mac": 4}))
assert call("owner", "ratings.sync", edits=[one])["receipts"][0]["status"] == "unavailable"
request = dict(protection=stamp, library=scope, localOriginals=[local], edits=[one, four])
for _ in range(2):
    assert [r["status"] for r in call("owner", "ratings.sync", **request)["receipts"]] == ["accepted"] * 2
settle()
assert panel()["rated"] == 1
assert all(row["waiting"] == row["originals"] == 1 for row in panel()["modules"])
waiting = call("owner", "jobs.overview")["tasks"]
assert len(waiting) == 3 and all(row["frame"] == local and row["state"] == "original" for row in waiting)
assert demand(sam, gemma, face)["state"] == "waiting"
clear = dict(four, id=str(uuid.uuid4()).upper(), base=[four["id"]], after=dict(choices={"Mac": 0}))
assert call("owner", "ratings.sync", **dict(request, edits=[clear]))["receipts"][0]["status"] == "accepted"
settle()
assert panel()["rated"] == 0
print("PASS protected local-only rating, shared original dependency, replay and clear")

# Request an unrated Mac-only frame. No file, write-only file, racing
# gallery activity, explicit pause and incompatible nodes must stay distinct.
with patch("time.time", return_value=time.time() - 300):
    call("owner", "jobs.selection", active=True)
    early = dict(module="pose", frames=[local], token=stamp["token"])
    assert call("second", "protection.ack", **stamp)["accepted"]
    for who in ("owner", "second"):
        assert call(who, "jobs.early", **early)["state"] == "ok"
    assert call("owner", "jobs.early", **early, cancel=True)["state"] == "ok"
    assert call("second", "protection.check", **stamp, early=True)["early"] == [local]
    assert call("owner", "protection.check", **stamp, early=True)["early"] == []
    for module_name in ("pose", "gemma", "face"):
        assert call("owner", "jobs.early", **dict(early, module=module_name))["state"] == "ok"
    assert call("owner", "protection.check", **stamp, early=True)["early"] == [local]
    before = call("owner", "jobs.overview")["tasks"]
    assert any(row["frame"] == local and row["queue"] == "pose" and row["state"] == "original" for row in before)
    assert sorted(row["queue"] for row in before if row["frame"] == local and row["state"] == "original"
                  and row.get("early")) == ["face", "gemma", "pose"]
    assert demand(sam)["state"] == "waiting"
    automatic = rate("fresh", 3)
    settle()
    assert demand(sam, face, gemma)["state"] == "waiting"
    marker = root / (".luma-transfer-" + hashlib.sha256(b"early").hexdigest()[:32])
    marker.write_text(json.dumps(dict(complete=False)))
    (root / "early.png").write_bytes(pixel(90))
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    settle()
    assert claim(sam)["state"] == "waiting"
    assert claim(face)["state"] == claim(gemma)["state"] == "waiting"
    marker.write_text(json.dumps(dict(complete=True, sha256={"early.png": local})))
    assert ingest.scan(root)
    settle()
    assert call("owner", "jobs.early", **early, cancel=True)["state"] == "ok"
    assert demand(sam)["state"] == "ready", "second Mac still needs this exact frame"
    pause = panel(paused=True, policy=panel()["policy"])
    assert claim(sam)["state"] == "paused"
    assert not panel(paused=False, policy=pause["policy"])["paused"]
    (tmp / "io").write_text("some avg10=70.00 avg60=5.00")
    assert claim(sam)["state"] == "paused"
    (tmp / "io").unlink()
    assert call("apple", "jobs.claim", profile=sam, backend="mac", extensions=["jpg"])["state"] == "waiting"
    analysis_admin.selection_activity(dict(active=True))
    lease = claim(sam)
    assert lease["frame"] == local and lease["manual"]
    extra_leases = {}
    for model in (gemma, face):
        assert call("apple", "jobs.claim", profile=model, backend="mac", extensions=["jpg"])["state"] == "waiting"
        ticket = claim(model)
        assert ticket["frame"] == local and ticket["manual"]
        extra_leases[model] = ticket["lease"]
    running = call("owner", "jobs.overview")["tasks"]
    assert sorted(row["queue"] for row in running if row["frame"] == local and row["state"] == "active"
                  and row["node"] == "win") == ["face", "gemma", "pose"]
    assert call("owner", "protection.check", **stamp, early=True)["early"] == []
    call("owner", "jobs.selection", active=True)
    assert call("win", "jobs.input", profile=sam, lease=lease["lease"], offset=0)["state"] == "ok"
    assert demand(sam, face, gemma)["state"] == "waiting"
    for name, model in (("gemma", gemma), ("face", face)):
        assert call("owner", "jobs.early", **dict(early, module=name, cancel=True))["state"] == "ok"
        assert call("win", "jobs.input", profile=model, lease=extra_leases[model], offset=0)["state"] == "stale"
    fresh_clear = rate("fresh", 0, automatic)
    settle()
print("PASS early pose, Gemma and face share one verified upload and only compatible nodes, survive continued selection")

# Transfer two full groups but publish readback for just one. The NAS
# inventory, not file presence or Mac download progress, releases leases.
pending = []
for number in (91, 92):
    key = f"upload{number}"
    data = pixel(number)
    digest = base64.b64encode(hashlib.sha256(data).digest()).decode()
    photo = dict(one, photo=digest, id=str(uuid.uuid4()).upper())
    payload = dict(request, localOriginals=[digest], edits=[photo])
    assert call("owner", "ratings.sync", **payload)["receipts"][0]["status"] == "accepted"
    marker = root / (".luma-transfer-" + hashlib.sha256(key.encode()).hexdigest()[:32])
    marker.write_text(json.dumps(dict(complete=False)))
    (root / (key + ".png")).write_bytes(data)
    pending.append((key, marker, photo))
assert ingest.scan(root) and ingest.scan(root, settle=0)
settle()
assert demand(sam, gemma, face)["state"] == "waiting"
with patch("time.time", return_value=time.time() - 150) as clock:
    call("owner", "jobs.selection", active=True)
    clock.return_value += 121
    for index, (key, marker, photo) in enumerate(pending):
        marker.write_text(json.dumps(dict(complete=True, sha256={key+".png": photo["photo"]})))
        assert ingest.scan(root)
        settle()
        if not index:
            assert all(row["originals"] == row["originalsVerified"] == 1 for row in panel()["modules"])
        leases = {model: claim(model) for model in (gemma, sam, face)}
        assert all(lease["frame"] == photo["photo"] for lease in leases.values())
        assert all(claim(model, "apple")["state"] == "waiting" for model in leases)
    for _, _, photo in pending:
        cancel = dict(clear, photo=photo["photo"], id=str(uuid.uuid4()).upper(), base=[photo["id"]])
        assert call("owner", "ratings.sync", edits=[cancel])["receipts"][0]["status"] == "accepted"
    for model, lease in leases.items():
        assert call("win", "jobs.input", profile=model, lease=lease["lease"], offset=0)["state"] == "stale"
settle()
assert panel()["rated"] == 0
print("PASS independent readback, one lease per module, clear stops outstanding input")

historical = dict(one, id=str(uuid.uuid4()).upper(), photo=ratings.identity(groups["historical"]["files"]), initial=True)
assert call("owner", "ratings.sync", edits=[historical])["receipts"][0]["status"] == "accepted"
settle()
fresh = rate("fresh", 1, fresh_clear)
settle()
urgent = dict(module="face", frames=[historical["photo"]], token=token)
assert call("owner", "jobs.early", **urgent)["state"] == "ok"
assert demand(gemma, sam, face)["profile"] == face
assert call("apple", "jobs.claim", **dict(mac, pressure="foreground"))["state"] == "waiting"
urgent_lease = claim(face)
assert urgent_lease["manual"] and urgent_lease["frame"] == historical["photo"]
for model in (gemma, sam, face):
    assert claim(model)["frame"] == ratings.identity(groups["fresh"]["files"])
rate("historical", 0, historical["id"])
assert call("win", "jobs.input", profile=face, lease=urgent_lease["lease"], offset=0)["state"] == "ok"
assert call("owner", "jobs.early", **urgent, cancel=True)["state"] == "ok"
assert call("win", "jobs.input", profile=face, lease=urgent_lease["lease"], offset=0)["state"] == "stale"
rate("fresh", 0, fresh)
settle()
print("PASS new rating precedes the initial backlog for every module")

# Publish a synthetic, selected Mac body after its automatic request was
# created. Neither the reviewed revision nor an identical duplicate may
# trigger a second automatic computation.
c = rate("c", 4, c)
settle()
policy = call("owner", "protection.sync")
assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
page = call("owner", "library.sync", policy=policy["epoch"])
assert page["complete"]
points = {side + part: [.5, .5, 1.] for side in ("left", "right")
          for part in ("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle")}
points["nose"] = [.5, .15, 1.]
body = dict(joints={k: dict(x=x, y=y, confidence=.9, visibility="visible")
                    for k, (x, y, _) in points.items()}, guide=points)
pose = dict(width=1, height=1, digest=base64.b64encode(bytes(32)).decode(), bodies=[body])
triangles = struct.pack("<HHH", 0, 1, 2) * 36874
mesh = dict(format="mhr-lod1-v1", width=1, height=1, faces=base64.b64encode(triangles).decode(),
            vertices=base64.b64encode(struct.pack("<fff", .2, .1, 1.) * 18439).decode())
with patch.object(jobs.surface_store, "TOPOLOGY", hashlib.sha256(triangles).hexdigest()):
    local = call("owner", "surface.publish", token=policy["token"], inventory=page["cursor"], profile=sam,
                 location="c", frame=ratings.identity(groups["c"]["files"]), pose=pose, guide=points, mesh=mesh)
    assert local["state"] == "accepted"
    assert module("pose")["completed"] == 1 and claim(sam)["state"] == "waiting"
    rate("c", 0, c)
    settle()
    assert claim(sam)["state"] == "waiting"
print("PASS local publication suppresses automatic work on every duplicate of that frame")

for n, ext in enumerate(("tif", "tiff")):
    key = f"image{n}"
    rated = rate(key, 4)
    settle()
    assert panel()["rated"] == 1
    assert demand(sam, gemma, face)["state"] == "waiting"
    for profile in (sam, gemma):
        assert call("win", "jobs.claim", backend="cuda", profile=profile)["state"] == "waiting"
    pixels = dict(width=1, height=1, digest=base64.b64encode(hashlib.sha256(bytes((n, 120, 220))).digest()).decode())
    for profile, result in ((sam, dict(pose=dict(pixels, bodies=[]))), (face, dict(faces=dict(pixels, detections=[]))),
                            (gemma, dict(vector=base64.b64encode(unit).decode()))):
        assert claim(profile)["state"] == "waiting"
        caps = dict(profile=profile, backend="mac", extensions=["jpg", "jpeg", "png", "tif", "tiff"])
        assert call("apple", "jobs.demand", capabilities=[caps])["profile"] == profile
        lease = call("apple", "jobs.claim", **caps)
        assert lease["state"] == "leased"
        ticket = dict(profile=profile, lease=lease["lease"])
        block = call("apple", "jobs.input", offset=0, **ticket)
        assert block["extension"] == ext and base64.b64decode(block["data"]) == (root / f"{key}.{ext.upper()}").read_bytes()
        assert call("apple", "jobs.submit", **ticket, **result)["state"] == "accepted"
    assert all(row["total"] == row["completed"] == 1 for row in panel()["modules"])
    rate(key, 0, rated)
    settle()
    assert panel()["rated"] == 0
print("PASS TIF and TIFF opt-in only, six SAM / face / Gemma claims, input and submissions")

a = rate("a", 2, a0)
b = rate("b", 3, b, other)
settle()
assert panel()["rated"] == 2
assert demand(sam, gemma)["profile"] == sam
lease = claim(gemma)
assert lease["state"] == "leased"
assert demand(sam, gemma)["profile"] == gemma
status = panel()
assert module("gemma", status)["active"] == 1
assert sum(w["active"] for w in module("gemma", status)["workers"]) == 1
paused = call("owner", "jobs.rated", paused=True, policy=status["policy"])
assert demand(sam, gemma)["state"] == claim(gemma)["state"] == "paused"
ticket = dict(profile=gemma, lease=lease["lease"])
assert call("win", "jobs.input", **ticket, offset=0)["state"] == "ok"
assert call("win", "jobs.submit", **ticket, vector=base64.b64encode(unit).decode())["state"] == "accepted"
assert module("gemma")["completed"] == 1
assert not panel(paused=False, policy=paused["policy"])["paused"]
assert demand(sam, gemma)["profile"] == gemma
print("PASS live rating guard, model affinity, in-flight completion and persistent pause")


def selected(action, key, module_name="pose", **extra):
    return analysis_admin.panel(dict(action=action, module=module_name, profile=jobs.PROFILES[module_name],
                                     revisions=[str(groups[key]["revision"])], **extra))


def dispatch(key, target):
    review = selected("status", key)
    return analysis_admin.panel(dict(action="dispatch", module="pose", profile=review["dispatchProfile"],
                                     policy=review["policy"], target=target,
                                     revisions=[str(groups[key]["revision"])]))


win = call("win", "status")["id"]
assert dispatch("a", win)["tasks"][0]["target"] == win
assert demand(sam, gemma)["profile"] == sam
assert selected("hold", "b")["held"] == 1
a0 = rate("a", 0, a)
b = rate("b", 3, b)
settle()
assert module("pose")["held"] == 1
assert claim(sam, "apple")["state"] == "waiting"
for attempt in range(3):
    with patch("time.time", return_value=time.time() - 150):
        call("owner", "jobs.selection", active=True)
        assert claim(face)["state"] == "waiting"
        target = claim(sam)
        assert target["manual"] is True
    assert target["state"] == "leased" and target["frame"] == ratings.identity(groups["a"]["files"])
    outcome = call("win", "jobs.fail", profile=sam, lease=target["lease"], reason="decode")
    assert outcome["state"] == ("failed" if attempt == 2 else "retry")
a = rate("a", 4, a0)
settle()
assert module("pose")["held"] == module("pose")["failed"] == 1
failed = [row for row in call("owner", "jobs.overview")["tasks"]
          if row["queue"] == "pose" and row["state"] == "failed"]
assert len(failed) == 1 and failed[0].get("node") == "win" and failed[0]["reason"] == "decode"
assert module("gemma")["completed"] == 1
assert selected("status", "a")["tasks"][0]["target"] == win
assert demand(sam)["state"] == "waiting"
print("PASS manual target survives a clear, held and failed states survive enrollment, completed result reused")

# A later, explicit request for a previously failed automatic job is
# independent of the rating that originally put it in the queue.
retry = rate("retry", 4)
settle()
for attempt in range(3):
    task = claim(sam)
    assert task["state"] == "leased" and task["frame"] == ratings.identity(groups["retry"]["files"])
    reply = call("win", "jobs.fail", profile=sam, lease=task["lease"], reason="decode")
    assert reply["state"] == ("failed" if attempt == 2 else "retry")
rate("retry", 0, retry)
settle()
review = selected("status", "retry")
assert review["pose3d"]["state"] == "failed"
assert selected("enqueue3d", "retry", policy=review["policy"], target=win)["queued3d"]
assert claim(sam, "apple")["state"] == "waiting"
task = claim(sam)
assert task["state"] == "leased"
ticket = dict(profile=sam, lease=task["lease"])
assert call("win", "jobs.input", **ticket, offset=0)["state"] == "ok"
with patch("time.time", return_value=time.time() - 145):
    analysis_admin.selection_activity(dict(active=True))
    submitted = call("win", "jobs.submit", **ticket, batch=True, pose=dict(pixels, bodies=[]))
    assert submitted["state"] == "accepted" and not submitted.get("paused")
print("PASS explicit selected SAM retry after rating removal")

# The old, manually requested Vision base survives a scoped clear, but
# its v4 variant is deleted. Repair it only under the same held permission.
legacy = selected("status", "unrated")
assert selected("enqueue", "unrated", policy=legacy["policy"])["waiting"] == 1
manual = rate("unrated", 3)
settle()
assert selected("status", "unrated")["pose3d"]["state"] == "waiting"
assert selected("clear", "unrated")["held"] == 1
settle()
assert selected("status", "unrated")["pose3d"]["state"] == "held"
assert selected("resume", "unrated")["pose3d"]["state"] == "waiting"
rate("unrated", 0, manual)
settle()
assert module("pose")["waiting"] == 0
print("PASS bounded repair respects a scoped hold without another scan or rating")

# A rating persists independently of a copy temporarily going missing.
late = rate("late", 5)
(root / "late.png").rename(tmp / "away.png")
assert ingest.scan(root)
settle()
assert panel()["rated"] == 2
(tmp / "away.png").rename(root / "late.png")
assert ingest.scan(root)
settle()
assert panel()["rated"] == 2
assert ingest.scan(root, settle=0)
groups = inventory()
settle()
assert panel()["rated"] == 3
assert selected("status", "late")["tasks"][0]["state"] == "waiting"
(root / "only.NEF").write_bytes(b"synthetic raw fixture")
assert ingest.scan(root) and ingest.scan(root, settle=0)
groups = inventory()
rate("only", 4)
settle()
assert panel()["rated"] == 4
assert all(m["total"] == 3 for m in panel()["modules"] if m["enabled"])
assert selected("status", "only")["tasks"][0]["state"] == "missing"
print("PASS late verified inventory picked up, unsupported RAW does not spin")

# The face queue has three eligible frames, one with a duplicate. A sample
# of two must never reserve all three or bill the duplicate independently.
def configure_faces(sample):
    return analysis_admin.panel(dict(action="configure", module="face", profile=face, mode="balanced",
                                     start=0, end=0, sample=sample))


assert configure_faces(2)["schedule"]["sample"] == 2
request = dict(capability(face), batch=4, direct="smb-v1")
first = call("win", "jobs.claim", **request)
second, = first["batch"]
assert (first["delay"], second["delay"]) == (.25, 0) and "batch" not in second
assert first["lease"] != second["lease"] and first["frame"] != second["frame"]
badge = call("owner", "jobs.overview", badge=True)
assert badge["running"] >= 2 and "tasks" not in badge
live = call("owner", "jobs.overview")["tasks"]
assert badge["running"] == sum(row["state"] == "active" for row in live)
assert badge["failed"] == sum(row["state"] == "failed" for row in live)
assert all(any(row["queue"] == "face" and row["frame"] == lease["frame"] and row["node"] == "win"
               for row in live) for lease in (first, second))
assert module("face")["active"] == 2 and call("apple", "jobs.claim", **request)["state"] == "paused"
assert call("win", "jobs.claim", **request)["state"] == "paused"
assert first["direct"]["path"] in {"a.png", "copy.png", "b.png", "late.png"}
data = (root / first["direct"]["path"]).read_bytes()
receipt = dict(size=len(data), digest=base64.b64encode(hashlib.sha256(data).digest()).decode())
assert first["direct"]["size"] == receipt["size"] and first["frame"] == receipt["digest"]
with Image.open(root / first["direct"]["path"]) as image:
    faces = dict(width=1, height=1, digest=base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode(),
                 detections=[])
result = dict(profile=face, lease=first["lease"], batch=True, faces=faces)
assert call("win", "jobs.submit", **result)["state"] == "stale"
assert call("win", "jobs.submit", **result, direct=dict(receipt, size=1))["state"] == "stale"
with patch("time.time", return_value=time.time() - 125):
    analysis_admin.selection_activity(dict(active=True))
    assert call("win", "jobs.submit", **result, direct=receipt) == dict(state="accepted", paused=True)
    assert module("face")["completed"] == 1
pause = panel(paused=True, policy=panel()["policy"])
for _ in range(2):
    assert call("win", "jobs.submit", **result, direct=receipt) == dict(state="accepted", paused=True)
assert call("win", "jobs.fail", profile=face, lease=second["lease"], reason="interrupted",
            pressure="manual") == dict(state="retry")
assert not panel(paused=False, policy=pause["policy"])["paused"]
assert configure_faces(None)["schedule"]["sample"] is None
assert module("face")["completed"] == 1 and module("face")["waiting"] == 2
finished = call("owner", "jobs.overview")["tasks"]
assert sorted(row["queue"] for row in finished if row["frame"] == first["frame"]
              and row["queue"] in ("face", "cluster") and row["state"] == "completed") == ["cluster", "face"]
print("PASS bounded rated leases, direct confirmation and replay, pauses and returned unused leases")

overlap = rate("overlap", 1)
settle()
assert jobs.auto_enqueue() == "ok"
rate("overlap", 0, overlap)
settle()
assert selected("status", "overlap", "gemma")["tasks"][0]["state"] == "waiting"
with patch("time.time", return_value=time.time() - 121):
    analysis_admin.selection_activity(dict(active=True))
    assert claim(gemma)["state"] == "waiting"
print("PASS a separate automatic Gemma backfill survives clearing the rating and respects selection")

with database() as db:
    protection.exclude(db, "blocked", True)
settle()
assert panel()["rated"] == 5
with database() as db:
    protection.exclude(db, ".", False)
settle()
assert panel()["rated"] == 0 and all(m["total"] == 0 for m in panel()["modules"])
assert demand(sam, gemma)["state"] == "waiting"
with database() as db:
    protection.advance(db, protection.head(db, writing=True)[0], clearing=uuid.uuid4())
settle()
assert panel() == dict(state="disabled") and demand(sam, gemma)["state"] == "disabled"
print("PASS exclusion changes, full clear never renews approval")
