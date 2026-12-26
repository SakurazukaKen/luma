"""Read-only NAS inventory. Only the Mac transfer writer publishes receipts."""
import base64
import hashlib
import json
import math
import os
import stat
import sys
import time
import unicodedata
from datetime import date, datetime
from fractions import Fraction
from pathlib import Path

import exifread
from psycopg.types.json import Jsonb

from server import database
import ratings
import protection

PHOTOS = set("arw raf cr2 cr3 nef nrw dng orf rw2 srw pef rwl 3fr jpg jpeg heic heif png tif tiff avif".split())
MEMBERS = PHOTOS | {"xmp", "acr"}
BATCH_GROUPS = 32
SETTLE_SECONDS = 30


def install(db):
    db.execute("""
        CREATE TABLE IF NOT EXISTS public.nas_volume(
            singleton boolean PRIMARY KEY CHECK(singleton), device bigint, inode numeric, online boolean);
        CREATE TABLE IF NOT EXISTS public.selection_wait(
            singleton boolean PRIMARY KEY CHECK(singleton), deadline double precision NOT NULL);
        INSERT INTO public.selection_wait VALUES(true,0) ON CONFLICT DO NOTHING;
        CREATE TABLE IF NOT EXISTS public.nas_scan(
            singleton boolean PRIMARY KEY CHECK(singleton),
            state text NOT NULL DEFAULT 'disabled', seconds integer NOT NULL DEFAULT 0,
            enqueue text NOT NULL DEFAULT 'off',
            next_check timestamptz, last_success timestamptz, checked bigint NOT NULL DEFAULT 0,
            ready bigint, settling bigint, transferring bigint);
        INSERT INTO public.nas_scan(singleton) VALUES (true) ON CONFLICT DO NOTHING;
        CREATE TABLE IF NOT EXISTS public.file_samples_v1(
            path text PRIMARY KEY, sha256 text NOT NULL, stamp jsonb NOT NULL, sample text NOT NULL);
        CREATE TABLE IF NOT EXISTS public.nas_groups(
            location text PRIMARY KEY, state text NOT NULL, stamps jsonb NOT NULL,
            observed double precision NOT NULL, files jsonb NOT NULL, revision bigserial UNIQUE);
        ALTER TABLE public.nas_groups ADD COLUMN IF NOT EXISTS photo text;
        ALTER TABLE public.nas_groups ADD COLUMN IF NOT EXISTS capture jsonb;
        ALTER TABLE public.nas_groups ADD COLUMN IF NOT EXISTS observation bigint;
        CREATE UNIQUE INDEX IF NOT EXISTS nas_observations ON public.nas_groups(observation)
            WHERE observation IS NOT NULL;
        CREATE INDEX IF NOT EXISTS nas_settling ON public.nas_groups(observed) WHERE state='settling';
        CREATE INDEX IF NOT EXISTS nas_photos ON public.nas_groups(photo,location) WHERE state='ready';
        CREATE TABLE IF NOT EXISTS public.mac_cursors(
            device uuid, token uuid DEFAULT gen_random_uuid(), revision bigint NOT NULL,
            checked bigint NOT NULL, horizon bigint NOT NULL, total bigint NOT NULL,
            PRIMARY KEY(device, token));
        ALTER TABLE public.mac_cursors ADD COLUMN IF NOT EXISTS priority text;
        ALTER TABLE public.mac_cursors ADD COLUMN IF NOT EXISTS prioritized bigint NOT NULL DEFAULT 0;
        ALTER TABLE public.mac_cursors ADD COLUMN IF NOT EXISTS exchanging_until timestamptz;
        CREATE TABLE IF NOT EXISTS public.nas_exclusions(
            folder text, ai boolean, PRIMARY KEY(folder, ai));
    """)

    protection.install(db)
    # Backfill pre-existing inventories without rescanning or changing revisions.
    while batch := db.execute("""
        SELECT location,files FROM public.nas_groups WHERE state='ready' AND photo IS NULL LIMIT 1000
    """).fetchall():
        with db.cursor() as cur:
            updates = [(ratings.identity(files), location) for location, files in batch]
            if any(photo is None for photo, _ in updates):
                raise ValueError("Cannot identify a ready NAS group")
            cur.executemany("UPDATE public.nas_groups SET photo=%s WHERE location=%s", updates)


