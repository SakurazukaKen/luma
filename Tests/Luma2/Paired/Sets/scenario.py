"""Two independent Mac homes, invitations and clocks on one disposable NAS."""
import asyncio
import base64
import hashlib
import json
import os
from types import SimpleNamespace
import uuid

from PIL import Image

import devices
import ingest


async def paired_sets(work, tls, invitation, binary, mode):
    originals = work / "originals"
    originals.mkdir()
    for n in range(1, 9):
        exif = Image.Exif()
        exif[34665] = {36867: f"2025:10:06 09:00:0{n}"}
        Image.new("RGB", (60, 60), (n * 20, 47, 87)).save(originals / f"{n}.jpg", exif=exif)
    assert ingest.scan(originals) and ingest.scan(originals, settle=0)

    lock = asyncio.Lock()
    operations = []
    edits = []
    clocks = []

    async def serve(reader, writer):
        async with lock:
            async def read():
                line = await reader.readline()
                request = json.loads(line[len(devices.PREFIX):])
                operations.append(request["op"])
                if request["op"] == "sets.sync" and "edit" in request["payload"]:
                    assert str(work) not in line.decode() and "before" not in request["payload"]["edit"]
                    edits.append(request)
                    if clocks:
                        # Alter only the clock at the simulated Mac boundary.
                        stamp = clocks.pop(0)
                        edit = request["payload"]["edit"]
                        if stamp is None:
                            edit["offset"] = 900_000
                        else:
                            edit["at"] = stamp - edit["offset"]
                        return devices.PREFIX + json.dumps(request).encode() + b"\n"
                return line
            await devices.handle(SimpleNamespace(readline=read), writer)

    service = await asyncio.start_server(serve, "127.0.0.1", 0, ssl=tls, limit=devices.LIMIT)
    async with service:
        port = str(service.sockets[0].getsockname()[1])
        peers = {}

        async def start(name):
            home = work / name / "home"
            home.mkdir(parents=True, exist_ok=True)
            client = await asyncio.create_subprocess_exec(
                binary, port, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                env=dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home)))
            peers[name] = client
            async with lock:
                client.stdin.write((invitation("mac") + "\n").encode())

        async def run(name, command, expected=None):
            client = peers[name]
            client.stdin.write((command + "\n").encode())
            await client.stdin.drain()
            while True:
                line = (await asyncio.wait_for(client.stdout.readline(), 35)).decode().strip()
                print(name, command, line)
                assert line
                if line.startswith("ok "):
                    break
            if expected:
                assert line[3:] == expected, (line, expected)
            return line[3:]

        async def restart(name, expected):
            peers[name].stdin.close()
            assert await peers[name].wait() == 0
            await start(name)
            await run(name, "sync", expected)

        try:
            await start("A")
            await run("A", "seed", "1=1234 5=56 7=78")
            await start("B")
            await run("B", "sync", "1=1234 5=56 7=78")
            if mode == "--links":
                from Sets.links import linked_sets
                await linked_sets(run, work, restart, edits, lock)
                assert not set(operations).intersection({"semantic.publish", "faces.publish", "surface.publish"})
                return
            operations.clear()
            # After undoing its first pin, the same photo may be selected
            # again. Undo it again to leave the group open to suggestions.
            for _ in range(2):
                await run("A", "cover 4", "4=1234 5=56 7=78")
                await run("A", "sync-open", "4=1234 5=56 7=78")
                await run("B", "sync", "4=1234 5=56 7=78")
                await run("A", "undo", "1=1234 5=56 7=78")
                for name in ("A", "B"):
                    await run(name, "sync", "1=1234 5=56 7=78")
            await run("B", "move 2 7", "1=134 7=278 5=56")
            await run("A", "move 1 5", "5=156 2=234 7=78")
            await run("A", "sync")
            await run("B", "sync", "5=156 7=278 3=34")
            await run("A", "sync", "5=156 7=278 3=34")
            # Same photo. B edited later but connects first.
            await run("A", "move 4 7")
            await asyncio.sleep(.15)
            await run("B", "move 4 5")
            await run("B", "sync")
            await run("A", "sync", "5=1456 7=278 3=3")
            await run("B", "sync", "5=1456 7=278 3=3")
            # An explicit exit also beats an earlier, late-arriving move.
            await run("B", "move 5 7")
            await asyncio.sleep(.15)
            await run("A", "move 5 -")
            await run("A", "sync")
            await run("B", "sync", "1=146 7=278 3=3 -=5")
            await run("A", "sync", "1=146 7=278 3=3 -=5")
            # A queued batch and its undo straddle B's edit to one member.
            await run("A", "move 14 7")
            await asyncio.sleep(.15)
            await run("B", "move 1 3")
            await run("B", "sync")
            await run("A", "undo", "1=146 7=278 3=3 -=5")
            await run("A", "sync", "3=13 7=2478 6=6 -=5")
            await run("B", "sync", "3=13 7=2478 6=6 -=5")
            # Uncontested undo also restores a valid, previously moved cover.
            await run("A", "move 7 6")
            await run("A", "undo")
            await run("A", "sync", "3=13 7=2478 6=6 -=5")
            await run("B", "sync", "3=13 7=2478 6=6 -=5")
            # The NAS cannot match a verified local-only photo yet.
            local = work / "A/home/9.jpg"
            exif[34665] = {36867: "2025:10:06 09:00:09"}
            Image.new("RGB", (60, 60), (222, 47, 87)).save(local, exif=exif)
            await run("A", "local", "3=13 7=2478 6=6 -=59")
            await run("A", "move 9 6")
            count = len(edits)
            await run("A", "sync")
            await run("B", "sync", "3=13 7=2478 6=6 -=5")
            assert count == len(edits)
            async with lock:
                (originals / "9.jpg").write_bytes(local.read_bytes())
                assert ingest.scan(originals) and ingest.scan(originals, settle=0)
            await run("A", "sync", "3=13 7=2478 6=69 -=5")
            await run("B", "sync", "3=13 7=2478 6=69 -=5")
            # Retry the accepted message after the original destination loses.
            saved = edits[-1]
            await run("B", "move 9 7")
            await run("B", "sync")
            async with lock:
                watch = dict(library=saved["payload"]["library"], sets=saved["payload"]["edit"]["id"])
                assert devices.dispatch(dict(saved, op="ratings.watch", payload=watch))["result"]["changed"]
                assert devices.dispatch(saved)["result"]["status"] == "accepted"
                wrong = dict(saved, payload=dict(saved["payload"], library=str(uuid.uuid4())))
                assert devices.dispatch(wrong)["result"]["state"] == "wrong-library"
                bad = dict(saved, payload=dict(saved["payload"], inventory="old"))
                assert devices.dispatch(bad)["result"]["state"] == "changed"
            await run("A", "sync-open", "3=13 7=24789 6=6 -=5")
            for name in ("A", "B"):
                await restart(name, "3=13 7=24789 6=6 -=5")
            # Identical corrected times use the NAS order. A consecutive
            # change is newer even when that Mac's clock goes backwards.
            clocks.extend([123_000, 123_000, 100_000, None, 99_000])
            await run("A", "move 9 3")
            await run("B", "move 9 6")
            await run("B", "sync")
            await run("A", "sync", "3=139 7=2478 6=6 -=5")
            await run("A", "move 9 7")
            await run("A", "sync")
            await run("B", "sync", "3=13 7=24789 6=6 -=5")
            await run("A", "move 9 3")
            await run("B", "move 9 6")
            await run("A", "sync")
            await run("B", "sync", "3=13 7=2478 6=69 -=5")
            await run("A", "sync", "3=13 7=2478 6=69 -=5")
            merged = await split_and_cover(run, clocks, edits, lock)
            await recycle_covers(run, originals, edits, lock)
            for name in ("A", "B"):
                await restart(name, "3=1239 4=468 -=57")
                await run(name, "ids", merged)
                await run(name, "adjusted", "129 46 5")
            assert not clocks
            assert not set(operations).intersection({"semantic.publish", "faces.publish", "surface.publish"})
        finally:
            for client in peers.values():
                client.stdin.close()
                await client.wait()


