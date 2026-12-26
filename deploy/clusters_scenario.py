"""On an empty Unix-only test PG with schema luma_ai. Synthetic pixels and face observations only."""
import base64
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import struct
import sys
import uuid
import zlib

from PIL import Image

import analysis_admin
import devices
import face_groups
import face_regroup
import gallery
import ingest
import jobs
import people
import protection
import ratings
import renditions
from unittest.mock import patch
from server import database


if len(sys.argv) != 2:
    raise SystemExit("Usage: clusters_scenario.py /tmp/test")
tmp = Path(sys.argv[1]).resolve(strict=True)
host = os.environ.get("PGHOST", "")
if (not host.startswith("/") or "," in host or os.getenv("PGHOSTADDR") or os.getenv("PGSERVICE")
        or not tmp.is_relative_to(Path("/tmp").resolve()) or tmp == Path("/tmp").resolve()):
    raise RuntimeError("Use a private Unix socket and a fresh scratch directory")
root = tmp / "originals"
os.environ.update(LUMA_JOB_ORIGINALS=str(root), LUMA_IO_PRESSURE=str(tmp / "io"))
os.environ.pop("LUMA_SURFACE_SOCKET", None)
FACE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"


def digest(data):
    return base64.b64encode(hashlib.sha256(data).digest()).decode()


def rgb(n):
    return bytes((n, 17, 32))


def pixel(n):
    def chunk(name, data):
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\0" + rgb(n))) + chunk(b"IEND", b""))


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


def mac(action="list", **payload):
    return call("owner", "faces.groups", **dict(auth, action=action, **payload))


def web(action="list", **payload):
    with database() as db:
        return face_groups.request(db, dict(action=action, **payload))


def maintain(**options):
    with database() as db:
        return face_groups.consolidate(db, **options)


def panel(action, *names, **options):
    if names:
        options["revisions"] = [rev[name] for name in names]
    return analysis_admin.panel(dict(module="face", profile=FACE, action=action, **options))


def face(axis, x):
    return dict(box=[x, .1, x+.2, .6], eyes=[], confidence=.97, vector=[float(i == axis) for i in range(512)])


def submit(name, *detections):
    assert panel("dispatch", name, policy=panel("status")["policy"], target=None)["state"] == "ok"
    lease = call("worker", "jobs.claim", profile=FACE, backend="mac", extensions=["jpg", "jpeg", "png"])
    assert lease["state"] == "leased" and lease["frame"] == digest(pixel(images[name])), lease
    ticket = dict(profile=FACE, lease=lease["lease"])
    assert call("worker", "jobs.input", **ticket, offset=0)["digest"] == lease["frame"]
    result = dict(width=1, height=1, digest=digest(rgb(images[name])), detections=list(detections))
    for _ in range(2):
        assert call("worker", "jobs.submit", **ticket, faces=result) == dict(state="accepted")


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
    for who in ("owner", "worker"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (who, "mac" if who == "owner" else "worker", devices.digest(who)))
root.mkdir()
(root / "scope").mkdir()
images = {"a": 1, "b": 2, "c": 3, "scope/pair": 4, "copy": 4, "z": 5, "last": 6, "empty": 7,
          "former": 8, "reference": 10, "rivals": 11}
for name, n in images.items():
    (root / (name + ".png")).write_bytes(pixel(n))
assert ingest.scan(root) and ingest.scan(root, settle=0)
auth, rev = inventory()
assert web() == mac() == dict(state="disabled")
assert maintain() == dict(state="disabled")
assert devices.dispatch(dict(token="worker", op="faces.groups", payload={})) == {"error": "forbidden"}
with database() as db:
    jobs.install(db, FACE)
assert mac(token="old") == dict(state="changed")
assert mac(inventory="old") == dict(state="inventory")
assert web()["total"] == 0

a, b = face(0, .1), face(1, .6)
submit("a", a)
first = mac()
assert first["total"] == 1
group = first["groups"][0]
assert group["name"] == "" and group["count"] == 1 and group["cover"]["frame"] == digest(pixel(1))
assert group["cover"]["revision"] == rev["a"] and group["cover"]["box"] == a["box"]
A = group["id"]
portrait_id = group["cover"]["id"]
payload = dict(auth, members=[portrait_id])
assert devices.dispatch(dict(token="worker", op="faces.portraits", payload=payload)) == {"error": "forbidden"}
assert call("owner", "faces.portraits", **dict(payload, members=[portrait_id]*5))["state"] == "invalid"
assert call("owner", "faces.portraits", **dict(payload, inventory="old"))["state"] == "inventory"
assert call("owner", "faces.portraits", **dict(payload, token="old"))["state"] == "changed"
before = first["version"]
(root / "a.png").chmod(0o640)
with patch.object(jobs, "source", side_effect=AssertionError("cold browse opened original")):
    assert not call("owner", "faces.portraits", **payload)["tiles"]
worker = renditions.PortraitQueue()
worker.advance()
with patch.object(jobs, "source", side_effect=AssertionError("cache hit opened original")):
    tile = call("owner", "faces.portraits", **payload)["tiles"][portrait_id]
    assert not renditions.PortraitQueue().advance()
print("PASS portrait requests never open originals and worker restarts reuse cached covers")
assert tile["frame"] == group["cover"]["frame"] and tile["box"] == a["box"]
assert Image.open(BytesIO(base64.b64decode(tile["jpeg"]))).size == (384, 384)
assert mac()["version"] == before
assert ingest.scan(root) and mac()["version"] == before
print("PASS metadata-only change keeps face reads and portrait crops on the same inventory")
with database() as db:
    owner = db.execute("SELECT id FROM public.devices WHERE name='owner'").fetchone()[0]
    # A different photo changes the global revision, not this face.
    db.execute("UPDATE public.nas_groups SET revision=DEFAULT WHERE location='empty'")
    assert not protection.current_inventory(db, owner, auth["inventory"])
    page = face_groups.mac(db, owner, dict(auth, action="list"))
    assert page["liveReferences"] and page["groups"][0]["id"] == A
    refs = face_groups.mac(db, owner, dict(auth, action="references", groups=[A]))
    assert refs["groups"][0]["id"] == A
    matches = face_groups.mac(db, owner, dict(auth, action="search", groups=[A], version=refs["version"]))
    assert matches["total"] == 1 and matches["matches"][0]["frame"] == group["cover"]["frame"]
    assert portrait_id in renditions.portraits(db, owner, payload)["tiles"]
    assert face_groups.mac(db, owner, dict(auth, action="rename", group=A, name="not written",
                                           version=refs["version"])) == dict(state="inventory")
    db.rollback()