def schedule_state(state, interval, enqueue="off", *, first=False):
    with database() as db:
        delay = interval
        if first and state == "waiting" and progress(db)["settling"]:
            delay = min(interval, SETTLE_SECONDS)
        db.execute("""
            UPDATE public.nas_scan SET state=%s, seconds=%s, enqueue=%s,
                next_check=clock_timestamp()+nullif(%s,0)*interval '1 second'
        """, (state, interval, enqueue, delay))
        return delay


def progress(db):
    row = db.execute("""
        SELECT state, seconds, enqueue, extract(epoch FROM next_check)::float,
            extract(epoch FROM last_success)::float, checked,
            CASE WHEN state='scanning' THEN (
                SELECT ARRAY[count(*) FILTER (WHERE state='ready'),
                    count(*) FILTER (WHERE state='settling'), count(*) FILTER (WHERE state='transferring')]
                FROM public.nas_groups)
            ELSE ARRAY[ready, settling, transferring] END
        FROM public.nas_scan
    """).fetchone()
    return dict(zip(("state", "interval", "enqueue", "nextCheck", "lastSuccess", "checked",
                     "ready", "settling", "transferring"), (*row[:-1], *row[-1])))


def sync(db, device, payload):
    current = protection.epoch(db)
    if payload.get("policy", current) != current:
        return {"changed": True}
    cursor = payload.get("cursor")
    if cursor is not None and not isinstance(cursor, str):
        raise ValueError("Invalid cursor")
    row = db.execute("""
        SELECT revision, checked, horizon, total, priority, prioritized FROM public.mac_cursors
        WHERE device=%s AND token::text=%s
    """, (device, cursor)).fetchone()
    # A scan commits one batch at a time. Keep the boundary, total and page
    # consistent within this short, authenticated transaction.
    db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
    if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
        return {"online": False}
    horizon, = db.execute("SELECT coalesce(max(revision),0) FROM public.nas_groups").fetchone()
    if row and row[2] > horizon:
        row = None
    priority = payload.get("priority")
    if priority is not None and (not isinstance(priority, str) or len(priority) > 4096 or
                                 any(part in ("", ".", "..") for part in priority.split("/"))):
        raise ValueError("Invalid priority folder")
    after, checked, previous, total, priority, prioritized = row or (0, horizon, -1, 0, priority, 0)
    if previous != horizon:
        total, = db.execute("SELECT count(*) FROM public.nas_groups WHERE state='ready'").fetchone()
    rules = db.execute("SELECT folder, ai FROM public.nas_exclusions ORDER BY folder").fetchall()
    invalidate, groups = [], []
    # Invalidate even a ready replacement. A client may have missed the
    # intermediate missing/settling states while its Mac was offline.
    if checked < horizon:
        rows = db.execute("""
            SELECT location, revision FROM public.nas_groups
            WHERE revision>%s ORDER BY revision LIMIT 500
        """, (checked,)).fetchall()
        checked = rows[-1][1]
        invalidate = [location for location, _ in rows]
    else:
        # Keep the preferred subtree's watermark independent. A higher
        # revision in this folder must never skip a lower one elsewhere.
        rows = []
        if priority and after == 0:
            rows = db.execute("""
                SELECT location, files, capture, revision FROM public.nas_groups
                WHERE revision>%s AND state='ready' AND starts_with(location,%s)
                ORDER BY revision LIMIT 250
            """, (prioritized, priority + "/")).fetchall()
            if rows:
                prioritized = rows[-1][-1]
        if len(rows) < 250:
            rows.extend(db.execute("""
                SELECT location, files, capture, revision FROM public.nas_groups
                WHERE revision>%s AND state='ready' AND (revision>%s OR NOT starts_with(location,%s))
                ORDER BY revision LIMIT %s
            """, (after, prioritized, (priority or "") + "/", 250 - len(rows))).fetchall())
            after = rows[-1][-1] if len(rows) == 250 else horizon
            if after >= prioritized:
                priority, prioritized = None, 0
        groups = [dict(location=location, files=files, capture=capture, revision=revision)
                  for location, files, capture, revision in rows]
    # Keep the request checkpoint too, so a lost response can be replayed.
    db.execute("DELETE FROM public.mac_cursors WHERE device=%s AND token::text IS DISTINCT FROM %s",
               (device, cursor))
    token, = db.execute("""
        INSERT INTO public.mac_cursors(device, revision, checked, horizon, total, priority, prioritized)
        VALUES (%s,%s,%s,%s,%s,%s,%s) RETURNING token
    """, (device, after, checked, horizon, total, priority, prioritized)).fetchone()
    return dict(online=True, thumbnails=1, reset=row is None, count=total, groups=groups,
                complete=after == horizon, cursor=str(token), invalidate=invalidate,
                excluded=[name for name, ai in rules if not ai],
                aiExcluded=[] if "policy" in payload else [name for name, ai in rules if ai])


