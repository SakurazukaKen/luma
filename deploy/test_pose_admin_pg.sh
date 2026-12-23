#!/bin/sh
# sh deploy/test_pose_admin_pg.sh — tiny PNG/JPEG fixtures, private PG socket only.
set -eu
cd "$(dirname "$0")"
exec env -i PATH="$PATH" /bin/sh -eu <<'SH'
umask 077
root=$(mktemp -d /private/tmp/luma-pose-admin.XXXXXXXX)
export HOME="$root" TMPDIR="$root" CFFIXED_USER_HOME="$root" PGHOST="$root"
export PGUSER=luma PGDATABASE=luma PGPASSFILE="$root/pgpass" LUMA_IO_PRESSURE="$root/io"
export WEB_ORIGINALS="$root/originals" LUMA_JOB_ORIGINALS="$root/originals" WEB_PREVIEWS="$root/previews"
cleanup() {
    if [ -f "$root/db/postmaster.pid" ]; then
        pg_ctl -D "$root/db" -m fast -w stop || return 1
    fi
    rm -rf "$root"
}
trap cleanup EXIT
initdb -D "$root/db" -U postgres --auth-local=trust --auth-host=reject -E UTF8 --no-locale >/dev/null
pg_ctl -D "$root/db" -o "-k $root -h ''" -l "$root/log" -w start
test "$(psql -XAt -U postgres -d postgres -c 'SHOW data_directory')" = "$root/db"
psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
python3 -B -s - <<'PY'
import asyncio
import base64
import hashlib
import io
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import AsyncMock
from uuid import uuid4

from aiohttp import web
from aiohttp.test_utils import make_mocked_request
from PIL import Image

import analysis_admin
import comparison
import gallery
import ingest
import jobs
import people
import protection
import ratings
from server import database

root = Path(os.environ["WEB_ORIGINALS"])
root.mkdir()
image = Image.new("RGB", (64, 96), "navy")
image.save(root / "one.png")
with database() as db:
    assert db.execute("SELECT inet_server_addr() IS NULL, current_setting('listen_addresses')").fetchone() == (True, "")
    ingest.install(db)
    ratings.install(db)
    people.install(db)
    # Only the rows read by scheduler.nodes and comparison.read. No device service or Web login.
    db.execute("""
        CREATE TABLE public.devices(id uuid, name text, role text, revoked timestamptz);
        CREATE TABLE public.web_sessions(digest text, expires timestamptz);
        INSERT INTO public.web_sessions VALUES ('test', now()+interval '1 hour');
    """)
    device, = db.execute("""
        INSERT INTO public.devices VALUES (gen_random_uuid(),'Windows','worker',NULL) RETURNING id::text
    """).fetchone()
assert ingest.scan(root) and ingest.scan(root, settle=0)
with database() as db:
    revision, = db.execute("SELECT revision FROM public.nas_groups WHERE state='ready'").fetchone()


def panel(data):
    request = AsyncMock()
    request.json.return_value = data
    return json.loads(asyncio.run(analysis_admin.analysis(request)).body)


def claim(profile=jobs.POSE_V4, backend="cuda", extension="png"):
    with database() as db:
        return jobs.claim(db, device, dict(profile=profile, backend=backend, extensions=[extension]))


status = dict(module="pose", action="status", revisions=[str(revision)])
assert panel(status)["state"] == "disabled"
assert panel(dict(status, action="enqueue3d", profile=jobs.POSE_PROFILE, policy="0"))["state"] == "disabled"
with database() as db:
    jobs.install(db, jobs.POSE_PROFILE)
missing = panel(status)
enqueue = dict(status, action="enqueue3d", profile=missing["profile"], policy=missing["policy"])
assert missing["missing"] == 1 and "pose3d" not in missing
assert panel(enqueue)["state"] == "stale"
with database() as db:
    assert not db.execute("SELECT * FROM luma_ai.pose_inputs").fetchall()
    assert not db.execute("SELECT * FROM luma_ai.jobs").fetchall()
    jobs.enqueue(db, jobs.POSE_PROFILE)

for invalid in (dict(enqueue, revisions=status["revisions"] * 2), dict(enqueue, folder="."),
                dict(enqueue, profile=jobs.POSE_V4), dict(enqueue, extra=True),
                {k: v for k, v in enqueue.items() if k != "policy"}):
    try:
        panel(invalid)
    except web.HTTPBadRequest:
        continue
    raise AssertionError(invalid)
