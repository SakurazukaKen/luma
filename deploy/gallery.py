"""Browser access to the current NAS inventory."""
import asyncio
import base64
import hashlib
import io
import os
import re
import stat
import tempfile
import uuid
from collections import Counter
from contextlib import contextmanager, nullcontext
from fractions import Fraction
from functools import cache
from pathlib import Path
from threading import Lock

from aiohttp import web
import exifread
from PIL import Image, ImageOps
from psycopg.types.json import Jsonb

import comparison
import face_groups
import ingest
import jobs
import retrieval
import ratings
import people
import protection
import views
import poses
from server import database

ROOT = Path(os.getenv("WEB_ORIGINALS", "/originals"))
CACHE = Path(os.getenv("WEB_PREVIEWS", "/cache/previews"))
SIZES = {"thumb": 480, "preview": 2560}
# Overlap two grid reads on the NAS. Neither the grid nor the viewer can
# occupy every slot, and at most two full-sized images decode at once.
DECODERS = asyncio.Semaphore(3)
THUMBNAILS = asyncio.Semaphore(2)
VIEWERS = asyncio.Semaphore(2)
READBACK = asyncio.Semaphore(1)
JPEG = {"jpg", "jpeg"}
BITMAP = JPEG | {"png", "heic", "heif", "tiff", "tif", "avif"}
BITMAP_SETUP = Lock()


def rating(heads):
    # Only the version IDs and agreed value are public. Never send the journal,
    # device identifiers or source labels (which may contain catalog paths).
    values = {v for head in heads for v in (head["after"]["choices"].values() or [0])}
    return dict(stars=None if len(values) > 1 else next(iter(values), 0),
                base=[head["id"] for head in heads])


def mark(heads):
    status = rating(heads)
    stars = status["stars"]
    return dict(present=None if stars is None else bool(stars), base=status["base"])


# An absent result includes an explicit removal. Keep its versions on the
# item for the next add, but omit empty albums and conflicts from the scope.
PRESENT = """(edit->'after'->'choices') @? '$.* ? (@ == 1)'
             AND NOT (edit->'after'->'choices') @? '$.* ? (@ == 0)'"""
MEMBERS = f"""
    SELECT photo,field FROM public.rating_events
    WHERE active AND field <> 'rating'
    GROUP BY photo,field
    HAVING bool_and({PRESENT})
"""
# The picker needs only one visible member of each label. Seek past the
# previous name via web_mark_fields, checking *all* heads of each candidate
# against rating_heads so a concurrent removal still hides a disputed mark.
COLLECTIONS = f"""
    WITH RECURSIVE labels(name) AS (
        VALUES (''::text)
        UNION ALL
        SELECT candidate.field FROM labels l CROSS JOIN LATERAL (
            SELECT e.field FROM public.rating_events e
            WHERE active AND field <> 'rating' AND field > l.name AND {PRESENT}
                AND (SELECT bool_and({PRESENT}) FROM public.rating_events m
                     WHERE m.active AND m.field=e.field AND m.photo=e.photo)
                AND EXISTS (SELECT FROM public.nas_groups g WHERE g.state='ready' AND g.photo=e.photo)
            ORDER BY field LIMIT 1
        ) candidate
    ) SELECT name FROM labels WHERE name<>'' ORDER BY name
"""


# Settled observations are browseable by revision only. No rating, search or
# synchronization may treat a path, a stamp or a revision as a photo identity.
SETTLED = f"""g.state='settling'
    AND g.observed <= extract(epoch FROM statement_timestamp()) - {ingest.SETTLE_SECONDS}
    AND (SELECT last_success IS NOT NULL FROM public.nas_scan)"""
CANDIDATE = f"""{SETTLED}
    AND g.stamps <> '{{}}' AND NOT g.stamps @? '$.*[2] ? (@ == 0)'
    AND NOT EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=g.location AND d.action<>'restore')"""


def version(db):
    # All revision columns are indexed. Never send journal contents, device
    # identities or paths on the socket. bigint values must survive JS intact.
    # A group can become browseable before the next scan publishes a batch.
    journal, inventory, annotations, online, settled, library = db.execute(f"""
        SELECT (SELECT coalesce(max(revision),0)::text FROM public.rating_events),
               (SELECT coalesce(max(revision),0)::text FROM public.nas_groups),
               (SELECT coalesce(max(seq),0)::text FROM public.people_events),
               (SELECT online FROM public.nas_volume),
               (SELECT max(observed)::text FROM public.nas_groups g WHERE {SETTLED}),
               (SELECT id::text FROM public.rating_library WHERE singleton)
    """).fetchone()
    return dict(journal=journal, inventory=inventory, people=annotations, online=bool(online), settled=settled, library=library)


def add_states(db, photos):
    current = ratings.current(db, photos)
    marks = {}
    for photo, field, edit in db.execute("""
        SELECT photo,field,edit FROM public.rating_events
        WHERE active AND photo=ANY(%s) AND field <> 'rating' ORDER BY id
    """, (list(photos),)):
        marks.setdefault((photo, field), []).append(edit)
    for (photo, field), heads in marks.items():
        photos[photo]["marks"][field] = mark(heads)
    for photo, item in photos.items():
        item["rating"] = rating(current[photo])


