"""Native face results on an empty throwaway Unix-only PG cluster. Synthetic pixels only."""
import base64
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import uuid
import zlib

import analysis_admin
import devices
import ingest
import jobs
import people
import protection
import rated_jobs
import ratings
import scheduler
from server import database


if len(sys.argv) != 2:
    raise SystemExit("Usage: face_scenario.py /tmp/test")
tmp = Path(sys.argv[1]).resolve(strict=True)
host = os.environ.get("PGHOST", "")
if (not host.startswith("/") or "," in host or os.getenv("PGHOSTADDR") or os.getenv("PGSERVICE")
        or not tmp.is_relative_to(Path("/tmp").resolve()) or tmp == Path("/tmp").resolve()):
    raise RuntimeError("Use a private Unix socket and a fresh scratch directory")
root = tmp / "originals"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(tmp / "io"))
os.environ.pop("LUMA_SURFACE_SOCKET", None)
OLD_FACE = "face/YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
FACE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
ALL = (jobs.PROFILE, jobs.GEMMA_PROFILE, jobs.POSE_V4, FACE)


def cli(*args):
    command = [sys.executable, "-B", "-s", str(Path(__file__).with_name("jobs.py")), *args]
    return json.loads(subprocess.check_output(command))


def call(who, op, **payload):
    response = devices.dispatch(dict(token=who, op=op, payload=payload))
    assert "result" in response, response
    return response["result"]


def inventory():
    policy = call("owner", "protection.sync")
    assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
    page = call("owner", "library.sync", policy=policy["epoch"])
    assert page["complete"]
    return (dict(token=policy["token"], inventory=page["cursor"]),
            {item["location"]: str(item["revision"]) for item in page["groups"]})


def panel(action, **options):
    return analysis_admin.panel(dict(module="face", profile=FACE, action=action, **options))


def read(*names, **changes):
    payload = dict(auth, profile=FACE, revisions=[rev[name] for name in names])
    return call("owner", "faces.read", **dict(payload, **changes))


def cap(who, profile=FACE):
    return dict(profile=profile, backend="mac" if who == "apple" else "cuda", extensions=["jpg", "jpeg", "png"])


def demand(who, profiles=ALL):
    return call(who, "jobs.demand", capabilities=[cap(who, p) for p in profiles])


def digest(data):
    return base64.b64encode(hashlib.sha256(data).digest()).decode()


def rgb(n):
    return bytes((n, 17, 32))


def pixel(n):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\0" + rgb(n))) + chunk(b"IEND", b""))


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
    for who in ("apple", "win", "owner", "other"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (who, "mac" if who in ("owner", "other") else "worker", devices.digest(who)))
root.mkdir()
(root / "private").mkdir()
for name, n in (("a", 1), ("copy", 1), ("private/a", 1), ("b", 2), ("c", 3)):
    (root / (name + ".png")).write_bytes(pixel(n))
(root / "unsupported.nef").write_bytes(b"synthetic RAW")
assert ingest.scan(root) and ingest.scan(root, settle=0)
with database() as db:
    protection.exclude(db, "private", False)

auth, rev = inventory()
assert read("a") == dict(state="disabled")
assert demand("win") == dict(state="disabled")
assert cli("init-face", "--experimental") == dict(state="initialized")
assert cli("init-face", "--experimental") == dict(state="unchanged")
assert cli("status", "--module", "face")["waiting"] == 0
assert cli("status", "--module", "gemma") == dict(state="disabled")
assert panel("status")["total"] == 0 and read("a")["rows"] == []
assert cli("init-gemma", "--experimental") == dict(state="initialized")
assert demand("win") == demand("apple") == dict(state="waiting")
assert call("win", "jobs.claim", **dict(cap("win"), extensions=["nef"])) == dict(state="incompatible")
assert demand("win") == dict(state="waiting")
assert devices.dispatch(dict(token="win", op="faces.read", payload={})) == {"error": "forbidden"}
assert read("a", token="old") == dict(state="changed")
assert read("a", inventory="old") == dict(state="inventory")
assert read("a", "private/a") == dict(state="stale")
assert call("owner", "semantic.sync", **auth, profile=FACE) == dict(state="incompatible")
print("PASS separate face approval, no bulk enrollment, Mac-only current policy and inventory")