print("PASS live directory, portraits and ID search during imports, writes still require a current inventory")
submit("b", a)
submit("c", b)
# A query resembles only the discarded seed. Use real merge history,
# then roll back so the two original groups can still share a frame.
with database() as db:
    groups = face_groups.request(db, dict(action="list"))
    ids = [g["id"] for g in groups["groups"]]
    assert ids[0] == A
    result = face_groups.request(db, dict(action="merge", groups=ids, version=groups["version"]))
    assert result["state"] == "ok"
    reps = list(face_groups.representatives(db, "incoming"))
    assert [str(x) for x in face_groups.assign([b["vector"]], reps)] == [A]
    assert face_groups.assign([a["vector"], b["vector"]], reps) == [None, None]
    replay = face_regroup.regroup(db, benchmark=True)
    assert replay["replay"]["held"] == replay["replay"]["incremental"]["correct"] == 1
    assert replay["cold_start"]["pairs"]["labeled"] == 3
    assert str(face_groups.match_frame(db, "incoming", [b["vector"]])[0]) == A
    db.rollback()
print("PASS face recruited by absorbed seed, same-frame ambiguity and held-out merge history")
submit("scope/pair", b, a)
submit("empty")
assert devices.dispatch(dict(token="worker", op="faces.sync", payload={})) == {"error": "forbidden"}
def sync(**params):
    return call("owner", "faces.sync", **dict(auth, profile=FACE, **params))


assert sync(token="stale")["state"] == "changed"
shared = sync()
assert shared["state"] == "ok" and shared["complete"]
paired = next(r for r in shared["rows"] if r["frame"] == digest(pixel(4)))
assert paired["faces"]["detections"] == [b, a]
assert len({m["group"] for m in paired["members"]}) == 2
assert next(m["group"] for m in paired["members"] if m["box"] == a["box"]) == A
assert sync(version=shared["version"])["rows"] == []
assert call("owner", "protection.check", token=auth["token"], capabilities=True)["faceManifest"] == 1
manifest = sync(manifest=True)
assert manifest["complete"] and manifest["version"] == shared["version"]
assert sync(manifest=True, version=manifest["version"])["unchanged"]
assert sync(manifest=True, token="stale")["state"] == "changed"
assert sync(frames=[paired["frame"], paired["frame"]], version=manifest["version"])["state"] == "invalid"
key = base64.b64encode(hashlib.sha256(paired["frame"].encode()).digest()[:16]).decode()
stamp = dict(manifest["stamps"])[key]
assert len(stamp) == 64
delta = sync(frames=[paired["frame"]], version=manifest["version"], cached={paired["frame"]: stamp[:32]})
assert len(delta["rows"]) == 1 and delta["rows"][0]["faces"] is None
assert delta["rows"][0]["members"] == paired["members"]
assert sync(frames=[paired["frame"]], version=manifest["version"])["rows"][0]["faces"] == paired["faces"]
print("PASS authorized face exchange returns distinct stable groups with descriptors, unchanged replay")
assert mac(version=first["version"]) == first
# Metadata edits keep both the existing page boundary and its matching frames.
renamed = mac("rename", version=first["version"], group=A, name="初选")
revised = sync(manifest=True, version=manifest["version"])
assert not revised["unchanged"] and dict(revised["stamps"])[key][:32] == stamp[:32]
assert dict(revised["stamps"])[key][32:] != stamp[32:]
assert sync(frames=[paired["frame"]], version=manifest["version"])["state"] == "stale"
print("PASS rename changes membership metadata only, cached features omitted, stale delta refused")
assert call("owner", "protection.check", token=auth["token"], checkInventory=auth["inventory"],
            checkPeople=True)["peopleVersion"] == mac()["version"]
assert mac(version=renamed["version"], offset=1)["groups"] == []
assert mac(version=renamed["version"])["groups"][0]["membership"] == group["membership"]
assert mac()["groups"][0]["membership"] != group["membership"]
covered = mac("cover", version=renamed["version"], group=A, member=group["cover"]["id"])
assert web("search", version=covered["version"], groups=[A])["total"] == 1
page = web(limit=1)
version = page["version"]
assert page["total"] == 2 and page["groups"][0]["id"] == A and page["groups"][0]["count"] == 3
assert page["groups"][0]["cover"].keys() == {"id", "revision", "box"}
other = web(limit=1, offset=1, version=version)["groups"][0]
B = other["id"]
assert other["count"] == 2 and B != A
# The blocked frame belongs to a non-cover face on both sides.
targets = mac(version=version, moveFrom=A)
assert next(g for g in targets["groups"] if g["id"] == B)["sharedFrames"] == [digest(pixel(4))]
assert web(version=version, moveFrom=A) == dict(state="invalid")
assert web(version=version, offset=2)["groups"] == []
assert web("search", version=version, groups=[A, B])["total"] == 1
assert web("search", version=version, groups=[A, B], mode="any")["total"] == 4
assert web("similar", version=version, group=A) == dict(state="ok", version=version, total=0, groups=[])
assert web("merge", version=version, groups=[A, B]) == dict(state="invalid", reason="frame")
assert mac("members", version=version, group=A, offset=2)["members"][0]["revision"] == rev["scope/pair"]
print("PASS consent, incremental processing and replay, two-person intersection, stable pages and singleton")

members = web("members", version=version, group=A)["members"]
assert [m["revision"] for m in members] == [rev["a"], rev["b"], rev["scope/pair"]]
head = members[1]["id"]
foreign = other["cover"]["id"]
for action, attrs in (("cover", dict(member=foreign)), ("split", dict(members=[head, foreign])),
                      ("split", dict(members=[m["id"] for m in members]))):
    assert web(action, version=version, group=A, **attrs) == dict(state="invalid")
assert web()["version"] == version
prior_stamp = ingest.stamp((root / "b.png").stat())
(root / "b.png").chmod(0o640)
current_stamp = ingest.stamp((root / "b.png").stat())
assert current_stamp[:4] == prior_stamp[:4] and current_stamp != prior_stamp
while worker.advance():
    pass
changed = mac("cover", version=version, group=A, member=head)
with patch.object(renditions, "isolated_portrait", wraps=renditions.isolated_portrait) as crop:
    while worker.advance():
        pass
    assert crop.call_count == 1
with database() as db:
    assert {str(r[0]) for r in db.execute("SELECT member FROM luma_ai.face_portraits")} == {head, foreign}