async def photo_states(request):
    """Refresh a visible page by exact revisions, without replaying a search."""
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        keys = await request.json()
        if not isinstance(keys, list) or len(keys) > 120 or not all(
                isinstance(key, str) and re.fullmatch("[1-9][0-9]{0,18}", key) and int(key) < 2**63
                for key in keys):
            raise ValueError
    except ValueError:
        raise web.HTTPBadRequest()

    def read():
        with database() as db:
            db.commit()
            db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            snapshot = version(db)
            photos = {photo: dict(photo=photo, revision=str(revision), marks={})
                      for photo, revision in db.execute("""
                          SELECT photo,revision FROM public.nas_groups
                          WHERE state='ready' AND revision=ANY(%s::bigint[])
                      """, (list(map(int, keys)),))}
            add_states(db, photos)
            return dict(version=snapshot, items=list(photos.values()))

    return web.json_response(await asyncio.to_thread(read))


def observed_files(location, stamps):
    folder = location.rpartition("/")[0]
    return [dict(path=folder + "/" + name if folder else name, size=stamp[2])
            for name, stamp in sorted(stamps.items())]


def listing(offset, limit, collection="", key=None, focus=False, semantic=False, vector=None,
            unrated=False, conditions=None, reference=None, session=None, day=None, profile=jobs.PROFILE,
            faces=None):
    if day not in (None, "") and (not views.label(day) or "/" in day or day in (".", "..")):
        raise ValueError
    with (retrieval.serial if semantic else nullcontext()), database() as db:
        db.commit()
        db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        if semantic and not jobs.enabled(db, profile):
            retrieval.discard()
            raise retrieval.unavailable(profile)
        if (semantic or faces is not None) and session is not None:
            # Encoding and other queued searches can outlive the login.
            retrieval.require_session(db, session)
        if faces is not None:
            predicate, selected = face_groups.gallery_scope(db, faces)
        snapshot = version(db)
        # The page and its file flags see the same snapshot. Skip the per-copy
        # exclusion lookup only when there are no rating exclusions at all.
        excluded = {name for name, in db.execute("SELECT folder FROM public.nas_exclusions WHERE NOT ai")}
        collections = [field for field, in db.execute(COLLECTIONS)]
        joins, where, params = "", "g.state='ready'", []
        direction = "DESC"
        evidence = {}
        if key or conditions is not None or day:
            view = views.read(db, key) if key else dict(scope="nas", order="descending", filter=0,
                                                        search=dict(include=[], exclude=[], any=False))
            if day is not None:
                if day:
                    view["day"] = day
                else:
                    view.pop("day", None)
            if conditions is not None:
                # The editor replaces rules, preserving the selected scope and collection.
                if not isinstance(conditions, dict) or "collection" in conditions:
                    raise ValueError
                current = view["search"].get("collection", collection)
                view["search"] = dict(conditions, **({"collection": current} if current else {}))
            joins, where, params = views.conditions(view, db, evidence, has_exclusions=bool(excluded), unrated=unrated)
            collection = view["search"].get("collection", "" if key else collection)
            direction = "ASC" if view["order"] == "ascending" else "DESC"
        if unrated:
            if not joins:
                joins = views.STARS
            if excluded:
                where += " AND " + views.EXCLUDED
            where += " AND (rated IS NULL OR score=0)"
        if faces is not None:
            where += " AND " + predicate
            params.extend(selected)
        scope = f"FROM public.nas_groups g {joins} WHERE {where}"
        if collection:
            scope += f" AND photo IN (SELECT photo FROM ({MEMBERS}) AS members WHERE field=%s)"
            params.append(collection)
        position = reason = None
        observations = {}
        stats = {}
        if semantic:
            candidates = "SELECT photo,g.location,g.revision " + scope
            full = not (joins or collection) and where == "g.state='ready'"
            rows, count, stats = retrieval.ranked(db, candidates, params, vector, offset, limit, reference,
                                                  full=full, session=session, profile=profile)
        else:
            scope = "SELECT photo,max(location) AS anchor " + scope + " GROUP BY photo"
            # Only plain browsing can include unknown identities. All filters
            # and saved views continue to use the verified inventory.
            if snapshot["online"] and not (key or collection or unrated or conditions is not None or faces is not None):
                scope += f" UNION ALL SELECT NULL, g.location FROM public.nas_groups g WHERE {CANDIDATE}"
                if day:
                    scope += f" AND ({views.DAY})=%s"
                    params.append(day)
            if key and focus and "name" not in view:
                target = view.get("photo")
                if not target or not views.visible(db, target) or view["scope"] == "mac":
                    reason = "unavailable"
                else:
                    match = db.execute(f"""
                        SELECT n FROM (SELECT photo, row_number() OVER (ORDER BY anchor {direction})-1 AS n
                            FROM ({scope}) AS hits) AS numbered WHERE photo=%s
                    """, (*params, target)).fetchone()
                    if match:
                        position = match[0] % limit
                        offset = match[0] - position
                    else:
                        reason = "filtered"
            # Count deduplicated identities even on an empty page. Sort from
            # the nearer end so a tail page needs only a small top-N heap.
            # Cap the page explicitly so the planner can bound the copy join
            # even when the last page's actual length depends on the count.
            reverse = "ASC" if direction == "DESC" else "DESC"
            # For a face filter only the matching copy may supply the display
            # revision. A duplicate may have an excluded or different companion.
            exact = "AND g.location=page.anchor" if faces is not None else ""
            page = db.execute(f"""
                WITH hits AS MATERIALIZED ({scope}),
                summary AS (SELECT count(*) AS total, %s::bigint AS wanted, %s::bigint AS skipped FROM hits),
                bounds AS (
                    SELECT total, skipped, greatest(0, total-skipped-wanted) AS tail_skip,
                           least(wanted, greatest(0, total-skipped)) AS available FROM summary
                ),
                page AS (
                    SELECT total, photo, anchor FROM bounds
                    LEFT JOIN LATERAL (
                        SELECT * FROM hits
                        ORDER BY CASE WHEN tail_skip < skipped THEN anchor END {reverse}, anchor {direction}
                        LIMIT available OFFSET least(skipped, tail_skip)
                    ) AS slice ON true LIMIT %s
                )
                SELECT total,g.photo,coalesce(g.revision,c.revision),g.files,c.location,c.stamps,g.observation
                FROM page LEFT JOIN public.nas_groups g ON g.photo=page.photo AND g.state='ready' {exact}
                LEFT JOIN public.nas_groups c ON page.photo IS NULL AND c.location=page.anchor
                ORDER BY anchor {direction},(g.location=anchor) DESC,g.location DESC
            """, (*params, limit, offset, limit)).fetchall()
            count = page[0][0]
            observations = {row[2]: str(row[-1]) for row in page if row[-1] is not None}
            rows = ((photo, revision, files or observed_files(location, stamps))
                    for _, photo, revision, files, location, stamps, _ in page if revision is not None)
        photos = {}
        for photo, revision, files in rows:
            skip = any(str(parent) in excluded for parent in Path(files[0]["path"]).parents)
            if photo is None:
                name = Path(ratings.primary(files)["path"]).name
                photos[revision] = dict(revision=str(revision), name=name, files=files, excluded=skip,
                                        pending=True, marks={}, rating=dict(stars=None, base=[]))
                continue
            name = next(Path(f["path"]).name for f in files if f["sha256"] == photo)
            if photo not in photos:
                photos[photo] = dict(revision=str(revision), photo=photo, name=name, files=[], excluded=True,
                                     marks={})
                if revision in observations:
                    photos[photo]["observation"] = observations[revision]
                if revision in evidence:
                    photos[photo]["evidence"] = evidence[revision]
            photos[photo]["files"].extend(files)
            if not skip:
                photos[photo]["excluded"] = False
        if key or conditions is not None:
            # The PWA can re-evaluate stars, pitch and backgrounds from current
            # marks. Report any independent OR match for the same copy.
            search = view["search"]
            other = [rule for rule in search["include"] if not {"stars", "pitch", "background"}.intersection(rule)]
            if search["any"] and 0 < len(other) < len(search["include"]):
                scope = dict(view, search=dict(search, include=other))
                joins, where, params = views.conditions(scope, db, has_exclusions=bool(excluded))
                for revision, photo in db.execute(
                        f"SELECT g.revision,g.photo FROM public.nas_groups g {joins} WHERE {where} AND g.photo=ANY(%s)",
                        (*params, list(photos))):
                    if str(revision) == photos[photo]["revision"]:
                        photos[photo]["matchesOtherRule"] = True
        if faces is not None:
            face_groups.verify_gallery(db, [int(item["revision"]) for item in photos.values()])
            stats["faceGroups"] = dict(mode="all") | faces
        add_states(db, {key: item for key, item in photos.items() if "photo" in item})
        if (semantic or faces is not None) and session is not None:
            # A logout during a cold load is invisible in the old snapshot.
            db.commit()
            retrieval.require_session(db, session)
        return dict(online=snapshot["online"], version=snapshot, count=count,
                    items=list(photos.values()), collections=collections,
                    offset=offset, position=position, reason=reason, **stats)