def page(db, after=0, limit=100):
    """Page current copies in change order. A non-ready row invalidates prior input."""
    online, count, revision = db.execute("""
        SELECT coalesce((SELECT online FROM public.nas_volume), false),
               count(*) FILTER (WHERE state='ready'), coalesce(max(revision),0)
        FROM public.nas_groups
    """).fetchone()
    rows = db.execute("""
        SELECT location, state, files, revision FROM public.nas_groups
        WHERE revision > %s AND revision <= %s ORDER BY revision LIMIT %s
    """, (after, revision, limit)).fetchall()
    return dict(online=online, count=count, revision=revision, groups=[
        dict(location=location, state=state, files=files, revision=version)
        for location, state, files, version in rows])


def stamp(info):
    return [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns]


def same_version(before, after):
    # Device, inode, size and mtime identify a candidate. SMB attributes can
    # change ctime without editing a photo. Confirm those bytes before reuse.
    return bool(before and len(before) == len(after) == 5 and before[:4] == after[:4])


def matches_file(folder, name, before, after, digest):
    if before == after:
        return True
    if not digest or not same_version(before, after):
        return False
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or stamp(info) != after:
            return False
        content = hashlib.sha256()
        for block in iter(lambda: stream.read(2 * 1024 * 1024), b""):
            content.update(block)
        return (base64.b64encode(content.digest()).decode() == digest
                and stamp(os.fstat(fd)) == after
                and stamp(os.stat(name, dir_fd=folder, follow_symlinks=False)) == after)


def jpeg_header(data):
    # Same encoded image and orientation contract as JPEGFrame.swift.
    if not data.startswith(b"\xff\xd8"):
        return None
    start, offset = 0, 2
    digest = hashlib.sha256()
    while offset + 4 <= len(data) and data[offset] == 0xff:
        marker = data[offset + 1]
        if marker == 0xda:
            digest.update(data[start:])
            return digest
        length = int.from_bytes(data[offset + 2:offset + 4], "big")
        end = offset + 2 + length
        if length < 2 or end > len(data):
            return None
        if marker in (0xe1, 0xed, 0xfe):
            digest.update(data[start:offset])
            start = end
        offset = end
    return None


