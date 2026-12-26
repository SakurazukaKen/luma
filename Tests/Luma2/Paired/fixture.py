"""Disposable Mac + NAS loopback. The only originals are generated in this process."""
import asyncio
import base64
import hashlib
import json
import logging
import os
from pathlib import Path
import ssl
import sys
from types import SimpleNamespace
import uuid

from PIL import Image
import psycopg

import analysis_admin
import devices
import ingest
import jobs
import ratings
from server import database, device_invitation

work = Path(os.environ["PGHOST"])
if (not work.name.startswith("luma-paired.") or work.parent != Path("/private/tmp")
        or work.resolve() != work or not (work / "data-pg").is_dir()
        or os.environ["HOME"] != str(work / "home") or not __debug__):
    raise SystemExit("Run only in a fresh isolated PGlite directory")
logging.getLogger("exifread").setLevel(logging.ERROR)  # synthetic PNGs carry no EXIF
root = work / "originals"
FACE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"

# PGlite multiplexes libpq clients on a single backend. Reset its session-local
# objects on disconnect and serialize incoming requests at the socket boundary.
close = psycopg.Connection.close


def disconnect(db):
    if not db.closed:
        db.rollback()
        db.autocommit = True
        db.execute("DISCARD TEMP")
        db.execute("SELECT pg_advisory_unlock_all()")
        db.execute("DEALLOCATE ALL")
    close(db)


psycopg.Connection.close = disconnect


def digest(data):
    return base64.b64encode(hashlib.sha256(data).digest()).decode()


def invitation(role):
    with database() as db:
        return device_invitation(db, pin, role)


def call(credential, operation, **payload):
    reply = devices.dispatch(dict(token=credential, op=operation, payload=payload))
    assert "result" in reply, operation
    return reply["result"]


def pair(role):
    return call(invitation(role).split(".")[-1], "pair", role=role, name="fixture")["token"]


def inventory():
    policy = call(owner, "protection.sync")
    assert call(owner, "protection.ack", token=policy["token"], epoch=policy["epoch"])["accepted"]
    page = call(owner, "library.sync", policy=policy["epoch"])
    assert page["complete"]
    return (dict(token=policy["token"], inventory=page["cursor"]),
            {row["location"]: str(row["revision"]) for row in page["groups"]})


def photo(n):
    return root / "album" / f"{n:03d}.png"


def seed():
    root.mkdir()
    (root / "album").mkdir()
    (root / "control").mkdir()
    for n in range(1, 82):
        Image.new("RGB", (480, 640), (n, 47, 87)).save(photo(n))
    Image.new("RGB", (32, 32), (1, 2, 3)).save(root / "control/other.png")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    auth, revisions = inventory()
    assert len(revisions) == 82
    with database() as db:
        jobs.install(db, FACE)

    def panel(action, **options):
        return analysis_admin.panel(dict(module="face", profile=FACE, action=action, **options))
    policy = panel("status")["policy"]
    for n in range(1, 82):
        revision = revisions[f"album/{n:03d}"]
        assert panel("dispatch", revisions=[revision], policy=policy, target=None)["state"] == "ok"
        lease = call(worker, "jobs.claim", profile=FACE, backend="mac", extensions=["png", "jpg", "jpeg"])
        assert lease["state"] == "leased" and lease["frame"] == digest(photo(n).read_bytes())
        ticket = dict(profile=FACE, lease=lease["lease"])
        assert call(worker, "jobs.input", **ticket, offset=0)["digest"] == lease["frame"]
        vector = [float(i == max(0, n-33)) for i in range(512)]
        face = dict(box=[.1, .1, .3, .6], eyes=[], confidence=.97, vector=vector)
        faces = dict(width=480, height=640, digest=digest(Image.open(photo(n)).tobytes()), detections=[face])
        assert call(worker, "jobs.submit", **ticket, faces=faces)["state"] == "accepted"
    page = call(owner, "faces.groups", **auth, action="list", limit=80)
    assert page["total"] == 49 and page["groups"][0]["count"] == 33
    version = page["version"]
    for n, group in enumerate(page["groups"]):
        version = call(owner, "faces.groups", **auth, action="rename", group=group["id"],
                       version=version, name=f"同场 {n}")["version"]
    print("NAS seeded 82 photos, 49 groups", flush=True)


def edit(name):
    if name == "append":
        Image.new("RGB", (32, 32), (1, 3, 4)).save(root / "control/new.png")
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        (work / "delay").touch()

    if name in ("rate", "restore"):
        after = 4 if name == "rate" else 0
        photo_id = digest((root / "control/other.png").read_bytes())
        with database() as db:
            current = ratings.current(db, [photo_id])[photo_id]
        change = dict(id=str(uuid.uuid4()).upper(), field="rating", photo=photo_id, initial=False, source="Mac",
                      base=[e["id"] for e in current], before=current[0]["after"] if current else dict(choices={}),
                      after=dict(choices={"Mac": after}))
        assert call(owner, "ratings.sync", edits=[change])["receipts"][0]["status"] == "accepted"
        with database() as db:
            assert ratings.current(db, [photo_id])[photo_id][0]["after"] == change["after"]
    if name in ("rename", "restore"):
        auth, _ = inventory()
        page = call(owner, "faces.groups", **auth, action="list")
        updated = "同场 已改" if name == "rename" else "同场 10"
        assert call(owner, "faces.groups", **auth, action="rename", group=page["groups"][10]["id"],
                    version=page["version"], name=updated)["state"] == "ok"
        assert call(owner, "faces.groups", **auth, action="list")["groups"][10]["name"] == updated


async def run():
    lock = asyncio.Lock()
    async def serve(reader, writer):
        async with lock:
            async def delayed():
                line = await reader.readline()
                flag = work / "delay"
                if flag.exists() and json.loads(line[len(devices.PREFIX):])["op"] == "library.sync":
                    flag.unlink()
                    await asyncio.sleep(1)
                return line
            await devices.handle(SimpleNamespace(readline=delayed), writer)
    service = await asyncio.start_server(serve, "127.0.0.1", 0, ssl=tls, limit=devices.LIMIT)
    async with service:
        port = str(service.sockets[0].getsockname()[1])
        client = await asyncio.create_subprocess_exec(sys.argv[1], port, stdin=asyncio.subprocess.PIPE)
        client.stdin.write((invitation("mac") + "\n").encode())
        await client.stdin.drain()
        client.stdin.close()
        try:
            while client.returncode is None:
                for name in ("rate", "rename", "restore", "append"):
                    flag = work / name
                    if flag.exists():
                        async with lock:
                            edit(name)
                            flag.unlink()
                await asyncio.sleep(.025)
        finally:
            if client.returncode is None:
                client.terminate()
                await client.wait()
        return client.returncode


with database() as db:
    assert db.execute("SELECT inet_server_addr() IS NULL, current_setting('listen_addresses')").fetchone() == (True, "")
    assert not db.execute("SELECT FROM pg_tables WHERE schemaname IN ('public','luma_ai') LIMIT 1").fetchone()
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
pin = devices.fingerprint(devices.certificate(devices.initialize(tls)))
owner, worker = pair("mac"), pair("worker")
if sys.argv[2:] in (["--sets"], ["--links"]):
    from Sets.scenario import paired_sets
    asyncio.run(paired_sets(work, tls, invitation, sys.argv[1], sys.argv[2]))
    sys.exit(0)
seed()
sys.exit(asyncio.run(run()))
