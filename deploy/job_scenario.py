"""Direct worker TLS against a disposable, synthetic NAS. Caddy never starts."""
import base64
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import time
import uuid
import zlib

from device_client import DeviceClient
from device_scenario import DeviceIsolation, admin
import ingest


def queue(*args):
    return json.loads(subprocess.check_output([sys.executable, "jobs.py", *args]))


def check_pose(service, mac, image):
    import jobs
    from devices import dispatch
    from server import database
    from worker_scenario import faulty_service

    def native(*args, port=service.port):
        command = [os.path.join(os.environ["PGHOST"], "node"), *args, service.host, str(port), "Swift"]
        return subprocess.check_output(command, input=admin("invite", "worker"), text=True, timeout=60).strip()

    semantic = queue("status")
    module = ("--module", "pose")
    assert queue("status", *module) == {"state": "disabled"}
    plan = queue("enqueue", "--experimental", *module)
    assert plan["waiting"] == 1
    assert native("check", *module) == "ready" and queue("status", *module) == plan

    # A peer that ignores the format restriction cannot trigger the RAW fallback.
    formats = set()
    def send_raw(request):
        op = request["op"]
        if op == "jobs.claim":
            formats.update(request["payload"].get("extensions", []))
        response = dispatch(request)
        if op == "jobs.input":
            response["result"]["extension"] = "arw"
        if op == "jobs.fail":
            assert request["payload"]["reason"] == "decode"
        return json.dumps(response).encode() + b"\n", op in ("jobs.submit", "jobs.fail")

    with faulty_service(send_raw) as port:
        outcome = native("once", "--experimental", *module, port=port)
    assert formats == {"jpg", "jpeg", "png"} and outcome == "retry", (formats, outcome)
    assert queue("status", *module) == plan
    print("PASS · shared pose requests JPEG or PNG only and declines unexpected RAW inputs")
    assert native("once", "--experimental", *module) == "accepted"
    assert queue("status", *module)["completed"] == 1 and queue("status") == semantic
    group, = [g for g in mac.call("library.sync")["groups"] if g["location"] == "day/a"]
    frame = base64.b64encode(hashlib.sha256(image).digest()).decode()
    pixels = base64.b64encode(hashlib.sha256(b"\xff\0\0\xff" * 1024 * 1024).digest()).decode()
    with database() as db:
        assert jobs.pose_for_revision(db, group["revision"]) == dict(
            profile=plan["profile"], frame=frame, pose=dict(width=1024, height=1024, digest=pixels, bodies=[]))
    print("PASS · explicit Vision worker over TLS, upright pixels and separate semantic queue")