async def split_and_cover(run, clocks, edits, lock):
    # Merging protects the destination without overriding a concurrent
    # choice of cover there. The source is no longer visible.
    await run("A", "merge 6 7", "3=13 7=246789 -=5")
    merged = await run("A", "ids")
    await run("B", "cover 8", "3=13 8=2478 6=69 -=5")
    await run("A", "sync")
    await run("B", "sync", "3=13 8=246789 -=5")
    await run("A", "sync", "3=13 8=246789 -=5")
    # Concurrent choices use corrected gesture time. The later choice
    # reaches the NAS first. Equal / uncertain clocks use receipt order.
    for earlier, later, winner in ((90_000, 100_000, "4"), (110_000, 110_000, "2"), (None, 120_000, "2")):
        clocks.extend([later, earlier])
        await run("A", "cover 2")
        await run("B", "cover 4")
        await run("B", "sync")
        for name in ("A", "B"):
            await run(name, "sync", f"3=13 {winner}=246789 -=5")
    clocks.append(50_000)
    await run("A", "cover 8")  # successor after clock rollback
    for name in ("A", "B"):
        await run(name, "sync", "3=13 8=246789 -=5")

    # Undoing a choice on an already protected member restores its
    # predecessor as a new decision on both Macs.
    await run("A", "cover 9")
    await run("A", "undo", "3=13 8=246789 -=5")
    for name in ("A", "B"):
        await run(name, "sync", "3=13 8=246789 -=5")

    # Splitting names a new stable set. A later move steals its intended
    # cover. Both Macs independently elect the five-star remaining member.
    await run("A", "split 247", "3=13 2=247 8=689 -=5")
    split_ids = await run("A", "ids")
    await run("B", "rate 7 5")
    await run("B", "move 2 3")
    await run("A", "sync")
    split = edits[-1]
    await run("B", "sync", "3=123 7=47 8=689 -=5")
    await run("A", "sync", "3=123 7=47 8=689 -=5")
    # B's delayed repair has a higher clock than the new manual choice,
    # but was made against an obsolete version. Retry the original split.
    clocks.extend([100_000, 110_000, 120_000])
    await run("A", "cover 4")
    await run("A", "sync", "3=123 4=47 8=689 -=5")
    async with lock:
        assert devices.dispatch(split)["result"]["status"] == "accepted"
    for name in ("B", "A"):
        await run(name, "sync", "3=123 4=47 8=689 -=5")
        await run(name, "ids", split_ids)

    # A subsequent change to the destination's cover invalidates the
    # complete merge inverse, including both moved members and the source.
    await run("A", "merge 4 8")
    await run("A", "sync-open", "3=123 8=46789 -=5")
    await run("B", "cover 6")
    await run("B", "sync", "3=123 6=46789 -=5")
    await run("A", "undo", "3=123 4=47 8=689 -=5")
    for name in ("A", "B"):
        await run(name, "sync", "3=123 6=46789 -=5")

    # Only 7 has a cached preview on this Mac. Editing another member
    # while offline must not publish that fallback.
    await run("B", "offline 37", "3=123 7=46789 -=5")
    await run("B", "move 9 3")
    for name in ("B", "A"):
        await run(name, "sync", "3=1239 6=4678 -=5")
    return merged