def fingerprint(fd, name, paired):
    digest = hashlib.sha256()
    with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as file:
        if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
            raise OSError("Not a regular file")
        block = file.read(2 * 1024 * 1024)
        digest.update(block)
        visual = jpeg_header(block) if paired else None
        for block in iter(lambda: file.read(2 * 1024 * 1024), b""):
            digest.update(block)
            if visual:
                visual.update(block)
        result = dict(sha256=base64.b64encode(digest.digest()).decode())
        if visual:
            try:
                file.seek(0)
                tags = exifread.process_file(file, details=False)
                tag = tags.get("Image Orientation")
                orientation = int(tag.values[0]) if tag else 1
                if 1 <= orientation <= 8:
                    if orientation != 1:
                        visual.update(bytes([orientation]))
                    result["frame"] = base64.b64encode(visual.digest()).decode()
            except Exception:
                pass  # Fall back to strict file identity on malformed metadata.
        return result


def group_key(name):
    return unicodedata.normalize("NFC", name.rpartition(".")[0].lower())


def listing(fd, folder):
    """Enumerate once. Fill in each group's stamps immediately before checking it."""
    shots, dirs, markers = {}, [], set()
    with os.scandir(fd) as entries:
        for entry in entries:
            name = entry.name
            if name.startswith(".luma-transfer-"):
                markers.add(name)
            if name.startswith(".") or name.lower() == "#recycle":
                continue
            if entry.is_dir(follow_symlinks=False):
                dirs.append(name)
                continue
            stem, _, ext = name.rpartition(".")
            if stem and ext.lower() in MEMBERS and entry.is_file(follow_symlinks=False):
                key = folder + group_key(name)
                shots.setdefault(key, []).append(name)
    return dirs, markers, {
        key: dict.fromkeys(sorted(names)) for key, names in shots.items()
        if any(name.rpartition(".")[2].lower() in PHOTOS for name in names)
    }


def receipt(fd, key, markers=None):
    name = ".luma-transfer-" + hashlib.sha256(key.encode()).hexdigest()[:32]
    if markers is not None and name not in markers:
        return None
    try:
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None
    if stat.S_ISREG(info.st_mode) and info.st_size < 1024 * 1024:
        with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as file:
            try:
                record = json.loads(file.read(1024 * 1024))
                if record["complete"] is True and isinstance(record["sha256"], dict):
                    return record
            except (TypeError, KeyError, ValueError, RecursionError):
                pass
    return {}  # Pending or unreadable. Never time out an interrupted transfer.


def readback(fd, folder, members):
    raw = any(name.rpartition(".")[2].lower() in ratings.RAW for name in members)
    # JSONB observations and fresh directory listings may enumerate differently.
    return [dict(path=folder + name, size=members[name][2],
                 **fingerprint(fd, name, raw and name.lower().endswith((".jpg", ".jpeg"))))
            for name in sorted(members)]


def evaluate(fd, folder, location, members, prior, now, full, settle, markers):
    state, stamps, observed, files = prior
    record = receipt(fd, location[len(folder):], markers) if markers else None
    if record == {} or (state == "transferring" and record is None):
        return "transferring", []
    if any(info[2] == 0 for info in members.values()):
        return "settling", []
    proof = record and record["sha256"]
    restricted = bool(record and record.get("aiExcluded"))
    unchanged = stamps == members
    if unchanged and state == "ready" and not full and restricted == any(f.get("aiExcluded") for f in files):
        return state, files
    if (not unchanged and state == "ready" and stamps.keys() == members.keys()
            and all(same_version(stamps[name], current) for name, current in members.items())):
        digests = {item["path"]: item["sha256"] for item in files}
        if not all(matches_file(fd, name, stamps[name], current, digests.get(folder + name))
                   for name, current in members.items()):
            return "settling", []
        if not full and restricted == any(f.get("aiExcluded") for f in files):
            return state, files
        unchanged = True
    stable = unchanged and (state == "ready" or state == "settling" and now - observed >= settle)
    if not stable and (not proof or set(proof) != members.keys()):
        return "settling", []
    verified = readback(fd, folder, members)
    if restricted:
        for file in verified:
            file["aiExcluded"] = True
    if stable and state == "ready" and files != verified:
        return "settling", []
    if not stable and any(proof[file["path"][len(folder):]] != file["sha256"] for file in verified):
        return "settling", []
    return "ready", verified


