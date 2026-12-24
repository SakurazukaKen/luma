"""Explicit cross-device analysis. Run only on an empty throwaway Unix-only PG cluster."""
import base64
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import zlib

import analysis_admin
import devices
import ingest
import jobs
import protection
import ratings
import scheduler
import surface_store
from server import database

tmp = Path(sys.argv[1]).resolve(strict=True)
if (not os.environ.get("PGHOST", "").startswith("/") or
        not tmp.is_relative_to(Path("/tmp").resolve()) or tmp == Path("/tmp").resolve()):
    raise RuntimeError("Use a private Unix socket and fresh scratch directory")
root = tmp / "originals"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(tmp / "io"))
os.environ.pop("LUMA_SURFACE_SOCKET", None)
GEMMA, SAM = jobs.GEMMA_PROFILE, jobs.POSE_V4
legacy = Path(sys.argv[2]).resolve(strict=True) if len(sys.argv) > 2 else None


def old_queue(op):
    """Optional real v40 deploy directory. Use its imports and only this synthetic PG cluster."""
    cmd = """
import json,sys,psycopg
import jobs,scheduler
from server import database
op = sys.argv[1]
with database() as db:
    worker, = db.execute("SELECT id::text FROM public.devices WHERE name=%s",
                         ("apple" if op == "blocked" else "win",)).fetchone()
    payload = dict(profile=jobs.GEMMA_PROFILE,
                   backend="cuda",extensions=["png"])
    if op == "install":
        for profile in jobs.PROFILES.values():
            jobs.install(db, profile)
        assert jobs.claim(db, worker, payload)["state"] == "waiting"
        scheduler.configure(db, jobs.GEMMA_PROFILE, dict(mode="eco", start=8, end=8, node=worker, sample=3))
        row = db.execute("SELECT location,revision,photo,files FROM public.nas_groups WHERE location='prior'").fetchone()
        jobs.prioritize_inputs(db, jobs.eligible_inputs(db, [row], jobs.exclusions(db)), jobs.GEMMA_PROFILE)
    try:
        result = jobs.claim(db, worker, payload)
    except psycopg.errors.CheckViolation as error:
        assert error.diag.constraint_name == "job_target_lease"
        db.rollback()
        result = dict(state="blocked")
    print(json.dumps(result))
"""
    return json.loads(subprocess.check_output([sys.executable, "-B", "-s", "-c", cmd, op], cwd=legacy))


def call(who, op, **payload):
    reply = devices.dispatch(dict(token=who, op=op, payload=payload))
    assert "result" in reply, reply
    return reply["result"]


def panel(action, module="gemma", **payload):
    return analysis_admin.panel(dict(action=action, module=module, **payload))


def caps(who, profile):
    item = dict(profile=profile, backend="mac" if who == "apple" else "cuda", extensions=["jpg", "png"])
    if profile == SAM:
        item["surface"] = True
    return item


def demand(who, *profiles, pressure=""):
    return call(who, "jobs.demand", capabilities=[caps(who, p) for p in profiles], pressure=pressure)


def claim(who, profile, pressure=""):
    return call(who, "jobs.claim", **caps(who, profile), pressure=pressure)


def pixel(n):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes((0, n, 42, 255)))) + chunk(b"IEND", b""))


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
    for who in ("apple", "win", "owner"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (who, "mac" if who == "owner" else "worker", devices.digest(who)))

assert demand("apple", GEMMA)["state"] == "disabled"
assert devices.dispatch(dict(token="owner", op="jobs.demand", payload={})) == {"error":"forbidden"}
assert devices.dispatch(dict(token="win", op="jobs.enqueue", payload={})) == {"error":"forbidden"}
root.mkdir()
for name in ("a", "b", "c", "d", "prior", "earlier"):
    (root / (name + ".png")).write_bytes(pixel(ord(name[0])))