class FolderProgress:
    """One inventory snapshot shared by Web readers. Ratings can change between scans."""

    def __init__(self):
        self.inventory = None
        self.journal = 0

    def rebuild(self, db):
        totals = dict(db.execute(f"""
            SELECT {views.DAY} AS day,count(DISTINCT g.photo) + count(*) FILTER (WHERE g.photo IS NULL)
            FROM public.nas_groups g WHERE g.state='ready' OR ({CANDIDATE})
            GROUP BY GROUPING SETS (day, ())
        """))
        scored, photos = Counter(), set()
        # Stream agreed positive identities. Keep only set membership,
        # never file lists, versions or individual scores.
        with db.cursor("scored") as rows:
            rows.execute(f"""
                SELECT DISTINCT {views.DAY},g.photo
                FROM public.nas_groups g {views.STARS} WHERE g.state='ready' AND score>0
            """)
            for day, photo in rows:
                scored[day] += 1
                photos.add(photo)
        self.count = totals.pop(None)
        self.folders = {day: value for day, value in totals.items() if views.label(day)}
        self.scored, self.photos = scored, photos

    def advance(self, db):
        # Journal order agrees with commit order. Bound a long backlog after
        # a disconnected browser or bulk import, then use a fresh snapshot.
        changes = [photo for photo, in db.execute("""
            SELECT photo FROM public.rating_events WHERE revision>%s
            AND field='rating' AND accepted ORDER BY revision LIMIT 4097
        """, (self.journal,))]
        if len(changes) > 4096:
            return self.rebuild(db)
        if not changes:
            return
        heads = ratings.current(db, set(changes))
        delta = {photo: int((rating(values)["stars"] or 0) > 0) - int(photo in self.photos)
                 for photo, values in heads.items()}
        changed = [photo for photo, difference in delta.items() if difference]
        if not changed:
            return
        for photo, day in db.execute(f"""
            SELECT DISTINCT g.photo,{views.DAY} FROM public.nas_groups g
            WHERE g.state='ready' AND g.photo=ANY(%s)
        """, (changed,)):
            self.scored[day] += delta[photo]
            if delta[photo] > 0:
                self.photos.add(photo)
            else:
                self.photos.discard(photo)

    def read(self):
        with database() as db:
            db.commit()
            db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            snapshot = version(db)
            if not snapshot["online"]:
                raise web.HTTPServiceUnavailable()
            inventory = snapshot["inventory"], snapshot["settled"]
            journal = int(snapshot["journal"])
            if self.inventory != inventory or journal < self.journal:
                self.rebuild(db)
            elif self.journal < journal:
                self.advance(db)
            self.inventory, self.journal = inventory, journal
            return dict(inventory=snapshot["inventory"], settled=snapshot["settled"],
                        count=self.count, folders=self.folders, journal=snapshot["journal"],
                        rated=len(self.photos), ratedFolders={day: self.scored[day] for day in self.folders})


