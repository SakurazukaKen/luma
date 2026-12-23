"""Run only inside test_database.sh's fresh private cluster."""
import json
import os
import socket
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from server import database
from ingest import scan, page
from device_client import DeviceClient
from device_scenario import DeviceIsolation, admin


if not os.environ.get("PGHOST", "").startswith("/tmp/luma40."):
    sys.exit("Use test_database.sh with a fresh private cluster")


def inventory(after=0):
    with database() as db:
        return page(db, after)


with TemporaryDirectory() as tmp:
    root = Path(tmp) / "原片"
    assert not scan(root)
    assert not inventory()["online"]
    folder = root / "260101"
    folder.mkdir(parents=True)
    for name in ["A.ARW", "a.JPG", "a.xmp", "B.ACR", "ignore.tmp", ".hidden.jpg"]:
        (folder / name).write_bytes(b"abc")
    (folder / "outside.jpg").symlink_to(folder / "a.JPG")
    (root / "#recycle").mkdir()
    (root / "#recycle" / "X.JPG").write_bytes(b"abc")

    initial_files = {p.name: p.stat().st_mtime_ns for p in folder.iterdir()}
    scan(root)
    scan(root, full=True)
    assert inventory()["count"] == 0
    scan(root, settle=0)
    result = inventory()
    assert result["online"] and result["count"] == 1
    group, = result["groups"]
    assert group["location"] == "260101/a" and group["state"] == "ready"
    assert group["files"] == [
        {"path": "260101/" + name, "size": 3, "sha256": "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="}
        for name in ["A.ARW", "a.JPG", "a.xmp"]]
    scan(root, full=True)
    assert inventory() == result
    assert {p.name: p.stat().st_mtime_ns for p in folder.iterdir()} == initial_files
    assert inventory(result["revision"])["groups"] == []
    print("PASS · stable groups, SHA-256, relative locations, incremental and full inventory")

    photo = folder / "a.JPG"
    old = photo.stat()
    photo.write_bytes(b"new")
    os.utime(photo, ns=(old.st_atime_ns, old.st_mtime_ns))
    scan(root)
    changed, = inventory(result["revision"])["groups"]
    assert changed["state"] == "settling" and not changed["files"]
    photo.write_bytes(b"xyz")
    scan(root, settle=0)
    assert inventory()["count"] == 0
    scan(root, settle=0)
    current = inventory()
    assert current["groups"][0]["files"][1]["sha256"] != group["files"][1]["sha256"]
    moved = root.rename(root.with_name("offline"))
    assert not scan(root)
    assert inventory() == dict(current, online=False)
    root.mkdir()
    assert not scan(root)
    assert inventory() == dict(current, online=False)
    root.rmdir()
    moved.rename(root)
    assert scan(root)
    assert inventory() == current
    folder.rename(root / "260102")
    scan(root)
    scan(root, settle=0)
    moved_groups = inventory()
    assert moved_groups["count"] == 1
    assert {g["location"]: g["state"] for g in moved_groups["groups"]} == {
        "260101/a": "missing", "260102/a": "ready"}
    print("PASS · external replacement, unstable content, offline volume, empty mountpoint and relocation")

    if os.environ.get("TRANSFER_TEST"):
        def transfer(mode):
            subprocess.run([os.environ["TRANSFER_TEST"], tmp, root, mode], check=True)
        for mode in ["partial", "unverified", "subset"]:
            transfer(mode)
            assert scan(root)
            assert scan(root, settle=0, full=True)
            assert inventory()["count"] == 1, mode
        transfer("complete")
        assert scan(root)
        complete = inventory()
        assert complete["count"] == 2
        assert len(complete["groups"][-1]["files"]) == 3
        transfer("complete")
        assert scan(root)
        assert inventory() == complete
        (root / "2026/2026-01-03" / "微光.JPG").write_bytes(b"external")
        assert scan(root)
        assert inventory()["count"] == 1
        assert scan(root, settle=0)
        assert inventory()["count"] == 2
        print("PASS · Mac interruption, complete pending readback, subset retry, receipt and external change")

    first = json.loads(subprocess.check_output([sys.executable, "ingest.py", "list", "--limit", "1"]))
    assert len(first["groups"]) == 1 and first["count"] == inventory()["count"]
    second = json.loads(subprocess.check_output([sys.executable, "ingest.py", "list", "--after",
                                                str(first["groups"][0]["revision"])]))
    assert second["groups"] == inventory()["groups"][1:]

    service = DeviceIsolation()
    try:
        service.setUp()
        mac = DeviceClient.pair(service.host, service.port, admin("invite", "mac"), "离线图库")
        snapshot = mac.call("library.sync")
        expected = ["260102/a", "2026/2026-01-03/微光"] if os.environ.get("TRANSFER_TEST") else ["260102/a"]
        assert snapshot["reset"] and snapshot["complete"] and snapshot["count"] == len(expected)
        assert [g["location"] for g in snapshot["groups"]] == expected
        delta = mac.call("library.sync", {"cursor": snapshot["cursor"]})
        assert delta["complete"] and not delta["reset"] and not delta["groups"]
        print("PASS · Mac snapshot and empty incremental sync")
        (root / "260102").rename(root / "260104")
        scan(root)
        scan(root, settle=0)
        subprocess.run([sys.executable, "ingest.py", "exclude", "260104"], check=True)
        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", "260104"], check=True)
        changes = mac.call("library.sync", {"cursor": delta["cursor"]})
        assert "260102/a" in changes["invalidate"]
        assert changes["excluded"] == changes["aiExcluded"] == ["260104"]
        assert not changes["groups"] and not changes["complete"]
        replay = mac.call("library.sync", {"cursor": delta["cursor"]})
        assert replay["invalidate"] == changes["invalidate"] and not replay["reset"]
        result = mac.call("library.sync", {"cursor": replay["cursor"]})
        assert result["complete"] and [g["location"] for g in result["groups"]] == ["260104/a"]
        reset = mac.call("library.sync", {"cursor": snapshot["cursor"]})
        assert reset["reset"] and len(reset["groups"]) == len(expected)
        print("PASS · protect first, response loss, expired cursor recovery")
        if os.environ.get("TRANSFER_TEST"):
            subprocess.run([os.environ["TRANSFER_TEST"], tmp, root, "sync", str(service.port)],
                           input=admin("invite", "mac"), text=True, check=True)
            moved = root.rename(root.with_name("absent"))
            subprocess.run([os.environ["TRANSFER_TEST"], tmp, root, "offline"], check=True)
            moved.rename(root)
            (root / "2026/2026-01-03").rename(root / ".deleted")
            additions = root / "2026/2026-01-05"
            additions.mkdir(parents=True)
            for index in range(261):
                (additions / f"IMG{index}.jpg").write_bytes(str(index).encode())
            scan(root)
            scan(root, settle=0)
            for mode in ["pause", "resume", "expired"]:
                transfer(mode)
            # Keep a loopback port reserved without a listener while SMB files remain readable.
            with socket.socket() as offline:
                offline.bind(("127.0.0.1", 0))
                subprocess.run([os.environ["TRANSFER_TEST"], tmp, root, "ratings", str(service.port),
                                str(offline.getsockname()[1])], input=admin("invite", "mac") + "\n" +
                               admin("invite", "mac"), text=True, check=True)
            identifier = next(r["id"] for r in json.loads(admin("list")) if r["name"] == "离线测试")
            admin("revoke", identifier)
            (root / "260104" / "A.ARW").write_bytes(b"new original")
            transfer("revoked")
        from rating_scenario import check_ratings
        import hashlib, base64
        photo = base64.b64encode(hashlib.sha256(b"259").digest()).decode() if os.environ.get("TRANSFER_TEST") else result["groups"][0]["files"][0]["sha256"]
        check_ratings(service, photo, result["groups"][0]["files"][1]["sha256"])
    finally:
        service.doCleanups()
