"""Only a disposable Postgres cluster, no device listener or mounted originals."""
import hashlib
import json
import logging
import os
import sys
import uuid
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import devices
import ingest
import job_input
import renditions
import protection
from server import database


if not os.environ.get("PGHOST", "").startswith("/tmp/luma40."):
    raise RuntimeError("Run test_database.sh --ingest-batches")


def inventory():
    with database() as db:
        return ingest.page(db), ingest.progress(db)


logging.getLogger("exifread").setLevel(logging.ERROR)
with TemporaryDirectory() as tmp:
    root = Path(tmp) / "originals"
    root.mkdir()
    older, recent = root / "260101", root / "261201"
    older.mkdir()
    recent.mkdir()
    (older / "old.jpg").write_bytes(b"old")
    for index in range(33):
        for extension in ("ARW", "JPG", "xmp"):
            (recent / f"IMG{index:02}.{extension}").write_bytes(b"abc")
    with database() as db:
        ingest.install(db)

    class Interrupted(Exception):
        pass

    open_file = os.open
    live = []

    def stop_at(name):
        def interrupt(target, *args, **kwargs):
            if target == name:
                # Even startup DDL can complete while the scanner is reading a
                # file. A transaction left open on the groups table blocks it.
                with database() as reader:
                    ingest.install(reader)
                    live.append((ingest.page(reader), ingest.progress(reader)))
                raise Interrupted
            return open_file(target, *args, **kwargs)

        return patch("os.open", interrupt)

    # A valid Mac receipt in an otherwise unverified library may be checked
    # immediately. Losing power before the first traversal finishes must not
    # hide that batch or publish any of its unverified neighbours.
    marker = recent / (".luma-transfer-" + hashlib.sha256(b"img32").hexdigest()[:32])
    proof = {f"IMG32.{ext}": "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=" for ext in ("ARW", "JPG", "xmp")}
    marker.write_text(json.dumps(dict(complete=True, sha256=proof)))
    with stop_at(older.name):
        try:
            ingest.scan(root, automatic=True)
        except Interrupted:
            pass
        else:
            raise AssertionError("Second directory never started")
    first, report = inventory()
    assert first["online"] and first["count"] == 1
    assert report["lastSuccess"] is None and report["settling"] == 32
    assert [g["location"] for g in first["groups"] if g["state"] == "ready"] == ["261201/img32"]
    marker.unlink()
    (recent / "IMG32.ARW").write_bytes(b"abc")
    print("PASS · only a verified complete transfer is visible before the first traversal ends")

    os.environ.pop("LUMA_GEMMA_AUTO_ENQUEUE", None)
    os.environ["LUMA_IO_PRESSURE"] = os.devnull
    scan = partial(ingest.scan, root)
    # A previous successful check of an empty directory is not the first
    # observation of a library that is subsequently attached.
    for folder in (older, recent):
        folder.rename(Path(tmp) / folder.name)
    assert devices.inventory_pass(scan, 300) == 300
    assert inventory()[1]["checked"] == 0
    for folder in (older, recent):
        (Path(tmp) / folder.name).rename(folder)
    assert devices.inventory_pass(scan, 300) == 30
    initial, status = inventory()
    assert initial["count"] == 0 and status["settling"] == 34
    assert status["interval"] == 300 and 30 <= status["nextCheck"] - status["lastSuccess"] < 35
    assert devices.inventory_pass(scan, 300) == 300
    again, status = inventory()
    assert again == initial
    print("PASS · first follow-up at 30 seconds, no premature verification, normal interval restored")

    # Interrupt the next batch while a separate reader is browsing the first.
    with stop_at("IMG00.ARW"):
        try:
            ingest.scan(root, automatic=True, settle=0)
        except Interrupted:
            pass
        else:
            raise AssertionError("Second batch never started")

    partial, report = inventory()
    assert live[-1] == (partial, report)
    assert partial["online"] and partial["count"] == 32, partial["count"]
    assert (report["checked"], report["ready"], report["settling"], report["transferring"]) == (32, 32, 2, 0)
    assert report["lastSuccess"] == status["lastSuccess"]
    with database() as db:
        page = ingest.sync(db, uuid.uuid4(), {})
    assert [group["location"] for group in page["groups"]] == [f"261201/img{i:02}" for i in range(32, 0, -1)]
    assert all(len(g["files"]) == 3 and all(f["sha256"] == "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="
                                            for f in g["files"]) for g in page["groups"])
    print("PASS · newest complete groups and progress survive an interrupted folder")

    # A restart can re-list the directory, but cannot reread already verified
    # originals. Count actual file system enumerations, regardless of API.
    listings = []
    recent_stat = recent.stat()

    def audit(event, args):
        if event in {"os.scandir", "os.listdir"}:
            target = args[0]
            info = os.fstat(target) if isinstance(target, int) else os.stat(target)
            if os.path.samestat(recent_stat, info):
                listings.append(event)

    def resume(name, *args, **kwargs):
        if isinstance(name, str) and name.startswith("IMG"):
            assert name.startswith("IMG00."), name
        return open_file(name, *args, **kwargs)

    sys.addaudithook(audit)
    with patch("os.open", resume):
        assert ingest.scan(root, automatic=True, settle=0)
    assert len(listings) == 1, listings
    resumed, report = inventory()
    assert resumed["count"] == report["ready"] == report["checked"] == 34
    assert [g for g in resumed["groups"] if g["revision"] <= partial["revision"]] == [
        g for g in partial["groups"] if g["state"] == "ready"]
    print("PASS · one directory listing on resume, no reread of verified originals")

    # Editing an earlier member in place leaves the directory stamp unchanged.
    # A late edit must not survive the final consistency check for that folder.
    (recent / "IMG00.ARW").write_bytes(b"new")
    assert ingest.scan(root, automatic=True)
    edits = []

    def edit_previous(name, *args, **kwargs):
        if name == "IMG00.ARW" and not edits:
            edits.append((recent / "IMG32.ARW").write_bytes(b"changed"))
        return open_file(name, *args, **kwargs)

    with patch("os.open", edit_previous):
        assert ingest.scan(root, automatic=True, settle=0)
    edited, status = inventory()
    assert edits and (status["checked"], status["ready"], status["settling"]) == (34, 33, 1), status
    changed, = (g for g in edited["groups"] if g["location"] == "261201/img32")
    assert changed["state"] == "settling" and changed["files"] == []
    print("PASS · editing an earlier batch in place invalidates stale evidence without double-counting")

    # Add an attachment and a new photo between enumeration and readback.
    # Re-listing must invalidate the old composition and include the newcomer.
    arrivals = []

    def arrive(name, *args, **kwargs):
        if name == "IMG32.ARW" and not arrivals:
            arrivals.append((recent / "IMG32.acr").write_bytes(b"sidecar"))
            (recent / "IMG33.ARW").write_bytes(b"fresh")
        return open_file(name, *args, **kwargs)

    with patch("os.open", arrive):
        assert ingest.scan(root, automatic=True, settle=0)
    arrived, status = inventory()
    assert arrivals and (status["checked"], status["ready"], status["settling"]) == (35, 33, 2)
    assert {g["location"] for g in arrived["groups"] if g["state"] == "settling"} == {
        "261201/img32", "261201/img33"}
    assert ingest.scan(root, automatic=True, settle=0)
    verified, status = inventory()
    changed, = (g for g in verified["groups"] if g["location"] == "261201/img32")
    assert len(changed["files"]) == 4 and status["ready"] == 35
    print("PASS · new sidecar and group trigger a fresh listing and stability observation")

    (recent / "IMG00.ARW").write_bytes(b"replacement")
    assert ingest.scan(root, automatic=True)
    checkpoint, status = inventory()
    (older / "old.jpg").unlink()
    disconnected = Path(tmp) / "disconnected"

    def swap_volume(name, *args, **kwargs):
        if name == "IMG00.ARW" and not disconnected.exists():
            root.rename(disconnected)
            root.mkdir()
        return open_file(name, *args, **kwargs)

    with patch("os.open", swap_volume):
        assert not ingest.scan(root, automatic=True, settle=0)
    failed, report = inventory()
    assert failed == dict(checkpoint, online=False)
    assert report["lastSuccess"] == status["lastSuccess"]
    root.rmdir()
    disconnected.rename(root)
    assert ingest.scan(root, automatic=True, settle=0)
    restored, report = inventory()
    assert restored["online"] and restored["count"] == report["checked"] == 34
    assert [g["location"] for g in restored["groups"] if g["state"] == "missing"] == ["260101/old"]
    print("PASS · volume replacement rolls back the interrupted batch and defers missing until success")

    # A Mac publishes a new receipt using atomic rename while we enumerate.
    # Two changes in succession must defer the scan, not disconnect the NAS.
    original_listing = ingest.listing
    def publish_during_scan(fd, folder):
        result = original_listing(fd, folder)
        if not folder:
            before = os.fstat(fd).st_mtime_ns
            temp = root / ".uploading"
            temp.write_bytes(b"{}")
            temp.replace(root / ".luma-transfer-test")
            # tmpfs can coalesce both renames into the same clock tick.
            os.utime(fd, ns=(before, before + 1_000_000_000))
        return result
    with patch.object(ingest, "listing", publish_during_scan):
        try:
            ingest.scan(root, automatic=True)
        except ingest.ScanBusy:
            pass
        else:
            raise AssertionError("Expected an incomplete scan")
    after_busy, busy_status = inventory()
    assert after_busy == restored and busy_status["lastSuccess"] == report["lastSuccess"]
    (root / ".luma-transfer-test").unlink()
    print("PASS · concurrent receipt publication keeps the verified volume online")

    # A Mac removal can arrive before the file is moved. Once reconfirmed,
    # that same deleted copy must remain hidden and keep its revision.
    copy = recent / "IMG33.ARW"
    group, = (g for g in restored["groups"] if g["location"] == "261201/img33")
    removal = dict(id=str(uuid.uuid4()), location=group["location"], frame=group["files"][0]["sha256"],
                   action="soft", files=[copy.name], revision=group["revision"])
    with database() as db:
        protection.sync(db, None, dict(records=[removal]))
    assert ingest.scan(root, automatic=True)
    removed, status = inventory()
    assert removed["count"] == 33
    os.utime(copy, (100, 100))
    assert ingest.scan(root, automatic=True) and ingest.scan(root, automatic=True, settle=0)
    removed, _ = inventory()
    assert removed["count"] == 33 and removed["groups"][-1]["state"] == "removed"
    assert ingest.scan(root, automatic=True)
    assert inventory()[0] == removed
    with database() as db:
        protection.sync(db, None, dict(records=[dict(removal, action="restore")]))
    assert ingest.scan(root, automatic=True)
    assert inventory()[0]["count"] == 33
    assert ingest.scan(root, automatic=True, settle=0)
    returned, _ = inventory()
    assert returned["count"] == 34
    with database() as db:
        protection.sync(db, None, dict(records=[dict(removal, id=str(uuid.uuid4()), revision=returned["revision"])]))
    assert inventory()[0]["count"] == 33
    source = copy.rename(recent / ".old")
    copy.write_bytes(source.read_bytes())
    assert ingest.scan(root, automatic=True)
    assert inventory()[0]["count"] == 33
    assert ingest.scan(root, automatic=True, settle=0)
    assert inventory()[0]["count"] == 34
    print("PASS · deleted copy stays hidden without churn, replacement requires full verification")

    # Pending receipts do not expire. Hidden originals, symbolic links and
    # trash remain absent. AI exclusion leaves normal browsing available.
    marker = recent / (".luma-transfer-" + hashlib.sha256(b"img01").hexdigest()[:32])
    marker.write_text('{"complete":false}')
    (recent / ".hidden.jpg").write_bytes(b"hidden")
    (older / "link.jpg").symlink_to(recent / "IMG01.JPG")
    (root / "linked").symlink_to(recent, target_is_directory=True)
    (root / "#Recycle").mkdir()
    (root / "#Recycle" / "bin.jpg").write_bytes(b"hidden")
    with database() as db:
        protection.exclude(db, recent.name, False)
    assert ingest.scan(root, automatic=True, settle=0)
    pending, report = inventory()
    assert (report["checked"], report["ready"], report["transferring"]) == (34, 33, 1)
    marker.unlink()
    assert ingest.scan(root, automatic=True, settle=0)
    assert inventory()[0] == pending
    proof = {f"IMG01.{ext}": "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=" for ext in ("ARW", "JPG", "xmp")}
    marker.write_text(json.dumps(dict(complete=True, sha256=proof)))
    assert ingest.scan(root, automatic=True)
    regular, report = inventory()
    assert (report["ready"], report["transferring"]) == (34, 0)
    with database() as db:
        page = ingest.sync(db, uuid.uuid4(), {})
        assert page["aiExcluded"] == [recent.name] and page["count"] == 34
        assert not protection.authorize(db, "261201/img01", regular["revision"], protection.epoch(db))
    assert ingest.scan(root, full=True)
    assert inventory()[0] == regular
    print("PASS · pending receipts, hidden paths, symlinks, AI exclusion and unchanged full verification")

    # SMB clients can touch just a JPEG's attributes while browsing a RAW pair.
    jpeg = recent / "IMG02.JPG"
    row = next(g for g in regular["groups"] if g["location"] == "261201/img02")
    key, rev = row["location"], row["revision"]
    with database() as db:
        db.execute("DELETE FROM public.nas_exclusions WHERE ai")
        stamps, files, photo = db.execute("SELECT stamps,files,photo FROM public.nas_groups WHERE location=%s", (key,)).fetchone()
    frame = protection.frame(photo, files)
    member = next(f for f in files if f["path"].endswith(".JPG"))
    volume = (root.stat().st_dev, root.stat().st_ino)

    def read_face():
        with patch.dict(os.environ, LUMA_JOB_ORIGINALS=str(root)), database() as db:
            with job_input.source(db, key, rev, frame, protection.epoch(db)) as (_, fd):
                assert os.read(fd, 3) == b"abc"

    jpeg.chmod(0o600 if jpeg.stat().st_mode & 0o044 else 0o640)
    assert stamps[jpeg.name][:4] == ingest.stamp(jpeg.stat())[:4] and stamps[jpeg.name] != ingest.stamp(jpeg.stat())
    read_face()
    with renditions.original(root, volume, member, stamps) as stream:
        assert stream.read() == b"abc"
    assert ingest.scan(root, automatic=True)
    with database() as db:
        assert db.execute("SELECT state,revision,stamps FROM public.nas_groups WHERE location=%s", (key,)).fetchone() == (
            "ready", rev, dict(stamps, **{jpeg.name: ingest.stamp(jpeg.stat())}))
    assert inventory()[0]["revision"] == regular["revision"]
    print("PASS · metadata-only JPEG changes preserve live face access, renditions and inventory revision")

    # A real replacement with the same mtime and length must still be rejected.
    before = jpeg.stat()
    jpeg.write_bytes(b"xyz")
    os.utime(jpeg, ns=(before.st_atime_ns, before.st_mtime_ns))
    try:
        read_face()
    except ingest.Changed:
        pass
    else:
        raise AssertionError("A changed photo was accepted")
    assert ingest.scan(root, automatic=True)
    assert inventory()[1]["settling"] == 1
    print("PASS · same length and mtime cannot mask changed JPEG content")