FOLDER_PROGRESS = FolderProgress()
FOLDER_LOCK = Lock()


async def folders(request):
    def read():
        with FOLDER_LOCK:
            return FOLDER_PROGRESS.read()

    return web.json_response(await asyncio.to_thread(read))


async def photos(request):
    try:
        offset = int(request.query.get("offset", "0"))
        limit = int(request.query.get("limit", "72"))
        if not (0 <= offset <= 2**31-1 and 1 <= limit <= 120):
            raise ValueError
    except ValueError:
        raise web.HTTPBadRequest()
    collection = request.query.get("collection", "")
    if collection and not ratings.mark_field(collection):
        raise web.HTTPBadRequest()
    try:
        page = await asyncio.to_thread(listing, offset, limit, collection, request.query.get("view"),
                                       request.query.get("focus") == "1", day=request.query.get("day"))
        return web.json_response(page, headers={"X-Luma-Library": page["version"]["library"],
                                                 "X-Luma-Time": str(ratings.now_ms())})
    except ValueError:
        raise web.HTTPBadRequest()


async def saved_items(request):
    store = poses if request.path == "/api/poses" else views

    def access():
        with database() as db:
            if request.method == "POST":
                if store is poses:
                    comparison.check_save(db, request)
                store.save(db, data)
                return {"id": data["id"]}
            if store is views:
                return views.page(db, colors=request.headers.get("X-Luma-Person-Colors") == "1",
                                  scenes=request.headers.get("X-Luma-Scene-Marks") == "1",
                                  poses=request.headers.get("X-Luma-Person-Poses") == "1")
            return store.page(db)

    try:
        if request.method == "POST":
            if request.content_type != "application/json":
                raise web.HTTPUnsupportedMediaType()
            data = await request.json()
        return web.json_response(await asyncio.to_thread(access))
    except (ValueError, KeyError, TypeError, OverflowError):
        raise web.HTTPBadRequest()


