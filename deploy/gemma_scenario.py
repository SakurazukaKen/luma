"""Tiny Gemma workflow on an empty, Unix-only test cluster. Run via test_gemma_pg.sh."""
import asyncio
import base64
import json
import os
import subprocess
import sys
from pathlib import Path
from uuid import uuid4

from PIL import Image

scratch = Path(sys.argv[1]).resolve(strict=True)
if not os.environ.get("PGHOST", "").startswith("/") or not scratch.is_relative_to(Path("/tmp").resolve()):
    raise RuntimeError("Use a private Unix socket and a temporary test directory")
os.environ.update(WEB_ORIGINALS=str(scratch / "originals"), LUMA_JOB_ORIGINALS=str(scratch / "originals"),
                  LUMA_IO_PRESSURE=str(scratch / "io"), LUMA_GEMMA_ENCODER=str(scratch / "gemma.sock"),
                  LUMA_ENCODER=str(scratch / "query.sock"))


import analysis_admin
import devices
import ingest
import jobs
import people
import photo_sets
import protection
import ratings
from server import database
from test_gemma_semantic import GEMMA, LARGE, LAST, FIRST


def cli(*args):
    return json.loads(subprocess.check_output([sys.executable, "-B", "-s", str(Path(__file__).with_name("jobs.py")), *args]))


def call(role, op, **payload):
    response = devices.dispatch(dict(token=role, op=op, payload=payload))
    assert "result" in response, response
    return response["result"]


def panel(action, module="gemma", **fields):
    return analysis_admin.panel(dict(module=module, action=action, **fields))


root = Path(os.environ["WEB_ORIGINALS"])
root.mkdir()
for name, color in (("a", "red"), ("b", "blue")):
    Image.new("RGB", (16, 16), color).save(root / (name + ".png"))
with database() as db:
    assert db.execute("SELECT inet_server_addr() IS NULL, current_setting('listen_addresses')").fetchone() == (True, "")
    if db.execute("SELECT FROM pg_tables WHERE schemaname IN ('public','luma_ai') LIMIT 1").fetchone():
        raise RuntimeError("The temporary database must be empty")
    ingest.install(db)
    ratings.install(db)
    people.install(db)
    photo_sets.install(db)
    db.execute("""
        CREATE TABLE public.devices(id uuid DEFAULT gen_random_uuid(), name text, role text,
            revoked timestamptz, digest text, last_seen timestamptz, worker_seen timestamptz, joined_epoch bigint DEFAULT 0);
        CREATE TABLE public.web_sessions(digest text, expires timestamptz);
        INSERT INTO public.web_sessions VALUES ('session', now()+interval '1 hour');
    """)
    for role in ("worker", "mac"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)", (role,role,devices.digest(role)))
assert ingest.scan(root) and ingest.scan(root, settle=0)
assert panel("status")["state"] == "disabled"
assert cli("init-gemma", "--experimental") == dict(state="initialized")
assert cli("init-gemma", "--experimental") == dict(state="unchanged")
assert cli("status", "--module", "gemma")["waiting"] == 0
try:
    panel("status", "semantic")
    raise AssertionError("retired module is reachable")
except ValueError:
    pass
assert call("worker", "jobs.check", profile=GEMMA)["state"] == "ready"
assert call("worker", "jobs.claim", profile=GEMMA, backend="cuda")["state"] == "waiting"
assert panel("status")["total"] == 0
print("PASS independent opt-in does not enroll the gallery or accept the retired module")


def b64(raw):
    return base64.b64encode(raw).decode()