print("PASS replacing a cover evicts the old crop and renders only the changed group")
assert changed["state"] == "ok" and changed["group"] == A
assert mac()["groups"][0]["cover"]["id"] == head
assert ingest.scan(root) and mac(version=changed["version"])["groups"][0]["cover"]["id"] == head
print("PASS changing cover before the next scan survives a ctime-only update and refresh")
assert mac("rename", version=version, group=A, name="Late") == dict(state="stale")
updated = web("rename", version=changed["version"], group=A, name="  跨年  ")
named = mac(q="跨", version=updated["version"])
assert named["total"] == 1 and named["groups"][0]["name"] == "跨年"
assert named["groups"][0]["cover"]["id"] == head
detached = mac("split", version=updated["version"], group=A, members=[head])
C = detached["group"]
assert C != A and web("members", version=detached["version"], group=C)["group"]["cover"]["id"] == head
assert web("members", version=detached["version"], group=A)["group"]["cover"]["id"] != head
# A freshly split group has no cached seed. Its closest group still comes
# first and unrelated groups stay available for explicit manual review.
dv = detached["version"]
near = web("similar", version=dv, group=C, limit=1)
assert near.keys() == {"state", "version", "total", "groups"} and near["total"] == 2
assert near["groups"] == web(q="跨")["groups"]
assert web("similar", version=dv, group=C, limit=1, offset=1)["groups"] == [other]
assert web("similar", version=dv, group=C, offset=2)["groups"] == []
assert mac("similar", version=dv, group=C, q="跨")["groups"] == mac(q="跨")["groups"]
assert [g["id"] for g in web("similar", version=dv, group=A)["groups"]] == [C]
assert web("similar", version=version, group=C) == dict(state="stale")
assert mac("similar", version=dv, group=str(uuid.uuid4())) == dict(state="stale")
reviewed = maintain()
assert reviewed["eligible"] == 1 and reviewed["merges"] == 0
submit("z", a)
assert web("members", version=detached["version"], group=C)["total"] == 1
# Two equal representatives must not recruit one another or a new ambiguous arrival.
assert mac()["total"] == 4
v = mac()["version"]
v = mac("rename", version=v, group=C, name="蓝衣")["version"]
v = web("rename", version=v, group=C, name="小蓝")["version"]
keeper = web(q="跨年")["groups"][0]
merged = web("merge", groups=[A, C], version=v)
for alias in ("小蓝", "蓝衣"):
    assert web(q=alias)["groups"] == [dict(keeper, count=3)]
assert mac("search", groups=[C], version=merged["version"])["total"] == 3
refs = mac("references", groups=[C, A], version=merged["version"])
stamp = mac(q="跨年")["groups"][0]["membership"]
assert refs.get("groups") == [{"id": A, "name": "跨年", "membership": stamp}] * 2, refs
assert web("references", groups=[C, A], version=merged["version"]) == dict(state="invalid")
assert mac("search", groups=[C, A], version=merged["version"]) == dict(state="stale")
members = [m for row in sync()["rows"] for m in row["members"] if m["group"] == A]
assert len(members) == 3 and all(C in m["redirects"] and "小蓝" in m["aliases"] for m in members)
assert merged["group"] == A and merged["version"] != v
assert mac("members", group=C, version=merged["version"]) == dict(state="stale")
assert mac("members", group=A, version=merged["version"])["total"] == 3
assert web(q="跨年")["total"] == 1
print("PASS cross-client review, stale/foreign/all-or-nothing rejection, split persistence, manual merge")


def selection(mode="all"):
    return dict(version=mac()["version"], groups=[A, B], mode=mode)


def filtered(expected, *args, **kwargs):
    try:
        gallery.listing(*args, **kwargs)
    except face_groups.Refused as error:
        assert error.state == expected, error.state
    else:
        raise AssertionError("A stale filter escaped to the gallery")


filtered("stale", 0, 10, faces=dict(version=version, groups=[A]))
both = selection()
either = selection("any")
hits = gallery.listing(0, 1, faces=both)
assert hits["faceGroups"] == both and hits["count"] == 1 and hits["items"][0]["revision"] == rev["scope/pair"]
assert [f["path"] for f in hits["items"][0]["files"]] == ["scope/pair.png"]
assert gallery.listing(1, 1, faces=both)["items"] == []
pages = [gallery.listing(n, 1, faces=either) for n in range(4)]
assert {p["items"][0]["revision"] for p in pages} == {rev[n] for n in ("a", "b", "c", "scope/pair")}
assert {p["count"] for p in pages} == {4}
assert gallery.listing(0, 2, faces=either, day="scope")["count"] == 1
assert gallery.listing(0, 2, faces=both, conditions=dict(
    include=[dict(filename={"_0": "copy"})], exclude=[], any=False))["count"] == 0
photo = digest(pixel(4))
edits = [dict(id=str(uuid.uuid4()).upper(), field=field, photo=photo, base=[], source="Mac",
              initial=False, before=dict(choices={}), after=dict(choices={"Mac": value}))
         for field, value in (("rating", 5), ("favorite", 1))]
for edit in edits:
    assert call("owner", "ratings.sync", edits=[edit])["receipts"][0]["status"] == "accepted"
assert gallery.listing(0, 2, faces=either, conditions=dict(
    include=[dict(stars={"_0": 4})], exclude=[], any=False))["count"] == 1
assert gallery.listing(0, 2, faces=either, collection="favorite")["count"] == 1
assert gallery.listing(0, 2, faces=both, unrated=True)["count"] == 0
print("PASS full-gallery strict intersection before pagination, scope, stars and favorites")

gemma = jobs.GEMMA_PROFILE
with database() as db:
    jobs.install(db, gemma)
for name, score in (("a", 1.), ("scope/pair", -1.)):
    opts = dict(module="gemma", profile=gemma)
    status = analysis_admin.panel(dict(opts, action="status"))
    assert analysis_admin.panel(dict(opts, action="dispatch", revisions=[rev[name]], target=None,
                                     policy=status["policy"]))["state"] == "ok"
    lease = call("worker", "jobs.claim", profile=gemma, backend="mac", extensions=["jpg", "jpeg", "png"])
    vector = struct.pack("<f", score) + bytes(jobs.VECTORS[gemma].size - 4)
    assert call("worker", "jobs.submit", profile=gemma, lease=lease["lease"],
                vector=base64.b64encode(vector).decode()) == dict(state="accepted")
ranked = gallery.listing(0, 1, semantic=True, reference=int(rev["a"]), profile=gemma, faces=both)
assert ranked["items"][0]["revision"] == rev["scope/pair"] and ranked["count"] == 1
assert ranked["eligible"] == ranked["coverage"] == 1
assert gallery.listing(0, 5, semantic=True, profile=gemma, faces=either)["count"] == 2
print("PASS same-frame restriction precedes reference ranking, pending and coverage")

v = mac()["version"]
pair_a = next(m["id"] for m in mac("members", group=A, version=v)["members"] if m["revision"] == rev["scope/pair"])
assert mac("cover", group=A, member=pair_a, version=v)["state"] == "ok"
prior = web(q="跨年")
assert panel("rebuild", "scope/pair")["waiting"] == 1
assert web(version=prior["version"]) == dict(state="stale")
assert web(q="跨年")["groups"][0]["cover"]["id"] != pair_a
submit("scope/pair", a, b)  # reverse detector order
restored = web(q="跨年")["groups"][0]
assert restored["id"] == A and restored["cover"]["id"] == pair_a
assert panel("configure", mode="paused", start=0, end=0)["schedule"]["paused"]
assert web("search", **selection())["total"] == 1
assert not panel("configure", mode="balanced", start=0, end=0)["schedule"]["paused"]
assert panel("dispatch", "copy", policy=panel("status")["policy"], target=None)["state"] == "ok"
assert web("search", **selection())["total"] == 1
with database() as db:
    protection.exclude(db, "scope", False)
assert mac() == dict(state="changed")
assert web("search", **both) == dict(state="stale")
auth, rev = inventory()
assert mac("search", **selection())["matches"][0]["revision"] == rev["copy"]
assert web(q="跨年")["groups"][0]["cover"]["revision"] == rev["copy"]
assert panel("clear", "copy")["held"] == 1
auth, rev = inventory()
assert web("search", **selection())["total"] == 0
assert web(q="跨年")["groups"][0]["cover"]["id"] != pair_a
assert web()["total"] == 3
with database() as db:
    db.execute("UPDATE public.nas_volume SET online=false")
