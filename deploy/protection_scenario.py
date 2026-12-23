"""Run against test_database.sh's disposable PostgreSQL and loopback TLS service."""
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import uuid

from device_client import DeviceClient, DeviceError
from device_scenario import DeviceIsolation, admin
import ingest
from server import database


def exclude(folder, remove=False):
    subprocess.run([sys.executable, 'ingest.py', 'exclude', '--ai', folder] +
                   (['--remove'] if remove else []), check=True)


def run(service, root):
    def pair(role, name):
        return DeviceClient.pair(service.host, service.port, admin("invite", role), name)
    mac = pair("mac", "owner")
    offline = pair("mac", "offline")
    worker = pair("worker", "node")
    try:
        worker.call("protection.clear", {"id": str(uuid.uuid4())})
        assert False
    except DeviceError as error:
        assert "forbidden" in str(error)
    for folder in ["私密/day", "私密2"]:
        (root / folder).mkdir(parents=True)
        (root / folder / "a.jpg").write_bytes(base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/lRkAAAAASUVORK5CYII="))
    if os.environ.get("TRANSFER_TEST"):
        subprocess.run([os.environ["TRANSFER_TEST"], root.parent, root, "protect-fixture"], check=True)
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    before = mac.call("protection.sync")
    exclude("私密")
    protected = mac.call("protection.sync")
    assert protected["epoch"] > before["epoch"] and protected["folders"] == ["私密"]
    assert mac.call("library.sync")["count"] == 2
    import protection
    with database() as db:
        revisions = {g['location']: g['revision'] for g in ingest.page(db)['groups'] if g['state']=='ready'}
        def allowed(path, epoch=protected['epoch']):
            return bool(protection.authorize(db, path, revisions[path], epoch))
        assert not allowed("私密/day/a") and allowed("私密2/a")
        assert not allowed("私密2/a", before['epoch'])
    exclude("私密", True)
    assert offline.call("protection.sync")["history"]["私密"] == protected["epoch"]
    request = dict(id=str(uuid.uuid4()))
    clear = mac.call("protection.clear", request)
    assert mac.call("protection.clear", request) == clear
    newcomer = pair("mac", "newcomer")
    assert newcomer.call("protection.sync")["cleared"] == 0
    # Re-pairing an existing library must not turn its old mirror into a clean install.
    assert newcomer.call("protection.sync", before)["cleared"] == clear["epoch"]
    assert offline.call("protection.sync")["cleared"] == clear["epoch"]
    admin("revoke", worker.call("status")["id"])
    assert not offline.call("protection.ack", before)["accepted"]
    assert not mac.call("protection.check", clear)["current"]
    assert mac.call("protection.ack", clear)["accepted"]
    assert mac.call("protection.check", clear)["current"]
    states = {d["name"]:d["cleanup"] for d in json.loads(admin("list"))}
    assert states["owner"]=="processed" and states["offline"]=="pending" and states["node"]=="revoked"
    print("PASS · TLS cleanup receipts, revocation, offline exclusion history, per-copy authorization")

    if os.environ.get("TRANSFER_TEST"):
        def swift(mode, invite=""):
            subprocess.run([os.environ["TRANSFER_TEST"], root.parent, root, "protect-"+mode, str(service.port)],
                           input=invite, text=True, check=True)
        swift("start", admin("invite", "mac"))
        backup = root.parent / "backup"
        backup.mkdir()
        for path in root.parent.glob("*.sqlite*"):
            shutil.copyfile(path, backup / path.name)
        exclude("私密")
        swift("exclude")
        mac.call("protection.clear", dict(id=str(uuid.uuid4())))
        swift("clear")
        for path in backup.iterdir():
            shutil.copyfile(path, root.parent / path.name)
        swift("clear")
        swift("delete")
        assert mac.call("library.sync")["count"] == 1
        swift("restore")
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        assert mac.call("library.sync")["count"] == 2
        admin("revoke", next(r["id"] for r in json.loads(admin("list")) if r["name"]=="Swift"))
        swift("revoked")
        print("PASS · SQLite offline reconnect, protected annotations, local deletion and revoked SMB access")
    group = next(g for g in mac.call("library.sync")["groups"] if g["location"]=="私密2/a")
    record = dict(id=str(uuid.uuid4()), location=group["location"], frame=group["files"][0]["sha256"],
                  action="soft", files=["a.jpg"])
    def update(**values):
        return mac.call("protection.sync", dict(records=[dict(record, **values)]))
    soft = update()
    assert soft["epoch"] > clear["epoch"] and offline.call("library.sync")["count"] == 1
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert offline.call("library.sync")["count"] == 1
    restored = update(action="restore")
    assert update()["epoch"] == restored["epoch"]
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert offline.call("library.sync")["count"] == 2
    permanent = update(id=str(uuid.uuid4()), action="purge", purgedAt=1_700_000_000)
    assert offline.call("protection.sync")["deletions"][0]["purgedAt"] == 1_700_000_000
    assert offline.call("protection.sync", dict(epoch=0, token=permanent["token"])) == dict(rollback=True)
    copy = root / "私密2" / "a.jpg"
    data = copy.read_bytes()
    copy.unlink()
    copy.write_bytes(data)
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert offline.call("library.sync")["count"] == 2, "Re-verified new copy remains hidden"
    (root / "私密2" / "a.jpg").write_bytes(b"replacement")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert offline.call("library.sync")["count"] == 2
    print("PASS · soft delete, replay after restore, permanent tombstone, replacement and rollback")
    # Escaped multibyte paths exceed the transport ceiling despite a modest row count.
    rules = {str(i) + "/" + "昔" * 500 for i in range(850)}
    with database() as db:
        for rule in rules:
            protection.exclude(db, rule, False)
    page = mac.call("protection.sync")
    folders, history = set(), {}
    while True:
        folders.update(page["folders"])
        history.update(page["history"])
        if not page.get("more"):
            break
        page = mac.call("protection.sync", dict(epoch=page["epoch"], token=page["token"], after=page["more"]))
    assert rules <= folders and rules <= history.keys()
    print("PASS · policy pages fit TLS byte budget")
    newcomer = pair("mac", "first upload")
    history = [dict(record, location=f"old{i}/a", id=str(uuid.uuid4())) for i in range(201)]
    first = newcomer.call("protection.sync", dict(records=history[:200]))
    pending = dict(token=first["token"], epoch=first["epoch"], initialSync=True)
    assert newcomer.call("protection.sync", pending)["cleared"] == 0
    assert newcomer.call("protection.sync", dict(pending, records=history[200:]))["cleared"] == 0
    print("PASS · initial sync restart and second batch retain independent local results")


if __name__ == '__main__':
    if not os.environ.get("PGHOST", "").startswith("/tmp/luma40."):
        sys.exit("Use test_database.sh")
    service = DeviceIsolation()
    try:
        service.setUp()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'NAS'
            root.mkdir()
            run(service, root)
    finally:
        service.doCleanups()