(root / "raw.nef").write_bytes(b"synthetic RAW")
(root / "pair.nef").write_bytes(b"paired RAW")
(root / "pair.JPG").write_bytes(pixel(11))
(root / "page.tiff").write_bytes(pixel(12))
(root / "copy.png").write_bytes((root / "a.png").read_bytes())
(root / "private").mkdir()
(root / "private" / "same.png").write_bytes((root / "a.png").read_bytes())
assert ingest.scan(root) and ingest.scan(root, settle=0)
with database() as db:
    protection.exclude(db, "private", False)
if legacy:
    pending = old_queue("install")
    assert pending["state"] == "leased"
    with database() as db:
        before = scheduler.read(db, GEMMA)
        approval = protection.head(db, writing=True)
        # Mirror both startup migrations, including the v40 camera table.
        for _ in range(2):
            scheduler.upgrade(db)
            surface_store.upgrade(db)
        assert before == scheduler.read(db, GEMMA) and before["sample"] == 2 and before["mode"] == "eco"
        assert approval == protection.head(db)
    assert analysis_admin.panel(dict(action="rated"))["state"] == "ok"
    ticket = dict(profile=GEMMA, lease=pending["lease"])
    assert call("win", "jobs.input", **ticket, offset=0)["state"] == "ok"
    assert call("win", "jobs.submit", **ticket,
                vector=base64.b64encode(struct.pack("<f",1.) + bytes(3068)).decode())["state"] == "accepted"
    assert panel("status", "gemma")["completed"] == 1
    with database() as db:
        scheduler.configure(db, GEMMA, dict(mode="balanced", start=0, end=0, node=None, sample=None))
    print("PASS v40 upgrade preserves permission, active lease, profile choice, mode, hours and quota")
else:
    with database() as db:
        for profile in jobs.PROFILES.values():
            jobs.install(db, profile)