def run(service, root):
    # A blank environment should identify missing wheels before pairing or loading a model.
    check = subprocess.run([sys.executable, "-I", "-B", "-S", "windows_worker.py", "--check-runtime"],
                           text=True, capture_output=True, timeout=10)
    assert check.returncode != 0 and "torch==" in check.stderr and "pillow==" in check.stderr
    assert "usearch" not in check.stderr
    for folder in ("day", "night"):
        (root / folder).mkdir(parents=True)
        (root / folder / "a.jpg").write_bytes(b"same frame")
        (root / folder / "a.xmp").write_bytes(b"metadata")
    # A copy of an AI-excluded original shares its capture day with an
    # ordinary photo. The browser must see both, the worker only the latter.
    private = root / "day/private.jpg"
    private.write_bytes(b"restricted original")
    marker = private.with_name(".luma-transfer-" + hashlib.sha256(b"private").hexdigest()[:32])
    digest = base64.b64encode(hashlib.sha256(private.read_bytes()).digest()).decode()
    marker.write_text(json.dumps(dict(complete=True, files=[private.name],
                                      sha256={private.name: digest}, aiExcluded=True)))
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    reader = DeviceClient.pair(service.host, service.port, admin("invite", "mac"), "transfer reader")
    assert "day/private" in {g["location"] for g in reader.call("library.sync")["groups"]}
    worker = DeviceClient.pair(service.host, service.port, admin("invite", "worker"), "Mac node")
    from worker_scenario import check_framing
    check_framing(worker)
    enqueue = ("enqueue", "--experimental")
    plan = queue(*enqueue)
    assert plan["waiting"] == 1 and plan["active"] == 0
    private.unlink()
    marker.unlink()
    assert ingest.scan(root)
    print("PASS · AI-excluded transfer remains browseable without creating a worker job")
    profile = plan["profile"]
    if os.getenv("LUMA_TEST_WORKER") == "1":
        probe = [os.path.join(os.environ["PGHOST"], "node"), "check", service.host, str(service.port), "Swift"]
        state = subprocess.check_output(probe, input=admin("invite", "worker"), text=True, timeout=15)
        assert state.strip() == "ready" and queue("status") == plan
        print("PASS · native TLS preflight without a model, Keychain or lease")
    assert worker.call("jobs.claim", {"profile": "unknown"}) == {"state": "incompatible"}
    assert queue(*enqueue) == plan
    job = worker.call("jobs.claim", {"profile": profile})
    assert job["state"] == "leased" and job["profile"] == profile
    assert queue("status")["active"] == 1
    assert worker.call("jobs.claim", {"profile": profile}) == {"state": "waiting"}
    print("PASS · one durable lease per frame, incompatible workers leave the queue intact")

    peer = DeviceClient.pair(service.host, service.port, admin("invite", "worker"), "Second")
    request = dict(profile=profile, lease=job["lease"], offset=0)
    assert peer.call("jobs.input", request)["state"] == "stale"
    assert worker.call("jobs.input", dict(request, profile="old"))["state"] == "stale"
    chunk = worker.call("jobs.input", dict(request, path="a.xmp"))
    assert base64.b64decode(chunk["data"]) == b"same frame" and chunk["size"] == 10
    assert chunk["digest"] == job["frame"]
    raw = dict(request, encoding="binary-v1", path="a.xmp")
    assert peer.call("jobs.input", raw)["state"] == "stale"
    chunk = worker.call("jobs.input", raw)
    assert chunk["data"] == b"same frame" and chunk["size"] == 10 and chunk["offset"] == 0
    for file in root.glob("*/a.jpg"):
        file.write_bytes(b"new pixels")
    assert worker.call("jobs.input", request)["state"] == "stale"
    assert worker.call("jobs.input", raw)["state"] == "stale"
    print("PASS · only the current leased image, no sidecar or replacement")

    vector = base64.b64encode(struct.pack("<f", 1.0) + bytes(3068)).decode()
    def result(job, **kwargs):
        return dict(dict(profile=profile, lease=job["lease"], vector=vector), **kwargs)
    assert worker.call("jobs.submit", result(job))["state"] == "stale"
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    job = worker.call("jobs.claim", {"profile": profile})
    assert worker.call("jobs.submit", result(job, profile="wrong"))["state"] == "stale"
    assert worker.call("jobs.submit", result(job, vector="AQ=="))["state"] == "invalid"
    assert worker.call("jobs.submit", result(job))["state"] == "accepted"
    assert worker.call("jobs.submit", result(job))["state"] == "accepted"
    assert worker.call("jobs.input", dict(request, lease=job["lease"]))["state"] == "stale"
    assert queue(*enqueue)["completed"] == 1
    assert worker.call("jobs.claim", {"profile": profile}) == {"state": "waiting"}
    print("PASS · stale submission rejected, valid vector committed once")

    reader = DeviceClient.pair(service.host, service.port, admin("invite", "mac"), "offline")
    policy = reader.call("protection.sync", {})
    assert reader.call("protection.ack", policy)["accepted"]
    inventory = reader.call("library.sync", {"policy": policy["epoch"]})
    assert inventory["complete"]
    request = dict(profile=profile, token=policy["token"], inventory=inventory["cursor"])
    assert reader.call("semantic.sync", dict(request, profile="wrong"))["state"] == "incompatible"
    first = reader.call("semantic.sync", request)
    assert first["reset"] and first["complete"]
    assert {r["location"] for r in first["rows"]} == {"day/a", "night/a"}
    assert all(r["vector"] == vector and r["frame"] == job["frame"] for r in first["rows"])
    resume = dict(request, cursor=first["cursor"])
    for _ in range(2):
        delta = reader.call("semantic.sync", resume)
        assert not delta["reset"] and delta["complete"] and delta["rows"] == []
    print("PASS · compatible mirror, lost-response replay, no unchanged payload")

    def exclude(folder, remove=False):
        subprocess.run([sys.executable, "ingest.py", "exclude", "--ai", folder] +
                       (["--remove"] if remove else []), check=True)

    (root / "other.jpg").write_bytes(b"new pending photo")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert reader.call("semantic.sync", resume)["state"] == "inventory"
    # A lost reply at a page boundary cannot skip or duplicate later changes.
    copies = [root / ("copy%d.jpg" % i) for i in range(204)]
    for copy in copies:
        copy.write_bytes(b"new pixels")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    def refreshed():
        nonlocal inventory
        while True:
            inventory = reader.call("library.sync", {"policy": policy["epoch"], "cursor": inventory["cursor"]})
            if inventory["complete"]:
                return inventory["cursor"]
    resume.update(inventory=refreshed(), cursor=delta["cursor"])
    partial = reader.call("semantic.sync", resume)
    assert not partial["complete"] and not partial["reset"]
    again = reader.call("semantic.sync", resume)
    assert again["rows"] == partial["rows"]
    last = reader.call("semantic.sync", dict(resume, cursor=again["cursor"]))
    assert last["complete"]
    paths = [entry["location"] for entry in again["rows"] + last["rows"] if "vector" in entry]
    assert sorted(paths) == sorted(copy.stem for copy in copies)
    for copy in copies:
        copy.unlink()
    (root / "other.jpg").unlink()
    assert ingest.scan(root)
    resume.update(inventory=refreshed(), cursor=last["cursor"])
    invalidated = reader.call("semantic.sync", resume)
    assert invalidated["rows"] and all("vector" not in entry for entry in invalidated["rows"])
    print("PASS · interrupt, resume, replacement fence and invalidations")
    exclude("DAY")
    assert reader.call("semantic.sync", resume)["state"] == "changed"
    assert queue("status")["completed"] == 1
    exclude("night")
    assert queue("status")["completed"] == 0
    exclude("DAY", remove=True)
    assert queue(*enqueue)["waiting"] == 1  # exclusive result was actually cleared
    job = worker.call("jobs.claim", {"profile": profile})
    exclude("day")
    assert worker.call("jobs.input", dict(request, lease=job["lease"]))["state"] == "stale"
    assert worker.call("jobs.submit", result(job))["state"] == "stale"
    exclude("day", remove=True)
    assert queue(*enqueue)["waiting"] == 1
    job = worker.call("jobs.claim", {"profile": profile})
    mac = DeviceClient.pair(service.host, service.port, admin("invite", "mac"), "owner")
    mac.call("protection.clear", dict(id=str(uuid.uuid4())))
    assert worker.call("jobs.submit", result(job))["state"] == "stale"
    assert queue("status")["waiting"] == 0
    print("PASS · keep eligible copies only, mid-flight exclusion and clear fence old leases")

    assert queue(*enqueue)["waiting"] == 1
    job = worker.call("jobs.claim", {"profile": profile})
    service.doCleanups()
    os.environ["LUMA_LEASE_SECONDS"] = "1"
    service.start_server()
    worker = DeviceClient(service.host, service.port, worker.pin, worker.token)
    peer = DeviceClient(service.host, service.port, peer.pin, peer.token)
    assert queue("status")["active"] == 1
    assert worker.call("jobs.fail", dict(job, reason="decode"))["state"] == "retry"
    lost = worker.call("jobs.claim", {"profile": profile})
    time.sleep(1.1)
    retry = peer.call("jobs.claim", {"profile": profile})
    assert lost["lease"] != retry["lease"]
    assert worker.call("jobs.submit", result(lost))["state"] == "stale"
    assert peer.call("jobs.fail", dict(retry, reason="encode"))["state"] == "failed"
    assert queue(*enqueue)["failures"] == {"encode": 1}
    assert worker.call("jobs.claim", {"profile": profile}) == {"state": "waiting"}
    assert queue("retry")["waiting"] == 1
    print("PASS · restart, timeout handoff, late result, bounded retries and actionable status")

    original = root / "day/a.jpg"
    temporary = original.with_suffix(".offline")
    original.rename(temporary)
    for _ in range(3):
        worker.call("jobs.claim", {"profile": profile})
    assert queue("status")["failures"] == {"read": 1}
    temporary.rename(original)
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["failures"] == {"read": 1}
    assert queue("retry")["waiting"] == 1
    mac = DeviceClient(service.host, service.port, mac.pin, mac.token)
    job = worker.call("jobs.claim", {"profile": profile})
    assert worker.call("jobs.submit", result(job))["state"] == "accepted"
    original = root / "day/a.jpg"
    original.rename(root / "night/moved.jpg")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue("status")["completed"] == 0
    (root / "night/moved.jpg").rename(original)
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    print("PASS · moving to an excluded folder drops the last approved source")

    def remove(action, **kwargs):
        record = dict(id=str(uuid.uuid4()), location="day/a", frame=job["frame"], action=action,
                      files=["a.jpg"], **kwargs)
        mac.call("protection.sync", {"records":[record]})
        return record
    job = worker.call("jobs.claim", {"profile": profile})
    assert worker.call("jobs.submit", result(job))["state"] == "accepted"
    soft = remove("soft")
    assert queue("status")["completed"] == 0
    mac.call("protection.sync", {"records":[dict(soft,action="restore")]})
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1 and queue("status")["completed"] == 0
    assert worker.call("jobs.submit", result(job))["state"] == "stale"
    job = worker.call("jobs.claim", {"profile": profile})
    assert worker.call("jobs.submit", result(job))["state"] == "accepted"
    (root / "night/a.jpg").unlink()
    (root / "day/extra.jpg").write_bytes(original.read_bytes())
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    remove("purge", purgedAt=time.time() - 31*86400)
    assert queue(*enqueue)["completed"] == 1, "A verified copy had not been enqueued yet"
    mac.call("protection.sync", {"records": [dict(soft, id=str(uuid.uuid4()), location="day/extra",
        files=["extra.jpg"], action="purge", purgedAt=time.time()-31*86400)]})
    (root / "day/extra.jpg").unlink()
    original.rename(root / "day/b.jpg")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    (root / "day/b.jpg").unlink()
    print("PASS · last-copy deletion rejects stale vectors, verified siblings preserve coverage")

    raw = root / "day/raw.arw"
    jpg = root / "day/raw.jpg"
    raw.write_bytes(b"raw")
    jpg.write_bytes(b"companion")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    job = worker.call("jobs.claim", {"profile": profile})
    chunk = worker.call("jobs.input", dict(job, offset=0))
    assert base64.b64decode(chunk["data"]) == b"companion" and chunk["digest"] == job["frame"].split(".")[1]
    raw.write_bytes(b"changed primary")
    assert worker.call("jobs.submit", result(job))["state"] == "stale"
    raw.unlink()
    os.link(jpg, root / "night/linked.jpg")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    assert worker.call("jobs.claim", {"profile": profile})["state"] == "stale"
    jpg.unlink()
    print("PASS · only paired JPEG delivered, both members checked, hard links refused")

    raw.write_bytes(b"raw-only")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    formats = dict(profile=profile, extensions=["jpg", "jpeg", "png"])
    assert peer.call("jobs.claim", formats)["state"] == "waiting"
    assert worker.call("jobs.claim", {"profile": profile, "extensions": ["arw"]})["state"] == "leased"
    jpg.write_bytes(b"pair")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    paired = peer.call("jobs.claim", formats)
    assert paired["state"] == "leased"
    assert base64.b64decode(peer.call("jobs.input", dict(paired, offset=0))["data"]) == b"pair"
    assert peer.call("jobs.submit", result(paired))["state"] == "accepted"
    # Same primary digest with another JPEG version still in the recycle bin.
    second_frame = paired["frame"].split(".")[0] + "." + base64.b64encode(hashlib.sha256(b"alt").digest()).decode()
    mac.call("protection.sync", dict(records=[
        dict(id=str(uuid.uuid4()), location="day/alt", frame=second_frame,
             action="soft", files=["alt.arw", "alt.jpg"]),
        dict(id=str(uuid.uuid4()), location="day/raw", frame=paired["frame"],
             action="purge", files=["raw.arw", "raw.jpg"], purgedAt=time.time()-31*86400)]))
    raw = raw.rename(root / "day/reappeared.arw")
    jpg = jpg.rename(root / "day/reappeared.jpg")
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1 and queue("status")["completed"] == 0, "A different JPEG cannot preserve this frame"
    raw.unlink()
    jpg.unlink()
    print("PASS · limited decoders leave RAW for compatible nodes and receive paired JPEG")

    runtime = os.environ.get("LUMA_TEST_RUNTIME")
    portable = os.environ.get("LUMA_TEST_PORTABLE")
    def png_chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag+data))
    image = (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 1024, 8, 2, 0, 0, 0))
             + png_chunk(b"IDAT", zlib.compress((b"\0" + b"\xff\0\0"*1024)*1024, level=0))
             + png_chunk(b"IEND", b""))
    mac = DeviceClient(service.host, service.port, mac.pin, mac.token)
    mac.call("protection.clear", dict(id=str(uuid.uuid4())))
    (root / "day/a.png").write_bytes(image)
    assert ingest.scan(root) and ingest.scan(root, settle=0)
    assert queue(*enqueue)["waiting"] == 1
    # A slow but progressing transfer must survive the original one-second lease.
    slow = peer.call("jobs.claim", formats)
    time.sleep(.55)
    first = peer.call("jobs.input", dict(slow, offset=0))
    offset = len(base64.b64decode(first["data"]))
    assert 0 < offset < len(image)
    time.sleep(.55)
    last = peer.call("jobs.input", dict(slow, offset=offset))
    assert last["state"] == "ok" and base64.b64decode(last["data"]) == image[offset:]
    assert peer.call("jobs.submit", result(slow))["state"] == "accepted"
    print("PASS · sequential input progress keeps a slow worker's lease alive")
    mac.call("protection.clear", dict(id=str(uuid.uuid4())))
    assert queue(*enqueue)["waiting"] == 1
    repeated = peer.call("jobs.claim", formats)
    for _ in range(2):
        part = peer.call("jobs.input", dict(repeated, offset=0, encoding="binary-v1"))
        assert part["data"] == image[:offset]
        time.sleep(.55)
    takeover = worker.call("jobs.claim", formats)
    assert takeover["state"] == "leased" and takeover["frame"] == repeated["frame"]
    assert peer.call("jobs.submit", result(repeated))["state"] == "stale"
    assert worker.call("jobs.input", dict(takeover, offset=0, encoding="binary-v1"))["data"] == image[:offset]
    exclude("day")
    assert worker.call("jobs.input", dict(takeover, offset=offset, encoding="binary-v1")) == {"state": "stale"}
    exclude("day", remove=True)
    assert queue(*enqueue)["waiting"] == 1
    print("PASS · replay cannot retain a lease, mid-transfer exclusion fences the next binary block")
    service.doCleanups()
    del os.environ["LUMA_LEASE_SECONDS"]
    service.start_server()
    mac = DeviceClient(service.host, service.port, mac.pin, mac.token)
    from worker_scenario import check_gaming, check_interrupt, check_worker
    peer = DeviceClient(service.host, service.port, peer.pin, peer.token)
    check_interrupt(peer)
    assert queue("status")["waiting"] == 1
    print("PASS · stopping the Windows worker returns the current lease immediately")
    # A plain interruption, foreground throttling and an unrelated pressure
    # category must not allow bypassing the three-attempt limit.
    for pressure, expected in (("foreground", "retry"), ("battery", "failed")):
        attempt = peer.call("jobs.claim", dict(formats, backend="cuda"))
        failure = dict(attempt, reason="interrupted", pressure=pressure)
        assert peer.call("jobs.fail", failure)["state"] == expected, pressure
    assert queue("status")["failures"] == {"interrupted": 1}
    assert queue("retry")["waiting"] == 1
    print("PASS · only matching pressure defers an attempt, ordinary interruptions stay bounded")
    check_gaming(peer, lambda: queue("status")["active"] > 0)
    assert queue("status")["completed"] == 1
    print("PASS · three mid-task game starts back off and resume without losing coverage")
    mac.call("protection.clear", dict(id=str(uuid.uuid4())))
    assert queue(*enqueue)["waiting"] == 1
    for native in (False, True) if os.getenv("LUMA_TEST_WORKER") == "1" else (False,):
        check_worker(native, "oversized")
        check_worker(native, {})
        check_worker(native, {"state": "leased", "profile": "old", "lease": str(uuid.uuid4())})
        check_worker(native, "reconnect")
        assert queue("status")["completed"] == 1
        mac.call("protection.clear", dict(id=str(uuid.uuid4())))
        assert queue(*enqueue)["waiting"] == 1
        print("PASS · paused startup, incompatible response, interrupted input and lost submit reply", "Mac" if native else "portable")
    if os.getenv("LUMA_TEST_WINDOWS_KIT") == "1":
        from worker_scenario import check_kit
        lost = peer.call("jobs.claim", formats)
        assert peer.call("jobs.input", dict(lost, offset=0, encoding="binary-v1"))["data"] == image[:offset]
        assert peer.call("jobs.fail", dict(lost, reason="interrupted"))["state"] == "retry"
        check_kit(service)
        assert peer.call("jobs.submit", result(lost))["state"] == "stale"
        assert (root / "day/a.png").read_bytes() == image
        assert queue(*enqueue)["completed"] == 1 and queue("status")["waiting"] == 0
        # A reader reconnects after the kit has exited and its authorization was revoked.
        reader = DeviceClient.pair(service.host, service.port, admin("invite", "mac"), "offline reader")
        policy = reader.call("protection.sync")
        assert reader.call("protection.ack", policy)["accepted"]
        inventory = reader.call("library.sync", {"policy": policy["epoch"]})
        while not inventory["complete"]:
            inventory = reader.call("library.sync", dict(policy=policy["epoch"], cursor=inventory["cursor"]))
        request = dict(profile=profile, token=policy["token"], inventory=inventory["cursor"])
        rows = []
        while True:
            mirror = reader.call("semantic.sync", request)
            rows.extend((row["location"], row["vector"]) for row in mirror["rows"] if "vector" in row)
            if mirror["complete"]:
                break
            request["cursor"] = mirror["cursor"]
        assert rows == [("day/a", vector)]
        mac.call("protection.clear", dict(id=str(uuid.uuid4())))
        assert queue(*enqueue)["waiting"] == 1
        print("PASS · standalone Windows ZIP over TLS, handoff, late submit rejected and offline result visible")
    if os.getenv("LUMA_TEST_WORKER") == "1":
        check_pose(service, mac, image)
    if portable:
        (root / "day/second.png").write_bytes(image[:-12] + png_chunk(b"tEXt", b"Title\0two") + image[-12:])
        (root / "day/broken.jpg").write_bytes(b"invalid jpg")
        assert ingest.scan(root) and ingest.scan(root, settle=0)
        assert queue(*enqueue)["waiting"] == 3
        config = os.path.join(os.environ["PGHOST"], "paired")
        invitation = admin("invite", "worker")
        subprocess.run([sys.executable, "device_client.py", "--config", config, "pair",
                        service.host, "portable", "--port", str(service.port)], input=invitation,
                       text=True, check=True)
        command = [os.path.join(portable, ".venv/bin/python"), "-I", "-B", "windows_worker.py",
                   "--config", config, "--experimental", "--model", os.path.join(portable, "model")]
        if sys.platform == "darwin":
            unavailable = subprocess.run(command, capture_output=True, text=True, timeout=120)
            assert unavailable.returncode != 0 and "CUDA unavailable" in unavailable.stderr
            assert queue("status")["waiting"] == 3
        subprocess.run(command + ["--device", "cpu"], check=True, timeout=120)
        assert (root / "day/a.png").read_bytes() == image
        status = queue("status")
        assert status["completed"] == 2 and status["failures"] == {"decode": 1}
        exclude("day")
        assert queue("status")["completed"] == 0
        print("PASS · portable worker over TLS, original intact and result available after exit")

    if runtime:
        if portable:
            exclude("day", remove=True)
            (root / "day/second.png").unlink()
            (root / "day/broken.jpg").unlink()
            assert ingest.scan(root)
            mac.call("protection.clear", dict(id=str(uuid.uuid4())))
            assert queue(*enqueue)["waiting"] == 1
        command = [os.path.join(os.environ["PGHOST"], "node"), "once", "--experimental",
                   runtime, service.host, str(service.port), "Swift"]
        subprocess.run(command, input=admin("invite", "worker"), text=True, check=True, timeout=120)
        assert queue("status")["completed"] == 1
        print("PASS · native Mac paired node, multi-chunk task and sandboxed inference")


if __name__ == "__main__":
    host = os.environ.get("PGHOST", "")
    if (not host.startswith("/tmp/luma62.") or os.environ["LUMA_JOB_ORIGINALS"] != host + "/originals"
            or os.environ["LUMA_DEVICE_DIR"] != host + "/devices"):
        sys.exit("Use test_jobs.sh")
    service = DeviceIsolation()
    try:
        service.setUp()
        run(service, Path(os.environ["LUMA_JOB_ORIGINALS"]))
    finally:
        service.doCleanups()