def write_rating(data, sent_at=None, connection=None):
    def identifier(value):
        if not isinstance(value, str):
            raise ValueError
        return str(uuid.UUID(value)).upper()

    try:
        if not isinstance(data, dict) or not isinstance(data.get("base"), list):
            raise ValueError
        data = data.copy()
        scope = data.pop("library", None)
        clock = {name: data.pop(name) for name in ("at", "offset", "device") if name in data}
        if clock and (not scope or not {"at", "device"} <= clock.keys()):
            raise ValueError
        source = "Web · 批量 " + identifier(data.pop("batch")) if "batch" in data else "Web"
        photo, uid = data["photo"], identifier(data["id"])
        if not isinstance(photo, str) or len(base64.b64decode(photo, validate=True)) != 32:
            raise ValueError
        base = sorted(identifier(key) for key in data["base"])
        field = data.get("field", "rating")
        if "field" in data and not ratings.mark_field(field):
            raise ValueError
        if set(data) == {"photo", "id", "base", "field", "present"} and type(data["present"]) is bool:
            target = None
            value = int(data["present"])
        elif set(data) == {"photo", "id", "base", "undoOf"} | ({"field"} if field != "rating" else set()) and len(base) == 1:
            target = identifier(data["undoOf"])
        elif (set(data) == {"photo", "id", "base", "stars"}
              and type(data["stars"]) is int and 0 <= data["stars"] <= 5):
            target = None
            value = data["stars"]
        else:
            raise ValueError
    except (KeyError, ValueError):
        raise web.HTTPBadRequest()
    with (nullcontext(connection) if connection else database()) as db:
        if scope is not None and scope != ratings.library(db):
            raise web.HTTPConflict()
        db.execute("SELECT pg_advisory_xact_lock(260044)")
        rows = db.execute("""
            SELECT files FROM public.nas_groups, public.nas_volume
            WHERE online AND state='ready' AND files @> %s FOR SHARE
        """, (Jsonb([dict(sha256=photo)]),))
        if not any(ratings.identity(files) == photo for files, in rows):
            raise web.HTTPNotFound()
        # Reconstruct the exact observed state even on a retry after another
        # client edited. Never rebase a delayed operation on the latest heads.
        parents = [e for e, in db.execute("""
            SELECT edit FROM public.rating_events
            WHERE photo=%s AND field=%s AND id=ANY(%s::uuid[])
              -- A later offline edit may have observed a now-stale Web undo.
              -- Keep that exact parent so no newer Mac head is retired.
              AND (accepted OR (actor='Web' AND edit ? 'undoOf')) ORDER BY id
        """, (photo, field, base))]
        if len(parents) != len(base) or (field == "rating" and rating(parents)["stars"] is None):
            raise web.HTTPConflict()
        choices = {}
        for parent in parents:
            values = parent["after"]["choices"]
            if field != "rating" and len(parents) > 1 and not values:
                values = {"未设置": 0}
            for origin, previous in values.items():
                if origin in choices and choices[origin] != previous:
                    origin = origin[:86] + " · " + parent["id"]
                choices[origin] = previous
        edit = dict(id=uid, field=field, source=source, initial=False, photo=photo, base=base,
                    before=dict(choices=choices))
        if target:
            prior = db.execute("""
                SELECT edit FROM public.rating_events
                WHERE photo=%s AND field=%s AND accepted AND id=%s AND actor='Web'
            """, (photo, field, target)).fetchone()
            if not prior or "undoOf" in prior[0] or prior[0]["source"] != source:
                raise web.HTTPConflict()
            edit.update(undoOf=target, after=prior[0]["before"])
        else:
            edit["after"] = dict(choices={source: value})
        edit.update(clock)
        status = ratings.submit(db, "Web", edit, sent_at)
        if status == "invalid":
            raise web.HTTPBadRequest()
        journal, = db.execute("SELECT max(revision)::text FROM public.rating_events").fetchone()
        heads = ratings.current(db, [photo], field)[photo]
        if field != "rating":
            result = mark(heads)
            if not result["present"]:
                result["empty"] = db.execute(f"""
                    SELECT FROM ({MEMBERS}) AS members
                    WHERE field=%s AND EXISTS (
                        SELECT FROM public.nas_groups g WHERE g.state='ready' AND g.photo=members.photo
                    ) LIMIT 1
                """, (field,)).fetchone() is None
            return dict(id=uid, status=status, field=field, mark=result), journal
        return dict(id=uid, status=status, rating=rating(heads)), journal


def write_ratings(data, sent_at):
    if not isinstance(data, dict) or set(data) != {"edits"}:
        return write_rating(data, sent_at)
    edits = data["edits"]
    if not isinstance(edits, list) or not 1 <= len(edits) <= 100:
        raise web.HTTPBadRequest()
    # A burst commits once. A missing photo or bad base leaves only that
    # entry pending. Return per-edit positions for the offline preview cache.
    receipts = []
    with database() as db:
        for edit in edits:
            try:
                receipt, journal = write_rating(edit, sent_at, db)
                receipts.append(dict(receipt, journal=journal))
            except web.HTTPClientError as error:
                receipts.append(dict(error=error.status))
    return dict(receipts=receipts), next((r["journal"] for r in reversed(receipts) if "journal" in r), "0")


async def rate(request):
    if request.content_type != "application/json":
        raise web.HTTPUnsupportedMediaType()
    try:
        data = await request.json()
    except ValueError:
        raise web.HTTPBadRequest()
    try:
        sent_at = int(request.headers["X-Luma-Sent-At"]) if "X-Luma-Sent-At" in request.headers else None
    except ValueError:
        raise web.HTTPBadRequest()
    receipt, journal = await asyncio.to_thread(write_ratings, data, sent_at)
    return web.json_response(receipt, headers={"X-Luma-Journal": journal})