assert panel(dict(enqueue, revisions=[str(revision + 1)]))["state"] == "stale"
assert panel(dict(enqueue, policy=str(int(missing["policy"]) + 1)))["state"] == "stale"
with database() as db:
    db.execute("UPDATE public.nas_volume SET online=false")
assert panel(enqueue)["state"] == "offline"
with database() as db:
    db.execute("UPDATE public.nas_volume SET online=true")
assert panel(dict(enqueue, action="hold"))["held"] == 1
assert panel(enqueue)["pose3d"]["state"] == "held"
assert panel(dict(enqueue, action="resume"))["held"] == 0
assert claim(jobs.POSE_V3)["state"] == "waiting"
assert claim(backend="cpu")["state"] == "incompatible"
assert claim(backend="mac")["state"] == "waiting"
assert panel(status)["pose3d"] == dict(state="available", online=True)
assert claim(extension="jpg")["state"] == "waiting"
assert panel(status)["pose3d"] == dict(state="available", online=False)
assert claim()["state"] == "waiting"
assert panel(status)["pose3d"] == dict(state="available", online=True)
with database() as db:
    assert db.execute("SELECT profile FROM luma_ai.jobs").fetchall() == [(jobs.POSE_PROFILE,)]
print("PASS single registered revision, policy, hold and compatible Windows worker")

waiting = panel(enqueue)
assert waiting["pose3d"]["state"] == "waiting" and not waiting.get("hasPoseResult")
assert waiting["queued3d"] is True and "queued3d" not in panel(status) and "queued3d" not in panel(enqueue)
for attempt in range(jobs.MAX_ATTEMPTS):
    failed = claim()
    with database() as db:
        result = jobs.fail(db, device, dict(failed, reason="encode"))
    assert result["state"] == ("failed" if attempt + 1 == jobs.MAX_ATTEMPTS else "retry")
assert panel(status)["pose3d"]["state"] == "failed" and claim()["state"] == "waiting"
retry = panel(enqueue)
assert retry["pose3d"]["state"] == "waiting" and retry["queued3d"] is True
lease = claim()
assert lease["state"] == "leased" and lease["profile"] == jobs.POSE_V4
active = panel(enqueue)
assert active["pose3d"]["state"] == "active" and "queued3d" not in active
key = dict(profile=lease["profile"], lease=lease["lease"])
points = {"nose": [.5, .1, 1]}
for side, x in (("left", .65), ("right", .35)):
    for part, y in zip(("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"), (.2, .35, .55, .5, .7, .9)):
        points[side + part] = [x, y, 1]
joints = {k: dict(x=x, y=y, confidence=.9, visibility="visible") for k, (x, y, _) in points.items()}
pose = dict(width=image.width, height=image.height, bodies=[dict(joints=joints, guide=points)],
            digest=base64.b64encode(hashlib.sha256(image.convert("RGBA").tobytes()).digest()).decode())
with database() as db:
    chunk = jobs.read(db, device, dict(key, offset=0))
    assert base64.b64decode(chunk["data"]) == (root / "one.png").read_bytes()
    assert jobs.submit(db, device, dict(key, pose=pose))["state"] == "accepted"
report = panel(status)
assert report["pose3d"]["state"] == "completed" and report["hasPoseResult"] is True
assert report["waiting"] == 1 and report["completed"] == 0
assert panel(enqueue)["pose3d"]["state"] == "completed" and claim()["state"] == "waiting"

request = make_mocked_request("GET", f"/api/people/{revision}?pose=1", match_info={"revision": str(revision)})
request["session"] = "test"
menu = json.loads(asyncio.run(gallery.annotations(request)).body)
assert menu["poseProfile"] == jobs.POSE_V4
detected, = menu["detected"]
selection = dict(revision=str(revision), choice=detected["choice"])
with database() as db:
    assert db.execute("SELECT profile FROM luma_ai.schedules").fetchall() == [(jobs.POSE_PROFILE,)]
    assert db.execute("SELECT revision FROM luma_ai.pose_inputs").fetchall() == [(revision,)]
    _, projection, jpeg = comparison.read(db, selection, "test")
    assert projection["guide"] == points and projection["joints"] == joints
    assert "surfaceUnavailable" not in projection
    assert Image.open(io.BytesIO(jpeg)).size == image.size
print("PASS CUDA v4 result, Web subject selection and comparison before v1 completion")

with database() as db:
    protection.exclude(db, ".", False)
excluded = panel(status)
assert not excluded.get("hasPoseResult") and "pose3d" not in excluded
assert panel(dict(enqueue, policy=excluded["policy"]))["state"] == "stale"
with database() as db:
    assert not db.execute("SELECT * FROM luma_ai.jobs").fetchall()
    assert not db.execute("SELECT * FROM luma_ai.pose_inputs").fetchall()
    try:
        comparison.read(db, selection, "test")
    except web.HTTPNotFound:
        pass
    else:
        raise AssertionError("Exclusion must invalidate the old comparison")
