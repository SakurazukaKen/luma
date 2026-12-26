"""Two isolated Macs organize a linked export on the disposable paired NAS."""
import asyncio
import uuid

from PIL import Image

import devices
import ingest


async def linked_sets(run, work, restart, edits, lock):
    originals = work / "originals"
    unchanged = {path: path.read_bytes() for path in originals.glob("*.jpg")}
    # A hand-picked export leaves its original set via a link. The other
    # Mac has a different top-rated candidate when it receives the repair.
    await run("A", "cover 4")
    await run("A", "sync")
    await run("B", "sync", "4=1234 5=56 7=78")
    await run("A", "link 4 5", "1=123 5=456 7=78")
    await run("A", "sync")
    await run("B", "rate 2 5")
    await run("B", "sync", "1=123 5=456 7=78")
    await run("B", "rate 2 0")
    await run("B", "sync")
    await run("A", "unlink 4")
    for name in ("A", "B"):
        await run(name, "sync", "1=1234 5=56 7=78")
    await run("A", "move 1 5", "5=156 2=234 7=78")
    await run("A", "sync")
    await run("B", "sync", "5=156 2=234 7=78")
    await run("A", "link 8 3", "5=156 2=2348 7=7")
    await run("A", "sync")
    async with lock:
        link = edits[-1]
        wrong = dict(link, payload=dict(link["payload"], library=str(uuid.uuid4())))
        assert devices.dispatch(wrong)["result"]["state"] == "wrong-library"
    await run("B", "sync-open", "5=156 2=2348 7=7")
    await run("B", "inspect 8", "3 0")

    # An export with no retained placement must not be copied into a set
    # by an offline follow after the other Mac has removed the association.
    await run("B", "move 3 5", "5=13568 2=24 7=7")
    await run("A", "unlink 8")
    await run("A", "sync")
    await run("B", "sync", "5=1356 2=24 7=78")
    await run("B", "move 3 2")
    await run("B", "sync")
    await run("A", "sync", "5=156 2=234 7=78")
    await run("A", "link 8 3")
    await run("A", "sync")
    link = edits[-1]
    await run("B", "sync", "5=156 2=2348 7=7")

    # B can move only the original, undo the second move and restore both.
    await run("B", "move 3 5", "5=13568 2=24 7=7")
    await run("B", "sync")
    await run("A", "sync", "5=13568 2=24 7=7")
    await run("B", "move 3 7", "5=156 2=24 7=378")
    await run("B", "undo", "5=13568 2=24 7=7")
    await run("B", "sync", "5=13568 2=24 7=7")
    await run("A", "sync", "5=13568 2=24 7=7")

    # An explicit move wins over a following move, even when made earlier.
    await run("A", "rate 8 5")
    await run("A", "move 8 -", "5=1356 2=24 7=7 -=8")
    await asyncio.sleep(.15)
    await run("B", "rate 3 2")
    await run("B", "move 3 7", "5=156 2=24 7=378")
    await run("B", "sync")
    following = edits[-1]
    await run("A", "sync", "5=156 2=24 7=37 -=8")
    async with lock:
        for saved in (link, following):
            assert devices.dispatch(saved)["result"]["status"] == "accepted"
    await run("B", "sync", "5=156 2=24 7=37 -=8")
    await run("B", "move 3 2", "5=156 2=234 7=7 -=8")
    await run("B", "sync")
    for name in ("A", "B"):
        await restart(name, "5=156 2=234 7=7 -=8")
        await run(name, "inspect 8", "3 5")
        await run(name, "inspect 3", "- 2")

    # A and B concurrently choose different new placements for the export.
    # The later manual change survives a reconnect and a repeated old link.
    await run("A", "move 8 5")
    await asyncio.sleep(.15)
    await run("B", "move 8 7")
    await run("B", "sync")
    await run("A", "sync", "5=156 2=234 7=78")
    async with lock:
        assert devices.dispatch(link)["result"]["status"] == "accepted"
    await run("B", "sync", "5=156 2=234 7=78")
    await run("B", "unlink 8")
    await run("B", "sync")
    async with lock:
        assert devices.dispatch(link)["result"]["status"] == "accepted"
    await run("A", "sync", "5=156 2=234 7=78")
    await run("A", "inspect 8", "- 5")
    await run("A", "inspect 3", "- 2")

    # The same local photo is an unmatched export and an unmatched original.
    local = work / "A/home/9.jpg"
    exif = Image.Exif()
    exif[34665] = {36867: "2025:10:06 09:00:09"}
    Image.new("RGB", (60, 60), (222, 47, 87)).save(local, exif=exif)
    await run("A", "local", "5=156 2=234 7=78 -=9")
    count = len(edits)
    await run("A", "link 4 9")
    await run("A", "move 4 7", "5=156 2=23 7=478 -=9")
    await run("A", "link 9 3", "5=156 2=239 7=478")
    await run("A", "sync")
    await run("B", "sync", "5=156 2=234 7=78")
    await run("B", "inspect 4", "- 0")
    assert len(edits) == count
    async with lock:
        (originals / "9.jpg").write_bytes(local.read_bytes())
        assert ingest.scan(originals) and ingest.scan(originals, settle=0)
    await run("A", "sync", "5=156 2=239 7=478")
    await run("B", "sync", "5=156 2=239 7=478")
    await run("B", "inspect 4", "9 0")
    await run("B", "inspect 9", "3 0")
    await run("B", "move 3 5", "5=13569 2=2 7=478")
    await run("B", "sync")
    await run("A", "sync", "5=13569 2=2 7=478")

    # Undoing a standalone move restores following. After an unlink,
    # a disconnected peer's old following move can only move the original.
    await run("A", "move 9 -", "5=1356 2=2 7=478 -=9")
    await run("A", "undo", "5=13569 2=2 7=478")
    await run("A", "sync")
    await run("B", "sync", "5=13569 2=2 7=478")
    await run("B", "move 3 2", "5=156 2=239 7=478")
    await run("B", "sync")
    await run("A", "sync", "5=156 2=239 7=478")
    await run("B", "move 3 7", "5=156 2=2 7=34789")
    await run("A", "unlink 9", "5=156 2=239 7=478")
    await run("A", "sync")
    await run("B", "sync", "5=156 2=29 7=3478")
    await run("B", "inspect 9", "- 0")
    await run("A", "sync", "5=156 2=29 7=3478")
    assert all(path.read_bytes() == data for path, data in unchanged.items())
    assert (originals / "9.jpg").read_bytes() == local.read_bytes()