def extension(member):
    return member["path"].rpartition(".")[2].lower()


def lookup(revision):
    with database() as db:
        row = db.execute(f"""
            SELECT device, inode, stamps, files, location FROM public.nas_volume, public.nas_groups g
            WHERE online AND ((revision=%s AND (state='ready' OR ({CANDIDATE})))
                OR (observation=%s AND state='ready'))
        """, (revision, revision)).fetchone()
        if not row:
            raise web.HTTPNotFound()
        return row


@contextmanager
def source_folder(volume, path):
    parts = path.split("/")
    if any(not p or p.startswith(".") for p in parts):
        raise web.HTTPNotFound()
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    folder = os.open(ROOT, flags)
    try:
        root = os.fstat(folder)
        if (root.st_dev, root.st_ino) != volume:
            raise OSError("Originals volume changed")
        for part in parts[:-1]:
            child = os.open(part, flags, dir_fd=folder)
            os.close(folder)
            folder = child
        yield folder, parts[-1]
    finally:
        os.close(folder)


def check_observation(folder, key, stamps):
    if ingest.receipt(folder, key) == {}:
        raise ingest.Changed("Transfer in progress")
    ingest.verify_members(folder, [stamps])


def identify(revision):
    device, inode, stamps, files, location = lookup(revision)
    volume = (device, inode)
    with source_folder(volume, location) as (fd, key):
        before = ingest.stamp(os.fstat(fd))
        folder = location[:-len(key)]
        check_observation(fd, key, stamps)
        if ingest.listing(fd, folder)[2].get(location, {}).keys() != stamps.keys():
            raise ingest.Changed("Group membership changed")
        # No database transaction, scanner lock or decoder slot during readback.
        if not files:
            verified = ingest.readback(fd, folder, stamps)
            photo = ratings.identity(verified)
            capture = ingest.capture(fd, verified, photo)
        with database() as db:
            protection.epoch(db)
            if not files:
                published = db.execute(f"""
                    UPDATE public.nas_groups g SET state='ready', observation=revision, revision=DEFAULT,
                        files=%s, photo=%s, capture=%s
                    WHERE revision=%s AND {CANDIDATE}
                """, (Jsonb(verified), photo, Jsonb(capture), revision))
                if published.rowcount:
                    db.execute("""
                        UPDATE public.nas_scan SET ready=ready+1, settling=settling-1 WHERE state<>'scanning'
                    """)
            # A concurrent scan can win. Only the same observation, with no
            # intervening change, can satisfy the request in either order.
            row = db.execute("""
                SELECT revision, photo, files FROM public.nas_groups, public.nas_volume
                WHERE online AND state='ready' AND (revision=%s OR observation=%s)
                FOR SHARE
            """, (revision, revision)).fetchone()
            if not row:
                raise web.HTTPConflict()
            current, photo, files = row
            with source_folder(volume, location) as (attached, _):
                if ingest.stamp(os.fstat(attached)) != before:
                    raise ingest.Changed("Folder changed")
                check_observation(attached, key, stamps)
            result = dict(photo=photo, revision=str(current), files=files, marks={})
            add_states(db, {photo: result})
            return result


async def identify_photo(request):
    async with READBACK:
        if not request.transport:
            raise web.HTTPServiceUnavailable()
        try:
            return web.json_response(await asyncio.to_thread(identify, int(request.match_info["revision"])))
        except OSError:
            raise web.HTTPConflict()


@contextmanager
def original(volume, member, stamps):
    with source_folder(volume, member["path"]) as (folder, name):
        candidate = "sha256" not in member
        if candidate:
            check_observation(folder, ingest.group_key(name), stamps)
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or ingest.stamp(info) != stamps[name]:
                raise OSError("Source changed")
            yield source
            if ingest.stamp(os.fstat(fd)) != stamps[name]:
                raise OSError("Source changed")
        if candidate:
            check_observation(folder, ingest.group_key(name), stamps)
            ingest.require_volume(ROOT, volume)


@cache
def bitmap_formats():
    try:
        from pillow_heif import register_heif_opener
    except ModuleNotFoundError as error:
        if error.name != "pillow_heif":
            raise
        # The JPEG-only NAS preview uses Alpine's native Pillow package.
        return ("JPEG", "PNG", "TIFF")

    register_heif_opener()
    return ("JPEG", "PNG", "HEIF", "TIFF", "AVIF")