assert web() == dict(state="offline")
assert maintain() == dict(state="offline")
with database() as db:
    db.execute("UPDATE public.nas_volume SET online=true")
(root / "a.png").write_bytes(pixel(9) + b"changed")
assert web() == dict(state="stale")
call("owner", "protection.clear", id=str(uuid.uuid4()))
assert web() == dict(state="disabled")
with database() as db:
    assert not db.execute("SELECT 1 FROM luma_ai.face_portraits").fetchone()
with database() as db:
    jobs.install(db, FACE)
assert web()["total"] == 0
print("PASS pause, exact rebuild, duplicate, revoked cover, scoped and full erasure, offline and replaced sources")

# Two unusual looks are initially too far apart. A third is equally close
# to both and becomes a separate, larger anchor when it recurs.
auth, rev = inventory()
for name, sign in (("b", -1), ("c", 1)):
    look = face(0, .1)
    look["vector"][:2] = [.85, sign * (1 - .85**2)**.5]
    submit(name, look)
submit("former", a)
submit("z", a)
# Remove the anchor's original cover. Its displayed substitute must beat
# both older source members, even if a new member arrives after listing.
assert panel("clear", "former")["held"] == 1
auth, rev = inventory()
listed = web()
fallback = next(g for g in listed["groups"] if g["cover"]["revision"] == rev["z"])
submit("last", a)
before = web()
anchor, left, right = before["groups"]
assert anchor["count"] == 2 and anchor["id"] == fallback["id"] and anchor["cover"] == fallback["cover"]
while worker.advance():
    pass
with database() as db:
    assert db.execute("SELECT count(*) FROM luma_ai.face_portraits").fetchone() == (3,)
    merged = face_groups.request(db, dict(action="merge", version=listed["version"],
                                         groups=[anchor["id"], left["id"], right["id"]]))
    assert merged["state"] == "ok" and merged["group"] == anchor["id"]
    kept = face_groups.request(db, dict(action="members", version=merged["version"], group=anchor["id"]))
    assert kept["total"] == 4 and kept["group"]["cover"] == fallback["cover"]
    assert not worker.reconcile(db, face_groups.snapshot(db)[1])
    assert db.execute("SELECT member::text FROM luma_ai.face_portraits").fetchall() == [(fallback["cover"]["id"],)]
    db.rollback()
print("PASS merge retains the chosen cached portrait and removes both absorbed covers without decoding")
print("PASS manual merge pins the displayed substitute cover before absorbing older members")
old_members = {m["id"] for g in before["groups"]
               for m in web("members", version=before["version"], group=g["id"])["members"]}
# Preflight is read-only. Exercise the maintenance write and redirect paths
# under rollback, so the legacy consolidation cases keep the same fixture.
with database() as db:
    report = face_regroup.regroup(db)
    assert report["redirects"] == 2 and report["moved"] == 2, report
    try:
        face_regroup.regroup(db, "stale")
        raise AssertionError("regroup accepted a stale plan")
    except face_groups.Refused as error:
        assert error.state == "stale"
    assert face_groups.snapshot(db)[0] == before["version"]
    face_regroup.regroup(db, report["plan"])
    assert face_groups.resolve_groups(db, [left["id"], right["id"]]) == [anchor["id"]]*2
    assert face_groups.snapshot(db)[0] != before["version"]
    db.rollback()
assert web() == before
print("PASS regroup preflight, changed ticket rejection, old search references, rollback")
with database() as db:
    db.execute("UPDATE luma_ai.face_clusters SET managed=true WHERE id=ANY(%s::uuid[])", ([left["id"],right["id"]],))
    db.execute("""INSERT INTO luma_ai.face_links(device,local_id,cluster)
                  SELECT gen_random_uuid(),id::text,id FROM luma_ai.face_clusters WHERE managed""")
    assert {str(g.key) for g in face_regroup.load(db)[0] if g.fixed} == {left["id"], right["id"]}
    plan = face_regroup.regroup(db, include_imports=True)
    face_regroup.regroup(db, plan["plan"], include_imports=True)
    linked = db.execute("SELECT cluster::text FROM luma_ai.face_links WHERE local_id=ANY(%s)",
                        ([left["id"], right["id"]],)).fetchall()
    assert linked == [(anchor["id"],)]*2, (linked,anchor["id"],plan)
    db.rollback()
print("PASS imported groups are opt-in and device links follow the surviving seed")
preview = maintain()
assert preview["dry_run"] and preview["members"] == len(old_members) == 4 and preview["largest"] == 4
assert preview["groups"] == preview["eligible"] == 3 and preview["merges"] == preview["moved"] == 2
assert preview["remaining_singletons"] == 0 and preview["remaining"] == 1
assert web() == before
apply = dict(dry_run=False, version=preview["version"], plan=preview["plan"])
assert maintain(**dict(apply, plan="wrong")) == dict(state="stale")
with database() as db:
    # A legacy result awaiting indexing must not move under the old ticket.
    db.execute("INSERT INTO luma_ai.face_pending VALUES(%s)", (digest(pixel(images["b"])),))
    assert face_groups.consolidate(db, **apply) == dict(state="stale")
    assert face_groups.consolidate(db)["eligible"] == 2
    candidates = face_groups.request(db, dict(action="similar", version=before["version"], group=anchor["id"]))
    assert candidates["groups"] == [right]
    db.rollback()
submit("empty", face(7, .1))
assert maintain(**apply) == dict(state="stale")  # Ordinary appends also invalidate a maintenance ticket.
preview = maintain()
apply.update(version=preview["version"], plan=preview["plan"])
done = maintain(**apply)
assert done["state"] == "ok" and not done["dry_run"] and done["version"] != preview["version"]
assert maintain(**apply) == dict(state="stale")
assert web(version=preview["version"]) == dict(state="stale")
kept = mac("members", version=done["version"], group=anchor["id"])
assert kept["group"]["cover"]["id"] == anchor["cover"]["id"]
assert {m["id"] for m in kept["members"]} == old_members
again = maintain()
assert again["groups"] == again["eligible"] == 2 and again["members"] == 5 and again["merges"] == 0
assert maintain(dry_run=False, version=again["version"], plan=again["plan"])["version"] == done["version"]
print("PASS dry run, pending and stale tickets, stable automatic anchor, covers, members and idempotent replay")

