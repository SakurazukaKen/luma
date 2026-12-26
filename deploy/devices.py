"""Local administration and native-only TLS listener for Luma devices."""
import argparse
import asyncio
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import stat
import subprocess
import tempfile
import uuid

import psycopg

from device_client import PREFIX, LIMIT
from server import database, device_invitation, device_list, revoke_device
import ingest
import backup_verify
import ratings
import photo_sets
import people
import views
import poses
import protection
import jobs
import dispatch_jobs
import face_groups
import rated_jobs
import mirror
import scheduler
import surface_store


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def device_directory():
    return Path(os.getenv("LUMA_DEVICE_DIR", "/data/devices"))


def certificate(identity):
    parent = identity.parent.lstat()
    if not stat.S_ISDIR(parent.st_mode) or parent.st_mode & 0o077:
        raise RuntimeError("Use a private directory (0700) for Luma device identity")
    with os.fdopen(os.open(identity, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077 or info.st_nlink != 1
                or not 0 < info.st_size <= 65536):
            raise RuntimeError("Use a private identity file (0600)")
        _, begin, data = stream.read(65537).partition(b"-----BEGIN CERTIFICATE-----")
        body, end, extra = data.partition(b"-----END CERTIFICATE-----")
        if not end or extra.strip():
            raise RuntimeError("Expected one device certificate")
        return (begin + body + end).decode("ascii")


def fingerprint(cert):
    return hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert)).hexdigest()


def publish(db, pin):
    db.execute("""
        CREATE TABLE IF NOT EXISTS public.device_identity (
            singleton boolean PRIMARY KEY CHECK(singleton),
            pin text NOT NULL CHECK (pin ~ '^[0-9a-f]{64}$')
        );
        REVOKE ALL ON public.device_identity FROM PUBLIC
    """)
    db.execute("""
        INSERT INTO public.device_identity(singleton,pin) VALUES(true,%s)
        ON CONFLICT(singleton) DO UPDATE SET pin=excluded.pin
    """, (pin,))


def publish_running(port):
    # Only the server can read identity.pem. An upgrade must never create
    # a replacement identity or publish a certificate from a different listener.
    cert = certificate(device_directory() / "identity.pem")
    pin = fingerprint(cert)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.load_verify_locations(cadata=cert)
    with socket.create_connection(("127.0.0.1", port), timeout=5) as connection:
        with context.wrap_socket(connection) as peer:
            if hashlib.sha256(peer.getpeercert(binary_form=True)).hexdigest() != pin:
                raise RuntimeError("Device identity mismatch")
    with database() as db:
        publish(db, pin)


def initialize(context=None):
    directory = device_directory()
    directory.mkdir(exist_ok=True, mode=0o700)
    if directory.is_symlink() or directory.stat().st_mode & 0o077:
        raise RuntimeError("Use a private directory (0700) for Luma device identity")
    identity = directory / "identity.pem"
    if not identity.exists():
        with tempfile.TemporaryDirectory(dir=directory) as scratch:
            key = Path(scratch) / "key.pem"
            cert = Path(scratch) / "cert.pem"
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:3072", "-sha256",
                            "-nodes", "-days", "3650", "-subj", "/CN=Luma Device",
                            "-keyout", key, "-out", cert], check=True, stderr=subprocess.PIPE)
            key.chmod(0o600)
            with key.open("ab") as output:
                output.write(cert.read_bytes())
            try:
                os.link(key, identity)
            except FileExistsError:
                pass
    pin = fingerprint(certificate(identity))
    (context or ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)).load_cert_chain(identity)
    with database() as db:
        db.execute("""
            CREATE TABLE IF NOT EXISTS public.device_invites (
                digest text PRIMARY KEY, role text NOT NULL CHECK (role IN ('mac','worker')),
                expires timestamptz NOT NULL DEFAULT now() + interval '10 minutes'
            );
            CREATE TABLE IF NOT EXISTS public.devices (
                id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL,
                role text NOT NULL CHECK (role IN ('mac','worker')),
                digest text UNIQUE NOT NULL,
                last_seen timestamptz NOT NULL DEFAULT now(), revoked timestamptz
            );
            ALTER TABLE public.devices ADD COLUMN IF NOT EXISTS joined_epoch bigint NOT NULL DEFAULT 0;
            ALTER TABLE public.devices ADD COLUMN IF NOT EXISTS worker_seen timestamptz;
            REVOKE ALL ON public.devices, public.device_invites FROM PUBLIC
        """)
        publish(db, pin)
        ingest.install(db)
        ratings.install(db)
        photo_sets.install(db)
        people.install(db)
        views.install(db)
        poses.install(db)
        scheduler.upgrade(db)
        surface_store.upgrade(db)
    return identity


