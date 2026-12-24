"""sh deploy/test_gemma_pg.sh backfill — disposable paired library and real worker requests."""
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import sys
import time
import uuid
from unittest.mock import patch

from PIL import Image

import analysis_admin
import devices
import ingest
import jobs
import rated_jobs
import ratings
from server import database
from test_gemma_semantic import GEMMA, FIRST


scratch = Path(sys.argv[1]).resolve(strict=True)
if (scratch.parent != Path("/tmp").resolve() or Path(os.environ["PGHOST"]).resolve() != scratch
        or any(os.getenv(name) for name in ("PGHOSTADDR", "PGSERVICE"))):
    raise RuntimeError("Expected private scratch directory and socket")
root, local = scratch / "originals", scratch / "Mac"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(scratch / "io"))
root.mkdir()
local.mkdir()


def call(who, op, **fields):
    response = devices.dispatch(dict(token=who, op=op, payload=fields))
    assert "result" in response, response
    return response["result"]


def inventory():
    policy = call("owner", "protection.sync")
    assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
    page = call("owner", "library.sync", policy=policy["epoch"])
    assert page["complete"]
    return dict(token=policy["token"], inventory=page["cursor"], profile=GEMMA), {
        row["location"]: row for row in page["groups"]}


def claim(worker="win", formats=("png",)):
    return call(worker, "jobs.claim", profile=GEMMA, backend="mac" if worker == "apple" else "cuda",
                extensions=list(formats))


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
    for who in ("owner", "apple", "win"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (who, "mac" if who == "owner" else "worker", devices.digest(who)))
    jobs.install(db, GEMMA)