class Changed(OSError):
    pass


def capture(fd, files, photo):
    # Match the Mac search index. Only a paired JPEG can supplement a RAW.
    info = {}
    main = next(f for f in files if f["sha256"] == photo)
    inputs = [main]
    if main["path"].rpartition(".")[2].lower() in ratings.RAW:
        inputs.extend([f for f in files if f["path"].lower().endswith((".jpg", ".jpeg"))][:1])
    for member in inputs:
        name = Path(member["path"]).name
        with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as file:
            if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                raise Changed("Not a regular file")
            try:
                tags = exifread.process_file(file, details=False)
            except Exception:
                continue  # An unsupported format must not block ordinary browsing.
        for key, tag in (("day", "EXIF DateTimeOriginal"), ("camera", "Image Model"),
                         ("lens", "EXIF LensModel"), ("focalLength", "EXIF FocalLength"),
                         ("equivalent", "EXIF FocalLengthIn35mmFilm")):
            try:
                value = str(tags[tag]).strip()
                if key == "day":
                    day = date.fromisoformat(value[:10].replace(":", "-")).isoformat()
                    info.setdefault("day", day)
                    # Null distinguishes a checked date-only tag from the old index.
                    info.setdefault("captured", None)
                    if info["day"] == day and not info["captured"]:
                        stamp = datetime.strptime(value, "%Y:%m:%d %H:%M:%S")
                        info["captured"] = stamp.strftime("%Y:%m:%d %H:%M:%S")
                    continue
                elif key in ("focalLength", "equivalent"):
                    value = float(Fraction(value))
                    if not math.isfinite(value) or value <= 0:
                        continue
                elif not value or not value.isprintable():
                    continue
                else:
                    value = value[:256]
                info.setdefault(key, value)
            except (KeyError, ValueError, ArithmeticError):
                pass
    return info


def verify_members(fd, groups):
    for members in groups:
        for name, expected in members.items():
            if stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) != expected:
                raise Changed("File changed during scan; retry")


def observe_batch(db, fd, folder, found, full, settle, check, markers, *, backfill=False):
    previous = {location: ((state, stamps, observed, files), indexed, deleted)
                for location, state, stamps, observed, files, indexed, deleted in db.execute("""
        SELECT location, state, stamps, observed, files,
            capture IS NOT NULL AND (NOT (capture ? 'day') OR capture ? 'captured'),
            state='removed' AND EXISTS (
                SELECT FROM public.ai_deletions d WHERE d.location=g.location
                AND d.action<>'restore' AND (
                    d.stamps=g.stamps OR NOT EXISTS (
                        SELECT FROM public.ai_deletions r
                        WHERE r.location=d.location AND r.action='restore')))
        FROM public.nas_groups g WHERE location=ANY(%s)
    """, (list(found),))}
    # Digesting even one batch may take minutes. Leave no transaction open.
    db.commit()
    changes = []
    refreshed = []
    published = False
    now = time.time()
    for location, members in found.items():
        prior, indexed, deleted = previous.get(location, ((None, {}, now, []), False, False))
        # A removal can precede the SMB move. After a metadata change the
        # readback can reconfirm the tombstone with newer stamps. Without a
        # restore that decision still holds for these exact same members.
        if deleted and prior[1] == members:
            continue
        state, files = evaluate(fd, folder, location, members, prior, now, full, settle, markers)
        if (indexed and state == prior[0] == "ready" and files == prior[3] and members != prior[1]
                and members.keys() == prior[1].keys()
                and all(same_version(prior[1][name], current) for name, current in members.items())):
            refreshed.append((location, members, prior[1], files))
            continue
        if (state, members, files) != (prior[0], prior[1], prior[3]) or (not indexed and state == "ready"):
            photo = ratings.identity(files)
            info = Jsonb(capture(fd, files, photo)) if photo else None
            changes.append((location, state, members, files, photo, info))
            if backfill and state == "ready":
                # Do not hold the first group's receipt hostage to a slow or
                # interrupted sidecar readback in the next group.
                published |= publish_groups(db, fd, found, changes, now, check)
                changes.clear()
                db.commit()
                try:
                    import jobs
                    jobs.backfill_verified(db, location)
                    db.commit()
                except Exception as error:
                    db.rollback()
                    print(f"Gemma enrollment deferred ({type(error).__name__})", file=sys.stderr)
    published = publish_groups(db, fd, found, changes, now, check) or published
    if refreshed:
        verify_members(fd, [members for _, members, _, _ in refreshed])
        check()
        # Persist the verified observation without invalidating any cursor.
        # Never overwrite a concurrent removal or a different generation.
        with db.cursor() as cur:
            cur.executemany("""
                UPDATE public.nas_groups SET stamps=%s WHERE location=%s AND state='ready'
                    AND stamps=%s AND files=%s
            """, [(Jsonb(members), location, Jsonb(old), Jsonb(files)) for location, members, old, files in refreshed])
    return published