# The stronger rival is pinned by a rename, then restored by exact box
# after the detector reverses order. It must still veto the weaker match.
submit("reference", face(20, .1))
strong, weak = face(20, .1), face(20, .6)
strong["vector"][20:22] = [.80, .60]
weak["vector"][20:22] = [.76, -(1 - .76**2)**.5]
submit("rivals", strong, weak)
listed = web()
reference = next(g for g in listed["groups"] if g["cover"]["revision"] == rev["reference"])
rivals = [g for g in listed["groups"] if g["cover"]["revision"] == rev["rivals"]]
assert reference["count"] == 1 and len(rivals) == 2
fixed = next(g for g in rivals if g["cover"]["box"] == strong["box"])
assert web("rename", version=listed["version"], group=fixed["id"], name="固定")["state"] == "ok"
assert panel("rebuild", "rivals")["waiting"] == 1
submit("rivals", weak, strong)
restored = web()
assert next(g for g in restored["groups"] if g["id"] == reference["id"]) == reference
assert next(g for g in restored["groups"] if g["id"] == fixed["id"]) == dict(fixed, name="固定")
assert len([g for g in restored["groups"] if g["cover"]["revision"] == rev["rivals"]]) == 2
print("PASS an exactly restored rival still participates in reverse matching")

# A pre-upgrade Mac has its own names and cover choices, and detector order.
def upload(name, detections, changes, **kwargs):
    n = images[name]
    faces = dict(width=1, height=1, digest=digest(rgb(n)), detections=detections)
    row = dict(revision=rev[name], frame=digest(pixel(n)), faces=faces, choices=changes)
    return call("owner", "faces.publish", **dict(auth, profile=FACE, row=dict(row, **kwargs)))


first_choice = dict(box=strong["box"], local=uuid.uuid4().hex, name="本机", cover=True)
other_choice = dict(box=weak["box"], local=uuid.uuid4().hex, name="本机", cover=True)
for _ in range(2):
    result = upload("rivals", [strong, weak], [first_choice, other_choice])
    assert result["state"] == "ok" and result["review"] == 0, result
    synced = next(row for row in sync()["rows"] if row["revision"] == rev["rivals"])
    assert len(synced["members"]) == 2
    kept = next(m for m in synced["members"] if m["group"] == fixed["id"])
    assert kept["name"] == "固定" and kept["aliases"] == ["本机"] and kept["cover"]
    assert next(m for m in synced["members"] if m["group"] != fixed["id"])["name"] == "本机"
    assert web(q="本机")["total"] == 2
assert upload("rivals", [strong, weak], [first_choice], revision=rev["z"])["state"] == "stale"
unseen = face(25, .1)
choice = dict(first_choice, local=uuid.uuid4().hex, name="旅拍")
assert upload("copy", [unseen], [choice])["state"] == "ok"
assert web(q="旅拍")["total"] == 1
assert next(row for row in sync()["rows"] if row["revision"] == rev["copy"])["faces"]["detections"] == [unseen]
print("PASS first exchange preserves independent names and covers, publishes verified Mac faces once")

operation = str(uuid.uuid4())
pending = dict(action="rename", group=fixed["id"], name="离线改名")
for attempt in range(2):
    assert call("owner", "faces.apply", **auth, id=operation, change=pending)["group"] == fixed["id"]
    assert web(q="离线改名")["total"] == web(q="固定")["total"] == 1
    if not attempt:
        applied = web()["version"]
assert web()["version"] == applied
print("PASS durable offline edit receipts survive lost replies, old names remain searchable")

# Erase the last permitted descriptor, not its human corrections.
before = web(q="旅拍")["groups"][0]
assert panel("clear", "copy")["held"] == 1
auth, rev = inventory()
assert web(q="旅拍")["total"] == 0
assert not any(row["revision"] == rev["copy"] for row in sync()["rows"])
assert panel("rebuild", "copy")["waiting"] == 1
submit("copy", unseen)
assert web(q="旅拍")["groups"] == [before]
assert panel("rebuild", "copy")["waiting"] == 1
submit("copy", unseen, unseen)
assert web(q="旅拍")["total"] == 0
assert next(row for row in sync()["rows"] if row["revision"] == rev["copy"])["review"] == 1
assert panel("rebuild", "copy")["waiting"] == 1
submit("copy", unseen)
assert web(q="旅拍")["groups"] == [before]
print("PASS last-copy erasure hides a group, ambiguous redetection awaits review, exact restoration relinks")

removed = dict(id=str(uuid.uuid4()), location="copy", frame=digest(pixel(4)), revision=int(rev["copy"]),
               action="soft", files=["copy.png"])
call("owner", "protection.sync", records=[removed])
assert web(q="旅拍")["total"] == 0
call("owner", "protection.sync", records=[dict(removed, action="restore")])
assert ingest.scan(root) and ingest.scan(root, settle=0)
auth, rev = inventory()
submit("copy", unseen)
assert web(q="旅拍")["groups"][0]["id"] == before["id"]
print("PASS reverified soft-deleted frame requires new descriptors and recovers the same manual group")

record = dict(id=str(uuid.uuid4()), box=unseen["box"], action={"reject": {"_0": str(uuid.uuid4())}})
for _ in range(2):
    assert upload("copy", [unseen], [], corrections=[record])["state"] == "ok"
    restored = next(row for row in sync()["rows"] if row["revision"] == rev["copy"])
    assert restored["members"][0]["corrections"] == [dict(id=record["id"], action=record["action"])]
print("PASS legacy manual correction travels with its uniquely matched member without duplicating on retry")

# The Mac outbox and Web edits obey the same hard constraints, even for
# conflicts between two sources in a larger selection.
def offline(change):
    return call("owner", "faces.apply", **auth, id=str(uuid.uuid4()), change=change)


left, right = fixed["id"], before["id"]
assert offline(dict(action="deny", groups=[left, right]))["group"] == left
assert web("merge", groups=[right, left], version=web()["version"]) == dict(state="invalid", reason="denied")
assert all(right in m["denied"] for row in sync()["rows"] for m in row["members"] if m["group"] == left)
assert right not in [item["id"] for item in mac("similar", group=left, version=web()["version"])["groups"]]
print("PASS paired rejection blocks a reverse Web merge and survives directory sync")

# Independently confirmed identities have priority over a group edit.
another = next(m for row in sync()["rows"] if row["revision"] == rev["rivals"]
               for m in row["members"] if m["group"] != left)
for title, location, box in (("甲", "copy", unseen["box"]), ("乙", "rivals", another["box"])):
    profile = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                   profile=dict(cn=title, aliases="", homepage="", notes=""))
    subject = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                   person=dict(frame=digest(pixel(images[location])), box=box, model=profile["id"],
                               role="primary", session="", look="", representative=False))
    assert call("owner", "people.sync", edits=[profile, subject])["receipts"] == ["accepted", "accepted"]
assert offline(dict(action="merge", groups=[right, another["group"]])) == dict(state="invalid")
print("PASS distinct confirmed subjects prevent an offline merge on the service")