def inventory():
    policy = call("mac", "protection.sync")
    assert call("mac", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
    page = call("mac", "library.sync", policy=policy["epoch"])
    assert page["complete"]
    return dict(token=policy["token"], inventory=page["cursor"], profile=GEMMA), {
        row["location"]: row for row in page["groups"]}


auth, groups = inventory()
rev = str(groups["a"]["revision"])
prior = call("mac", "semantic.sync", **auth)
assert prior["state"] == "ok" and prior["rows"] == [] and prior["reset"]
queued = panel("enqueue", profile=GEMMA, policy="0", revisions=[rev])
assert queued["waiting"] == 1 and queued["profile"] == GEMMA
lease = call("worker", "jobs.claim", profile=GEMMA, backend="cuda", extensions=["png"])
assert lease["state"] == "leased" and lease["frame"] == groups["a"]["files"][0]["sha256"]
task = dict(profile=GEMMA, lease=lease["lease"])
assert call("worker", "jobs.input", **task, offset=0)["digest"] == lease["frame"]
assert call("worker", "jobs.submit", **task, vector=b64(FIRST + bytes(1024)))["state"] == "invalid"
for _ in range(2):
    assert call("worker", "jobs.submit", **task, vector=b64(LAST))["state"] == "accepted"
assert panel("status")["vectorBytes"] == 3072 and panel("status")["completed"] == 1
delta = call("mac", "semantic.sync", **auth, cursor=prior["cursor"])
assert not delta["reset"] and delta["rows"] == [dict(location="a", frame=lease["frame"], vector=b64(LAST))]
large = call("mac", "semantic.sync", **dict(auth, profile=LARGE), cursor=delta["cursor"])
assert large == dict(state="incompatible")
assert not call("mac", "semantic.sync", **auth, cursor=delta["cursor"])["reset"]
print("PASS the current mirror rejects a retired cursor request")


with database() as db:
    library = ratings.library(db)
def suggest(**extra):
    return call("mac", "sets.suggestions", **dict(dict(auth, library=library), **extra))
assert call("mac", "protection.check", token=auth["token"], capabilities=True)["setSuggestions"] == 1
assert suggest(manifest=True) == dict(state="ok", signatures=[])
assert suggest(manifest=True, token="stale") == dict(state="changed")
assert suggest(manifest=True, inventory="expired") == dict(state="inventory")
assert suggest(library="other", manifest=True) == dict(state="wrong-library")
key = dict(day="2026-01-02", signature="a" * 32)
def auto_result(frame):
    group = "auto:" + "e" * 32
    return dict(**key, frames=[frame], covers={group: frame}, decisions={
        frame: dict(basis="direct", setID=group, quality=0.9, representativeness=1, supportingIdentities=[])})
result = auto_result(lease["frame"])
assert suggest(**key, result=dict(result, path="secret")) == dict(state="invalid")
assert suggest(**key, result=auto_result(groups["b"]["files"][0]["sha256"])) == dict(state="inventory")
assert suggest(**key, result=result) == dict(state="ok", accepted=True)
assert suggest(**key, result=result) == dict(state="ok", result=result)
assert suggest(manifest=True)["signatures"] == [key["signature"]]
assert suggest(**key) == dict(state="ok", result=result)
with database() as db:
    assert db.execute("SELECT count(*) FROM public.photo_set_events").fetchone() == (0,)
print("PASS indexed day suggestions round-trip independently of manual decisions")


async def search(**params):
    from unittest.mock import MagicMock, AsyncMock
    import retrieval
    req = MagicMock(content_type="application/json")
    req.__getitem__.return_value = "session"
    req.clone.return_value.json = AsyncMock(return_value=params)
    return json.loads((await retrieval.search(req)).body)


# Archive sentinels: manual edits and unrelated analysis share the database.
originals = {p: p.read_bytes() for p in root.glob("*.png")}
rating = dict(id=str(uuid4()).upper(), field="rating", photo=lease["frame"], base=[], source="Mac", initial=False,
              before=dict(choices={}), after=dict(choices={"Mac": 4}))
assert call("mac", "ratings.sync", edits=[rating])["receipts"][0]["status"] == "accepted"
person = dict(id=str(uuid4()).upper(), version=str(uuid4()).upper(),
              profile=dict(cn="Example", aliases="", homepage="", notes="Manual"))
assert call("mac", "people.sync", edits=[person])["receipts"] == ["accepted"]
manual = call("mac", "people.sync")
stars = call("mac", "ratings.sync")["events"]
with database() as db:
    db.execute("ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS faces bytea")
    db.execute("ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS pose bytea")
    db.execute("INSERT INTO luma_ai.jobs(profile,frame,faces,pose) VALUES (%s,%s,%s,NULL),(%s,%s,NULL,%s)",
               (jobs.FACE_PROFILE, lease["frame"], b'{"detections":[]}', jobs.POSE_V4, lease["frame"], b'{"bodies":[]}'))

# Simulate restoring a mixed pre-upgrade snapshot. Both copies used to be
# covered by Large, only a has a current Gemma result.
for restore in range(2):
    with database() as db:
        db.execute("""
            CREATE TABLE luma_ai.inputs (LIKE luma_ai.inputs_eg2_f9972ac2_560 INCLUDING ALL);
            CREATE TABLE luma_ai.delta (location text PRIMARY KEY, seq bigserial);
            CREATE TABLE luma_ai.inputs_787800c8 (LIKE luma_ai.inputs_eg2_f9972ac2_560 INCLUDING ALL);
            CREATE TABLE luma_ai.delta_787800c8 (location text PRIMARY KEY, seq bigserial);
            INSERT INTO luma_ai.inputs_787800c8 SELECT * FROM luma_ai.inputs_eg2_f9972ac2_560;
        """)
        db.execute("INSERT INTO luma_ai.schedules(profile,approved_epoch) VALUES (%s,0)", (LARGE,))
        db.execute("INSERT INTO luma_ai.jobs(profile,frame,vector) VALUES (%s,%s,%s),(%s,'pending',NULL)",
                   (LARGE, groups["b"]["files"][0]["sha256"], FIRST + bytes(1024), LARGE))
    for _ in range(2):
        assert cli("init-gemma", "--experimental") == dict(state="unchanged")
        with database() as db:
            for name in ("inputs", "delta", "inputs_787800c8", "delta_787800c8"):
                assert db.execute("SELECT to_regclass(%s)", ("luma_ai." + name,)).fetchone() == (None,)
            assert db.execute("SELECT count(*) FROM luma_ai.jobs WHERE profile=%s", (LARGE,)).fetchone() == (0,)
            assert dict(db.execute("SELECT profile,coalesce(faces,pose) FROM luma_ai.jobs WHERE profile IN (%s,%s)",
                                   (jobs.FACE_PROFILE, jobs.POSE_V4))) == {
                jobs.FACE_PROFILE: b'{"detections":[]}', jobs.POSE_V4: b'{"bodies":[]}'}
        assert call("mac", "people.sync") == manual
        assert call("mac", "ratings.sync")["events"] == stars
        assert all(p.read_bytes() == data for p, data in originals.items())
        assert call("worker", "jobs.claim", profile=LARGE, backend="cuda")["state"] == "incompatible"
        assert call("worker", "jobs.submit", profile=LARGE, lease=lease["lease"],
                    vector=b64(FIRST + bytes(1024)))["state"] == "stale"
        assert call("worker", "jobs.claim", profile=GEMMA, backend="cuda")["state"] == "waiting"
        assert call("mac", "semantic.sync", **auth)["rows"] == delta["rows"]
        assert panel("status")["completed"] == 1
        hits = asyncio.run(search(profile=GEMMA, reference=rev))
        assert hits["coverage"] == 1 and [hit["revision"] for hit in hits["items"]] == [rev]
        assert asyncio.run(search(profile=GEMMA, pending=True))["count"] == 1
print("PASS repeated upgrade and restore leave only the Gemma result and no additional work")


def publish(authorized, *rows):
    return call("mac", "semantic.publish", **authorized, rows=list(rows))


a = dict(location="a", frame=lease["frame"], vector=b64(FIRST))
b = dict(location="b", frame=groups["b"]["files"][0]["sha256"], vector=b64(FIRST))
assert devices.dispatch(dict(token="worker", op="semantic.publish", payload=dict(auth, rows=[a]))) == {"error":"forbidden"}
assert publish(dict(auth, token="old"), b)["state"] == "changed"
assert publish(dict(auth, inventory="other"), b)["state"] == "inventory"
assert publish(auth, dict(b, frame=a["frame"]))["skipped"] == 1
assert panel("status")["total"] == 1
for _ in range(2):
    assert publish(auth, a, b) == dict(state="ok", profile=GEMMA, token=auth["token"], accepted=2, skipped=0)
    mirror = call("mac", "semantic.sync", **auth)
    current = {r["location"]: r["vector"] for r in mirror["rows"]}
    assert current == {"a":b64(LAST), "b":b64(FIRST)}
assert panel("status")["completed"] == 2
assert call("worker", "jobs.claim", profile=GEMMA, backend="cuda")["state"] == "waiting"
assert publish(auth, b)["accepted"] == 1
assert call("mac", "semantic.sync", **auth, cursor=mirror["cursor"])["rows"] == []
overview = call("mac", "jobs.overview")
assert [(t["queue"], t["frame"]) for t in overview["tasks"]] == [("gemma", a["frame"])]
print("PASS matching Mac results are insert-only, no implicit jobs or replay deltas")


# After reconnect the Mac already holds b. A lost fetch response may be
# retried without advancing the manifest or transferring b a second time.
cap = call("mac", "protection.check", token=auth["token"], capabilities=True)
assert cap.get("gemmaManifest") == 1, cap
manifest = call("mac", "semantic.sync", **auth, manifest=True, dimensions=768)
assert manifest["complete"] and manifest["reset"] and manifest["dimensions"] == 768
assert sorted(manifest["rows"], key=lambda r: r["location"]) == [
    dict(location=r["location"], frame=r["frame"]) for r in (a, b)]
fetch = dict(auth, fetch=[dict(location="a", frame=a["frame"])], dimensions=768)
for _ in range(2):
    assert call("mac", "semantic.sync", **fetch)["rows"] == [dict(a, vector=b64(LAST))]
assert call("mac", "semantic.sync", **dict(fetch, dimensions=1024))["state"] == "incompatible"
assert call("mac", "semantic.sync", **dict(fetch, profile=GEMMA.replace("-v1", "-v0")))["state"] == "incompatible"
assert call("mac", "semantic.sync", **dict(fetch, fetch=[dict(location="a", frame=b["frame"])]))["state"] == "inventory"
assert not call("mac", "semantic.sync", **auth, manifest=True, cursor=manifest["cursor"])["rows"]
assert call("worker", "jobs.claim", profile=GEMMA, backend="cuda")["state"] == "waiting"
print("PASS Gemma metadata-only reconciliation and retry of a missing vector")


# The Mac sends only eligible inventory revisions, even when a local rating
# or person correction has not reached this database yet.
query = dict(auth, dimensions=768, vector=b64(FIRST), revisions=[rev, str(groups["b"]["revision"])])
ranked = call("mac", "semantic.search", **query)
assert ranked == dict(state="ok", profile=GEMMA, token=auth["token"], dimensions=768, eligible=2, coverage=2,
                      hits=[dict(photo=b["frame"], frame=b["frame"], revision=query["revisions"][1], score=1.),
                            dict(photo=a["frame"], frame=a["frame"], revision=rev, score=0.)]), ranked
assert call("mac", "semantic.search", **dict(query, revisions=[rev]))["hits"] == ranked["hits"][1:]
for wrong in (dict(dimensions=1024), dict(version="old"), dict(profile=GEMMA.replace("-v1", "-v0"))):
    assert call("mac", "semantic.search", **dict(query, **wrong))["state"] == "incompatible"
for wrong in (dict(vector=b64(FIRST[:-4])), dict(screenshot="anything"), dict(text="雨夜")):
    assert call("mac", "semantic.search", **dict(query, **wrong))["state"] == "invalid"
assert call("mac", "semantic.search", **dict(query, token="old"))["state"] == "changed"
assert devices.dispatch(dict(token="worker", op="semantic.search", payload=query)) == {"error": "forbidden"}
print("PASS paired vector search, strict revision set, exact scores, coverage and recipe fences")


async def check_web():
    import struct
    from aiohttp import web
    import retrieval

    hits = await search(profile=GEMMA, reference=rev)
    assert hits["profile"] == GEMMA and hits["coverage"] == 2 and hits["items"][0]["revision"] == rev
    for retired in ({"profile": LARGE}, {}, {"profile": GEMMA.replace("-v1", "-v2")}):
        try:
            await search(pending=True, **retired)
            raise AssertionError("obsolete search was accepted")
        except web.HTTPBadRequest:
            pass
    assert (await search(profile=GEMMA, pending=True))["count"] == 0
    try:
        await search(profile=GEMMA, query="红发")
        raise AssertionError("missing encoder")
    except web.HTTPServiceUnavailable as error:
        assert "Gemma" in error.text

    metadata = dict(auth, dimensions=768)
    assert call("mac", "semantic.encoder", **metadata)["state"] == "disabled"
    sent = []
    async def respond(reader, writer):
        n, = struct.unpack(">I", await reader.readexactly(4))
        if n:
            sent.append(await reader.readexactly(n))
        writer.write(GEMMA.encode() + b"\n" + (FIRST if n else b""))
        await writer.drain()
        writer.close()

    text = "夕阳下回头的女生" * 32
    rgb = bytes(256 * 256 * 3)
    async with await asyncio.start_unix_server(respond, os.environ["LUMA_GEMMA_ENCODER"]):
        info = await asyncio.to_thread(call, "mac", "semantic.encoder", **metadata)
        assert info == dict(state="ok", profile=GEMMA, token=auth["token"], dimensions=768)
        assert call("mac", "semantic.encode", **metadata, screenshot="no")["state"] == "invalid"
        result = await asyncio.to_thread(call, "mac", "semantic.encode", **metadata, text="雨夜")
        assert result == dict(info, vector=b64(FIRST)) and sent == ["雨夜".encode()]
        sent.clear()
        page = await search(profile=GEMMA, query=text)
        assert page["items"][0]["revision"] == str(groups["b"]["revision"]) and page["coverage"] == 2
        try:
            await search(profile=GEMMA, screenshot=b64(rgb))
            raise AssertionError("temporary pixels were accepted")
        except web.HTTPBadRequest:
            pass
    assert sent == [text.encode()]
    print("PASS paired text fallback, Web reference queries, rejected pixels and missing weights")


asyncio.run(check_web())


def release_handover():
    # An isolated prior release, never offered to clients as a model.
    # Exercise the new release with the actual bundled Gemma profile.
    from unittest.mock import patch
    from aiohttp import web
    import job_results

    prior = GEMMA.replace("-v1", "-v0")
    suffix = "eg2_earlier_test"
    with database() as db:
        db.execute(f"""
            CREATE TABLE luma_ai.inputs_{suffix} (LIKE luma_ai.inputs_eg2_f9972ac2_560 INCLUDING ALL);
            INSERT INTO luma_ai.inputs_{suffix} SELECT * FROM luma_ai.inputs_eg2_f9972ac2_560;
            CREATE TABLE luma_ai.delta_{suffix}(location text PRIMARY KEY, seq bigserial)
        """)
        db.execute("INSERT INTO luma_ai.schedules(profile,approved_epoch) VALUES (%s,0)", (prior,))
        db.execute(f"""INSERT INTO luma_ai.jobs(profile,frame,vector)
                       SELECT %s,frame,%s FROM luma_ai.inputs_{suffix}""", (prior, LAST))
        db.execute("UPDATE luma_ai.jobs SET vector=NULL WHERE profile=%s AND frame=%s", (GEMMA, b["frame"]))

    with patch.object(job_results, "GEMMA_PREDECESSOR", (prior, suffix)):
        # Computation is available, but neither search nor mirroring can expose
        # a partial replacement. The deployment runs its previous reader until promotion.
        assert call("worker", "jobs.check", profile=GEMMA)["state"] == "ready"
        assert call("mac", "semantic.sync", **auth)["state"] == "disabled"
        try:
            asyncio.run(search(profile=GEMMA, reference=rev))
            raise AssertionError("partial release became searchable")
        except web.HTTPServiceUnavailable:
            pass
        with database() as db:
            assert jobs.promote_gemma(db)["state"] == "incomplete"
            # A missing input cannot be hidden by equal vector counts.
            db.execute("UPDATE luma_ai.jobs SET vector=%s WHERE profile=%s AND frame=%s", (FIRST, GEMMA, b["frame"]))
            db.execute("UPDATE luma_ai.inputs_eg2_f9972ac2_560 SET revision=revision+100 WHERE location='b'")
        with database() as db:
            assert jobs.promote_gemma(db)["state"] == "incomplete"
            assert db.execute("SELECT count(*) FROM luma_ai.jobs WHERE profile=%s", (prior,)).fetchone() == (2,)
            db.execute("UPDATE luma_ai.inputs_eg2_f9972ac2_560 SET revision=revision-100 WHERE location='b'")
        with database() as db:
            db.execute("UPDATE luma_ai.jobs SET vector=%s WHERE profile=%s AND frame=%s",
                       (FIRST + bytes(1024), GEMMA, b["frame"]))
            assert jobs.promote_gemma(db)["state"] == "incomplete"
            db.execute("UPDATE luma_ai.jobs SET vector=%s WHERE profile=%s AND frame=%s", (FIRST, GEMMA, b["frame"]))
        with database() as db:
            assert jobs.promote_gemma(db)["state"] == "activated"
        with database() as db:
            assert jobs.promote_gemma(db)["state"] == "unchanged"
            assert db.execute("SELECT to_regclass(%s)", ("luma_ai.inputs_" + suffix,)).fetchone() == (None,)
        assert call("mac", "semantic.sync", **auth)["state"] == "ok"
        assert call("mac", "semantic.sync", **dict(auth, profile=prior))["state"] == "incompatible"
        hits = asyncio.run(search(profile=GEMMA, reference=rev))
        assert hits["coverage"] == 2 and hits["items"][0]["revision"] == rev
        print("PASS separate Gemma releases, full coverage barrier, atomic activation and retirement")


assert cli("promote-gemma", "--experimental") == dict(state="unchanged")
release_handover()

assert panel("clear", profile=GEMMA, revisions=[rev], policy="0")["held"] == 1
assert publish(auth, a)["state"] == "changed"
assert call("mac", "protection.sync").get("invalidGemma") == {a["frame"]: 1}
auth, _ = inventory()
assert publish(auth, a)["skipped"] == 1
assert panel("status")["completed"] == 1
# A newly verified duplicate of b has never been enrolled in a queue.
# Reuse the result on the second copy before invalidating the first.
(root / "copy").mkdir()
(root / "copy/other.png").write_bytes((root / "b.png").read_bytes())
assert ingest.scan(root) and ingest.scan(root, settle=0)
auth, _ = inventory()
def available(authorization):
    page = call("mac", "semantic.sync", **authorization, manifest=True, dimensions=768)
    return {r["location"]: r["frame"] for r in page["rows"] if "frame" in r}

assert available(auth) == {"b":b["frame"], "copy/other":b["frame"]}
assert call("worker", "jobs.claim", profile=GEMMA, backend="cuda")["state"] == "waiting"
Image.new("RGB", (16, 16), "green").save(root / "b.png")
assert publish(auth, b)["skipped"] == 1
assert ingest.scan(root) and ingest.scan(root, settle=0)
assert publish(auth, b)["state"] == "inventory"
auth, _ = inventory()
assert available(auth) == {"copy/other":b["frame"]}
with database() as db:
    protection.exclude(db, "copy", False)
assert call("mac", "semantic.sync", **auth, fetch=[dict(location="copy/other", frame=b["frame"])])["state"] == "changed"
auth, _ = inventory()
assert available(auth) == {}
assert publish(auth, dict(b, location="copy/other"))["skipped"] == 1
with database() as db:
    protection.exclude(db, "copy", True)
auth, _ = inventory()
assert available(auth) == {}
print("PASS verified duplicate reuses Gemma, final exclusion invalidates stale requests and restored coverage")
# Soft-deleting the only permitted copy also invalidates the vector.
# A verified restore of that path must not resurrect the old result.
auth, latest = inventory()
fresh = dict(b, frame=latest["b"]["files"][0]["sha256"])
assert publish(auth, fresh)["accepted"] == 1
removal = dict(id=str(uuid4()), location="b", frame=fresh["frame"], action="soft", files=["b.png"])
call("mac", "protection.sync", records=[removal])
assert publish(auth, fresh)["state"] == "changed"
call("mac", "protection.sync", records=[dict(removal, action="restore")])
# A Mac can miss both actions. Its old inventory must still be fenced.
history = call("mac", "protection.sync").get("restored", [])
assert [(r["location"], r["frame"], r["revision"]) for r in history] == [
    ("b", fresh["frame"], latest["b"]["revision"])]
assert ingest.scan(root) and ingest.scan(root, settle=0)
auth, _ = inventory()
assert available(auth) == {}
print("PASS restoring the last deleted copy never republishes a stale Gemma vector")
with database() as db:
    protection.exclude(db, ".", False)
auth, _ = inventory()
assert publish(auth, a, b)["skipped"] == 2
assert not any("vector" in row for row in call("mac", "semantic.sync", **auth)["rows"])
call("mac", "protection.clear", id=str(uuid4()))
auth, _ = inventory()
assert publish(auth, a)["state"] == "disabled"
assert panel("status")["state"] == "disabled"
print("PASS clear, changed files, stale inventory, exclusions and authorization reset")