win = call("win", "status")["id"]
request = dict(auth, module="face", profile=FACE, policy=panel("status")["policy"], target=win)
assert call("owner", "jobs.enqueue", **request, revisions=[rev["unsupported"]]) == dict(state="unsupported")
assert call("owner", "jobs.enqueue", **request, revisions=[rev["private/a"]]) == dict(state="stale")
queued = call("owner", "jobs.enqueue", **request, revisions=[rev["a"]])
assert queued["tasks"][0]["state"] == "waiting" and queued["tasks"][0]["target"] == win
assert demand("apple") == dict(state="waiting")
assert panel("configure", mode="paused", start=0, end=0)["schedule"]["paused"]
assert cli("init-face", "--experimental") == dict(state="unchanged")
assert demand("win", (FACE,)) == dict(state="paused")
assert call("win", "jobs.claim", **cap("win")) == dict(state="paused")
assert not panel("configure", mode="balanced", start=0, end=0)["schedule"]["paused"]
assert demand("win", ALL[:-1]) == dict(state="waiting")
assert demand("win") == dict(state="ready", profile=FACE, surface=False)
lease = call("win", "jobs.claim", **cap("win"))
assert lease["state"] == "leased" and lease["frame"] == digest(pixel(1))
ticket = dict(profile=FACE, lease=lease["lease"])
assert call("apple", "jobs.input", **ticket, offset=0) == dict(state="stale")
part = call("win", "jobs.input", **ticket, offset=0)
assert base64.b64decode(part["data"]) == pixel(1)
assert read("a")["rows"] == []
print("PASS named worker, per-module pause, older reports and scoped input")

face = dict(box=[.1, .2, .5, .6], eyes=[[.25, .32], [.35, .32]], confidence=.97,
            vector=[-.6, .8] + [0.] * 510)
result = dict(width=1, height=1, digest=digest(rgb(1)), detections=[face])
empty = dict(width=1, height=1, digest=digest(rgb(2)), detections=[])
for bad in (dict(result, detections=[dict(face, model="guessed")]), dict(result, digest="invalid"),
            dict(result, detections=[dict(face, vector=[0.] * 512)]),
            dict(result, detections=[dict(face, vector=[1.] + [0.] * 127)])):
    assert call("win", "jobs.submit", **ticket, faces=bad) == dict(state="invalid")
assert call("apple", "jobs.submit", **ticket, faces=result) == dict(state="stale")
for _ in range(2):
    assert call("win", "jobs.submit", **ticket, faces=result) == dict(state="accepted")
assert call("win", "jobs.submit", **ticket, faces=empty) == dict(state="stale")
first = dict(revision=rev["a"], frame=digest(pixel(1)), faces=result)
assert read("a", "copy") == dict(state="ok", profile=FACE, token=auth["token"], rows=[first])
assert call("other", "faces.read", **auth, profile=FACE, revisions=[rev["a"]]) == dict(state="changed")
other = call("other", "protection.sync")
assert call("other", "protection.ack", token=other["token"], epoch=other["epoch"])["accepted"]
assert call("other", "faces.read", **auth, profile=FACE, revisions=[rev["a"]]) == dict(state="inventory")
status = panel("status", revisions=[rev["a"]])
assert status["completed"] == 1 and status["resultBytes"] > 0
assert all(word not in json.dumps(status) for word in ('"faces"', '"detections"', '"vector"', '"vectorBytes"'))
assert call("owner", "semantic.sync", **auth, profile=jobs.GEMMA_PROFILE)["rows"] == []
print("PASS strict observations, immutable replay, unreviewed duplicate hidden, no Web or semantic descriptors")

