"""Incremental, device-bound copies of the currently approved NAS vectors."""
import base64

from job_results import PROFILE, GEMMA_PROFILE, SEMANTIC_TABLES, SEMANTIC_DELTAS, SEMANTIC_REVISIONS, decode_vector
import protection
from query_cpu import DIMENSIONS, consistent_metadata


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


def reuse_copies(db, frames=None):
    """Link verified copies to completed Gemma frames without creating jobs."""
    import jobs
    if not jobs.serving(db, GEMMA_PROFILE):
        return
    inputs = SEMANTIC_TABLES[GEMMA_PROFILE]
    scope = "AND j.frame=ANY(%s::text[])" if frames is not None else ""
    args = (GEMMA_PROFILE, DIMENSIONS * 4) + ((list(frames),) if scope else ())
    blocked = jobs.exclusions(db)
    with db.cursor(name="gemma_existing") as rows:
        rows.execute(f"""
            SELECT g.location,g.revision,g.photo,g.files,j.frame
            FROM public.nas_groups g
            JOIN luma_ai.jobs j ON g.photo=split_part(j.frame,'.',1)
            LEFT JOIN {inputs} i ON i.location=g.location
            WHERE j.profile=%s AND octet_length(j.vector)=%s {scope}
              AND g.state='ready' AND g.revision IS DISTINCT FROM i.revision
              AND EXISTS (SELECT FROM {inputs} old WHERE old.frame=j.frame
                          AND NOT EXISTS (SELECT FROM public.ai_deletions d
                              WHERE d.location=old.location AND d.revision=old.revision AND d.action<>'restore'))
        """, args)
        while batch := rows.fetchmany(500):
            exact = [(path, revision, photo, files) for path, revision, photo, files, frame in batch
                     if protection.frame(photo, files) == frame]
            if exact:
                jobs.register_inputs(db, jobs.eligible_inputs(db, exact, blocked), GEMMA_PROFILE)


def authorization(db, device, payload):
    import jobs
    profile = payload.get("profile")
    if profile != GEMMA_PROFILE or not consistent_metadata(payload):
        return "incompatible"
    if not protection.check(db, device, payload)["current"]:
        return "changed"
    if not jobs.serving(db, profile) or not db.execute("SELECT to_regclass(%s)", (SEMANTIC_DELTAS[profile],)).fetchone()[0]:
        return "disabled"
    if not protection.current_inventory(db, device, payload.get("inventory")):
        return "inventory"


def fetch(db, payload):
    """Fetch only missing frames. A fetch never consumes the page cursor."""
    import jobs
    requested = payload["fetch"]
    if not isinstance(requested, list) or not 1 <= len(requested) <= 200:
        return dict(state="invalid")
    targets = {}
    for row in requested:
        if (not isinstance(row, dict) or row.keys() != {"location", "frame"}
                or not isinstance(row["location"], str) or "\0" in row["location"]
                or not isinstance(row["frame"], str) or row["location"] in targets):
            return dict(state="invalid")
        targets[row["location"]] = row["frame"]
    profile = payload["profile"]
    rows = db.execute(f"""
        SELECT location,frame,vector FROM ({jobs.visible(profile)}) v
        WHERE location=ANY(%s::text[])
    """, (list(targets),)).fetchall()
    if len(rows) != len(targets) or any(targets[path] != frame for path, frame, _ in rows):
        return dict(state="inventory")
    return dict(state="ok", profile=profile, dimensions=DIMENSIONS, token=payload["token"],
                rows=[dict(location=path, frame=frame, vector=base64.b64encode(vector).decode())
                      for path, frame, vector in rows])


def sync(db, device, payload):
    import jobs
    if error := authorization(db, device, payload):
        return dict(state=error)
    profile = payload["profile"]
    manifest = payload.get("manifest") is True
    if "exchanging" in payload:
        active = payload["exchanging"]
        if type(active) is not bool or active != manifest or "fetch" in payload:
            return dict(state="invalid")
        # Yield only while the paired Mac is exchanging results against this
        # inventory. Renew per page, expire automatically after a disconnect.
        db.execute("""
            UPDATE public.mac_cursors SET exchanging_until=CASE WHEN %s THEN now()+interval '30 seconds' END
            WHERE device=%s AND token::text=%s
        """, (active, device, payload["inventory"]))
        if not active:
            return dict(state="ok")
    if "fetch" in payload:
        return fetch(db, payload)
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
        SELECT d.seq,d.location,v.frame,{"NULL" if manifest else "v.vector"} FROM
            (SELECT seq,location FROM {delta} WHERE seq>%s ORDER BY seq LIMIT 201) d
        LEFT JOIN ({jobs.visible(profile)}) v ON v.location=d.location AND v.profile=%s
        ORDER BY d.seq
    """, (after, profile)).fetchall()
    rows = []
    for after, path, frame, vector in result[:200]:
        if frame is None:
            rows.append(dict(location=path))
        elif manifest:
            rows.append(dict(location=path, frame=frame))
        else:
            rows.append(dict(location=path, frame=frame, vector=base64.b64encode(vector).decode()))
    db.execute("DELETE FROM luma_ai.cursors WHERE device=%s AND profile=%s AND cursor::text IS DISTINCT FROM %s",
               (device, profile, cursor))
    next_id, = db.execute("""
        INSERT INTO luma_ai.cursors(device,profile,policy,seq) VALUES (%s,%s,%s,%s) RETURNING cursor
    """, (device, profile, token, after)).fetchone()
    return dict(state="ok", profile=profile, token=token, cursor=str(next_id), dimensions=DIMENSIONS,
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
    db.execute("""
        UPDATE public.mac_cursors SET exchanging_until=now()+interval '30 seconds'
        WHERE device=%s AND token::text=%s AND exchanging_until IS NOT NULL
    """, (device, payload["inventory"]))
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
                    vector=excluded.vector,early=false,early_by=ARRAY[]::text[],
                    lease=NULL,expires=NULL,attempts=0,reason=NULL,started=NULL,seconds=NULL,
                    transferred=0,input_bytes=0
                WHERE j.vector IS NULL AND NOT j.held AND (j.expires IS NULL OR j.expires<=clock_timestamp())
            """, additions.values())
        db.execute(f"""UPDATE {SEMANTIC_DELTAS[GEMMA_PROFILE]} SET seq=DEFAULT WHERE location IN
                       (SELECT location FROM {SEMANTIC_TABLES[GEMMA_PROFILE]} WHERE frame=ANY(%s::text[]))""",
                   (list(additions),))
        reuse_copies(db, additions)
    return dict(state="ok", profile=GEMMA_PROFILE, token=payload["token"],
                accepted=len(accepted), skipped=len(copies)-len(accepted))


