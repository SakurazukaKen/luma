"""Two independent Mac homes, invitations and clocks on one disposable NAS."""
import asyncio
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

        try:
            await start("A")
            await run("A", "seed", "1=1234 5=56 7=78")
            await start("B")
            await run("B", "sync", "1=1234 5=56 7=78")
            if mode == "--links":
                from Sets.links import linked_sets
                await linked_sets(run, work, peers, start, edits, lock)
                return
            operations.clear()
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
                peers[name].stdin.close()
                assert await peers[name].wait() == 0
                await start(name)
                await run(name, "sync", "3=13 7=24789 6=6 -=5")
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
            assert not clocks
            assert not set(operations).intersection({"semantic.publish", "faces.publish", "surface.publish"})
        finally:
            for client in peers.values():
                client.stdin.close()
                await client.wait()