assert panel("dispatch", revisions=[rev["b"]], policy=status["policy"], target=None)["tasks"][0]["state"] == "waiting"
assert demand("apple") == dict(state="ready", profile=FACE, surface=False)
mac_task = dict(profile=FACE, lease=call("apple", "jobs.claim", **cap("apple"))["lease"])
assert call("apple", "jobs.input", **mac_task, offset=0)["digest"] == digest(pixel(2))
assert call("apple", "jobs.submit", **mac_task, faces=empty) == dict(state="accepted")
second = dict(revision=rev["b"], frame=digest(pixel(2)), faces=empty)
assert read("b", "c", "a")["rows"] == [second, first]
assert panel("clear", revisions=[rev["b"]])["held"] == 1
assert read("b") == dict(state="changed")
auth, rev = inventory()
assert read("b", "a")["rows"] == [first]
assert demand("apple") == dict(state="waiting")
assert panel("rebuild", revisions=[rev["b"]])["waiting"] == 1
retry = dict(profile=FACE, lease=call("apple", "jobs.claim", **cap("apple"))["lease"])
assert call("apple", "jobs.input", **retry, offset=0)["state"] == "ok"
print("PASS empty detections complete, requested order, scoped clear and rebuild")

# Synthetic v1 archive. Preserve the core journal and a completed, unrelated AI job.
photo = digest(pixel(1))
rating = dict(id=str(uuid.uuid4()).upper(), field="rating", photo=photo, base=[], source="Mac", initial=False,
              before=dict(choices={}), after=dict(choices={"Mac": 4}))
assert call("owner", "ratings.sync", edits=[rating])["receipts"][0]["status"] == "accepted"
model = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
             profile=dict(cn="Example", aliases="", homepage="", notes="Manual"))
character = dict(id="one", name="Example", type="角色")
assert call("owner", "cos.sync", entries=[character])["accepted"]
sample = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(), person=dict(
    model=model["id"], frame=photo, box=face["box"], representative=True, role="primary",
    session="test", look="test", cos=dict(character="one", work="", costume="")))
assert call("owner", "people.sync", edits=[model, sample])["receipts"] == ["accepted", "accepted"]
before = call("owner", "people.sync")
assert len(before["events"]) == 2
gemma = jobs.GEMMA_PROFILE
request = dict(auth, module="face", profile=FACE, policy=panel("status")["policy"], target=win)
assert call("owner", "jobs.enqueue", **dict(request, module="gemma", profile=gemma, target=None),
            revisions=[rev["a"]])["state"] == "ok"
g = call("win", "jobs.claim", **cap("win", gemma))
vector = struct.pack("<f", 1.) + bytes(jobs.VECTORS[gemma].size - 4)
assert call("win", "jobs.submit", profile=gemma, lease=g["lease"],
            vector=base64.b64encode(vector).decode()) == dict(state="accepted")
assert panel("dispatch", revisions=[rev["c"]], policy=panel("status")["policy"], target=None)["state"] == "ok"
assert panel("hold", revisions=[rev["c"]])["held"] == 1
assert panel("configure", mode="paused", start=1, end=1)["schedule"]["paused"]
legacy = dict(result, detections=[dict(face, vector=[1.] + [0.] * 127)])
with database() as db:
    db.execute("UPDATE luma_ai.jobs SET faces=%s WHERE profile=%s AND frame=%s",
               (json.dumps(legacy).encode(), FACE, photo))
    for table in ("jobs", "schedules", "capabilities"):
        db.execute(f"UPDATE luma_ai.{table} SET profile=%s WHERE profile=%s", (OLD_FACE, FACE))
    db.execute("UPDATE luma_ai.rated_queue SET models=ARRAY[%s,%s], journal=(SELECT max(revision) "
               "FROM public.rating_events)", (OLD_FACE, gemma))
    assert db.execute("SELECT 1 FROM luma_ai.capabilities WHERE profile=%s", (OLD_FACE,)).fetchone()
assert read("a") == dict(state="disabled")
assert read("a", profile=OLD_FACE) == dict(state="incompatible")
assert call("win", "jobs.check", profile=OLD_FACE) == dict(state="incompatible")
assert call("win", "jobs.claim", **cap("win", OLD_FACE)) == dict(state="incompatible")
assert demand("win", (*ALL[:-1], OLD_FACE)) == dict(state="incompatible")
assert call("owner", "jobs.enqueue", **dict(request, profile=OLD_FACE), revisions=[rev["a"]]) == dict(state="invalid")
assert call("apple", "jobs.submit", **dict(retry, profile=OLD_FACE), faces=legacy) == dict(state="stale")
with database() as db:
    # Check both startup upgrade and a direct CLI upgrade against the same old snapshot.
    scheduler.upgrade(db)
    scheduler.upgrade(db)
    assert not jobs.approved(db, FACE)
    assert not db.execute("SELECT 1 FROM luma_ai.jobs WHERE faces IS NOT NULL").fetchone()
    db.rollback()
