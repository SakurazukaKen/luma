"""A single, explicitly selected body, scoped to a live Web request."""
import asyncio
import base64
from contextlib import asynccontextmanager
import hashlib
import json
import os
import socket
import stat
import struct
import time
import uuid

from aiohttp import web
import psycopg

import comparison
import job_input
import jobs
import scheduler
import surface_store
from surface_store import valid_surface
from server import database


CLAIM_SECONDS = 20
TOTAL_SECONDS = 120
PREFER_SECONDS = 4


def selected(db, data, session):
    try:
        _, chosen, source, result = comparison.selection(db, data, session, require_detection=True)
    except web.HTTPNotFound:
        raise web.HTTPConflict()
    comparison.verify_session(db, session)
    if (result["profile"] != jobs.POSE_V4 or not chosen
            or not surface_store.unique_guide(result["pose"], chosen.get("guide"))):
        raise web.HTTPUnprocessableEntity()
    return source, result, chosen["guide"]


def cached(data, session):
    with database() as db:
        source, result, guide = selected(db, data, session)
        with job_input.source(db, *source):
            return surface_store.load(db, source[1], result, guide)


async def render(request, data, *, cached_only):
    # Reading is independent of the worker's queue, pause and socket.
    try:
        mesh = await asyncio.to_thread(cached, data, request["session"])
    except (OSError, ValueError):
        raise web.HTTPConflict()
    if mesh:
        return web.json_response(mesh, headers={"Cache-Control": "no-store"})
    if cached_only:
        raise web.HTTPNotFound(headers={"Cache-Control": "no-store"})
    relay = request.app.get(comparison.SURFACE)
    if not relay:
        raise web.HTTPServiceUnavailable()
    return await relay.render(request, data)


def eligible(db, data, session, device=None, *, leased=False):
    source, result, guide = selected(db, data, session)
    # A worker RGB digest cannot authenticate a Mac RGBA analysis.
    if result.get("origin") == "mac":
        raise web.HTTPUnprocessableEntity()
    # Completed results can still be viewed when paused. Reprocessing
    # one requires both the base approval and its v4 variant to be active.
    if db.execute("""
        SELECT 1 FROM luma_ai.jobs WHERE frame=%s AND profile IN (%s, %s) AND held
    """, (result["frame"], jobs.POSE_PROFILE, jobs.POSE_V4)).fetchone():
        raise web.HTTPServiceUnavailable()
    if device and not db.execute("""
        SELECT 1 FROM public.devices WHERE id=%s AND role='worker' AND revoked IS NULL FOR SHARE
    """, (device,)).fetchone():
        raise web.HTTPServiceUnavailable()
    if leased:
        # A later v4 report can pause this device even if the worker
        # never sends its interruption packet. Inference can outlast the
        # normal idle heartbeat, so elapsed heartbeat time alone is fine.
        node, = scheduler.nodes(db, jobs.POSE_V4, device, include_holds=False)
        if node["backend"] not in ("cuda", "mac") or node["pressure"] in scheduler.STOP:
            raise web.HTTPServiceUnavailable()
    if scheduler.read(db, jobs.POSE_PROFILE, dispatch=True, leased=leased)["paused"]:
        raise web.HTTPServiceUnavailable()
    return source, result, guide


def routing(db, data, result, extension):
    # A named point job remains private to that worker, unless a new
    # explicit choice (including automatic) accompanies this live request.
    prior, named = db.execute("""
        SELECT device::text,target::text FROM luma_ai.jobs WHERE profile=%s AND frame=%s
    """, (jobs.POSE_V4, result["frame"])).fetchone()
    target = data.get("target", named)
    if target or prior:
        for node in scheduler.nodes(db, jobs.POSE_V4, target or prior):
            if (node["online"] and node["compatible"] and node["pressure"] not in scheduler.STOP
                    and node["surface"] and (not node["extensions"] or extension in node["extensions"])):
                return target, None if target else prior
    if target:
        raise web.HTTPServiceUnavailable()
    return None, None


