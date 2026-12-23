"""Incremental, device-bound copies of the currently approved NAS vectors."""
import base64
from contextlib import contextmanager
import hashlib
import os
import stat

from job_results import PROFILE, GEMMA_PROFILE, SEMANTIC_TABLES, SEMANTIC_DELTAS, SEMANTIC_REVISIONS, decode_vector
import protection
from query_cpu import FILES


def install(db, profile=PROFILE):
    delta, inputs = SEMANTIC_DELTAS[profile], SEMANTIC_TABLES[profile]
    revision = SEMANTIC_REVISIONS[profile]
    db.execute(f"""
        CREATE TABLE IF NOT EXISTS {delta}(
            location text PRIMARY KEY, seq bigserial UNIQUE);
        CREATE TABLE IF NOT EXISTS luma_ai.cursors(
            device uuid, cursor uuid PRIMARY KEY DEFAULT gen_random_uuid(),
            profile text, policy uuid, seq bigint);
        CREATE OR REPLACE FUNCTION luma_ai.changed_{revision}() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            INSERT INTO {delta}(location) VALUES (coalesce(NEW.location, OLD.location))
            ON CONFLICT(location) DO UPDATE SET seq=DEFAULT;
            RETURN NULL;
        END $$;
        CREATE OR REPLACE TRIGGER changed AFTER INSERT OR UPDATE OR DELETE ON {inputs}
        FOR EACH ROW EXECUTE FUNCTION luma_ai.changed_{revision}();
        INSERT INTO {delta}(location) SELECT location FROM {inputs} i
            WHERE NOT EXISTS (SELECT FROM {delta} d WHERE i.location=d.location)
            ON CONFLICT DO NOTHING
    """)


def authorization(db, device, payload):
    import jobs
    profile = payload.get("profile")
    if not isinstance(profile, str) or profile not in SEMANTIC_TABLES:
        return "incompatible"
    if not protection.check(db, device, payload)["current"]:
        return "changed"
    if not jobs.enabled(db, profile) or not db.execute("SELECT to_regclass(%s)", (SEMANTIC_DELTAS[profile],)).fetchone()[0]:
        return "disabled"
    if not protection.current_inventory(db, device, payload.get("inventory")):
        return "inventory"


def sync(db, device, payload):
    import jobs
    if error := authorization(db, device, payload):
        return dict(state=error)
    profile = payload["profile"]
    delta = SEMANTIC_DELTAS[profile]
    # Wait for outstanding sequence allocations to commit before advancing.
    db.execute(f"LOCK TABLE {delta} IN SHARE MODE")
    cursor = payload.get("cursor")
    if cursor is not None and not isinstance(cursor, str):
        return dict(state="invalid")
    token = payload["token"]
    prior = db.execute("""
        SELECT seq FROM luma_ai.cursors
        WHERE device=%s AND cursor::text=%s AND profile=%s AND policy=%s
    """, (device, cursor, profile, token)).fetchone()
    after = prior[0] if prior else 0
    result = db.execute(f"""
        SELECT d.seq,d.location,v.frame,v.vector FROM
            (SELECT seq,location FROM {delta} WHERE seq>%s ORDER BY seq LIMIT 201) d
        LEFT JOIN ({jobs.visible(profile)}) v ON v.location=d.location AND v.profile=%s
        ORDER BY d.seq
    """, (after, profile)).fetchall()
    rows = []
    for after, path, frame, vector in result[:200]:
        if vector is None:
            rows.append(dict(location=path))
        else:
            rows.append(dict(location=path, frame=frame, vector=base64.b64encode(vector).decode()))
    db.execute("DELETE FROM luma_ai.cursors WHERE device=%s AND profile=%s AND cursor::text IS DISTINCT FROM %s",
               (device, profile, cursor))
    next_id, = db.execute("""
        INSERT INTO luma_ai.cursors(device,profile,policy,seq) VALUES (%s,%s,%s,%s) RETURNING cursor
    """, (device, profile, token, after)).fetchone()
    return dict(state="ok", profile=profile, token=token, cursor=str(next_id),
                complete=len(result) <= 200, reset=not prior, rows=rows)


def _upload_rows(payload):
    rows = payload.get("rows")
    if (payload.keys() != {"profile", "inventory", "token", "rows"}
            or not isinstance(rows, list) or not 1 <= len(rows) <= 200):
        raise ValueError
    copies = {}
    for row in rows:
        if not isinstance(row, dict) or row.keys() != {"location", "frame", "vector"}:
            raise ValueError
        path, frame = row["location"], row["frame"]
        if (not isinstance(path, str) or len(path.encode()) > 4096 or "\x00" in path or path in copies
                or any(not part or part.startswith(".") for part in path.split("/"))
                or not isinstance(frame, str) or len(frame) not in (44, 89) or frame.count(".") > 1):
            raise ValueError
        for digest in frame.split("."):
            raw = base64.b64decode(digest, validate=True)
            if len(raw) != 32 or base64.b64encode(raw).decode() != digest:
                raise ValueError
        copies[path] = (frame, decode_vector(GEMMA_PROFILE, row["vector"]))
    return copies


