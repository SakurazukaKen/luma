"""Read one protected snapshot. Keep descriptions and temporary images out of PostgreSQL."""
import asyncio
import base64
from contextlib import nullcontext
import json
import os
from pathlib import Path
import re
import struct
import threading

from aiohttp import web
import numpy as np

import jobs
import face_groups
import query_cpu
import views


async def encode(text, profile=jobs.PROFILE):
    layout = query_cpu.VECTORS[profile]
    try:
        async with asyncio.timeout(30):
            reader, writer = await asyncio.open_unix_connection(query_cpu.socket_path(profile))
            try:
                writer.write(struct.pack(">I", len(text)) + text)
                await writer.drain()
                if await reader.readline() != profile.encode() + b"\n":
                    raise ValueError
                query = np.frombuffer(await reader.readexactly(layout.size), dtype="<f4")
                if await reader.read(1) or not 0.999 <= query @ query <= 1.001:
                    raise ValueError
                return query
            finally:
                writer.close()
    except (OSError, ValueError, asyncio.IncompleteReadError):
        if profile == jobs.GEMMA_PROFILE:
            raise web.HTTPServiceUnavailable(text="EmbeddingGemma 2 查询服务不可用，请检查 NAS 模型与编码服务。") from None
        raise web.HTTPServiceUnavailable() from None


# Take this lock before opening a protected snapshot. Concurrent searches
# must not pin old snapshots or allocate multiple gallery-sized matrices.
serial = threading.Lock()
_queued = asyncio.Semaphore(1)
_index = None
_idle = None


def discard():
    global _index, _idle
    if _idle is not None:
        _idle.cancel()
    _index = _idle = None


def require_session(db, session):
    if not db.execute("""
        SELECT 1 FROM public.web_sessions WHERE digest=%s AND expires>clock_timestamp()
    """, (session,)).fetchone():
        discard()
        raise web.HTTPUnauthorized()


def _expire():
    with serial:
        if threading.current_thread() is _idle:
            discard()