def checked(data, session, device=None, op=None, payload=None, active=None):
    """One short transaction per use. Never keep a reader open during inference."""
    with database() as db:
        source, result, guide = eligible(db, data, session, device, leased=bool(device and op != "surface.claim"))
        pose = result["pose"]
        with job_input.source(db, *source) as (member, fd):
            extension = member["path"].rpartition(".")[2].lower()
            if op == "prepare":
                return extension, *routing(db, data, result, extension)
            if op is None:
                return extension
            if op == "surface.claim":
                if extension not in payload["extensions"]:
                    return dict(state="waiting")
                decision = scheduler.admit(db, device, dict(payload, surface=True), jobs.POSE_V4)
                if "state" in decision:
                    return decision
                reserved = decision.get("reserved")
                if not data.get("target") and reserved is not None and (not reserved or extension in reserved):
                    return dict(state="waiting")
                db.execute("""
                    UPDATE luma_ai.schedules SET sample=sample-1 WHERE profile=%s AND sample>0
                """, (jobs.POSE_PROFILE,))
                offer = dict(state="job", profile=jobs.POSE_V4, frame=source[2], lease=str(uuid.uuid4()),
                             delay=decision["delay"], guide=guide, width=pose["width"],
                             height=pose["height"], digest=pose["digest"])
                if "focal35" in result:
                    offer["focal35"] = result["focal35"]
                if reuse := surface_store.reusable(db, device, source):
                    offer["reuse"] = reuse
                return offer
            if op == "surface.input":
                offset = payload["offset"]
                if type(offset) != int or not 0 <= offset < member["size"]:
                    return dict(state="stale")
                block = os.pread(fd, 2 * 1024 * 1024, offset)
                if not block:
                    return dict(state="stale")
                return dict(state="ok", size=member["size"], digest=member["sha256"],
                            extension=extension, data=block)
            if op == "surface.fail":
                if payload["reason"] == "interrupted":
                    scheduler.pause_node(db, device, jobs.POSE_V4, payload.get("pressure"))
                return dict(state="failed")
            if op == "surface.submit" and valid_surface(payload["surface"], pose):
                if "reuse" in payload and payload["reuse"] != surface_store.reusable(db, device, source):
                    return dict(state="stale")
                if not surface_store.installed(db):
                    raise web.HTTPServiceUnavailable()
                if not surface_store.save(db, source[1], result, guide, payload["surface"]):
                    raise web.HTTPConflict()
                # Roll back a late commit if the browser has left or switched.
                comparison.verify_session(db, session)
                if active is not None and not active():
                    raise web.HTTPConflict()
                return dict(state="accepted")
            return dict(state="stale")


class Pending:
    def __init__(self, request, data):
        self.request, self.data = request, data
        self.session = request["session"]
        self.start = time.monotonic()
        self.done = asyncio.get_running_loop().create_future()
        self.device = self.lease = self.reuse = None
        self.preferred = None
        self.extension = self.cancelled = None
        self.lock = asyncio.Lock()
        self.transferred = 0
        self.complete = False
        self.digest = hashlib.sha256()

    def cancel(self, status):
        self.cancelled = status
        if not self.done.done():
            self.done.set_result((status, None))

    def live(self):
        transport = self.request.transport
        limit = TOTAL_SECONDS if self.device else CLAIM_SECONDS
        return (not self.done.done() and transport and not transport.is_closing()
                and time.monotonic() - self.start < limit)

    async def rpc(self, op, device, payload):
        target = self.data.get("target")
        # Prefer the backend that produced the original rays, whose
        # numerical tolerance must still be satisfied on every submission.
        chosen = target or (self.preferred if time.monotonic() - self.start < PREFER_SECONDS else None)
        if op == "offer":
            # No DB access or lock waits here. Server only asks after
            # admitting the authenticated worker against its normal policy.
            formats = payload["target" if target else "automatic"] if isinstance(payload, dict) else payload
            return dict(surface=bool(self.live() and not self.device and (not chosen or chosen == device)
                                     and self.extension in formats))
        async with self.lock:
            if not self.live():
                return dict(state="stale")
            if op == "surface.claim":
                if self.device or (chosen and chosen != device):
                    return dict(state="waiting")
                if (not {"profile", "backend", "extensions"} <= payload.keys()
                        <= {"profile", "backend", "extensions", "pressure"}
                        or payload["profile"] != jobs.POSE_V4 or payload["backend"] not in ("cuda", "mac")
                        or not isinstance(payload["extensions"], list)):
                    return dict(state="incompatible")
            elif (not self.lease or self.device != device or payload.get("lease") != self.lease
                  or payload.get("profile") != jobs.POSE_V4):
                return dict(state="stale")
            elif op == "surface.input":
                if (not {"profile", "lease", "offset"} <= payload.keys() <= {"profile", "lease", "offset", "encoding"}
                        or payload.get("encoding", "binary-v1") != "binary-v1"):
                    return dict(state="stale")
            elif op == "surface.fail":
                if (not {"profile", "lease", "reason"} <= payload.keys() <= {"profile", "lease", "reason", "pressure"}
                        or payload["reason"] not in ("unmatched", "decode", "digest", "size", "encode", "interrupted")
                        or payload.get("pressure", "") not in ("", *scheduler.STOP)
                        or (payload.get("pressure") == "unavailable" and
                            (self.transferred or payload["reason"] != "interrupted"))):
                    return dict(state="invalid")
            elif op == "surface.submit":
                fields = {"profile", "lease", "surface"}
                complete = self.complete and payload.keys() == fields
                retained = (self.reuse and payload.keys() == fields | {"reuse"} and payload["reuse"] == self.reuse)
                if not (complete or retained):
                    self.cancel(422)
                    return dict(state="stale")
            else:
                return dict(state="stale")
            try:
                result = await asyncio.to_thread(checked, self.data, self.session, device, op, payload, self.live)
            except web.HTTPException as error:
                if self.live():
                    self.done.set_result((error.status, None))
                return dict(state="stale")
            if not self.live():
                return dict(state="stale")
            if result["state"] == "job":
                self.device, self.lease, self.reuse = device, result["lease"], result.get("reuse")
            elif result["state"] == "ok":
                self.reuse = None  # Downloading any bytes opts out of the retained session.
                # Only contiguous bytes from this lease count. Replaying a
                # block neither duplicates credit nor extends the deadline.
                block = result["data"]
                if payload["offset"] == self.transferred:
                    self.transferred += len(block)
                    self.digest.update(block)
                    if self.transferred == result["size"]:
                        if base64.b64encode(self.digest.digest()).decode() != result["digest"]:
                            self.cancel(409)
                            return dict(state="stale")
                        self.complete = True
                result["data"] = base64.b64encode(block).decode()
            elif result["state"] == "failed":
                reason = payload["reason"]
                self.done.set_result((422 if reason == "unmatched" else 503, reason))
            elif op == "surface.submit":
                self.done.set_result((200, payload["surface"]) if result["state"] == "accepted" else (422, None))
            return result

    async def handle(self, reader, writer):
        try:
            if hasattr(socket, "SO_PEERCRED"):
                sock = writer.get_extra_info("socket")
                _, uid, _ = struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
                if uid != int(os.getenv("LUMA_SURFACE_SERVER_UID", os.getuid())):
                    return
            line = await asyncio.wait_for(reader.readline(), timeout=3)
            if not line.endswith(b"\n"):
                return
            result = await self.rpc(*json.loads(line))
            writer.write(json.dumps(result).encode()+b"\n")
            await writer.drain()
        except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, psycopg.Error):
            pass
        finally:
            writer.close()

    async def wait(self):
        next_check = self.start + 1
        while self.live():
            await asyncio.wait([self.done], timeout=.1)
            # A disconnected or revoked device may never send another
            # packet. The browser's authorization must still expire.
            if self.live() and time.monotonic() >= next_check and not self.lock.locked():
                async with self.lock:
                    await asyncio.to_thread(checked, self.data, self.session, self.device)
                next_check = time.monotonic() + 1
        if not self.done.done():
            self.done.cancel()
            raise web.HTTPGatewayTimeout() if self.device else web.HTTPServiceUnavailable()
        status, body = self.done.result()
        headers = {"Cache-Control": "no-store"}
        if status == 200:
            await asyncio.to_thread(checked, self.data, self.session, self.device)
            if self.cancelled:
                return web.Response(status=self.cancelled, headers=headers)
            if time.monotonic() - self.start >= TOTAL_SECONDS:
                raise web.HTTPGatewayTimeout()
            return web.json_response(body, headers=headers)
        if status == 503 and body in ("decode", "digest", "size", "encode"):
            headers["X-Luma-Surface-Error"] = body
        return web.Response(status=status, headers=headers)