print("PASS exclusion removes the job, input and previous comparison")

# A fresh Windows-only request registers the selected copy and dispatches once.
with database() as db:
    protection.exclude(db, ".", True)
assert claim()["state"] == "waiting"
first = panel(status)
assert first["missing"] == 1 and first.get("canStart3d") is True and "pose3d" not in first
direct = dict(enqueue, action="start3d", policy=first["policy"])
assert panel(dict(direct, action="enqueue3d"))["state"] == "stale"
assert panel(dict(direct, policy=missing["policy"]))["state"] == "stale"
assert claim(extension="jpg")["state"] == "waiting"
assert "canStart3d" not in panel(status) and panel(direct)["state"] == "stale"
assert claim()["state"] == "waiting"
with database() as db:
    db.execute("UPDATE luma_ai.schedules SET mode='paused'")
assert "canStart3d" not in panel(status) and panel(direct)["state"] == "stale"
with database() as db:
    db.execute("UPDATE luma_ai.schedules SET mode='balanced'")
assert panel(status)["missing"] == 1
started = panel(direct)
assert started["waiting"] == 1 and started["queued3d"] is True
again = panel(direct)
assert again["pose3d"] == dict(state="waiting", online=True) and "queued3d" not in again
assert claim(jobs.POSE_PROFILE, "mac")["state"] == "waiting"
first_lease = claim()
assert first_lease["state"] == "leased" and first_lease["profile"] == jobs.POSE_V4
assert panel(status)["active"] == 1 and panel(direct)["pose3d"]["state"] == "active"
with database() as db:
    assert jobs.submit(db, device, dict(lease=first_lease["lease"], profile=jobs.POSE_V4, pose=pose))["state"] == "accepted"
    assert jobs.status(db, jobs.POSE_PROFILE)["completed"] == 1
    assert jobs.pose_for_revision(db, revision)["profile"] == jobs.POSE_V4
assert panel(status)["completed"] == 1 and panel(status)["waiting"] == 0
assert claim(jobs.POSE_PROFILE, "mac")["state"] == claim()["state"] == "waiting"
print("PASS Windows-only first enrollment, one dispatch and correct progress")

# A byte-for-byte duplicate cannot expose earlier results before confirmation.
(root / "copy.png").write_bytes((root / "one.png").read_bytes())
assert ingest.scan(root) and ingest.scan(root, settle=0)
with database() as db:
    copy, = db.execute("SELECT revision FROM public.nas_groups WHERE state='ready' AND revision<>%s", (revision,)).fetchone()
    assert jobs.pose_for_revision(db, copy) is None
copy_status = dict(status, revisions=[str(copy)])
other = panel(copy_status)
assert other["missing"] == 1 and "pose3d" not in other and not other.get("hasPoseResult")
assert panel(dict(enqueue, revisions=[str(copy)], policy=other["policy"]))["state"] == "stale"
assert other.get("canStart3d") is True
shared = panel(dict(direct, revisions=[str(copy)]))
assert shared["pose3d"]["state"] == "completed" and "queued3d" not in shared
with database() as db:
    assert jobs.pose_for_revision(db, copy)["profile"] == jobs.POSE_V4
    assert jobs.status(db, jobs.POSE_PROFILE)["completed"] == 1
assert claim(jobs.POSE_PROFILE, "mac")["state"] == claim()["state"] == "waiting"
print("PASS identical bytes, separate consent, one completed job")

def change(action):
    return panel(dict(direct, action=action, policy=panel(status)["policy"]))


assert change("unfocus")["focused"] == 0
assert change("focus")["focused"] == 1
assert change("clear")["held"] == 1
with database() as db:
    assert jobs.pose_for_revision(db, revision) is None
assert claim(jobs.POSE_PROFILE, "mac")["state"] == claim()["state"] == "waiting"
assert change("rebuild")["waiting"] == 1
assert change("hold")["held"] == 1 and claim()["state"] == "waiting"
assert change("resume")["held"] == 0
assert claim(jobs.POSE_PROFILE, "mac")["state"] == "waiting"
for _ in range(jobs.MAX_ATTEMPTS):
    attempted = claim()
    assert attempted["state"] == "leased"
    with database() as db:
        jobs.fail(db, device, dict(attempted, reason="encode"))