def publish_groups(db, fd, found, changes, now, check):
    # Never publish a digest until all members in its group have been
    # rechecked. The final folder pass also covers previously verified rows.
    verified = [members for _, state, members, *_ in changes if state == "ready"]
    verify_members(fd, verified)
    check()
    if not changes:
        return False
    # Never keep policy changes waiting on folder hashing. Serialize only
    # publication of verified inventory with deletion and restoration.
    protection.epoch(db)
    removed = set()
    for path, frame, deleted in protection.deleted_stamps(db, [row[0] for row in changes]):
        # An unchanged deleted file cannot pass by settling again. A new inode
        # must still pass the normal whole-group readback before publication.
        if deleted and all(name in found[path] and found[path][name][:2] == stamp[:2]
                           for name, stamp in deleted.items()):
            removed.add((path, frame))
    updates = []
    for location, state, members, files, photo, info in changes:
        if photo and (location, protection.frame(photo, files)) in removed:
            state, files, photo, info = 'removed', [], None, None
        updates.append((location, state, Jsonb(members), now, Jsonb(files), photo, info))
    # A fresh inventory can expose its first verified batch immediately.
    # An offline inventory with prior evidence must finish the entire pass.
    if any(row[1] == "ready" for row in updates):
        db.execute("""
            UPDATE public.nas_volume SET online=true WHERE NOT online
                AND (SELECT last_success IS NULL FROM public.nas_scan)
                AND NOT EXISTS (SELECT FROM public.nas_groups WHERE state='ready')
        """)
    with db.cursor() as cur:
        cur.executemany("""
            INSERT INTO public.nas_groups AS g(location, state, stamps, observed, files, photo, capture)
            VALUES(%s, %s, %s, %s, %s, %s, %s)
            ON CONFLICT(location) DO UPDATE SET state=excluded.state, stamps=excluded.stamps,
                observed=excluded.observed, files=excluded.files, photo=excluded.photo, capture=excluded.capture,
                revision=excluded.revision, observation=CASE WHEN g.state='settling' AND excluded.state='ready'
                    AND g.stamps=excluded.stamps THEN g.revision END
            WHERE (g.state,g.stamps,g.files,g.photo,g.capture) IS DISTINCT FROM
                  (excluded.state,excluded.stamps,excluded.files,excluded.photo,excluded.capture)
        """, updates)
    check()
    return bool(verified)


