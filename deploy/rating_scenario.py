"""Public, authenticated rating operations on disposable inventory."""
import uuid

from device_client import DeviceClient
from device_scenario import admin


def edit(photo, stars, parents=(), source="Mac"):
    return dict(id=str(uuid.uuid4()).upper(), photo=photo, field="rating", source=source,
                base=[e["id"] for e in parents], initial=False,
                before=dict(choices={e["source"]: next(iter(e["after"]["choices"].values())) for e in parents}),
                after=dict(choices={source: stars}))


def check_ratings(service, photo, companion):
    def pair(name):
        return DeviceClient.pair(service.host, service.port, admin("invite", "mac"), name)
    a, b = pair("测试 A"), pair("测试 B")
    start = b.call("ratings.sync")["cursor"]
    first = edit(photo, 4)
    payload = dict(edits=[first])
    a.call("ratings.sync", payload)  # response lost
    receipt, = a.call("ratings.sync", payload)["receipts"]
    assert receipt == dict(id=first["id"], status="accepted")
    snapshot = b.call("ratings.sync", dict(cursor=start))
    event, = snapshot["events"]
    assert event["edit"] == first and event["actor"] == a.call("status")["id"]
    assert b.call("ratings.sync", dict(cursor=snapshot["cursor"]))["events"] == []
    print("PASS · authenticated rating delivery and idempotent retry")

    from ratings import current
    from server import database
    def heads(field="rating"):
        with database() as db:
            return {e["id"] for e in current(db, [photo], field)[photo]}

    left = edit(photo, 2, [first])
    right = edit(photo, 5, [first])
    late = edit(photo, 0, [left])
    favorite = dict(edit(photo, 1), field="favorite")
    def send(client, edits):
        return [r["status"] for r in client.call("ratings.sync", dict(edits=edits))["receipts"]]
    assert send(a, [edit(companion, 1)]) == ["unavailable"]
    assert send(a, [edit(photo, 6)]) == ["invalid"]
    assert send(a, [late]) == ["missing"]
    assert send(b, [right, favorite]) == ["accepted", "accepted"]
    assert send(a, [left, late]) == ["accepted", "accepted"]
    assert heads() == {late["id"], right["id"]} and heads("favorite") == {favorite["id"]}
    assert send(a, [dict(late, after=dict(choices={"Mac": 3}))]) == ["collision"]
    undo = dict(edit(photo, 2, [late]), undoOf=late["id"])
    assert send(a, [undo]) == ["stale"] and heads() == {late["id"], right["id"]}
    resolve = edit(photo, 1, [late, right])
    assert send(b, [resolve]) == ["accepted"] and heads() == {resolve["id"]}
    replay = a.call("ratings.sync", dict(cursor=str(uuid.uuid4())))
    assert replay["reset"] and len([e for e in replay["events"] if e["edit"]["photo"] == photo]) == 7
    assert not replay["events"][-2]["accepted"]
    print("PASS · reordered edits, independent fields, lost cursor, conflict, stale undo and resolution")

    lower = edit(photo, 3, [resolve], source="Web")
    lower["id"] = lower["id"].lower()
    assert send(b, [lower]) == ["accepted"]
    assert send(b, [dict(lower, id=lower["id"].upper())]) == ["accepted"]
    assert heads() == {lower["id"].upper()}
    chain = []
    for n in range(101):
        chain.append(edit(photo, n % 6, [chain[-1] if chain else lower]))
    assert send(a, chain[:100]) == ["accepted"] * 100 and send(a, chain[100:]) == ["accepted"]
    page = b.call("ratings.sync", dict(cursor=lower["id"]))
    assert not page["complete"] and len(page["events"]) == 100
    last = b.call("ratings.sync", dict(cursor=page["cursor"]))
    assert last["complete"] and last["events"][0]["edit"] == chain[-1]
    print("PASS · main-photo scope, UUID normalization, invalid input and paged journal")