def invite(identity, role):
    with database() as db:
        code = device_invitation(db, fingerprint(certificate(identity)), role)
    print(code)


def pair(db, credential, payload):
    name = payload.get("name")
    if payload.get("role") not in ("mac", "worker"):
        return {"error": "invalid role"}
    if not isinstance(name, str) or not 1 <= len(name) <= 64 or not name.strip() or not name.isprintable():
        return {"error": "invalid name"}
    row = db.execute("""
        DELETE FROM public.device_invites WHERE digest=%s AND role=%s AND expires > clock_timestamp()
        RETURNING role
    """, (credential, payload.get("role"))).fetchone()
    if not row:
        return {"error": "unauthorized"}
    token = secrets.token_urlsafe(32)
    db.execute("INSERT INTO public.devices (name, role, digest, joined_epoch) VALUES (%s,%s,%s,%s)",
               (name.strip(), row[0], digest(token), protection.epoch(db)))
    return {"result": {"token": token}}


def status(db, device_id, payload):
    role, name = db.execute("SELECT role,name FROM public.devices WHERE id=%s",
                            (device_id,)).fetchone()
    result = {"id": str(device_id), "role": role, "name": name}
    if role == "mac" and payload.get("originals") is True:
        result["smbRoot"] = os.getenv("LUMA_SMB_ROOT", "")
    return result


def sync_ratings(db, device_id, payload):
    # Keep the policy lock until this rating page commits. A deletion or
    # exclusion may have arrived since the Mac's last protection.check.
    if "protection" not in payload:
        return ratings.sync(db, device_id, payload)
    stamp = payload["protection"]
    if not isinstance(stamp, dict) or not protection.check(db, device_id, stamp)["current"]:
        return {"changed": True}
    return dict(ratings.sync(db, device_id, payload), protected=True)


SURFACE_OPS = {"surface.claim", "surface.input", "surface.submit", "surface.fail"}