def _budget():
    try:
        memory = os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE")
        requested = int(os.environ.get("LUMA_WEB_VECTOR_CACHE_MIB", "2048"))
        budget = min(2 << 30, memory // 16, requested << 20)
        # A dedicated container has its own hard limit. Leave at least half
        # for the interpreter, transient buffers, previews and other requests.
        for path in ("/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory/memory.limit_in_bytes"):
            try:
                limit = Path(path).read_text().strip()
            except FileNotFoundError:
                continue
            if limit != "max":
                budget = min(budget, int(limit) // 2)
        return max(0, budget)
    except (OSError, ValueError):
        return 0


def _rows(db, candidates, params, blocked, pending, profile):
    # Pending needs coverage only. Don't transfer or retain the vectors.
    field = "v.vector IS NOT NULL" if pending else "v.vector"
    with db.cursor(name="candidates", binary=True) as rows:
        rows.execute(f"""
            SELECT c.photo,c.location,c.revision,{field} FROM ({candidates}) c
            LEFT JOIN ({jobs.visible(profile)}) v ON v.location=c.location AND v.profile=%s
        """, (*params, profile))
        while batch := rows.fetchmany(512):
            for row in batch:
                if not blocked or blocked.isdisjoint(jobs.parents(row[1])):
                    yield row


def _stream(rows, vector, offset, limit):
    best = {}
    for photo, location, revision, data in rows:
        score = -2.
        if data:
            score = 0. if vector is None else float(np.frombuffer(data, dtype="<f4") @ vector)
        choice = (score, location, revision)
        if photo not in best or choice > best[photo]:
            best[photo] = choice
    covered = sum(score != -2. for score, _, _ in best.values())
    hits = sorted((row for row in best.values() if (row[0] == -2.) == (vector is None)), reverse=True)
    return [row[2] for row in hits[offset:offset+limit]], len(hits), dict(coverage=covered, eligible=len(best))


class _Index:
    """One immutable set of allowed copies, no query vectors or results."""
    def __init__(self, snapshot, scope, full, rows, size, layout):
        self.snapshot, self.scope, self.full = snapshot, scope, full
        self.subset = None
        self.matrix = np.empty((size, layout.size // 4), dtype="<f4")
        self.present = np.empty(size, dtype=bool)
        self.revision = np.empty(size, dtype=np.int64)
        self.photo = np.empty(size, dtype=np.int32)
        paths, photos = [], {}
        for index, (photo, location, revision, data) in enumerate(rows):
            self.photo[index] = photos.setdefault(photo, len(photos))
            paths.append(location)
            self.revision[index] = revision
            self.present[index] = bool(data)
            if data:
                if len(data) != layout.size:
                    raise ValueError
                self.matrix[index] = np.frombuffer(data, dtype="<f4")
        self.photo_count = len(photos)
        # Unique location is the second sort key, including across copies.
        # Discard path and identity strings as soon as the order is known.
        self.order = np.asarray(sorted(range(len(paths)), key=paths.__getitem__, reverse=True), dtype=np.int32)

    def select(self, db, candidates, params, scope):
        if scope == self.scope:
            return self.order
        if self.subset is not None and self.subset[0] == scope:
            return self.subset[1]
        # Only a fully populated index can be narrowed. Keep the SQL rules
        # authoritative, reading only matching revision numbers on a miss.
        with db.cursor(name="selected", binary=True) as rows:
            rows.execute(f"SELECT revision FROM ({candidates}) c", params)
            revisions = np.fromiter((revision for revision, in rows), dtype=np.int64)
        selected = self.order[np.isin(self.revision[self.order], revisions)]
        self.subset = scope, selected
        return selected

    def page(self, selected, vector, offset, limit):
        scores = np.full(len(self.order), -2, dtype=np.float32)
        covered = selected[self.present[selected]]
        if vector is None:
            scores[covered] = 0
        else:
            for start in range(0, len(covered), 2048):
                rows = covered[start:start+2048]
                # Batch single-row dot products. A matrix-vector multiply can
                # change the float32 reduction order and break close ties.
                scores[rows] = (self.matrix[rows, None, :] @ vector).ravel()
        ids = self.photo[selected]
        best = np.full(self.photo_count, -2, dtype=np.float32)
        np.maximum.at(best, ids, scores[selected])
        # Among the best-scoring copies keep the first descending path.
        positions = np.arange(len(selected), dtype=np.int32)
        first = np.full(self.photo_count, len(selected), dtype=np.int32)
        np.minimum.at(first, ids, np.where(scores[selected] == best[ids], positions, len(selected)))
        winners = selected[first[ids] == positions]
        available = self.present[winners]
        hits = winners[~available] if vector is None else winners[available]
        if vector is not None:
            hits = hits[np.argsort(-scores[hits], kind="stable")]
        return (self.revision[hits[offset:offset+limit]].tolist(), len(hits),
                dict(coverage=int(available.sum()), eligible=len(winners)))


def _cached(db, candidates, params, vector, offset, limit, snapshot, full, blocked, profile):
    global _index, _idle
    # Person filters can produce an unbounded list of revision numbers.
    if any(isinstance(p, list) for p in params):
        return None
    scope = candidates, tuple(params)
    if _index is None or not _index.full and scope != _index.scope:
        if vector is None:
            return None
        discard()
        budget = _budget()
        if not budget:
            return None
        count, names = db.execute(f"""
            SELECT count(*),coalesce(sum(octet_length(location)),0) FROM ({candidates}) c
        """, params).fetchone()
        # Include temporary identity, order and Unicode path storage.
        layout = query_cpu.VECTORS[profile]
        if count * (layout.size + 384) + 4 * names > budget:
            return None
        rows = _rows(db, candidates, params, blocked, False, profile)
        try:
            _index = _Index(snapshot, scope, full, rows, count, layout)
        finally:
            rows.close()
    if _idle is not None:
        _idle.cancel()
    _idle = threading.Timer(60, _expire)
    _idle.daemon = True
    _idle.start()
    selected = _index.select(db, candidates, params, scope)
    return _index.page(selected, vector, offset, limit)


def ranked(db, candidates, params, vector, offset, limit, reference=None, *, full=False, session=None,
           profile=jobs.PROFILE):
    if profile not in query_cpu.VECTORS:
        raise ValueError("Unsupported semantic profile")
    blocked = jobs.exclusions(db)
    # gallery.listing holds the policy lock in REPEATABLE READ and checks
    # module approval on every request. Include in-flight transactions, not
    # just a maximum sequence number: lower revisions can commit later.
    snapshot = (db.info.host, db.info.port, session, profile, blocked, db.execute("""
        SELECT pg_postmaster_start_time(),pg_current_snapshot()::text,
               (SELECT token FROM public.ai_policy ORDER BY epoch DESC LIMIT 1)
    """).fetchone())
    if _index is not None and _index.snapshot != snapshot:
        discard()
    if reference is not None:
        # Authorize the exact revision, even when it shares pixels with an allowed copy.
        source = db.execute(f"SELECT location,vector FROM ({jobs.visible(profile)}) v WHERE revision=%s AND profile=%s",
                            (reference, profile)).fetchone()
        if not source or not blocked.isdisjoint(jobs.parents(source[0])):
            raise ValueError
        vector = np.frombuffer(source[1], dtype="<f4")
    try:
        result = _cached(db, candidates, params, vector, offset, limit, snapshot, full, blocked, profile)
    except MemoryError:
        discard()
        result = None
    if result is None:
        result = _stream(_rows(db, candidates, params, blocked, vector is None, profile), vector, offset, limit)
    page, count, stats = result
    winners = db.execute("""
        SELECT photo,revision,files FROM unnest(%s::bigint[]) WITH ORDINALITY AS selected(revision,n)
        JOIN public.nas_groups USING(revision) ORDER BY n
    """, (page,))
    return winners, count, stats


def unavailable(profile):
    if profile == jobs.GEMMA_PROFILE:
        return web.HTTPServiceUnavailable(text="NAS 尚未启用 EmbeddingGemma 2 语义索引，或授权已失效。")
    return web.HTTPServiceUnavailable()


def approved(profile=jobs.PROFILE):
    from server import database
    with database() as db:
        enabled = jobs.enabled(db, profile)
    if not enabled:
        with serial:
            discard()
    return enabled


async def search(request):
    from gallery import listing, ratings
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        # Only this authenticated POST can receive fixed-size RGB. Keep other
        # routes at the original 8 KiB request limit. No multipart spooling.
        # 256 KiB of base64, 8 KiB of search conditions and JSON framing.
        data = await request.clone(client_max_size=272 * 1024).json()
        if not isinstance(data, dict):
            raise ValueError
        if "faceGroups" in data and not face_groups.valid_filter(data["faceGroups"]):
            raise face_groups.Refused("invalid")
        # A bare legacy search implied the retired Large recipe. Only strict
        # (non-semantic) filters can omit the exact wire profile.
        profile = data.get("profile", jobs.PROFILE if data.get("strictOnly") is True else None)
        if (profile != jobs.GEMMA_PROFILE or "version" in data or
                ("dimensions" in data and data["dimensions"] != query_cpu.DIMENSIONS)):
            raise ValueError
        if "screenshot" in data:
            pixels = data.pop("screenshot")
            if not isinstance(pixels, str):
                raise ValueError
            pixels = base64.b64decode(pixels, validate=True)
            if len(pixels) != query_cpu.PIXELS:
                raise ValueError
        else:
            pixels = None
        if len(json.dumps(data, ensure_ascii=False).encode()) > 8192:
            raise ValueError
        offset, limit = data.get("offset", 0), data.get("limit", 72)
        if type(offset) != int or type(limit) != int or not (0 <= offset <= 2**31-1 and 1 <= limit <= 120):
            raise ValueError
        collection = data.get("collection", "")
        if collection and not ratings.mark_field(collection):
            raise ValueError
        if "view" in data:
            views.identifier(data["view"])
        query = data.get("query", "")
        if not isinstance(query, str):
            raise ValueError
        text = query.strip().encode()
        pending = data.get("pending", False)
        strict = data.get("strictOnly", False)
        if type(strict) != bool or type(pending) != bool or (strict and (text or pending)):
            raise ValueError
        conditions = data.get("conditions")
        if "conditions" in data and not isinstance(conditions, dict):
            raise ValueError
        reference = None
        if "reference" in data:
            ref = data["reference"]
            if not isinstance(ref, str) or not re.fullmatch("[1-9][0-9]{0,18}", ref) or int(ref) >= 2**63:
                raise ValueError
            reference = int(ref)
            if pending or strict or text or pixels:
                raise ValueError
        elif pixels:
            if text or pending or strict:
                raise ValueError
        elif not (pending or strict) and not 0 < len(text) <= 4096:
            raise ValueError
        unrated = data.get("unrated", False)
        if type(unrated) != bool:
            raise ValueError
        vector = None
        if not (pending or strict or reference):
            if not await asyncio.to_thread(approved, profile):
                raise unavailable(profile)
            vector = await encode(pixels or text, profile)
        # Don't occupy the shared thread pool while waiting for a cold load.
        async with (nullcontext() if strict else _queued):
            if not request.transport:
                raise web.HTTPServiceUnavailable()
            result = await asyncio.to_thread(listing, offset, limit, collection, data.get("view"),
                                             semantic=not strict, vector=vector, unrated=unrated,
                                             conditions=conditions, reference=reference, session=request["session"],
                                             day=data.get("day"), profile=profile, faces=data.get("faceGroups"))
        if profile == jobs.GEMMA_PROFILE and not strict:
            result["profile"] = profile
        return web.json_response(result)
    except face_groups.Refused as error:
        status = web.HTTPBadRequest if error.state == "invalid" else web.HTTPConflict
        raise status(text=json.dumps(dict(state=error.state)), content_type="application/json") from None
    except (ValueError, TypeError, KeyError, OverflowError):
        raise web.HTTPBadRequest()