# Change the target from the default first selection. Verify the same
# identities on the Web and in the next Mac exchange, including replay.
kept = anchor["id"]
absorbed = next(item for item in mac()["groups"] if item["cover"]["revision"] == rev["empty"])
cover = next(member for member in old_members if member != anchor["cover"]["id"])
assert offline(dict(action="rename", group=kept, name="保留"))["group"] == kept
assert offline(dict(action="cover", group=kept, member=cover))["group"] == kept
assert offline(dict(action="rename", group=absorbed["id"], name="曾用名"))["group"] == absorbed["id"]
operation = dict(id=str(uuid.uuid4()), change=dict(action="merge", groups=[kept, absorbed["id"]]))
for _ in range(2):
    assert call("owner", "faces.apply", **auth, **operation)["group"] == kept
    visible = web(q="曾用名")
    assert visible["total"] == 1 and visible["groups"][0]["id"] == kept
    assert visible["groups"][0]["name"] == "保留" and visible["groups"][0]["cover"]["id"] == cover
    expected = old_members | {absorbed["cover"]["id"]}
    assert {m["id"] for m in web("members", group=kept, version=visible["version"])["members"]} == expected
    received = [m for row in sync()["rows"] for m in row["members"] if m["group"] == kept]
    assert {m["id"] for m in received} == expected and [m["id"] for m in received if m["cover"]] == [cover]
print("PASS repeated Mac rename, cover and merge yield identical members and aliases in Web and Mac")

# The offline client may display the remaining members in a different order.
# Preserve its chosen substitute and keep the destination cover unchanged.
source = web("members", group=kept, version=web()["version"])["members"]
others = [m["id"] for m in source if m["id"] != cover]
moving = [cover, *others[:2]]
destination = web("members", group=left, version=web()["version"])["group"]
transfer = dict(id=str(uuid.uuid4()), change=dict(action="move", group=kept, target=left,
                                                members=moving, replacement=others[-1]))
for _ in range(2):
    assert call("owner", "faces.apply", **auth, **transfer)["group"] == left
    original = web(q="保留")["groups"][0]
    assert original["id"] == kept and original["count"] == 2 and original["cover"]["id"] == others[-1]
    target = web("members", group=left, version=web()["version"])
    assert target["group"]["cover"] == destination["cover"]
    assert {m["id"] for m in target["members"]} == {destination["cover"]["id"], *moving}
    synced = [m for row in sync()["rows"] for m in row["members"] if m["group"] == left]
    assert {m["id"] for m in synced} == {destination["cover"]["id"], *moving}
assert offline(dict(action="move", group=kept, target=left, members=others[2:]))["state"] == "invalid"
assert offline(dict(action="move", group=left, target=another["group"],
                    members=[destination["cover"]["id"]]))["state"] == "invalid"
print("PASS moving three faces preserves both covers across Web and Mac, rejects empty and same-frame targets")

new_id = str(uuid.uuid4())
separate = dict(id=str(uuid.uuid4()), change=dict(action="split", group=left, members=moving[1:],
                                                 newGroup=new_id, name="另一个人"))
for _ in range(2):
    assert call("owner", "faces.apply", **auth, **separate)["group"] == new_id
    assert web(q="另一个人")["groups"][0]["id"] == new_id
    synced = [m for row in sync()["rows"] for m in row["members"] if m["group"] == new_id]
    assert {m["id"] for m in synced} == set(moving[1:])
    assert web("search", version=web()["version"], groups=[new_id])["total"] == 2
print("PASS named offline split keeps the same searchable identity across exchange and replay")

for client in (web, mac):
    suggestions = client("similar", group=right, version=client()["version"])["groups"]
    assert another["group"] not in [item["id"] for item in suggestions], "different confirmed models"
print("PASS different confirmed models are excluded from both clients' suggestions")

hidden_member = destination["cover"]["id"]
assert offline(dict(action="ignore", group=left, members=[hidden_member]))["group"] == left
for client in (mac, web):
    version = client()["version"]
    assert client("search", groups=[left], version=version)["total"] == 1
    assert client("search", groups=[another["group"]], version=version)["total"] == 1
    hidden = client(ignored=True)["groups"]
    assert len(hidden) == 1 and hidden[0]["count"] == 1 and hidden[0]["cover"]["id"] == hidden_member
assert web("restore", group=left, members=[hidden_member], version=web()["version"])["state"] == "ok"
assert mac("search", groups=[left], version=mac()["version"])["total"] == 2
assert web("ignore", group=right, version=web()["version"])["state"] == "ok"
assert web(q="旅拍")["total"] == 0
assert mac("search", groups=[right], version=mac()["version"])["total"] == 0
assert panel("rebuild", "copy")["waiting"] == 1
submit("copy", face(40, .1))
assert next(m for row in sync()["rows"] for m in row["members"] if m["group"] == right)["groupIgnored"]
assert web(ignored=True)["groups"][0]["id"] == right
assert offline(dict(action="restore", group=right))["group"] == right
assert web(q="旅拍")["total"] == 1
assert left not in [g["id"] for g in web("similar", group=right, version=web()["version"])["groups"]]
print("PASS ignoring and restoring one member or group survives changed descriptors, preserves other faces and denials")

candidate = profile["id"].lower()
assert offline(dict(action="link", group=right, model=candidate))["group"] == right
assert next(m for row in sync()["rows"] for m in row["members"] if m["group"] == right)["profile"] == candidate
assert mac(q="旅拍")["groups"][0]["profile"] == candidate
assert another["group"] not in [g["id"] for g in mac("similar", group=right, version=mac()["version"])["groups"]]
assert mac("merge", groups=[right, another["group"]], version=mac()["version"]) == dict(state="invalid", reason="models")
print("PASS a linked profile syncs independently and never replaces a confirmed subject")

# A changed detector cannot silently replace an ignored face with an
# unreviewed lookalike, even when the vector matches a known identity.
assert offline(dict(action="ignore", group=right))["group"] == right
assert panel("rebuild", "copy")["waiting"] == 1
submit("copy", face(40, .11), face(40, .14))
pending = next(row for row in sync()["rows"] if row["revision"] == rev["copy"])
assert pending["review"] == 1 and not pending["members"]
assert not any(row["cover"]["revision"] == rev["copy"] for row in web()["groups"])
assert panel("rebuild", "copy")["waiting"] == 1
submit("copy", face(42, .1))
assert web(ignored=True)["groups"][0]["id"] == right
assert offline(dict(action="restore", group=right))["group"] == right
print("PASS changed face boxes wait for review, exact redetection restores the ignored group")

# Newly paired Mac choices accompany only a verified rendering. Order of
# the two independent publications must not affect the group veto.
tag = dict(choice, groupIgnored=True, ignored=True, profile=candidate, denied=[other_choice["local"]])
assert upload("copy", [face(42, .1)], [tag])["state"] == "ok"
migrated = next(m for row in sync()["rows"] for m in row["members"] if m["group"] == right)
assert migrated["ignored"] and migrated["groupIgnored"] and another["group"] in migrated["denied"]
assert web(q="旅拍")["total"] == 0
assert web("restore", group=right, version=web()["version"])["state"] == "ok"
assert web(q="旅拍")["total"] == 0
assert web("restore", group=right, version=web()["version"])["state"] == "ok"
assert web(q="旅拍")["total"] == 1
print("PASS first publication keeps independent single-face and group visibility, profile and veto")

# Same vector as the confirmed person in the ignored group. A second
# photo already carries a different user's explicit annotation.
images.update(guest=18, labelled=19)
for name in ("guest", "labelled"):
    (root / (name + ".png")).write_bytes(pixel(images[name]))
