#!/bin/sh
# One fixture or the optional public real-frame worker replay. No TCP listener.
set -eu
umask 077
cd "$(dirname "$0")"
root=$(mktemp -d /private/tmp/luma-pose.XXXXXXXX)
export HOME="$root" TMPDIR="$root" CFFIXED_USER_HOME="$root" PGHOST="$root"
export PGUSER=luma PGDATABASE=luma LUMA_IO_PRESSURE="$root/io" LUMA_JOB_ORIGINALS="$root/originals"
unset PGHOSTADDR PGPORT PGSERVICE PGOPTIONS PGPASSWORD PGPASSFILE PGSERVICEFILE
initdb -D "$root/db" -U postgres -A trust -E UTF8 --no-locale >/dev/null
pg_ctl -D "$root/db" -o "-k $root -h ''" -l "$root/log" -w start
trap 'pg_ctl -D "$root/db" -m fast -w stop && rm -rf "$root"' EXIT
psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
REVOKE ALL ON DATABASE luma FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE luma TO luma;
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
if [ "${1:-}" = --surface-cache ]; then
    python3 -B surface_cache_scenario.py
    exit
fi
if [ "${1:-}" = --real-hmr ]; then
    shift
    python3 -B ../Benchmarks/Pose/replay_pg.py "$@"
    exit
fi
[ "$#" = 0 ] || exit 2
python3 -B - <<'PY'
import base64
import os
from pathlib import Path
import uuid
import struct
import zlib
import hashlib

import psycopg
import analysis_admin
import ingest
import jobs
import protection
import ratings
from server import database

root = Path(os.environ["LUMA_JOB_ORIGINALS"])
root.mkdir()
def chunk(name, data):
    return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

pixels = b"\xff\0\0\xff" * 12
png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 12, 10, 8, 6, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress((b"\0" + pixels) * 10)) + chunk(b"IEND", b""))
(root / "sample.png").write_bytes(png)
assert ingest.scan(root) and ingest.scan(root, settle=0)
v1, v2 = jobs.POSE_PROFILE, jobs.POSE_V2
device = str(uuid.uuid4())
pose = dict(width=12, height=10, digest=base64.b64encode(hashlib.sha256(pixels * 10).digest()).decode(), bodies=[])

def claim(db, profile):
    return jobs.claim(db, device, dict(profile=profile, backend="mac", extensions=["png"]))

with database() as db:
    print("PostgreSQL", db.info.server_version)
    assert db.execute("SELECT inet_server_addr() IS NULL").fetchone()[0]
    ratings.install(db)
    revision, = db.execute("SELECT revision FROM public.nas_groups WHERE state='ready'").fetchone()
    assert not jobs.enqueue_pose_v2(db, revision)
    jobs.install(db, v1)
    jobs.enqueue(db, v1)
    assert not jobs.enqueue_pose_v2(db, revision)
    v3 = jobs.POSE_V3
    db.execute("SAVEPOINT open_model")
    assert jobs.enqueue_rtmpose(db, revision)
    assert claim(db, v3)["state"] == "incompatible"
    job = jobs.claim(db, device, dict(profile=v3, backend="cuda", extensions=["png"]))
    assert job["state"] == "leased"
    assert jobs.submit(db, device, dict(profile=v2, lease=job["lease"], pose=pose))["state"] == "stale"
    assert jobs.submit(db, device, dict(profile=v3, lease=job["lease"], pose=pose))["state"] == "accepted"
    assert jobs.pose_for_revision(db, revision)["profile"] == v3
    db.execute("ROLLBACK TO open_model")
    print("PASS v3 independent CUDA lease before Vision")
    job = claim(db, v1)
    assert job["state"] == "leased"
    assert jobs.submit(db, device, dict(profile=v1, lease=job["lease"], pose=pose))["state"] == "accepted"
    assert jobs.pose_for_revision(db, revision)["profile"] == v1
    print("PASS v1")

with database() as reader:
    assert jobs.pose_for_revision(reader, revision)["profile"] == v1
    try:
        with database() as contender:
            contender.execute("SET LOCAL lock_timeout='150ms'")
            jobs.enqueue_pose_v2(contender, revision)
    except psycopg.errors.LockNotAvailable:
        pass
    else:
        raise AssertionError("enqueue must wait for the policy reader")
print("PASS policy lock")

