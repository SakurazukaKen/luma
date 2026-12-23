"""Mac stars-only reconciliation on an empty, private Unix-only PostgreSQL cluster."""
import base64
import os
from pathlib import Path
import sys
import uuid

from psycopg.types.json import Jsonb

import devices
import ingest
import people
import protection
import ratings
from server import database

tmp = Path(sys.argv[1]).resolve(strict=True)
if (not os.environ.get("PGHOST", "").startswith("/") or not tmp.is_dir() or
        not tmp.is_relative_to(Path("/tmp").resolve()) or tmp == Path("/tmp").resolve()):
    raise RuntimeError("Expected a private Unix socket and a scratch directory")

a, b, c, jpg = [base64.b64encode(bytes([i]) * 32).decode() for i in range(4)]
with database() as db:
    if (db.execute("SELECT inet_server_addr() IS NULL,current_setting('listen_addresses')").fetchone() != (True, "")
            or db.execute("SELECT FROM pg_tables WHERE schemaname IN ('public','luma_ai') LIMIT 1").fetchone()):
        raise RuntimeError("Expected empty private database")
    ingest.install(db)
    ratings.install(db)
    people.install(db)
    db.execute("""
        CREATE TABLE public.devices(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, role text,
            revoked timestamptz, digest text, last_seen timestamptz, worker_seen timestamptz, joined_epoch bigint DEFAULT 0);
        INSERT INTO public.nas_volume VALUES(true,1,1,true)
    """)
    for role in ("mac", "worker"):
        db.execute("INSERT INTO public.devices(name,role,digest) VALUES (%s,%s,%s)",
                   (role, role, devices.digest(role)))
    for name, state, photo in (("a", "ready", a), ("another", "ready", a), ("b", "ready", b),
                               ("c", "settling", c), ("bad", "ready", jpg)):
        files = [{"path": name + ".arw", "sha256": photo if photo != jpg else a},
                 {"path": name + ".jpg", "sha256": jpg}]
        db.execute("""INSERT INTO public.nas_groups(location,state,stamps,observed,files,photo)
                      VALUES (%s,%s,'{}',0,%s,%s)""", (name, state, Jsonb(files), photo))


def call(op, **payload):
    return devices.dispatch(dict(token="mac", op=op, payload=payload))["result"]


def edit(photo, value, field="rating", source="Mac"):
    return dict(id=str(uuid.uuid4()).upper(), field=field, photo=photo, source=source, initial=source=="旧版回执",
                base=[], before=dict(choices={}), after=dict(choices={source:value}))


policy = call("protection.sync")
stamp = dict(token=policy["token"], epoch=policy["epoch"])
request = dict(protection=stamp, photos=[b, c, a, jpg])
assert call("ratings.match", **request) == {"state": "changed"}
assert call("protection.ack", **stamp)["accepted"]
inventory = call("library.sync", policy=stamp["epoch"])
assert inventory["complete"]
assert call("protection.check", **stamp, checkInventory=inventory["cursor"]) == dict(current=True, thumbnails=1, inventoryCurrent=True)
assert call("protection.check", **stamp, checkInventory="missing") == dict(current=True, thumbnails=1, inventoryCurrent=False)
assert devices.dispatch(dict(token="worker", op="ratings.match", payload=request)) == {"error": "forbidden"}
assert call("ratings.match", **request) == dict(state="ok", known=[b, a])
assert call("ratings.match", **dict(request, photos=[a, a])) == dict(state="invalid")
assert call("ratings.match", **dict(request, protection=dict(stamp, epoch=stamp["epoch"] + 1))) == dict(state="changed")
with database() as db:
    device = db.execute("SELECT id FROM public.devices WHERE role='mac'").fetchone()[0]
    assert protection.current_inventory(db, device, inventory["cursor"])
    db.execute("UPDATE public.nas_volume SET online=false")
assert call("ratings.match", **request) == dict(state="offline")
with database() as db:
    db.execute("UPDATE public.nas_volume SET online=true")
print("PASS primary SHA, pair, duplicate, pending, offline, policy, worker, inventory unchanged")

star = dict(scope="stars", protection=stamp)
clear, favorite = edit(a, 0), edit(a, 1, "favorite")
history = call("ratings.sync", edits=[clear, favorite])
assert len(history["events"]) == 2 and "scope" not in history
pull = call("ratings.sync", **star, edits=[])
assert pull["scope"] == "stars" and pull["protected"] and pull["cursor"] == clear["id"]
assert [row["edit"] for row in pull["events"]] == [clear]
assert call("ratings.watch", scope="stars", library=pull["library"], cursor=pull["cursor"]) == {"changed": False}
assert call("ratings.sync", **star, edits=[edit(b, 1, "favorite")])["state"] == "invalid"
marks = dict(scope="marks", protection=stamp)
marked = call("ratings.sync", **marks, edits=[])
assert marked.get("scope") == "marks" and [row["edit"] for row in marked["events"]] == [favorite], marked
assert call("ratings.sync", **marks, edits=[edit(b, 1)])["state"] == "invalid"
assert call("ratings.sync", **marks, cursor=marked["cursor"], edits=[])["events"] == []
print("PASS protected collection edits use a separate stream while ratings are paused")
late, first = edit(a, 4, source="旧版回执"), edit(b, 5, source="旧版回执")
page = call("ratings.sync", **star, cursor=pull["cursor"], edits=[late, first])
assert [row["status"] for row in page["receipts"]] == ["stale", "accepted"]
assert [row["accepted"] for row in page["events"]] == [False, True]
assert call("ratings.sync", **star, cursor=page["cursor"], edits=[late, first])["events"] == []
assert [row["edit"] for row in call("ratings.sync", cursor=clear["id"])["events"]] == [favorite, late, first]
with database() as db:
    assert ratings.current(db, [a,b]) == {a:[clear], b:[first]}
    assert ratings.current(db, [a,b], "favorite") == {a:[favorite], b:[]}
    protection.exclude(db, "private", False)
assert call("ratings.match", **request) == {"state":"changed"}
assert call("ratings.sync", **star, edits=[edit(b, 1)]) == {"changed":True}
print("PASS independent stars stream, old clients, explicit clear race, safe retry and revocation")
