#!/bin/sh
# Test the admin CLI against a disposable, socket-only cluster. No image files.
set -eu
cd "$(dirname "$0")"
exec env -i PATH="$PATH" /bin/sh -eu <<'SH'
umask 077
root=$(mktemp -d /private/tmp/luma-init-pose.XXXXXXXX)
export HOME="$root" TMPDIR="$root" CFFIXED_USER_HOME="$root" PGHOST="$root"
export PGUSER=luma PGDATABASE=luma LUMA_IO_PRESSURE="$root/io" LUMA_JOB_ORIGINALS="$root/absent"
initdb -D "$root/db" -U postgres --auth-local=trust --auth-host=reject -E UTF8 --no-locale >/dev/null
pg_ctl -D "$root/db" -o "-k $root -h ''" -l "$root/log" -w start
trap 'pg_ctl -D "$root/db" -m fast -w stop && rm -rf "$root"' EXIT
test "$(psql -XAt -U postgres -d postgres -c 'SHOW data_directory')" = "$root/db"
psql -Xq -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
python3 -B -s - <<'PY'
import json
import subprocess
import sys
import uuid

import analysis_admin
import ingest
import jobs
import protection
import ratings
from server import database


def cli(*args):
    return json.loads(subprocess.check_output([sys.executable, "-B", "-s", "jobs.py", *args]))


def refused():
    result = subprocess.run([sys.executable, "-B", "-s", "jobs.py", *init], capture_output=True)
    assert result.returncode == 2 and b"error:" in result.stderr and not result.stdout, result
    assert analysis_admin.panel(single)["state"] == "disabled"


with database() as db:
    ingest.install(db)
    ratings.install(db)
    db.execute("""
        CREATE TABLE public.devices(id uuid, name text, role text, revoked timestamptz);
        INSERT INTO public.nas_volume(singleton,online) VALUES (true,true);
        INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo)
            VALUES ('sample','ready','{}',0,'[{"path":"sample.jpg","sha256":"image"}]','image');
    """)

init = ("init-pose", "--experimental")
single = dict(module="pose", action="status", revisions=["1"])
refused()  # No existing Large enrollment.
assert cli("enqueue", "--experimental")["waiting"] == 1
with database() as db:
    db.execute("UPDATE luma_ai.approval SET token=gen_random_uuid()")
refused()
with database() as db:
    db.execute("UPDATE luma_ai.approval SET token=%s", (protection.head(db)[1],))
    db.execute("ALTER TABLE luma_ai.capabilities RENAME COLUMN seen TO legacy_seen")
refused()
with database() as db:
    db.execute("ALTER TABLE luma_ai.capabilities RENAME COLUMN legacy_seen TO seen")
print("PASS no activation without current permissions and module-scoped reports")
with database() as db:
    db.execute("INSERT INTO luma_ai.jobs(profile,frame) VALUES (%s,'orphan')", (jobs.POSE_V4,))
refused()
with database() as db:
    assert db.execute("DELETE FROM luma_ai.jobs WHERE profile=%s", (jobs.POSE_V4,)).rowcount == 1
print("PASS an orphaned CUDA task cannot gain permission")
assert analysis_admin.panel(single)["state"] == "disabled"
assert cli(*init) == {"state": "initialized"}
status = analysis_admin.panel(single)
assert status["state"] == "ok" and status["missing"] == 1 and status["total"] == 0
assert cli("status", "--module", "pose")["waiting"] == 0
with database() as db:
    assert db.execute("SELECT profile FROM luma_ai.jobs").fetchall() == [(jobs.PROFILE,)]
    assert not db.execute("SELECT FROM luma_ai.pose_inputs").fetchall()
print("PASS first pose setup, no tasks or registered copies")
with database() as db:
    db.execute("UPDATE luma_ai.schedules SET mode='paused',sample=2")
    protection.exclude(db, "hidden", False)
    epoch = protection.epoch(db)
assert cli(*init) == {"state": "unchanged"}
assert analysis_admin.panel(single)["schedule"]["paused"]
with database() as db:
    assert protection.epoch(db) == epoch and jobs.exclusions(db) == {"hidden"}
    assert db.execute("SELECT mode,sample,approved_epoch FROM luma_ai.schedules").fetchall() == [
        ("paused", 2, 0), ("paused", 2, 0)]
print("PASS repeat setup preserves existing policy, approval, sample and pause")
with database() as db:
    protection.advance(db, protection.head(db, writing=True)[0], clearing=uuid.uuid4())
refused()
assert cli("enqueue", "--experimental")["waiting"] == 1
refused()
print("PASS full clear keeps pose disabled even after Large reapproval")
with database() as db:
    db.execute("DELETE FROM luma_ai.schedules WHERE profile=%s", (jobs.POSE_PROFILE,))
    db.execute("INSERT INTO luma_ai.pose_inputs VALUES ('sample','{.}',1,'image')")
refused()
print("PASS detached pose inputs stay disabled")
PY
SH