assert cli("init-face", "--experimental") == dict(state="initialized")
assert cli("init-face", "--experimental") == dict(state="unchanged")
with database() as db:
    scheduler.upgrade(db)
    for table in ("jobs", "schedules", "capabilities"):
        assert not db.execute(f"SELECT 1 FROM luma_ai.{table} WHERE profile=%s", (OLD_FACE,)).fetchone()
    assert not db.execute("SELECT 1 FROM luma_ai.jobs WHERE faces IS NOT NULL").fetchone()
    assert db.execute("SELECT vector FROM luma_ai.jobs WHERE profile=%s", (gemma,)).fetchone() == (vector,)
    assert db.execute("SELECT 1 FROM luma_ai.capabilities WHERE profile=%s", (gemma,)).fetchone()
assert call("owner", "people.sync") == before and call("owner", "cos.sync")["entries"] == [character]
assert call("apple", "jobs.input", **retry, offset=0) == dict(state="stale")
assert read("a", "copy", "b", "c") == dict(state="ok", profile=FACE, token=auth["token"], rows=[])
assert panel("status")["schedule"]["paused"]
assert panel("status", revisions=[rev["b"]])["waiting"] == 1
assert panel("status", revisions=[rev["c"]])["held"] == 1
assert panel("status", revisions=[rev["a"]])["total"] == 0
assert not rated_jobs.advance()
assert panel("status", revisions=[rev["a"]])["waiting"] == 1
assert not panel("configure", mode="balanced", start=0, end=0)["schedule"]["paused"]
assert panel("hold", revisions=[rev["b"]])["held"] == 1
assert demand("win", [FACE]) == dict(state="ready", profile=FACE, surface=False)
fresh = call("win", "jobs.claim", **cap("win"))
assert fresh["frame"] == photo
ticket = dict(profile=FACE, lease=fresh["lease"])
assert call("win", "jobs.input", **ticket, offset=0)["state"] == "ok"
assert call("win", "jobs.submit", **ticket, faces=legacy) == dict(state="invalid")
assert call("win", "jobs.submit", **ticket, faces=result) == dict(state="accepted")
assert cli("init-face", "--experimental") == dict(state="unchanged")
assert read("a")["rows"] == [first]
# An explicit hold survives a later exclusion. Resume both test requests so
# the next scenario exercises exclusion of a real, current v2 lease.
assert panel("resume", revisions=[rev["b"]])["waiting"] == 1
retry = dict(profile=FACE, lease=call("apple", "jobs.claim", **cap("apple"))["lease"])
assert call("apple", "jobs.input", **retry, offset=0)["digest"] == digest(pixel(2))
assert panel("resume", revisions=[rev["c"]])["waiting"] == 1
print("PASS v1 upgrade drops descriptors and leases, preserves controls, ratings, people, samples, roles and Gemma")

# Even before the next scan, a silently replaced original cannot return its old descriptors.
(root / "a.png").write_bytes(pixel(4) + b"changed")
assert read("a") == dict(state="stale")
with database() as db:
    protection.exclude(db, ".", False)
assert read("a") == dict(state="changed")
assert call("apple", "jobs.submit", **retry, faces=empty) == dict(state="stale")
auth, rev = inventory()
assert read("a") == dict(state="stale")
assert panel("status")["total"] == 0
with database() as db:
    protection.exclude(db, ".", True)
auth, rev = inventory()
assert read("a", "b")["rows"] == []
state = panel("dispatch", revisions=[rev["c"]], policy=panel("status")["policy"], target=None)["tasks"][0]["state"]
assert state == "waiting", state
call("owner", "protection.clear", id=str(uuid.uuid4()))
auth, rev = inventory()
assert read("c") == dict(state="disabled")
assert call("win", "jobs.check", profile=FACE) == dict(state="disabled")
assert cli("init-face", "--experimental") == dict(state="initialized")
assert panel("status")["total"] == 0
print("PASS changed files, exclusion, lease revocation and full cleanup without automatic reapproval")