def inventory():
    policy = call("owner", "protection.sync")
    assert call("owner", "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
    page = call("owner", "library.sync", policy=policy["epoch"])
    assert page["complete"]
    return (dict(token=policy["token"], inventory=page["cursor"]),
            {item["location"]: str(item["revision"]) for item in page["groups"]})


auth, rev = inventory()
apple = call("apple", "status")["id"]
win = call("win", "status")["id"]
all_models = GEMMA, SAM
assert demand("win", *all_models) == {"state":"waiting"}
assert demand("apple", *all_models, pressure="editing") == {"state":"paused"}
assert panel("status")["total"] == int(bool(legacy))
assert claim("apple", GEMMA, "editing") == {"state":"paused"}
assert demand("apple", *all_models) == {"state":"waiting"}
review = panel("status", revisions=[rev["a"]])
assert {n["id"] for n in review["nodes"] if n["online"] and n["compatible"]} == {apple, win}
request = dict(profile=GEMMA, policy=review["policy"], revisions=[rev["a"]])
assert panel("enqueue", **request)["waiting"] == 1
for _ in range(3):
    assert demand("win", *all_models) == dict(state="ready", profile=GEMMA, surface=False)
assert panel("status")["active"] == 0
initial = claim("apple", GEMMA)
assert initial["state"] == "leased"
assert demand("win", *all_models) == {"state":"waiting"}
assert claim("win", GEMMA)["state"] == "waiting"
print("PASS capability reporting without enrollment, leases, input or duplicate work")


def mac(module, *keys, **options):
    selection = dict(auth, module=module, revisions=[rev[k] for k in keys])
    if options:
        selection.update(options)
    return call("owner", "jobs.enqueue" if "target" in selection else "jobs.status", **selection)


def dispatch(module, *keys, target):
    revisions = [rev[k] for k in keys]
    review = panel("status", module, revisions=revisions)
    return panel("dispatch", module, profile=review["dispatchProfile"], policy=review["policy"],
                 revisions=revisions, target=target)


review = mac("gemma", "a", "b", "copy")
assert review["state"] == "ok"
assert [task["state"] for task in review["tasks"]] == ["active", "missing", "missing"]
assert review["tasks"][0]["device"] == apple
assert mac("gemma", "a", token="old") == dict(state="changed")
assert mac("gemma", "a", inventory="old") == dict(state="inventory")
assert mac("gemma", "private/same") == dict(state="stale")
write = dict(profile=GEMMA, policy=review["policy"], target=win)
assert mac("gemma", "b", "private/same", **write) == dict(state="stale")
assert mac("gemma", "b", **dict(write, policy="-1")) == dict(state="stale")
assert mac("gemma", "b", **dict(write, target=call("owner", "status")["id"])) == dict(state="unavailable")
assert mac("gemma", "b")["tasks"][0]["state"] == "missing"
if legacy:
    assert dispatch("gemma", "earlier", target=None)["tasks"][0]["state"] == "waiting"
    prior = old_queue("automatic")
    assert prior["state"] == "leased"
    assert call("win", "jobs.submit", profile=GEMMA, lease=prior["lease"],
                vector=base64.b64encode(struct.pack("<f",1.) + bytes(3068)).decode())["state"] == "accepted"
b = mac("gemma", "b", **write)
assert b["tasks"][0]["target"] == win and b["tasks"][0]["state"] == "waiting"
if legacy:
    assert old_queue("blocked") == dict(state="blocked")
    # The old service may not find a retired schedule, and its Large data
    # is never allowed to enter the current queue after restart.
    assert call("win", "jobs.check", profile="semantic/Siglip2-787800c8-sRGB2560-v1")["state"] == "incompatible"
assert mac("gemma", "a", **write)["tasks"][0] == review["tasks"][0]  # live, immutable
c = dispatch("gemma", "c", target=apple)
assert c["tasks"][0]["target"] == apple and c["tasks"][0]["state"] == "waiting"
assert dispatch("gemma", "copy", target=win)["tasks"][0]["device"] == apple
assert panel("status")["total"] == 3 + 2 * int(bool(legacy))
print("PASS device-bound approved revisions, active lease preserved, explicit Web and Mac routes")


def vector(who, lease):
    profile = lease["profile"]
    unit = struct.pack("<f", 1.) + bytes(jobs.VECTORS[profile].size - 4)
    return call(who, "jobs.submit", profile=profile, lease=lease["lease"],
                vector=base64.b64encode(unit).decode())["state"]


def configure(module, *, node=None, mode="balanced", **fields):
    return panel("configure", module, profile=jobs.PROFILES[module], mode=mode,
                 start=0, end=0, node=node, **fields)["schedule"]


assert vector("apple", initial) == "accepted"
assert mac("gemma", "a", "copy")["tasks"][1]["state"] == "completed"
assert configure("gemma", node=win)["node"] == win
assert demand("apple", *all_models) == dict(state="ready", profile=GEMMA, surface=False)
for _ in range(3):
    cold = claim("win", GEMMA)
    assert cold["state"] == "leased"
    assert call("win", "jobs.fail", profile=GEMMA, lease=cold["lease"],
                reason="interrupted", pressure="unavailable")["state"] == "retry"
    assert not any(n["online"] for n in mac("gemma", "b")["dispatchNodes"] if n["id"] == win)
    assert claim("apple", GEMMA, "editing")["state"] == "paused"
    assert demand("win", *all_models)["profile"] == GEMMA
assert demand("apple", *all_models)["profile"] == GEMMA
named = claim("win", GEMMA)
assert named["state"] == "leased"
assert claim("win", GEMMA)["state"] == "waiting"
assert mac("gemma", "b", **dict(write, target=apple))["tasks"][0]["device"] == win
part = call("win", "jobs.input", profile=GEMMA, lease=named["lease"], offset=0)
assert base64.b64decode(part["data"]) == pixel(ord("b"))
task, = panel("status", revisions=[rev["b"]])["tasks"]
assert task["transferred"] == task["inputBytes"] == len(pixel(ord("b"))) and task["target"] == win
assert vector("win", named) == "accepted"
for _ in range(4):
    lease = claim("apple", GEMMA)
    assert lease["state"] == "leased"
    assert call("apple", "jobs.fail", profile=GEMMA, lease=lease["lease"],
                reason="interrupted", pressure="editing")["state"] == "retry"
    assert demand("apple", *all_models, pressure="editing") == dict(state="paused")
    assert claim("win", GEMMA) == dict(state="waiting")  # strict even while Apple is editing
    task, = mac("gemma", "c")["tasks"]
    assert task["state"] == "waiting" and task["target"] == apple
    assert demand("apple", *all_models)["state"] == "ready"
assert dispatch("gemma", "c", target=None)["tasks"][0]["target"] is None
assert claim("apple", GEMMA) == dict(state="waiting")  # profile preference applies again
takeover = claim("win", GEMMA)
assert takeover["frame"] == lease["frame"] and takeover["lease"] != lease["lease"]
assert vector("apple", lease) == "stale"
assert vector("win", takeover) == "accepted"
assert panel("status")["completed"] == 3 + 2 * int(bool(legacy))
print("PASS named jobs override profile preference, editing four times costs no failures, progress and handover")

configure("gemma")
assert dispatch("gemma", "d", target=None)["tasks"][0]["state"] == "waiting"
assert dispatch("pose", "b", target=apple)["tasks"][0]["state"] == "waiting"
assert demand("apple", *all_models) == dict(state="ready", profile=SAM, surface=False)
assert demand("win", *all_models) == dict(state="ready", profile=GEMMA, surface=False)
assert claim("win", SAM) == dict(state="waiting")
assert claim("apple", jobs.POSE_PROFILE) == dict(state="waiting")  # permission anchor only
assert demand("apple", *all_models, pressure="battery") == dict(state="paused")
assert demand("win", *all_models, pressure="manual") == dict(state="paused")
assert demand("win", pressure="manual") == dict(state="paused")
assert not any(n["online"] for n in mac("pose", "b")["dispatchNodes"] if n["id"] == win)
assert demand("win", GEMMA)["profile"] == GEMMA
assert not any(n["online"] for n in mac("pose", "b")["dispatchNodes"] if n["id"] == win)
assert dispatch("pose", "a", target=win) == dict(state="unavailable")
assert demand("apple", *all_models)["profile"] == SAM
assert demand("win", *all_models)["profile"] == GEMMA
configure("gemma", mode="paused")
assert demand("win", GEMMA) == dict(state="paused")
configure("gemma", sample=1)
(tmp / "io").write_text("some avg10=30.0 avg60=0.0\n")
assert demand("win", *all_models) == dict(state="paused")
(tmp / "io").write_text("some avg10=0.0 avg60=0.0\n")
assert demand("win", *all_models)["profile"] == GEMMA
assert panel("status", "gemma")["schedule"]["sample"] == 1
with ThreadPoolExecutor(max_workers=2) as pool:
    rivals = dict(zip(("win", "apple"), pool.map(lambda who: claim(who, GEMMA), ("win", "apple"))))
assert sorted(value["state"] for value in rivals.values()) == ["leased", "paused"]
winner, = [key for key, value in rivals.items() if value["state"] == "leased"]
assert vector(winner, rivals[winner]) == "accepted"
assert panel("status", "gemma")["schedule"]["sample"] == 0
assert mac("gemma", "d")["tasks"][0]["device"] == (win if winner == "win" else apple)
print("PASS v4 priority without Vision, withdrawn capability, battery, stop, disk, quota and two concurrent workers")

sam = claim("apple", SAM)
assert sam["state"] == "leased" and sam["surfaceSession"] is True
assert claim("win", SAM) == dict(state="waiting")
assert dispatch("pose", "b", target=win)["tasks"][0]["device"] == apple
assert mac("pose", "b")["tasks"][0]["target"] == apple
assert call("apple", "jobs.input", profile=SAM, lease=sam["lease"], offset=0)["state"] == "ok"
pose = dict(width=1, height=1, bodies=[], digest=base64.b64encode(bytes(32)).decode())
assert call("apple", "jobs.submit", profile=SAM, lease=sam["lease"], pose=pose, focal35=35)["state"] == "accepted"
assert mac("pose", "b")["tasks"][0]["state"] == "completed"
assert demand("apple", *all_models) == dict(state="waiting")
assert dispatch("pose", "a", target=None)["tasks"][0]["state"] == "waiting"
assert claim("win", SAM)["state"] == "leased"
assert dispatch("gemma", "raw", target=None) == dict(state="unsupported")
assert mac("gemma", "raw")["tasks"][0]["state"] == "missing"
assert dispatch("gemma", "pair", "page", target=None)["state"] == "ok"
assert call("apple", "jobs.claim", profile="semantic/Siglip2-787800c8-sRGB2560-v1", backend="mac")["state"] == "incompatible"
print("PASS unpaired RAW rejected, Gemma paired JPEG/TIFF retained")

# Folder actions use the protection token, never a list of untrusted paths.
day = "2025/2025-06-28"
assert devices.dispatch(dict(token="win", op="folder.ai", payload={})) == {"error":"forbidden"}


def folder(action, path=day, **extra):
    return call("owner", "folder.ai", **dict(auth, action=action, folder=path, **extra))


auth, rev = inventory()
assert folder("exclude", day + "/private", inventory="") == dict(state="ok")
assert folder("include", day + "/private") == dict(state="changed")
auth, rev = inventory()
assert folder("exclude", day + "/private") == dict(state="ok")
assert folder("include", day + "/private/nested") == dict(state="parent")
assert folder("exclude", day + "/private/nested") == dict(state="ok")
auth, rev = inventory()
assert day + "/private/nested" in call("owner", "protection.sync")["folders"]
assert folder("analyze", day + "/private", modules=["face"]) == dict(state="excluded")
(root / day / "private").mkdir(parents=True)
(root / day / "more").mkdir()
(root / (day + "-other")).mkdir()
for n in range(101):
    (root / day / f"{n}.png").write_bytes(pixel(130 + n))
(root / day / "more" / "copy.png").write_bytes(pixel(130))
(root / day / "more" / "included.png").write_bytes(pixel(231))
(root / day / "private" / "excluded.png").write_bytes(pixel(232))
(root / day / "unsupported.nef").write_bytes(b"unpaired raw")
(root / (day + "-other") / "outside.png").write_bytes(pixel(233))
assert ingest.scan(root) and ingest.scan(root, settle=0)
modules = ["gemma", "pose", "face"]
assert folder("analyze", modules=modules) == dict(state="inventory")
auth, rev = inventory()
assert folder("analyze", modules=modules) == dict(state="ok", counts=dict.fromkeys(modules, 102), disabled=[])
assert folder("analyze", modules=modules) == dict(state="ok", counts=dict.fromkeys(modules, 0), disabled=[])
with database() as db:
    for profile in (GEMMA, SAM, jobs.FACE_PROFILE):
        copies = db.execute(f"""
            SELECT count(*), count(DISTINCT frame) FROM {jobs.INPUTS[profile]} WHERE starts_with(location,'2025/')
        """).fetchone()
        assert copies == (103, 102), copies
assert folder("exclude") == dict(state="ok")
auth, rev = inventory()
assert folder("analyze", modules=modules) == dict(state="excluded")
with database() as db:
    for profile in (GEMMA, SAM, jobs.FACE_PROFILE):
        assert not db.execute(f"SELECT 1 FROM {jobs.INPUTS[profile]} WHERE starts_with(location,'2025/')").fetchone()
assert folder("include") == dict(state="ok")
auth, rev = inventory()
assert folder("include") == dict(state="ok")
assert folder("analyze", day + "/private", modules=["gemma"]) == dict(state="excluded")
assert folder("analyze", modules=["gemma"])["counts"] == {"gemma":102}
print("PASS folder rules and unrated analysis across 100+ frames, nested exclusions, duplicates and stale snapshots")

with database() as db:
    protection.exclude(db, ".", False)
assert mac("pose", "b") == dict(state="changed")
assert demand("win", *all_models) == dict(state="waiting")
assert panel("status", "pose", revisions=[rev["a"]])["tasks"] == []
print("PASS SAM hit on paired Mac worker, automatic Windows lease and immediate revocation on exclusion")