assert ingest.scan(root) and ingest.scan(root, settle=0)
auth, rev = inventory()
labelled = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                person=dict(frame=digest(pixel(images["labelled"])), box=unseen["box"], model=profile["id"],
                            role="primary", session="", look="", representative=False))
assert call("owner", "people.sync", edits=[labelled])["receipts"] == ["accepted"]
assert web("ignore", group=right, version=web()["version"])["state"] == "ok"
submit("guest", face(42, .1))
assert web(ignored=True)["groups"][0]["count"] == 2
submit("labelled", face(42, .1))
assert web(ignored=True)["groups"][0]["count"] == 2
assert any(group["cover"]["revision"] == rev["labelled"] for group in web()["groups"])
assert not any(group["cover"]["revision"] == rev["guest"] for group in web()["groups"])
print("PASS ignored groups accept high-confidence arrivals except conflicting confirmed models")
assert web("restore", group=right, version=web()["version"])["state"] == "ok"
for client in (web, mac):
    occupants = client("members", group=right, version=client()["version"])["members"]
    assert next(m for m in occupants if m["revision"] == rev["guest"])["candidate"] == candidate
    assert "candidate" not in next(m for m in occupants if m["revision"] == rev["copy"])
print("PASS only unconfirmed arrivals receive the linked profile as a candidate")

# A late upload cannot re-date the user's intent. Exercise the very same
# receipts that a restarted Mac resubmits after losing its connection.
def replay(operation):
    return call("owner", "faces.apply", **auth, sentAt=ratings.now_ms(), **operation)


def queued(base, action, **fields):
    return dict(id=str(uuid.uuid4()), base=base, at=ratings.now_ms() - 60_000, offset=0,
                change=dict(action=action, **fields))


base = sync()["head"]
rename = queued(base, "rename", group=right, name="离线别名")
first_cover, next_cover = [m["id"] for m in occupants]
choice = queued(base, "cover", group=right, member=first_cover)
assert web("cover", version=web()["version"], group=right, member=next_cover)["state"] == "ok"
assert replay(rename)["state"] == "ok"
assert web(q="离线别名")["groups"][0]["cover"]["id"] == next_cover
assert web("rename", version=web()["version"], group=right, name="当天改名")["state"] == "ok"
older = queued(base, "rename", group=right, name="更早改名")
for _ in range(2):
    assert replay(older)["state"] == replay(choice)["state"] == "ok"
    found = web(q="更早改名")["groups"][0]
    assert found["name"] == "当天改名" and found["cover"]["id"] == next_cover
print("PASS clock-corrected rename and cover compete independently, late aliases remain searchable")

# Each branch sees two compatible groups. Recheck all three on replay.
def add_faces(rows):
    global auth, rev
    for name in rows:
        images[name] = max(images.values()) + 1
        (root / (name + ".png")).write_bytes(pixel(images[name]))
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    auth, rev = inventory()
    for name, detections in rows.items():
        submit(name, *detections)


def at(name, index=0):
    return next(row for row in sync()["rows"] if row["revision"] == rev[name])["members"][index]


add_faces({"alpha":[face(80,.1)], "beta":[face(81,.1)], "gamma":[face(82,.1)]})
alpha, beta, gamma = [at(name)["group"] for name in ("alpha", "beta", "gamma")]
delayed = queued(sync()["head"], "merge", groups=[alpha, beta])
assert web("merge", version=web()["version"], groups=[gamma, beta])["group"] == gamma
for _ in range(2):
    assert replay(delayed)["group"] == alpha
    assert all(at(name)["group"] == alpha for name in ("alpha", "beta", "gamma"))
print("PASS overlapping offline merge resolves the absorbed group through its current owner")

def history(client):
    result = client("history", version=client()["version"], limit=80)
    assert result["state"] == "ok", result
    return result["entries"]


add_faces({"shared":[face(83,.1),face(84,.6)], "middle":[face(85,.1)]})
one, two = [at("shared", i)["group"] for i in range(2)]
middle = at("middle")["group"]
blocked = queued(sync()["head"], "merge", groups=[one, middle])
assert web("merge", version=web()["version"], groups=[two, middle])["group"] == two
for _ in range(2):
    assert replay(blocked).get("review") == "frame"
    assert at("middle")["group"] == two
second_profile = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                      profile=dict(cn="丙", aliases="", homepage="", notes=""))
assert call("owner", "people.sync", edits=[second_profile])["receipts"] == ["accepted"]
link = queued(sync()["head"], "link", group=alpha, model=candidate)
model = second_profile["id"].lower()
assert web("link", version=web()["version"], group=alpha, model=model)["state"] == "ok"
for _ in range(2):
    assert replay(link).get("review") == "models"
    assert at("alpha")["profile"] == model
    for client in (mac, web):
        entries = history(client)
        assert [e["review"] for e in entries if e["operation"] == blocked["id"]] == ["frame"]
        assert [e["review"] for e in entries if e["operation"] == link["id"]] == ["models"]
        assert {e["model"] for e in entries if e["group"] == alpha and e["action"] == "link"} == {model,candidate}
print("PASS overlapping co-occurrence and conflicting profile links retain both decisions for review once")

def change_on(client, action, **fields):
    result = client(action, version=client()["version"], **fields)
    assert result["state"] == "ok", result
    return result["group"]


add_faces({f"portrait{i}":[face(90 if i<2 else 91,.1)] for i in range(7)})
x, y = at("portrait0")["group"], at("portrait2")["group"]
for group, name, i in ((x, "南", 1), (y, "北", 3)):
    change_on(web, "rename", group=group, name=name)
    change_on(web, "cover", group=group, member=at(f"portrait{i}")["id"])
late_merge = queued(sync()["head"], "merge", groups=[x, y])
three = [at(f"portrait{i}")["id"] for i in (4,5,6)]
apart = change_on(web, "split", group=y, members=three, name="独立三张")
originals = [web(q=name)["groups"][0] for name in ("南", "北")]
for _ in range(2):
    assert replay(late_merge)["group"] == x
    assert at("portrait2")["group"] == x
for i in (4,5,6):
    assert panel("rebuild", f"portrait{i}")["waiting"] == 1
    submit(f"portrait{i}", face(92,.1))
    assert at(f"portrait{i}")["group"] == apart
print("PASS a three-face split survives offline merge, redelivery and recomputation")

# The new follow-up is an automatic match, not an explicit choice of either original.
add_faces({"followup":[face(90,.1)]})
assert at("followup")["group"] == x
correction = dict(record, id=str(uuid.uuid4()), box=face(91,.1)["box"])
assert upload("portrait2", [face(91,.1)], [], corrections=[correction])["state"] == "ok"
annotation = dict(labelled, id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                  person=dict(labelled["person"], frame=digest(pixel(images["portrait2"])), box=correction["box"]))
assert call("owner", "people.sync", edits=[annotation])["receipts"] == ["accepted"]
entry = next(e for e in history(web) if e["operation"] == late_merge["id"])
assert entry["canUndo"]
change_on(web, "undo", event=entry["id"])
assert replay(late_merge)["group"] == x
assert [web(q=name)["groups"] for name in ("南", "北")] == [[g] for g in originals]
assert at("portrait2")["group"] == y and at("portrait2")["corrections"] == [dict(id=correction["id"], action=correction["action"])]
assert any(event["id"] == annotation["id"] for event in call("owner", "people.sync", edits=[])["events"])
assert at("portrait4")["group"] == apart
orphan = at("followup")
assert orphan["group"] not in (x,y,apart)
assert any(e["review"] == "membership" and e["group"] == orphan["group"] for e in history(mac))
assert next(e for e in history(mac) if e["id"] == entry["id"])["undone"]
print("PASS synchronized undo restores identities, names, covers, preserves later annotations and isolates unowned arrivals")