with database() as db:
    assert jobs.enqueue_pose_v2(db, revision)
    assert not jobs.enqueue_pose_v2(db, revision)
    assert jobs.pose_for_revision(db, revision)["profile"] == v1
    assert claim(db, v1)["state"] == "waiting"
    db.execute("UPDATE luma_ai.schedules SET mode='paused' WHERE profile=%s", (v1,))
    assert claim(db, v2)["state"] == "paused"
    db.execute("UPDATE luma_ai.schedules SET mode='balanced',sample=1 WHERE profile=%s", (v1,))
    assert jobs.claim(db, device, dict(profile=v2, backend="cpu"))["state"] == "incompatible"
    job = claim(db, v2)
    assert job["state"] == "leased" and job["profile"] == v2
    assert claim(db, v2)["state"] == "paused"
    first = dict(profile=v2, lease=job["lease"], pose=pose)
    assert jobs.submit(db, device, dict(first, profile=v1))["state"] == "stale"
    db.execute("UPDATE luma_ai.jobs SET expires=now()-interval '1 second' WHERE profile=%s", (v2,))
    assert jobs.submit(db, device, first)["state"] == "stale"
    db.execute("UPDATE luma_ai.schedules SET sample=NULL WHERE profile=%s", (v1,))
print("PASS opt-in, pause, quota, Mac only and expiry")

with database() as holder:
    holder.execute("SELECT 1 FROM luma_ai.jobs WHERE profile=%s FOR UPDATE", (v2,))
    with database() as peer:
        assert claim(peer, v2)["state"] == "waiting"
with database() as db:
    job = claim(db, v2)
    assert job["state"] == "leased" and job["lease"] != first["lease"]
    assert jobs.submit(db, device, first)["state"] == "stale"
    payload = dict(first, lease=job["lease"])
    assert jobs.read(db, device, dict(profile=v2, lease=job["lease"], offset=0))["state"] == "ok"
    assert jobs.submit(db, device, dict(payload, pose=dict(pose, width=11)))["state"] == "invalid"
    assert jobs.submit(db, device, payload)["state"] == "accepted"
    assert jobs.submit(db, device, payload)["state"] == "accepted"
    assert jobs.pose_for_revision(db, revision)["profile"] == v2
    assert not jobs.enqueue_pose_v2(db, revision)
    db.execute("SAVEPOINT damaged")
    db.execute("UPDATE luma_ai.jobs SET pose='{}' WHERE profile=%s", (v2,))
    assert jobs.pose_for_revision(db, revision)["profile"] == v1
    db.execute("ROLLBACK TO damaged")
print("PASS row lock, re-lease, source checks, replay and Web fallback")

with database() as db:
    db.execute("""INSERT INTO public.ai_deletions(id,location,frame,files,action,purged,revision)
                  SELECT gen_random_uuid(),location,frame,'{}','purge',100,revision FROM luma_ai.pose_inputs""")
    db.execute("UPDATE public.nas_groups SET state='missing'")
    jobs.expire(db, now=99 + 30 * 86400)
    assert db.execute("SELECT count(*) FROM luma_ai.jobs").fetchone() == (2,)
    jobs.expire(db, now=100 + 30 * 86400)
    assert db.execute("SELECT count(*) FROM luma_ai.jobs").fetchone() == (0,)
    db.rollback()
print("PASS 30-day retention for both profiles")

with database() as db:
    protection.exclude(db, ".", False)
    assert jobs.pose_for_revision(db, revision) is None
    assert db.execute("SELECT count(*) FROM luma_ai.jobs").fetchone() == (0,)
    db.rollback()
with database() as db:
    protection.head(db, writing=True)
    frames = "SELECT j.frame " + jobs.current(v1) + " WHERE j.profile=%s AND g.revision=%s"
    assert jobs.enqueue_rtmpose(db, revision)
    analysis_admin.update(db, "clear", frames, (v1, revision))
    assert not jobs.enqueue_pose_v2(db, revision)
    assert jobs.pose_for_revision(db, revision) is None
    assert db.execute("SELECT profile,held,pose FROM luma_ai.jobs").fetchall() == [(v1, True, None)]
    db.rollback()
with database() as db:
    epoch, _ = protection.head(db, writing=True)
    protection.advance(db, epoch, clearing=uuid.uuid4())
    assert not jobs.enqueue_pose_v2(db, revision)
    assert jobs.check(db, device, dict(profile=v2))["state"] == "disabled"
    assert jobs.submit(db, device, payload)["state"] == "stale"
    assert db.execute("SELECT count(*) FROM luma_ai.jobs").fetchone() == (0,)
print("PASS exclusion, scoped clear and revoked approval")
PY