@asynccontextmanager
async def listen(path, job):
    owner = path.parent.lstat()
    shared = int(os.getenv("LUMA_SURFACE_SERVER_UID", os.getuid())) != os.getuid()
    if (not path.is_absolute() or not stat.S_ISDIR(owner.st_mode) or owner.st_uid != os.getuid()
            or stat.S_IMODE(owner.st_mode) != (0o2710 if shared else 0o700)
            or (shared and not hasattr(socket, "SO_PEERCRED"))):
        raise web.HTTPServiceUnavailable()
    # A killed Web process can leave an inode behind. Never replace
    # another listener, a symlink, or an unrelated file.
    if os.path.lexists(path):
        stale = path.lstat()
        if not stat.S_ISSOCK(stale.st_mode) or stale.st_uid != owner.st_uid:
            raise web.HTTPServiceUnavailable()
        with socket.socket(socket.AF_UNIX) as probe:
            probe.setblocking(False)
            try:
                probe.connect(str(path))
            except ConnectionRefusedError:
                if os.path.samestat(stale, path.lstat()):
                    path.unlink()
            else:
                raise web.HTTPServiceUnavailable()
    with socket.socket(socket.AF_UNIX) as channel:
        channel.bind(str(path))
        created = path.lstat()
        try:
            path.chmod(0o660)
            async with await asyncio.start_unix_server(job.handle, sock=channel, limit=1024*1024):
                yield
        finally:
            if not job.done.done():
                job.done.cancel()
            if os.path.lexists(path) and os.path.samestat(created, path.lstat()):
                path.unlink()


class Relay:
    def __init__(self, path):
        self.path = path
        self.active = None

    def selected(self, session, data):
        if (self.active and self.active.session == session
                and {k:v for k,v in self.active.data.items() if k != "target"} != data):
            self.active.cancel(409)

    async def close(self, app):
        if self.active:
            self.active.cancel(503)

    async def render(self, request, data):
        if self.active:
            raise web.HTTPServiceUnavailable()
        job = self.active = Pending(request, data)
        try:
            job.extension, target, job.preferred = await asyncio.to_thread(checked, data, job.session, op="prepare")
            if target:
                job.data = dict(data, target=target)
            async with listen(self.path, job):
                return await job.wait()
        except (OSError, ValueError, psycopg.Error):
            raise web.HTTPServiceUnavailable()
        finally:
            self.active = None