def surface_rpc(op, device, payload):
    # No device credentials cross this boundary. The only message sent
    # inside a database transaction is a bounded, DB-free availability
    # probe. All authorization and disclosure operations run after commit.
    path = os.getenv("LUMA_SURFACE_SOCKET")
    if path:
        try:
            parent = Path(path).parent.lstat()
            info = os.lstat(path)
            owner = int(os.getenv("LUMA_SURFACE_WEB_UID", os.getuid()))
            shared = owner != os.getuid()
            if (not os.path.isabs(path) or not stat.S_ISDIR(parent.st_mode)
                    or stat.S_IMODE(parent.st_mode) != (0o2710 if shared else 0o700)
                    or not stat.S_ISSOCK(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o660
                    or info.st_uid != owner or parent.st_uid != owner
                    or (shared and (info.st_gid != os.getgid() or parent.st_gid != os.getgid()))):
                raise ValueError
            with socket.socket(socket.AF_UNIX) as channel:
                channel.settimeout(.25 if op == "offer" else 8)
                channel.connect(path)
                channel.sendall(json.dumps([op, device, payload]).encode() + b"\n")
                with channel.makefile("rb") as response:
                    line = response.readline(LIMIT)
                if line.endswith(b"\n"):
                    result = json.loads(line)
                    if isinstance(result, dict):
                        return result
        except (OSError, ValueError, RecursionError):
            pass
    return dict(state="waiting" if op == "surface.claim" else "stale")


def claim(db, device, payload):
    def pending(extensions):
        return surface_rpc("offer", device, extensions).get("surface") is True
    return jobs.claim(db, device, payload, offer=pending)


def demand(db, device, payload):
    def pending(extensions):
        return surface_rpc("offer", device, extensions).get("surface") is True
    return jobs.demand(db, device, payload, offer=pending)


def thumbnails(db, device, payload):
    from renditions import thumbnails
    return thumbnails(db, device, payload)


def portraits(db, device, payload):
    from renditions import portraits
    return portraits(db, device, payload)


# Explicitly opt each role in. Never route by URL, name lookup or client claims.
handlers = {
    "mac": {"archive.cached": backup_verify.cached_samples,
            "archive.samples": backup_verify.samples,
            "backup.verify": partial(backup_verify.verify, extensions=ingest.MEMBERS),
            "backup.verifyBatch": partial(backup_verify.verify_batch, extensions=ingest.MEMBERS),
            "status": status, "protection.sync": protection.sync, "protection.check": protection.check,
            "protection.clear": protection.clear, "protection.ack": protection.ack,
            "protection.status": protection.status,
            "semantic.sync": mirror.sync, "semantic.search": mirror.search,
            "semantic.publish": mirror.publish,
            "semantic.encoder": mirror.encoder, "semantic.encode": mirror.encode,
            "faces.read": dispatch_jobs.mac_faces,
            "faces.groups": face_groups.mac,
            "faces.portraits": portraits,
            "faces.sync": face_groups.sync,
            "faces.publish": face_groups.publish,
            "faces.apply": face_groups.apply,
            "library.sync": ingest.sync, "library.thumbnails": thumbnails, "ratings.sync": sync_ratings,
            "ratings.match": ratings.match, "ratings.watch": ratings.watch,
            "sets.sync": photo_sets.sync, "sets.suggestions": photo_sets.suggestions,
            "ratings.check": ratings.check, "people.sync": people.sync, "cos.sync": people.cos_sync,
            "views.sync": views.sync, "poses.sync": poses.sync,
            "surface.publish": surface_store.publish,
            "folder.ai": dispatch_jobs.mac_folder,
            "jobs.early": rated_jobs.early,
            "jobs.control": rated_jobs.manage, "jobs.overview": rated_jobs.overview,
             "jobs.rated": rated_jobs.mac, "jobs.selection": scheduler.selection,
            "jobs.status": dispatch_jobs.mac_status, "jobs.enqueue": dispatch_jobs.mac_enqueue},
    "worker": {"status": status, "protection.ack": protection.ack,
               "jobs.check": jobs.check, "jobs.demand": demand, "jobs.claim": claim, "jobs.input": jobs.read,
               "jobs.submit": jobs.submit, "jobs.mesh": jobs.mesh, "jobs.fail": jobs.fail},
}


def dispatch(request):
    if not isinstance(request, dict) or set(request) != {"token", "op", "payload"}:
        return {"error": "invalid request"}
    op, token, payload = request["op"], request["token"], request["payload"]
    if not isinstance(token, str) or not isinstance(op, str) or not isinstance(payload, dict):
        return {"error": "invalid request"}
    with database() as db:
        if op == "pair":
            return pair(db, digest(token), payload)
        row = db.execute("""
            UPDATE public.devices SET last_seen=clock_timestamp()
            WHERE digest=%s AND revoked IS NULL RETURNING id,role
        """, (digest(token),)).fetchone()
        if not row:
            return {"error": "unauthorized"}
        device_id, role = row
        if role != "worker" or op not in SURFACE_OPS:
            handler = handlers[role].get(op)
            if handler is None:
                return {"error": "forbidden"}
            result = handler(db, str(device_id), payload)
            if op in ("jobs.claim", "jobs.demand") or (op == "jobs.input" and result["state"] == "ok"):
                db.execute("UPDATE public.devices SET worker_seen=clock_timestamp() WHERE id=%s", (device_id,))
            return {"result": result}
    # Web takes its own locks on session, device, policy and input. Release
    # the connection and last_seen lock before forwarding the authenticated ID.
    result = surface_rpc(op, str(device_id), payload)
    if op == "surface.input" and result.get("state") == "ok":
        # Only a block accepted by the live relay counts. Never hold a
        # device lock across the RPC or revive a revoked worker.
        with database() as db:
            if not db.execute("""
                UPDATE public.devices SET worker_seen=clock_timestamp()
                WHERE id=%s AND role='worker' AND revoked IS NULL
            """, (device_id,)).rowcount:
                return {"result": dict(state="stale")}
            scheduler.heartbeat(db, str(device_id), jobs.POSE_V4)
    return {"result": result}


async def handle(reader, writer):
    try:
        line = await asyncio.wait_for(reader.readline(), timeout=10)
        if not line.startswith(PREFIX) or not line.endswith(b"\n"):
            return
        request = json.loads(line[len(PREFIX):])
        result = await asyncio.to_thread(dispatch, request)
        block = b""
        if ("result" in result and request["op"] == "jobs.input"
                and result["result"].get("encoding") == "binary-v1"):
            block = result["result"].pop("data")
        response = json.dumps(result).encode() + b"\n"
        if len(response) + len(block) <= LIMIT:
            writer.write(response)
            if block:
                writer.write(block)
        else:
            writer.write(b'{"error":"response too large"}\n')
        await writer.drain()
    except (RuntimeError, psycopg.Error) as error:
        print(f"Luma device operation failed ({type(error).__name__}). Run server.py --check.", flush=True)
    except (ValueError, KeyError, TypeError, AttributeError, ConnectionError, asyncio.TimeoutError):
        return
    finally:
        writer.close()


def expire_results():
    with database() as db:
        protection.expire(db)
        if db.execute("SELECT to_regclass('luma_ai.jobs')").fetchone()[0]:
            jobs.expire(db)


async def maintain_rated():
    # One small transaction at a time, independent of both rating writes
    # and the frequency (or absence) of automatic inventory scans.
    while True:
        try:
            more = await asyncio.to_thread(rated_jobs.advance)
        except Exception as error:
            print(f"Rated queue unavailable ({type(error).__name__}), retrying", flush=True)
            more = False
        await asyncio.sleep(.1 if more else 5)


async def maintain_faces():
    while True:
        try:
            more = await asyncio.to_thread(face_groups.advance)
        except Exception as error:
            print(f"Face index unavailable ({type(error).__name__}), retrying", flush=True)
            more = False
        await asyncio.sleep(.1 if more else 10)


async def maintain_portraits():
    from renditions import PortraitQueue
    queue = PortraitQueue()
    while True:
        try:
            more = await asyncio.to_thread(queue.advance)
        except Exception as error:
            print(f"Portrait cache unavailable ({type(error).__name__}), retrying", flush=True)
            queue = PortraitQueue()
            more = False
        await asyncio.sleep(.05 if more else 3)


async def maintain_results():
    while True:
        try:
            await asyncio.to_thread(expire_results)
        except (RuntimeError, psycopg.Error) as error:
            print(f"AI expiry failed ({type(error).__name__}), retrying in one minute", flush=True)
        await asyncio.sleep(60)


def inventory_pass(scan, interval):
    first = False
    try:
        if scheduler.disk_busy():
            state = "disk"
        else:
            if interval > ingest.SETTLE_SECONDS:
                with database() as db:
                    previous = ingest.progress(db)
                    first = previous["lastSuccess"] is None or previous["checked"] == 0
            state = "waiting" if scan(automatic=True) else "offline"
    except ingest.ScanBusy:
        state = "busy"
    except Exception as error:
        print(f"NAS scan failed ({type(error).__name__}), retrying in {interval}s", flush=True)
        state = "error"
    enqueue = "off"
    if os.getenv("LUMA_GEMMA_AUTO_ENQUEUE") == "experimental":
        enqueue = "deferred"
        if state == "waiting":
            try:
                enqueue = jobs.auto_enqueue()
            except Exception as error:
                print(f"Automatic enrollment failed ({type(error).__name__}), retrying after scan", flush=True)
                enqueue = "error"
    return ingest.schedule_state(state, interval, enqueue, first=first)


async def maintain_inventory(scan):
    value = os.getenv("LUMA_SCAN_INTERVAL", "0")
    valid = value.isascii() and value.isdecimal() and len(value) <= 5 and int(value) <= 86400
    interval = int(value) if valid else 0
    while True:
        delay = interval or 60
        try:
            if not interval:
                await asyncio.to_thread(ingest.schedule_state, "disabled" if valid else "invalid", 0)
                return
            delay = await asyncio.to_thread(inventory_pass, scan, interval)
        except (RuntimeError, psycopg.Error) as error:
            print(f"NAS scan status unavailable ({type(error).__name__})", flush=True)
        await asyncio.sleep(delay)


async def listen(host, port, scan):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    initialize(context)
    async with await asyncio.start_server(handle, host, port, ssl=context,
                                          ssl_handshake_timeout=5, limit=LIMIT) as server:
        print("Luma devices ready", server.sockets[0].getsockname()[1], flush=True)
        await asyncio.gather(server.serve_forever(), maintain_results(), maintain_rated(), maintain_faces(), maintain_portraits(),
                             maintain_inventory(scan))


def serve(host="0.0.0.0", port=7443, *, scan=partial(ingest.scan, Path("/originals"), require_mount=True)):
    asyncio.run(listen(host, port, scan))


def admin(parser):
    commands = parser.add_subparsers(required=True, dest="command")
    commands.add_parser("invite").add_argument("role", choices=("mac", "worker"))
    commands.add_parser("publish").add_argument("--port", type=int, default=7443)
    commands.add_parser("list")
    commands.add_parser("revoke").add_argument("id", type=uuid.UUID)
    args = parser.parse_args()
    if args.command == "invite":
        invite(device_directory() / "identity.pem", args.role)
    elif args.command == "publish":
        if not 1 <= args.port <= 65535:
            parser.error("invalid port")
        publish_running(args.port)
    elif args.command == "list":
        with database() as db:
            receipts = {r["id"]:r["cleanup"] for r in protection.receipts(db)}
            print(json.dumps([dict(row, cleanup=receipts.get(row["id"], "pending"))
                              for row in device_list(db)], ensure_ascii=False, indent=2))
    else:
        with database() as db:
            if not revoke_device(db, args.id):
                parser.error("unknown or already revoked device")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    try:
        admin(parser)
    except (OSError, KeyError, RuntimeError, ValueError, psycopg.Error) as error:
        parser.error(str(error))