def camera_thumbnail(image):
    """Read a declared grid preview, never a stereo view or an HDR gain map."""
    try:
        width, height = image.size
        exif = image.getexif()
        orientation = exif.get(274, 1)
        if image.format == "MPO":
            frames = image.mpinfo[0xB002]
            if (len(frames) != 2 or frames[0]["Attribute"]["MPType"] != "Baseline MP Primary Image"
                    or frames[1]["Attribute"]["MPType"] not in (
                        "Large Thumbnail (Full HD Equivalent)", "Large Thumbnail (VGA Equivalent)")):
                return image
            image.seek(1)
            small = image
        else:
            thumbnail = exif.get_ifd(-1)  # EXIF IFD1
            offset, length = thumbnail[513], thumbnail[514]
            # TIFF offsets start after the six-byte Exif prefix.
            data = image.info["exif"][6 + offset:6 + offset + length]
            if len(data) != length or thumbnail.get(274, orientation) != orientation:
                return None
            small = Image.open(io.BytesIO(data), formats=("JPEG",))
        # A 3:2 camera can pad the preview to 1616x1080. Preserve the
        # primary aspect and orientation, and never enlarge a tiny IFD1.
        size = SIZES["thumb"]
        if (not size <= max(small.size) <= max(width, height)
                or abs(small.width * height - small.height * width) > small.height * width * 0.01):
            return None
        scale = size / max(width, height)
        small.draft("RGB", (size, size))
        result = small.resize((round(width * scale), round(height * scale)), Image.Resampling.LANCZOS)
        result.getexif()[274] = orientation
        return result
    except (LookupError, EOFError, OSError, ValueError, TypeError, SyntaxError, Image.DecompressionBombError):
        return None


def jpeg(source, ext, kind):
    if ext in BITMAP:
        # Register the plugin once even on concurrent first requests.
        with BITMAP_SETUP:
            formats = bitmap_formats()
        image = Image.open(source, formats=formats)
        if kind == "thumb" and ext in JPEG and (image.format == "MPO" or "exif" in image.info):
            small = camera_thumbnail(image)
            if small:
                image = small
            elif image.format == "MPO":
                # A failed seek or decode may have left the MPO on another view.
                image = Image.open(source, formats=formats)
        if kind in SIZES:
            image.draft("RGB", (SIZES[kind], SIZES[kind]))
        ImageOps.exif_transpose(image, in_place=True)
        if image.mode != "RGB":
            image = image.convert("RGB")
    else:
        import rawpy

        try:
            with rawpy.imread(source) as raw:
                image = Image.fromarray(raw.postprocess(half_size=kind == "thumb"))
        except rawpy.LibRawError as error:
            raise OSError("Cannot decode RAW") from error
    if kind in SIZES:
        image.thumbnail((SIZES[kind], SIZES[kind]), Image.Resampling.LANCZOS)
    output = io.BytesIO()
    image.save(output, "JPEG", comment=b"", quality={"thumb": 83, "preview": 89, "full": 95}[kind])
    return output.getvalue()


def cached(path):
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
            if stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                data = file.read()
                if data.startswith(b"\xff\xd8") and data.endswith(b"\xff\xd9"):
                    return data
    except FileNotFoundError:
        pass


def publish(path, data):
    with tempfile.NamedTemporaryFile(dir=CACHE, delete=False) as file:
        try:
            file.write(data)
            file.close()
            os.replace(file.name, path)
        finally:
            Path(file.name).unlink(missing_ok=True)


def metadata(volume, files, stamps):
    tags = {
        "camera": ["Image Model"], "lens": ["EXIF LensModel"],
        "date": ["EXIF DateTimeOriginal", "Image DateTime"],
        "iso": ["EXIF ISOSpeedRatings"], "shutter": ["EXIF ExposureTime"],
        "aperture": ["EXIF FNumber"], "focal": ["EXIF FocalLength"],
        "equivalent": ["EXIF FocalLengthIn35mmFilm"],
    }
    info = {}
    # RAW metadata wins. A companion JPEG can fill missing fields.
    for member in sorted(files, key=lambda f: extension(f) in BITMAP):
        if extension(member) not in ingest.PHOTOS:
            continue
        with original(volume, member, stamps) as source:
            try:
                exif = exifread.process_file(source, details=False)
            except (ValueError, IndexError, KeyError, TypeError, OverflowError):
                continue
        for field, names in tags.items():
            for name in names:
                if name in exif and (value := str(exif[name]).strip()):
                    if field in ("focal", "equivalent"):
                        # EXIF uses zero when the 35 mm equivalent is unknown.
                        try:
                            if Fraction(value) <= 0:
                                continue
                        except (ValueError, ArithmeticError):
                            continue
                    info.setdefault(field, value[:128])
    return info


def render(revision, kind):
    device, inode, stamps, files, location = lookup(revision)
    if not files:
        if kind == "portrait":
            raise web.HTTPNotFound()
        files = observed_files(location, stamps)
    if kind == "info":
        return metadata((device, inode), files, stamps)
    primary = ratings.primary(files)
    if kind == "portrait":
        # A broken companion must never lead to drawing coordinates on a RAW fallback.
        member = people.paired_jpeg(files) or primary
        data = rendition((device, inode), member, stamps, "preview")
        if not data:
            raise OSError("No verified portrait")
        return data
    for member in sorted(files, key=lambda f: extension(f) not in JPEG):
        if extension(member) in JPEG or member is primary:
            data = rendition((device, inode), member, stamps, kind)
            if data:
                return data
    raise OSError("No decodable image")