for n in range(3000):
    Image.new("RGB", (4, 4), (n // 256, n % 256, 70)).save(local / f"{n:04}.png")
assert ingest.scan(root)
auth, groups = inventory()
assert not groups and jobs.auto_enqueue() == "ok"
assert "backfillPaused" not in call("owner", "jobs.rated")
assert call("owner", "jobs.overview")["tasks"] == [] and not any(root.iterdir())
assert claim()["state"] == claim("apple")["state"] == "waiting"
print("PASS 3,000 local originals, no uploads, no waits, no Mac or remote leases")


def copy(number, complete=False):
    name = f"{number:04}.png"
    source = (local / name).read_bytes()
    (root / name).write_bytes(source)
    sidecar = f"{number:04}.xmp"
    (root / sidecar).write_bytes(b"edits")
    receipt = root / (".luma-transfer-" + hashlib.sha256(name[:-4].encode()).hexdigest()[:32])
    digests = {p: base64.b64encode(hashlib.sha256((root / p).read_bytes()).digest()).decode()
               for p in (name, sidecar)}
    receipt.write_text(json.dumps(dict(complete=complete, sha256=digests)))
    return digests[name]


# Interrupt the second group in the same folder, after its image but before
# the sidecar has passed readback. Earlier groups must already be eligible.
os.environ["LUMA_GEMMA_AUTO_ENQUEUE"] = "experimental"
if os.getenv("MODE") == "pipeline":
    frames = {copy(n, True) for n in range(40)}
    assert ingest.scan(root, automatic=True)
    with database() as db:
        db.execute("UPDATE luma_ai.schedules SET mode='full' WHERE profile=%s", (GEMMA,))
    request = dict(profile=GEMMA, backend="cuda", extensions=["png"], direct="smb-v1", batch=4, pipeline=16)
    seen = set()
    for count in (16, 16, 8):
        lead = call("win", "jobs.claim", **request)
        assert lead.get("pipeline") == 16 and len(lead["batch"]) == count - 1, lead
        for item in [lead, *lead["batch"]]:
            assert item["frame"] in frames - seen and item["copyKey"]
            seen.add(item["frame"])
            receipt = dict(size=item["direct"]["size"], digest=item["frame"])
            reply = call("win", "jobs.submit", profile=GEMMA, lease=item["lease"], batch=True,
                         vector=base64.b64encode(FIRST).decode(), direct=receipt)
            assert reply["state"] == "accepted", reply
    assert seen == frames and call("win", "jobs.claim", **request)["state"] == "waiting"
    print("PASS full-speed Gemma backfill, 40 individual results in three claims")
    import dispatch_jobs
    with database() as db:
        jobs.install(db, jobs.FACE_PROFILE)
        inputs = jobs.eligible_inputs(db, db.execute(jobs.changed(jobs.FACE_PROFILE)).fetchall(), set())
        target, = db.execute("SELECT id FROM public.devices WHERE name='win'").fetchone()
        assert dispatch_jobs.schedule(db, jobs.FACE_PROFILE, inputs[:10], target) == 10
        assert dispatch_jobs.schedule(db, jobs.FACE_PROFILE, inputs[10:11], target) == 1
        jobs.prioritize_inputs(db, inputs[20:21], jobs.FACE_PROFILE)
        jobs.scheduler.prioritize(db, jobs.FACE_PROFILE)
        assert db.execute("SELECT count(*) FROM luma_ai.jobs WHERE focus AND priority=%s",
                          (jobs.scheduler.SINGLE_SHOT,)).fetchone()[0] == 2
    with database() as db:
        assert dispatch_jobs.schedule(db, jobs.FACE_PROFILE, inputs[11:20], None, folder=True) == 9
    request["profile"] = jobs.FACE_PROFILE
    web = call("apple", "jobs.claim", **dict(request, backend="mac"))
    assert web["frame"] == inputs[20][3] and web["batch"] == []
    single = call("win", "jobs.claim", **request)
    assert single["frame"] == inputs[10][3] and single["batch"] == []
    manual = call("win", "jobs.claim", **request)
    assert manual["pipeline"] == 4 and len(manual["batch"]) == 3, manual
    assert all(j["manual"] and j["frame"] in {row[3] for row in inputs[:10]} for j in [manual, *manual["batch"]])
    folder = call("apple", "jobs.claim", **dict(request, backend="mac"))
    assert len(folder["batch"]) == 3
    assert all(j["frame"] in {row[3] for row in inputs[11:20]} for j in [folder, *folder["batch"]])
    print("PASS focused single shot ahead of assigned work and independent folder batches")
    sys.exit(0)

if os.getenv("MODE") == "nodes":
    apple, win = [call(who, "status")["id"] for who in ("apple", "win")]
    with database() as db:
        jobs.install(db, jobs.FACE_PROFILE)
    auth, _ = inventory()
    assert call("win", "jobs.demand", capabilities=[
        dict(profile=p, backend="cuda", extensions=["png"]) for p in (GEMMA, jobs.FACE_PROFILE)
    ])["state"] == "waiting"

    def routing():
        return call("owner", "jobs.overview")["routing"]

    def nodes():
        return {row["id"]: row for row in routing()["nodes"]}

    report = nodes()
    assert set(report) == {apple, win}
    assert all(row["online"] and row["seen"] and not row["paused"] for row in report.values())
    assert report[apple]["models"] == ["gemma"] and set(report[win]["models"]) == {"gemma", "face"}
    assert routing()["preferred"] == {} and set(routing()["modules"]) == {"face", "gemma"}
    frame = copy(0, True)
    assert ingest.scan(root, automatic=True)
    auth, _ = inventory()
    lease = claim("apple")
    assert lease["frame"] == frame
    active, = call("owner", "jobs.overview")["tasks"]
    assert active["device"] == apple and active["frame"] == frame and active["state"] == "active"

    def finish(who, lease):
        task = dict(profile=GEMMA, lease=lease["lease"])
        assert call(who, "jobs.input", **task, offset=0)["digest"] == lease["frame"]
        assert call(who, "jobs.submit", **task, vector=base64.b64encode(FIRST).decode())["state"] == "accepted"

    finish("apple", lease)
    report = nodes()
    assert report[apple]["recent"] == 1 and report[apple]["seconds"] > 0 and report[win]["recent"] == 0
    print("PASS separate worker inventory, current frame, model support and recent throughput")

    def change(action, node, queue="gemma", expected="ok"):
        response = call("owner", "jobs.control", policy=call("owner", "jobs.overview")["policy"],
                        queue=queue, action=action, node=node)
        assert response["state"] == expected, response

    change("prefer", apple, "face", "invalid")
    change("prefer", call("owner", "status")["id"], expected="invalid")
    change("prefer", win, "face")
    change("prefer", apple)
    assert routing()["preferred"] == {"gemma": apple, "face": win}
    frames = {copy(n, True) for n in (1, 2)}
    assert ingest.scan(root, automatic=True)
    auth, _ = inventory()
    assert claim()["state"] == "waiting"
    a = claim("apple")
    b = claim()
    assert {a["frame"], b["frame"]} == frames and claim()["state"] == "waiting"
    finish("apple", a)
    finish("win", b)
    change("prefer", win)
    assert routing()["preferred"]["gemma"] == win
    print("PASS preferred node gets first lease, busy node yields another photo to compatible peer")

    change("pause", win, "node")
    with database() as db:
        jobs.scheduler.upgrade(db)
    assert nodes()[win]["paused"] and not nodes()[apple]["paused"]
    assert claim()["state"] == "paused"
    auth, groups = inventory()
    scope = dict(token=auth["token"], inventory=auth["inventory"], module="gemma",
                 revisions=[str(next(iter(groups.values()))["revision"])])
    status = call("owner", "jobs.status", **scope)
    assert next(n for n in status["dispatchNodes"] if n["id"] == win)["pressure"] == "manual"
    assert call("owner", "jobs.enqueue", **scope, target=win, profile=GEMMA,
                policy=status["policy"])["state"] == "unavailable"
    assert call("win", "jobs.check", profile=GEMMA)["state"] == "paused"
    assert call("apple", "jobs.check", profile=GEMMA)["state"] == "ready"
    assert call("win", "jobs.demand", capabilities=[
        dict(profile=p, backend="cuda", extensions=["png"]) for p in (GEMMA, jobs.FACE_PROFILE)
    ])["state"] == "paused"
    def add(number):
        frame = copy(number, True)
        assert ingest.scan(root, automatic=True)
        inventory()
        return frame

    frame = add(3)
    lease = claim("apple")
    assert lease["frame"] == frame
    finish("apple", lease)
    change("resume", win, "node")
    assert not nodes()[win]["paused"]
    frame = add(4)
    assert claim("apple")["state"] == "waiting"
    lease = claim()
    assert lease["frame"] == frame
    change("pause", win, "node")
    task = dict(profile=GEMMA, lease=lease["lease"])
    assert call("win", "jobs.input", **task, offset=0)["digest"] == frame
    assert call("win", "jobs.submit", **task, batch=True,
                vector=base64.b64encode(FIRST).decode()) == dict(state="accepted", paused=True)
    change("resume", win, "node")
    print("PASS node hold survives restart, requests batch stop, leaves peer handling new work")

    # Stop heartbeats and advance only the worker expiry threshold.
    frame = add(5)
    with patch.object(jobs.scheduler, "WORKER_TTL", 0):
        old = nodes()[win]
        assert not old["online"] and old["seen"] and routing()["preferred"]["gemma"] == win
        lease = claim("apple")
        assert lease["frame"] == frame
    assert claim()["state"] == "waiting" and nodes()[win]["online"]
    finish("apple", lease)
    frame = add(6)
    assert claim("apple")["state"] == "waiting"
    assert claim(formats=("jpg",))["state"] == "waiting"
    lease = claim("apple")
    assert lease["frame"] == frame
    finish("apple", lease)
    change("prefer", None)
    assert routing()["preferred"] == {"face": win}
    assert len(call("owner", "semantic.sync", **inventory()[0], manifest=True)["rows"]) == 7
    print("PASS offline takeover, reconnect, incompatible file format and return to automatic")
    assert claim()["state"] == "waiting"
    change("prefer", win)
    pending = copy(7, False)
    blocked = copy(9, True)
    marker = root / (".luma-transfer-" + hashlib.sha256(b"0009").hexdigest()[:32])
    marker.write_text(json.dumps(dict(json.loads(marker.read_text()), aiExcluded=True)))
    assert ingest.scan(root, automatic=True)
    inventory()
    assert claim()["state"] == "waiting"
    call("owner", "jobs.selection", active=True)
    frame = add(8)
    assert claim()["state"] == "waiting"
    states = {t["frame"]: t["state"] for t in call("owner", "jobs.overview")["tasks"]}
    assert states[frame] == "selection" and pending not in states and blocked not in states
    print("PASS AI exclusion, pending original and browsing block the preferred node")
    sys.exit()

if os.getenv("MODE") == "tasks":
    def control(action, queue="gemma", **fields):
        status = call("owner", "jobs.overview")
        response = call("owner", "jobs.control", policy=status["policy"], action=action, queue=queue, **fields)
        assert response["state"] == "ok", response
        return response

    assert devices.dispatch(dict(token="win", op="jobs.control", payload={})) == {"error": "forbidden"}
    control("pause")
    control("pause", "all")
    frames = [copy(n, True) for n in range(2)]
    assert ingest.scan(root, automatic=True)
    auth, groups = inventory()
    assert claim()["state"] == claim("apple")["state"] == "paused"
    control("resume", "all")
    with database() as db:
        jobs.scheduler.upgrade(db)
    assert claim()["state"] == claim("apple")["state"] == "paused"
    overview = call("owner", "jobs.overview")
    assert overview["paused"] == ["gemma"] and [r["state"] for r in overview["tasks"]] == ["held"] * 2
    control("pause", frames=frames[:1])
    control("resume")
    lease = claim()
    assert lease["frame"] == frames[1] and claim("apple")["state"] == "waiting"
    print("PASS independent Gemma and single-frame holds survive global resume and restart on both nodes")
    def submit(lease):
        task = dict(profile=GEMMA, lease=lease["lease"])
        assert call("win", "jobs.input", **task, offset=0)["digest"] == lease["frame"]
        return call("win", "jobs.submit", **task, batch=True, vector=base64.b64encode(FIRST).decode())

    control("pause", "all")
    assert submit(lease) == dict(state="accepted", paused=True)
    control("resume", "all")
    control("resume", frames=frames[:1])
    for attempt in range(3):
        retry = claim()
        assert retry["frame"] == frames[0]
        failure = call("win", "jobs.fail", profile=GEMMA, lease=retry["lease"], reason="decode")
        assert failure["state"] == ("retry" if attempt < 2 else "failed")
    assert claim("apple")["state"] == "waiting"
    failed = [t for t in call("owner", "jobs.overview")["tasks"] if t["state"] == "failed"]
    assert len(failed) == 1 and failed[0]["reason"] == "decode"
    assert control("retry", frames=frames)["changed"] == 1
    retry = claim()
    assert retry["frame"] == frames[0] and submit(retry)["state"] == "accepted"
    assert control("retry")["changed"] == 0 and claim()["state"] == "waiting"
    assert control("history")["changed"] == 2 and not call("owner", "jobs.overview")["tasks"]
    assert jobs.auto_enqueue() == "ok" and claim()["state"] == "waiting"
    assert len(call("owner", "semantic.sync", **auth, manifest=True)["rows"]) == 2
    print("PASS only the failed photo retried, preserved both results after clearing history")
    assert control("missing")["changed"] == 0 and claim()["state"] == "waiting"
    assert control("rerun", frames=[frames[0]])["changed"] == 1
    redo = claim()
    assert redo["frame"] == frames[0] and claim()["state"] == "waiting"
    assert len(call("owner", "semantic.sync", **auth, manifest=True)["rows"]) == 2
    assert submit(redo)["state"] == "accepted"
    assert control("clear", frames=[frames[0]])["changed"] == 1
    auth, _ = inventory()
    assert [r["frame"] for r in call("owner", "semantic.sync", **auth, manifest=True)["rows"] if "frame" in r] == [frames[1]]
    assert control("missing")["changed"] == 1
    redo = claim()
    assert redo["frame"] == frames[0] and submit(redo)["state"] == "accepted"
    assert claim()["state"] == "waiting"
    print("PASS reanalysis keeps existing vector until success, advanced clear and selective refill")
    del os.environ["LUMA_GEMMA_AUTO_ENQUEUE"]
    new = copy(8, True)
    assert ingest.scan(root)
    auth, _ = inventory()
    assert claim()["state"] == "waiting"
    assert control("missing")["changed"] == 1
    assert control("missing")["changed"] == 0
    fill = claim()
    assert fill["frame"] == new and submit(fill)["state"] == "accepted"
    assert claim()["state"] == "waiting"
    print("PASS fill only newly verified originals that had no request")
    import face_groups
    with database() as db:
        jobs.install(db, jobs.FACE_PROFILE)
    auth, _ = inventory()
    control("pause", "cluster")
    assert call("owner", "jobs.early", module="face", token=auth["token"], frames=frames[:1])["state"] == "ok"
    lease = call("win", "jobs.claim", profile=jobs.FACE_PROFILE, backend="cuda", extensions=["png"])
    task = dict(profile=jobs.FACE_PROFILE, lease=lease["lease"])
    assert call("win", "jobs.input", **task, offset=0)["digest"] == frames[0]
    with Image.open(root / "0000.png") as image:
        faces = dict(width=4, height=4, digest=base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode(),
                     detections=[])
    assert call("win", "jobs.submit", **task, faces=faces)["state"] == "accepted"
    def cluster():
        face_groups.advance()
        return [r["state"] for r in call("owner", "jobs.overview")["tasks"] if r["queue"] == "cluster"]
    assert cluster() == ["held"]
    assert control("history", "face")["changed"] == 0 and cluster() == ["held"]
    control("pause", "face")
    control("resume", "cluster")
    assert [r["state"] for r in call("owner", "jobs.overview")["tasks"] if r["queue"] == "cluster"] == ["waiting"]
    assert cluster() == ["completed"]
    print("PASS holding clustering allows detection to finish and defers its index")
    sys.exit()

copy(0)
copy(1, True)
first = copy(2, True)
open_file = os.open


class Interrupted(Exception):
    pass


def interrupt(name, *args, **kwargs):
    if name == "0001.xmp":
        raise Interrupted
    return open_file(name, *args, **kwargs)


with patch("os.open", interrupt):
    try:
        ingest.scan(root, automatic=True)
    except Interrupted:
        pass
    else:
        raise AssertionError("Did not reach the second readback")
assert [task["frame"] for task in call("owner", "jobs.overview")["tasks"]] == [first]
print("PASS only the complete group is eligible before the adjacent sidecar has passed readback")

# The organizer parks an already queued group before changing paths.
# Neither worker may claim it or consume a retry. Its request remains live.
marker = root / (".luma-transfer-" + hashlib.sha256(b"0002").hexdigest()[:32])
published = marker.read_bytes()
marker.write_text(json.dumps(dict(files=["0002.png", "0002.xmp"], complete=False,
                                  sha256={}, attempt=str(uuid.uuid4()))))
assert claim()["state"] == claim("apple")["state"] == "waiting"
marker.write_bytes(published)
assert [task["frame"] for task in call("owner", "jobs.overview")["tasks"]] == [first]
print("PASS pending path change parks an already queued group on both workers")

start = call("owner", "jobs.rated")
assert start["backfillPaused"] is False
pause = analysis_admin.panel(dict(action="rated", backfillPaused=True, policy=start["policy"]))
assert pause["backfillPaused"] and not pause["paused"]
assert call("owner", "jobs.rated", backfillPaused=False, policy=start["policy"])["state"] == "stale"
assert claim()["state"] == claim("apple")["state"] == "waiting"
assert call("owner", "jobs.overview")["tasks"][0]["state"] == "held"
assert jobs.auto_enqueue() == "manual"
assert ingest.scan(root, automatic=True)
assert len(call("owner", "jobs.overview")["tasks"]) == 1
global_pause = call("owner", "jobs.rated", paused=True, policy=pause["policy"])
assert claim()["state"] == "paused"
resume = call("owner", "jobs.rated", paused=False, policy=global_pause["policy"])
assert resume["backfillPaused"] and claim()["state"] == "waiting"
print("PASS separate pause survives a global pause and blocks both enqueue and dispatch")

# Ordinary backup continues while inference is paused. The Mac can publish
# already computed results immediately, including a previously queued frame.
frames = [copy(n, True) for n in range(100)]
assert ingest.scan(root)
auth, groups = inventory()
assert len(groups) == 100 and len(list(root.glob("*.png"))) == 100
vector = base64.b64encode(FIRST).decode()
rows = [dict(location=f"{n:04}", frame=frame, vector=vector) for n, frame in enumerate(frames[:80])]
assert call("owner", "semantic.publish", **auth, rows=rows)["accepted"] == 80
assert not call("owner", "jobs.rated", backfillPaused=False, policy=resume["policy"])["backfillPaused"]
with ThreadPoolExecutor(3) as pool:
    scans = [pool.submit(jobs.auto_enqueue) for _ in range(3)]
    assert [run.result() for run in scans] == ["ok"] * 3
tasks = call("owner", "jobs.overview")["tasks"]
assert len(tasks) == 20 and {row["queue"] for row in tasks} == {"gemma"}
assert {row["frame"] for row in tasks} == set(frames[80:])
assert claim(formats=["jpg"])["state"] == "waiting"
print("PASS 100 verified groups, 80 reused, only 20 claimable after concurrent scans")

# Yield while a paired Mac exchanges existing vectors. Its manifest alone
# does not grant a worker any authority to open originals.
assert call("owner", "semantic.sync", **auth, manifest=True, exchanging=True)["state"] == "ok"
assert claim()["state"] == "waiting"
assert call("owner", "semantic.sync", **auth, exchanging=False)["state"] == "ok"
print("PASS an active Gemma vector exchange has priority over whole-library backfill")


def rate(frame, historical):
    edit = dict(id=str(uuid.uuid4()).upper(), field="rating", photo=frame, base=[], initial=historical,
                source="Mac", before=dict(choices={}), after=dict(choices={"Mac": 4}))
    assert call("owner", "ratings.sync", edits=[edit])["receipts"][0]["status"] == "accepted"
    assert not rated_jobs.advance()


rate(frames[99], True)
rate(frames[98], False)
with patch("time.time", return_value=time.time() - 150) as clock:
    call("owner", "jobs.selection", active=True)
    assert claim()["state"] == claim("apple")["state"] == "waiting"
    assert call("owner", "jobs.early", module="gemma", frames=[frames[97]], token=auth["token"])["state"] == "ok"
    urgent = claim()
    assert urgent["manual"] and urgent["frame"] == frames[97]
    assert claim()["state"] == "waiting"
    clock.return_value += 121
    leased = [urgent, claim(), claim()]
    assert [row["frame"] for row in leased] == [frames[97], frames[98], frames[99]]
    leased.extend(claim() for _ in range(17))
    assert {row["frame"] for row in leased} == set(frames[80:])
    assert jobs.auto_enqueue() == "ok"
    assert claim()["state"] == claim("apple")["state"] == "waiting"
for row in leased:
    task = dict(profile=GEMMA, lease=row["lease"])
    assert call("win", "jobs.input", **task, offset=0)["digest"] == row["frame"]
    assert call("win", "jobs.submit", **task, vector=vector)["state"] == "accepted"
assert jobs.auto_enqueue() == "ok"
assert claim()["state"] == claim("apple")["state"] == "waiting"
assert len(call("owner", "semantic.sync", **auth, manifest=True)["rows"]) == 100
print("PASS manual, new stars, historical stars then backfill. Only 20 Gemma leases, 2,900 skipped")

blocked = copy(100, True)
marker = root / (".luma-transfer-" + hashlib.sha256(b"0100").hexdigest()[:32])
marker.write_text(json.dumps(dict(json.loads(marker.read_text()), aiExcluded=True)))
partial = copy(101)
(root / "not-yet-verified.png").write_bytes((local / "0102.png").read_bytes())
assert ingest.scan(root, automatic=True)
assert jobs.auto_enqueue() == "ok"
assert claim()["state"] == claim("apple")["state"] == "waiting"
assert not any(task["frame"] in (blocked, partial) for task in call("owner", "jobs.overview")["tasks"])
print("PASS AI-excluded receipt, pending transfer and filename alone cannot authorize a job")