def undo_latest(client, action):
    event = history(client)[0]
    assert event["action"] == action and event["canUndo"], event
    change_on(client, "undo", event=event["id"])
    assert client("undo", version=client()["version"], event=event["id"])["state"] == "invalid"


cover0 = at("portrait0")["id"]
change_on(web, "cover", group=x, member=cover0)
undo_latest(mac, "cover")
assert web(q="南")["groups"][0] == originals[0]
change_on(mac, "link", group=x, model=model)
undo_latest(web, "link")
assert at("portrait0")["profile"] is None
change_on(web, "ignore", group=x, members=[cover0])
undo_latest(mac, "ignore")
assert web(q="南")["groups"][0] == originals[0]
change_on(mac, "ignore", group=x)
change_on(web, "restore", group=x)
undo_latest(mac, "restore")
assert web(q="南")["total"] == 0
change_on(web, "restore", group=x)
change_on(mac, "rename", group=x, name="后来")
undo_latest(web, "rename")
assert web(q="南")["groups"][0] == originals[0]
change_on(web, "rename", group=x, name="第一次")
stale = history(mac)[0]
change_on(web, "rename", group=x, name="第二次")
assert mac("undo", event=stale["id"], version=mac()["version"])["state"] == "invalid"
assert web(q="南")["groups"][0]["name"] == "第二次"
print("PASS either endpoint can reverse metadata and visibility, stale and repeated undo cannot overwrite edits")

# Move and split undo are selective, even if the destination has since
# received other work. Restoring the old cover should not reset a new name.
original = web(q="第二次")["groups"][0]
moved = [original["cover"]["id"]]
change_on(mac, "move", group=x, target=y, members=moved)
move_event = history(web)[0]
change_on(web, "rename", group=y, name="保留新名")
change_on(web, "undo", event=move_event["id"])
assert web(q="第二次")["groups"] == [original]
assert web(q="保留新名")["groups"] == [dict(originals[1], name="保留新名")]
part = change_on(web, "split", group=x, members=moved)
undo_latest(mac, "split")
assert web(q="第二次")["groups"] == [original]
assert all(g["id"] != part for g in mac()["groups"])
print("PASS undo of move and split restores original memberships and covers without rolling back later edits")

# The operations queue must not stall behind a withdrawn photo. The next
# permitted edit and all review badges still reach the client.
row = next(row for row in sync()["rows"] if row["revision"] == rev["alpha"])
assert row.get("decisionReview")
base = sync()["head"]
obsolete = queued(base, "merge", groups=[x,apart])
valid = queued(base, "rename", group=y, name="新组名")
assert panel("clear", "portrait4")["held"] == 1
assert replay(obsolete)["state"] == "changed"
auth, rev = inventory()
assert replay(obsolete)["review"] == "stale"
assert replay(valid)["state"] == "ok" and web(q="新组名")["groups"][0]["id"] == y
assert not any(row["revision"] == rev["portrait4"] for row in sync()["rows"])
print("PASS revoked data stays absent, manual conflicts reach Mac review and unrelated edits still replay")

# Distinct explicit group links must never be lost when two merges overlap.
# A link on just the absorbed group follows that identity until undo.
add_faces({"a1":[face(96,.1)], "b1":[face(97,.1)], "c1":[face(98,.1)]})
a1, b1, c1 = [at(n)["group"] for n in ("a1", "b1", "c1")]
change_on(web, "link", group=a1, model=candidate)
change_on(web, "link", group=c1, model=model)
both = queued(sync()["head"], "merge", groups=[a1,b1])
change_on(web, "merge", groups=[b1,c1])
assert at("b1")["profile"] == model
assert replay(both).get("review") == "models"
assert at("a1")["profile"] == candidate
event = next(e for e in history(mac) if e["action"] == "merge" and e["group"] == b1)
change_on(mac, "undo", event=event["id"])
assert at("b1")["profile"] is None and at("c1")["profile"] == model
print("PASS compatible profile link follows a merge and undo, two overlapping profile links stay separate")

# A later choice moved to a different group, so the older selection is
# the last valid cover of the original identity.
add_faces({"p0":[face(100,.1)], "p1":[face(100,.1)], "p2":[face(100,.1)]})
group = at("p0")["group"]
survivor = at("p1")["id"]
other = at("p2")["id"]
pending = queued(sync()["head"], "cover", group=group, member=survivor)
change_on(web, "cover", group=group, member=other)
change_on(web, "split", group=group, members=[other])
assert replay(pending)["state"] == "ok"
assert at("p1")["cover"] and at("p2")["cover"]
print("PASS only still-valid covers compete when a concurrent split takes the newest choice")

# EXIF is outside a JPEG's visual digest. Face leases are bound to the
# verified file digest, whereas subject confirmations use the visual digest.
for n in (1, 2):
    stem = f"portrait{n}"
    (root / (stem + ".arw")).write_bytes(stem.encode())
    metadata = Image.Exif()
    metadata[274] = 1
    Image.new("RGB", (16, 16), (12*n, 23, 42)).save(root / (stem + ".jpg"), exif=metadata)
assert ingest.scan(root) and ingest.scan(root, settle=0)
auth, rev = inventory()
lookup = {g["location"]: g for g in call("owner", "library.sync",
          policy=call("owner", "protection.sync")["epoch"])["groups"]}
auth, rev = inventory()
paired_groups = []
for n in (1, 2):
    stem = f"portrait{n}"
    files = lookup[stem]["files"]
    annotation = people.frame(ratings.identity(files), files)
    analysis = protection.frame(ratings.identity(files), files)
    assert annotation != analysis
    detection = face(460+n, .1)
    person = dict(id=str(uuid.uuid4()).upper(), version=str(uuid.uuid4()).upper(),
                  person=dict(frame=annotation, box=detection["box"], model=[profile, second_profile][n-1]["id"],
                              role="primary", session="", look="", representative=False))
    assert call("owner", "people.sync", edits=[person])["receipts"] == ["accepted"]
    payload = dict(revision=rev[stem], frame=analysis, choices=[],
                   faces=dict(width=16, height=16, digest=digest(rgb(n)), detections=[detection]))
    assert call("owner", "faces.publish", **auth, profile=FACE, row=payload)["state"] == "ok"
    paired_groups.append(at(stem)["group"])
assert paired_groups[0] != paired_groups[1]
assert mac("merge", groups=paired_groups, version=mac()["version"]) == dict(state="invalid", reason="models")
print("PASS confirmed subjects on RAW + EXIF JPEG prevent a cross-model merge")