def observe(db, fd, folder, full, settle, automatic, checked, attached):
    before = stamp(os.fstat(fd))

    def check():
        attached()
        if before != stamp(os.fstat(fd)):
            raise Changed("Folder changed during scan; retry")

    dirs, markers, found = listing(fd, folder)
    check()
    paths = sorted(found, reverse=automatic)
    for offset in range(0, len(paths), BATCH_GROUPS):
        batch = {path: found[path] for path in paths[offset:offset + BATCH_GROUPS]}
        for members in batch.values():
            for name in members:
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if not stat.S_ISREG(info.st_mode):
                    raise Changed("File replaced during scan; retry")
                members[name] = stamp(info)
        published = observe_batch(db, fd, folder, batch, full, settle, check, markers,
                                  backfill=os.getenv("LUMA_GEMMA_AUTO_ENQUEUE") == "experimental")
        checked += len(batch)
        if automatic:
            db.execute("UPDATE public.nas_scan SET checked=%s", (checked,))
        db.commit()
        if automatic and published:
            time.sleep(0.1)  # Yield between readbacks, outside any transaction.
    # In-place edits to earlier batches do not change the directory stamp.
    # Register only the final successful listing, never a partial retry.
    verify_members(fd, found.values())
    check()
    if paths:
        db.execute("INSERT INTO pg_temp.seen SELECT unnest(%s::text[])", (paths,))
        db.commit()
    return checked, sorted(dirs, reverse=automatic)


def require_volume(root, identity):
    info = root.lstat()
    if not stat.S_ISDIR(info.st_mode) or (info.st_dev, info.st_ino) != identity:
        raise OSError("Originals volume changed or missing")


def walk(db, root, identity, full, settle, automatic):
    checked = 0

    def visit(name, folder, parent, check_parent):
        nonlocal checked
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        try:
            def attached():
                check_parent()
                current = os.stat(name, dir_fd=parent, follow_symlinks=False)
                if not os.path.samestat(current, os.fstat(fd)):
                    raise OSError("Originals folder moved or replaced")

            attached()
            try:
                checked, dirs = observe(db, fd, folder, full, settle, automatic, checked, attached)
            except (Changed, FileNotFoundError):
                db.rollback()
                # Keep prior commits but rebuild this folder's membership and
                # checked count from scratch. Unchanged ready rows need no hash.
                try:
                    checked, dirs = observe(db, fd, folder, full, settle, automatic, checked, attached)
                except (Changed, FileNotFoundError) as error:
                    # A busy directory is not a lost mount. Never publish
                    # missing rows from this partial pass. A detached parent
                    # still raises OSError and takes the volume offline.
                    db.rollback()
                    attached()
                    raise ScanBusy("Folder still changing during scan") from error
            for child in dirs:
                visit(child, folder + child + "/", fd, attached)
        finally:
            os.close(fd)

    visit(root, "", None, lambda: require_volume(root, identity))
    return checked


class ScanBusy(RuntimeError):
    pass