def search(db, device, payload):
    """Score the strict revision set from a paired Mac, leaving identity
    corrections and cross-page/cross-device deduplication to that Mac."""
    import jobs
    import numpy as np

    if error := authorization(db, device, payload):
        return dict(state=error)
    if payload.keys() != {"profile", "dimensions", "token", "inventory", "vector", "revisions"}:
        return dict(state="invalid")
    revisions = payload["revisions"]
    if (not isinstance(revisions, list) or not 1 <= len(revisions) <= 4096
            or any(not isinstance(r, str) or not 1 <= len(r) <= 19 or not r.isascii()
                   or not r.isdecimal() or r.startswith("0") or int(r) >= 2**63 for r in revisions)
            or len(set(revisions)) != len(revisions)):
        return dict(state="invalid")
    try:
        query = np.frombuffer(decode_vector(GEMMA_PROFILE, payload["vector"]), dtype="<f4")
    except ValueError:
        return dict(state="invalid")
    blocked = jobs.exclusions(db)
    seen, covered, hits = set(), set(), []
    with db.cursor(name="semantic_hits", binary=True) as rows:
        rows.execute(f"""
            SELECT g.revision,g.location,g.photo,v.frame,v.vector
            FROM public.nas_groups g LEFT JOIN ({jobs.visible(GEMMA_PROFILE)}) v
              ON g.revision=v.revision AND g.location=v.location
            WHERE g.state='ready' AND g.revision=ANY(%s::bigint[])
        """, ([int(r) for r in revisions],))
        for revision, location, photo, frame, raw in rows:
            if not blocked.isdisjoint(jobs.parents(location)):
                continue
            seen.add(photo)
            if raw is not None:
                score = float(query @ np.frombuffer(raw, dtype="<f4"))
                if not -1.002 <= score <= 1.002:
                    return dict(state="invalid")
                covered.add(photo)
                hits.append(dict(photo=photo, frame=frame, revision=str(revision), score=score))
    hits.sort(key=lambda item: item["score"], reverse=True)
    return dict(state="ok", profile=GEMMA_PROFILE, token=payload["token"], dimensions=DIMENSIONS,
                eligible=len(seen), coverage=len(covered), hits=hits)


def encoder(db, device, payload):
    return _encode(db, device, payload, False)


def encode(db, device, payload):
    return _encode(db, device, payload, True)


def _encode(db, device, payload, submit):
    """Probe without a query before the paired Mac discloses any text."""
    import socket
    import struct
    import query_cpu

    if error := authorization(db, device, payload):
        return dict(state=error)
    fields = {"profile", "dimensions", "token", "inventory"}
    if submit:
        fields.add("text")
    text = payload.get("text", "")
    if (payload.keys() != fields or not isinstance(text, str)
            or submit and (not text.strip() or len(text.encode()) > 4096)):
        return dict(state="invalid")
    query = text.encode()
    result = dict(state="ok", profile=GEMMA_PROFILE, dimensions=DIMENSIONS, token=payload["token"])
    try:
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(9)
            client.connect(query_cpu.socket_path(GEMMA_PROFILE))
            client.sendall(struct.pack(">I", len(query)) + query)
            with client.makefile("rb") as reply:
                if reply.readline(256) != GEMMA_PROFILE.encode() + b"\n":
                    return dict(state="incompatible")
                if submit:
                    result["vector"] = base64.b64encode(reply.read(query_cpu.VECTOR.size)).decode()
                    decode_vector(GEMMA_PROFILE, result["vector"])
                if reply.read(1):
                    return dict(state="incompatible")
    except (OSError, ValueError):
        return dict(state="disabled")
    return result