assert panel(status)["failures"] == {"encode": 1}
assert change("retry")["waiting"] == 1
assert claim(jobs.POSE_PROFILE, "mac")["state"] == "waiting" and claim()["state"] == "leased"
print("PASS Windows-only control follows the active queue through clear, rebuild and retry")
change("hold")
with database() as db:
    protection.exclude(db, ".", False)
assert panel(dict(direct, policy=panel(status)["policy"]))["state"] == "stale"
with database() as db:
    protection.exclude(db, ".", True)
assert change("enqueue")["held"] == 1
assert change("resume")["waiting"] == 1
assert claim()["state"] == "waiting"
mac = claim(jobs.POSE_PROFILE, "mac")
assert mac["state"] == "leased"
print("PASS removal discards Windows routing, fresh Mac enrollment respects the prior hold")

def annotated_projection(rev, lease, image):
    # An ordinary annotation menu gives an explicit subject handle but
    # doesn't open a photo or advertise the analysis version.
    digest = base64.b64encode(hashlib.sha256(image.convert("RGBA").tobytes()).digest()).decode()
    plain = dict(pose, bodies=[dict(joints=joints)], digest=digest)
    with database() as db:
        payload = dict(profile=lease["profile"], lease=lease["lease"], pose=plain)
        assert jobs.submit(db, device, payload)["state"] == "accepted"
        frame = people.page(db, rev, None, None)["frame"]
        person = dict(frame=frame, box=[.23,.02,.77,.98], role="primary", model="", session="", look="",
                      representative=False)
        edit = dict(id=str(uuid4()).upper(), version=str(uuid4()).upper(), person=person)
        assert people.page(db, rev, None, edit)["status"] == "accepted"
    request = make_mocked_request("GET", f"/api/people/{rev}", match_info={"revision": str(rev)})
    request["session"] = "test"
    menu = json.loads(asyncio.run(gallery.annotations(request)).body)
    assert "poseProfile" not in menu
    choice = dict(revision=str(rev), choice=menu["comparison"][edit["id"]])
    with database() as db:
        _, selected, _ = comparison.read(db, choice, "test")
        assert selected["joints"] == joints and "guide" not in selected
        return selected

assert "surfaceUnavailable" not in annotated_projection(revision, mac, image)

# No registration may survive an original disappearing between status and consent.
image.save(root / "two.jpeg")
assert ingest.scan(root) and ingest.scan(root, settle=0)
with database() as db:
    other, = db.execute("SELECT revision FROM public.nas_groups WHERE state='ready' AND revision NOT IN (%s,%s)",
                        (revision, copy)).fetchone()
assert claim(extension="jpeg")["state"] == "waiting"
other_status = dict(status, revisions=[str(other)])
first = panel(other_status)
assert first["canStart3d"] and first["missing"] == 1
start = dict(direct, policy=first["policy"], revisions=[str(other)])
(root / "two.jpeg").rename(root / ".moved")
assert panel(start)["state"] == "stale"
assert panel(other_status)["missing"] == 1
assert claim(extension="jpeg")["state"] == "waiting"
print("PASS stale, paused, incompatible and changed sources cannot start a new job")

# Two open pages can each see an unregistered copy before either confirms.
green = Image.new("RGB", (64, 96), "green")
for name in ("left.png", "right.png", "third.png"):
    green.save(root / name)
assert ingest.scan(root) and ingest.scan(root, settle=0)
assert claim()["state"] == "waiting"
with database() as db:
    revisions = db.execute("""
        SELECT revision FROM public.nas_groups WHERE state='ready' AND revision NOT IN (%s,%s)
    """, (revision, copy)).fetchall()
starts = []
for (rev,) in revisions:
    new = panel(dict(status, revisions=[str(rev)]))
    assert new.get("canStart3d") is True and "queued3d" not in new
    starts.append(dict(direct, revisions=[str(rev)], policy=new["policy"]))
assert len(starts) == 3
with ThreadPoolExecutor(max_workers=2) as pool:
    replies = list(pool.map(panel, starts[:2]))
assert all(r["pose3d"]["state"] == "waiting" for r in replies)
assert sum(r.get("queued3d") is True for r in replies) == 1
worker = claim()
assert worker["state"] == "leased"
shared = panel(starts[2])
assert shared["pose3d"]["state"] == "active" and "queued3d" not in shared
assert claim()["state"] == "waiting"
print("PASS concurrent approvals for duplicate frames share the job with only one new queue receipt")
assert annotated_projection(revisions[2][0], worker, green)["surfaceUnavailable"] == "guide"
print("PASS an annotated subject without a guide reports the missing mesh only for a verified v4 result")
PY
SH