def publish(db, device, payload):
    """Only completed, explicitly shared Mac results. Never dispatch a task or replace a newer result."""
    import jobs
    if payload.get("profile") != GEMMA_PROFILE:
        return dict(state="incompatible")
    try:
        copies = _upload_rows(payload)
    except (TypeError, ValueError):
        return dict(state="invalid")
    # Serialize the input registration and completed job with clear, enqueue
    # and worker leases. The approval and inventory must cover the entire page.
    epoch, _ = protection.head(db, writing=True)
    if error := authorization(db, device, payload):
        return dict(state=error)
    if db.execute("SELECT online FROM public.nas_volume FOR SHARE").fetchone() != (True,):
        return dict(state="offline")
    rows = db.execute("""
        SELECT location,revision,photo,files FROM public.nas_groups
        WHERE state='ready' AND location=ANY(%s::text[]) ORDER BY location
    """, (list(copies),)).fetchall()
    allowed = jobs.eligible_inputs(db, rows, jobs.exclusions(db))
    verified = []
    for item in allowed:
        path, _, revision, frame = item
        if copies[path][0] != frame:
            continue
        try:
            # Revalidate the scanned primary and paired JPEG, their volume,
            # transfer receipt and stamps. No file path comes from the client.
            with jobs.source(db, path, revision, frame, epoch):
                pass
        except OSError:
            continue
        verified.append(item)

    # Completed rows are immutable. Respect both per-frame holds (including
    # user-cleared frames) and in-flight work, even across duplicate copies.
    frames = [item[3] for item in verified]
    prior = {frame: (blocked, completed) for frame, blocked, completed in db.execute("""
        SELECT frame, held OR coalesce(expires > clock_timestamp(), false), vector IS NOT NULL
        FROM luma_ai.jobs WHERE profile=%s AND frame=ANY(%s::text[]) FOR UPDATE
    """, (GEMMA_PROFILE, frames))}
    accepted, additions = [], {}
    for item in verified:
        path, _, revision, frame = item
        blocked, completed = prior.get(frame, (False, False))
        if blocked:
            continue
        accepted.append(item)
        if not completed:
            additions.setdefault(frame, (GEMMA_PROFILE, frame, device, path, revision, epoch, copies[path][1]))
    if accepted:
        jobs.register_inputs(db, accepted, GEMMA_PROFILE)
    if additions:
        with db.cursor() as cursor:
            cursor.executemany("""
                INSERT INTO luma_ai.jobs AS j(profile,frame,device,location,revision,epoch,vector)
                VALUES (%s,%s,%s,%s,%s,%s,%s)
                ON CONFLICT(profile,frame) DO UPDATE
                SET device=excluded.device,location=excluded.location,revision=excluded.revision,epoch=excluded.epoch,
                    vector=excluded.vector,lease=NULL,expires=NULL,attempts=0,reason=NULL,started=NULL,seconds=NULL,
                    transferred=0,input_bytes=0
                WHERE j.vector IS NULL AND NOT j.held AND (j.expires IS NULL OR j.expires<=clock_timestamp())
            """, additions.values())
        db.execute(f"""UPDATE {SEMANTIC_DELTAS[GEMMA_PROFILE]} SET seq=DEFAULT WHERE location IN
                       (SELECT location FROM {SEMANTIC_TABLES[GEMMA_PROFILE]} WHERE frame=ANY(%s::text[]))""",
                   (list(additions),))
    return dict(state="ok", profile=GEMMA_PROFILE, token=payload["token"],
                accepted=len(accepted), skipped=len(copies)-len(accepted))


# Check the complete read-only model once, outside any client transaction.
# In particular a first 2 MiB download must not wait on a 3.53 GB digest.
_verified = {}


@contextmanager
def shared_file(root, name):
    directory = os.open(root, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
    try:
        source = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)
    try:
        yield source
    finally:
        os.close(source)


def identity(source):
    info = os.fstat(source)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise OSError("Expected an unlinked regular model file")
    return info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns, info.st_size


def prepare_share():
    global _verified
    _verified = {}
    root = os.getenv("LUMA_SHARE_ENCODER")
    if not root:
        return
    files = {}
    try:
        for name, expected in FILES.items():
            with shared_file(root, name) as source:
                before = identity(source)
                with os.fdopen(source, "rb", closefd=False) as stream:
                    digest = hashlib.file_digest(stream, "sha256").hexdigest()
                if digest != expected or before != identity(source):
                    raise OSError("Model changed or mismatched")
                files[name] = before
    except OSError:
        print("Large 256 model sharing unavailable. Check all six pinned files and permissions.", flush=True)
        return
    _verified = files


def model(db, device, payload):
    import jobs

    root = os.getenv("LUMA_SHARE_ENCODER")
    name, offset = payload.get("name"), payload.get("offset")
    if not root or payload.get("profile") != jobs.PROFILE or not jobs.enabled(db):
        return dict(state="disabled")
    if not isinstance(name, str) or name not in FILES or type(offset) != int or not 0 <= offset < 2**32:
        return dict(state="invalid")
    expected = _verified.get(name)
    if expected and offset < expected[-1]:
        try:
            with shared_file(root, name) as source:
                if identity(source) == expected:
                    chunk = os.pread(source, 2*1024*1024, offset)
                    if chunk and identity(source) == expected:
                        return dict(state="ok", size=expected[-1], data=base64.b64encode(chunk).decode())
        except OSError:
            pass
    return dict(state="unavailable")