def rendition(volume, member, stamps, kind):
    with original(volume, member, stamps) as source:
        # Ingest already hashed verified inputs. original() checks the file
        # stamp before and after decoding, including when the cache is cold.
        path = None
        if kind in SIZES and "sha256" in member:
            key = base64.b64decode(member["sha256"])
            path = CACHE / f"v1-{kind}-{key.hex()}.jpg"
            if data := cached(path):
                return data
        if kind == "thumb":
            # An observation can serve the same file after verification.
            # Its cache key never becomes a photo identity or a shared digest.
            version = (volume, member["path"], stamps[Path(member["path"]).name])
            token = hashlib.blake2s(repr(version).encode()).hexdigest()
            observed = CACHE / f"v1-observed-thumb-{token}.jpg"
            if data := cached(observed):
                if path:
                    try:
                        observed.replace(path)
                    except FileNotFoundError:
                        pass  # Another viewer promoted this entry.
                return data
            path = path or observed
        try:
            data = jpeg(source, extension(member), kind)
        except (OSError, ValueError, RuntimeError, Image.DecompressionBombError):
            return None  # A damaged JPEG may still have a usable RAW companion.
    if path:
        publish(path, data)
    return data


async def media(request):
    kind = request.match_info["kind"]
    async with THUMBNAILS if kind == "thumb" else VIEWERS, DECODERS:
        if not request.transport:
            raise web.HTTPServiceUnavailable()
        try:
            result = await asyncio.to_thread(render, int(request.match_info["revision"]), kind)
        except (OSError, ValueError, RuntimeError, Image.DecompressionBombError):
            raise web.HTTPServiceUnavailable()
    if kind == "info":
        return web.json_response(result)
    return web.Response(body=result, content_type="image/jpeg")


async def character_names(request):
    # The editor resolves shorthand locally. Preserve alias groups to detect
    # ambiguous names, without loading people, previews or candidate titles.
    def read():
        with database() as db:
            return [[name, *(aliases or [])] for name, aliases in db.execute("""
                SELECT entry->>'name',entry->'aliases' FROM public.cos_library
                WHERE entry->>'type'='角色' ORDER BY id
            """)]

    return web.json_response(dict(characters=await asyncio.to_thread(read)))


async def annotations(request):
    edit = sent_at = None
    direct = request.method == "GET" and request.query.get("pose") == "1" and not request.query.get("model")
    if request.method == "POST":
        if request.content_type != "application/json":
            raise web.HTTPUnsupportedMediaType()
        try:
            edit = await request.json()
            if "X-Luma-Sent-At" in request.headers:
                sent_at = int(request.headers["X-Luma-Sent-At"])
            if not isinstance(edit, dict):
                raise web.HTTPBadRequest()
        except ValueError:
            raise web.HTTPBadRequest()

    def read():
        with database() as db:
            revision = int(request.match_info["revision"])
            model = request.query.get("model")
            # As in comparison.read, verify policy and copy before locking
            # the people page. Ordinary annotation reads do not open images.
            pose = comparison.current_pose(db, revision) if direct else None
            if direct and not pose:
                return None
            enabled = not direct and edit is None and not model and jobs.approved(db, jobs.POSE_PROFILE)
            result = people.page(db, revision, model, edit, sent_at)
            if direct and result:
                epoch = protection.epoch(db)
                binding = comparison.binding_for(request["session"], revision, epoch,
                                                 result["frame"], result["people"], pose)
                result["policy"] = str(epoch)
                result["poseProfile"] = pose["profile"]
                result.update(comparison.detected_choices(pose["pose"], result["people"], binding))
            elif enabled and result:
                result["comparison"] = comparison.choices(request["session"], revision, result["frame"], result["people"])
            return result

    result = await asyncio.to_thread(read)
    if result is None:
        raise web.HTTPNotFound()
    if result.get("status") == "stale":
        raise web.HTTPConflict()
    if result.get("status") == "invalid":
        raise web.HTTPBadRequest()
    return web.json_response(result, headers={"Cache-Control": "no-store"} if direct else None)


routes = [
    web.get("/api/views", saved_items),
    web.post("/api/views", saved_items),
    web.get("/api/poses", saved_items),
    web.post("/api/poses", saved_items),
    web.post("/api/pose-comparison", comparison.compare),
    web.get("/api/people/characters", character_names),
    web.get(r"/api/people/{revision:[1-9][0-9]{0,17}}", annotations),
    web.post(r"/api/people/{revision:[1-9][0-9]{0,17}}", annotations),
    web.get("/api/folders", folders),
    web.get("/api/photos", photos),
    web.post("/api/photo-states", photo_states),
    web.post(r"/api/photos/{revision:[1-9][0-9]{0,17}}/identify", identify_photo),
    web.post("/api/search", retrieval.search),
    web.post("/api/ratings", rate),
    web.get(r"/api/photos/{revision:[1-9][0-9]{0,17}}/{kind:thumb|preview|full|info|portrait}", media),
]