def scan(root, *, full=False, settle=SETTLE_SECONDS, require_mount=False, automatic=False):
    with database() as db:
        if not db.execute("SELECT pg_try_advisory_lock(260042)").fetchone()[0]:
            # Disconnect is asynchronous. A just-finished scan may have
            # committed while PostgreSQL is still releasing its session lock.
            time.sleep(0.05)
            if not db.execute("SELECT pg_try_advisory_lock(260042)").fetchone()[0]:
                raise ScanBusy("A NAS scan is already running")
        # A crashed rename can be physically complete while the previous
        # inventory revision is still current. Let its durable intent replay
        # before treating either half of that move as a new observation.
        if (db.execute("SELECT to_regclass('public.path_items')").fetchone()[0] and
                db.execute("SELECT 1 FROM public.path_items WHERE state='moving' LIMIT 1").fetchone()):
            raise ScanBusy("An interrupted rename needs to finish first")
        # The device service already initialized the inventory at startup.
        # Repeating ALTER TABLE would compete with readers on every pass.
        if not automatic:
            install(db)
        else:
            db.execute("UPDATE public.nas_scan SET state='scanning', checked=0, next_check=NULL")
        db.execute("CREATE TEMP TABLE seen(location text PRIMARY KEY)")
        db.commit()
        try:
            if require_mount:
                mounts = Path("/proc/self/mountinfo").read_text().splitlines()
                if not any(line.split()[4] == str(root) for line in mounts):
                    raise OSError("Missing /originals bind mount")
                if not os.statvfs(root).f_flag & os.ST_RDONLY:
                    raise OSError("Expected read-only /originals")
            info = root.lstat()
            db.execute("""
                INSERT INTO public.nas_volume VALUES(true,%s,%s,false) ON CONFLICT DO NOTHING
            """, (info.st_dev, info.st_ino))
            identity = db.execute("SELECT device, inode FROM public.nas_volume").fetchone()
            require_volume(root, identity)
            db.commit()
            checked = walk(db, root, identity, full, settle, automatic)
            require_volume(root, identity)
        except OSError as error:
            db.rollback()
            db.execute("UPDATE public.nas_volume SET online=false")
            print(f"Originals unavailable: {error}", file=sys.stderr)
            return False
        protection.head(db)
        db.execute("""
            UPDATE public.nas_groups AS g SET state='missing', capture=NULL, photo=NULL, files='[]', revision=DEFAULT
            WHERE state <> 'missing' AND NOT EXISTS
                (SELECT FROM pg_temp.seen s WHERE s.location=g.location)
        """)
        db.execute("UPDATE public.nas_volume SET online=true")
        if db.execute("SELECT to_regclass('luma_ai.jobs')").fetchone()[0]:
            import jobs
            jobs.scanned(db)
        db.execute("""
            UPDATE public.nas_scan SET last_success=clock_timestamp(), checked=%s,
                (ready, settling, transferring) = (
                    SELECT count(*) FILTER (WHERE state='ready'),
                        count(*) FILTER (WHERE state='settling'),
                        count(*) FILTER (WHERE state='transferring') FROM public.nas_groups)
        """, (checked,))
        return True


def main():
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    start = commands.add_parser("scan", help="Check the read-only /originals mount")
    start.add_argument("--full", action="store_true", help="Rehash even unchanged groups")
    listing = commands.add_parser("list", help="Page the persisted inventory")
    listing.add_argument("--after", type=int, default=0)
    listing.add_argument("--limit", type=int, default=100)
    rule = commands.add_parser("exclude", help="Exclude a relative NAS folder and its descendants")
    rule.add_argument("folder", help="Use . for the entire NAS library")
    rule.add_argument("--ai", action="store_true")
    rule.add_argument("--remove", action="store_true")
    args = parser.parse_args()
    with database() as db:
        install(db)
        if args.command == "exclude":
            if args.folder != "." and any(p in ("", "..", ".") for p in args.folder.split("/")):
                parser.error("Expected a relative folder path")
            if args.ai:
                protection.exclude(db, args.folder, args.remove)
                return
            sql = ("DELETE FROM public.nas_exclusions WHERE folder=%s AND ai=%s" if args.remove else
                   "INSERT INTO public.nas_exclusions VALUES (%s,%s) ON CONFLICT DO NOTHING")
            db.execute(sql, (args.folder, args.ai))
            return
        if args.command == "list":
            if not (1 <= args.limit <= 1000 and args.after >= 0):
                parser.error("Use --limit 1..1000 and --after >= 0")
            print(json.dumps(page(db, args.after, args.limit), ensure_ascii=False))
            return
    if not scan(Path("/originals"), full=args.full, require_mount=True):
        sys.exit(1)
    with database() as db:
        result = page(db, limit=0)
        del result["groups"]
        print(json.dumps(result))


if __name__ == "__main__":
    main()