async def recycle_covers(run, originals, edits, lock):
    record = dict(id=str(uuid.uuid4()), location="6", files=["6.jpg"],
                  frame=base64.b64encode(hashlib.sha256((originals / "6.jpg").read_bytes()).digest()).decode())

    async def change(action, **kwargs):
        async with lock:
            payload = dict(records=[dict(record, action=action, **kwargs)])
            assert "result" in devices.dispatch(dict(edits[-1], op="protection.sync", payload=payload))
            assert ingest.scan(originals) and ingest.scan(originals, settle=0)

    # One Mac elects a permanent replacement and syncs it. The other Mac
    # does not reconnect until the old cover has been restored.
    await change("soft")
    await run("A", "sync", "3=1239 7=478 -=5")
    await run("A", "sync", "3=1239 7=478 -=5")
    await change("restore")
    for name in ("B", "A"):
        await run(name, "sync", "3=1239 7=4678 -=5")

    # Purge a different cover. A later import of the very same bytes is
    # a new copy and cannot recover either membership or cover protection.
    old = originals / "7.jpg"
    data = old.read_bytes()
    record = dict(id=str(uuid.uuid4()), location="7", files=["7.jpg"],
                  frame=base64.b64encode(hashlib.sha256(data).digest()).decode())
    await change("purge", purgedAt=1_700_000_000)
    await run("A", "sync", "3=1239 4=468 -=5")
    await run("A", "sync", "3=1239 4=468 -=5")
    async with lock:
        old.rename(originals.parent / "purged.jpg")
        old.write_bytes(data)
        assert ingest.scan(originals) and ingest.scan(originals, settle=0)
    for name in ("B", "A"):
        await run(name, "sync", "3=1239 4=468 -=57")
