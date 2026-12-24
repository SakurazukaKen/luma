"""Resource policy for explicit, authenticated analysis batches."""
import math
import os
import time

from job_results import (SEMANTIC_REVISIONS, POSE_PROFILE, POSE_V4, POSE_FORMATS, WORKER_FORMATS, RESULT,
                         CUDA_POSES, POSE_PROFILES, FACE_PROFILE, policy_profile)


# Only authenticated capability reports or attempts to work count.
WORKER_TTL = int(os.getenv("LUMA_WORKER_TTL", "45"))
IO_LIMIT = 20
SINGLE_SHOT = 4  # Automatic age/rating scores run through 3.
AUTOMATIC = (POSE_V4, *SEMANTIC_REVISIONS, FACE_PROFILE)
STOP = ("battery", "editing", "game", "manual", "unavailable")


def selection_wait(db, *, claim=False):
    # One paired library per NAS database. Lock through lease commit, but
    # never block activity on a worker probe or a task-page refresh.
    lock = " FOR SHARE" if claim else ""
    deadline, = db.execute("SELECT deadline FROM public.selection_wait" + lock).fetchone()
    return max(0, math.ceil(deadline - time.time()))


def selection(db, device, payload):
    if device and "library" in payload:
        import ratings
        if payload["library"] != ratings.library(db):
            return dict(state="wrong-library")
        payload = {key: value for key, value in payload.items() if key != "library"}
    if not payload:
        return dict(state="ok", remaining=selection_wait(db))
    if payload.keys() != {"active"} or payload["active"] is not True:
        return dict(state="invalid")
    # Only the NAS sets deadlines, including after a client clock change.
    db.execute("UPDATE public.selection_wait SET deadline=greatest(deadline,%s)", (time.time() + 120,))
    return dict(state="ok", remaining=selection_wait(db))


def valid_extensions(profile, extensions):
    limited = profile in POSE_PROFILES or profile == FACE_PROFILE
    formats = WORKER_FORMATS if profile in (POSE_V4, FACE_PROFILE) else POSE_FORMATS
    return (isinstance(extensions, list) and 1 <= len(extensions) <= 64
            and all(isinstance(ext, str) and ext.isalnum() and len(ext) <= 12
                    and (not limited or ext in formats) for ext in extensions))


def capabilities(payload):
    """One complete automatic report. A worker cannot select a frame or a fallback model."""
    items = payload.get("capabilities")
    pressure = payload.get("pressure", "")
    if (payload.keys() - {"capabilities", "pressure"} or not isinstance(items, list)
            or len(items) > len(AUTOMATIC)):
        return None
    if not items:
        return {} if pressure in ("manual", "unavailable") else None
    result = {}
    for item in items:
        if not isinstance(item, dict):
            return None
        profile = item.get("profile")
        backend = item.get("backend")
        if (profile not in AUTOMATIC or profile in result or backend not in ("cuda", "mac")
                or pressure not in (("", "manual", "game") if backend == "cuda" else ("", "manual", "battery", "editing"))
                or not valid_extensions(profile, item.get("extensions"))
                or item.keys() - {"profile", "backend", "extensions", "surface"}
                or ("surface" in item and (profile != POSE_V4 or type(item["surface"]) is not bool))):
            return None
        result[profile] = dict(item, pressure=pressure)
    return result


def install(db, profile, max_attempts):
    db.execute(f"""
        ALTER TABLE luma_ai.jobs
            ADD COLUMN IF NOT EXISTS started timestamptz,
            ADD COLUMN IF NOT EXISTS transferred bigint NOT NULL DEFAULT 0,
            ADD COLUMN IF NOT EXISTS input_bytes bigint NOT NULL DEFAULT 0,
            ADD COLUMN IF NOT EXISTS seconds double precision,
            ADD COLUMN IF NOT EXISTS held boolean NOT NULL DEFAULT false,
            ADD COLUMN IF NOT EXISTS focus boolean NOT NULL DEFAULT false,
            ADD COLUMN IF NOT EXISTS priority smallint NOT NULL DEFAULT 0,
            ADD COLUMN IF NOT EXISTS added timestamptz NOT NULL DEFAULT now();
        CREATE TABLE IF NOT EXISTS luma_ai.schedules(
            profile text PRIMARY KEY, mode text NOT NULL DEFAULT 'balanced',
            start_hour int DEFAULT 0, end_hour int DEFAULT 0, node uuid, sample int, enrolled timestamptz NOT NULL DEFAULT now());
        ALTER TABLE luma_ai.schedules ADD COLUMN IF NOT EXISTS approved_epoch bigint;
        CREATE TABLE IF NOT EXISTS luma_ai.capabilities(
            device uuid, profile text, backend text, extensions text[], pressure text,
            seen timestamptz, PRIMARY KEY(device,profile));
    """)
    upgrade(db)
    if profile in (POSE_PROFILE, FACE_PROFILE):
        module = "pose" if profile == POSE_PROFILE else "face_v2"
        db.execute(f"""
            CREATE INDEX IF NOT EXISTS dispatch_{module}_jobs
                ON luma_ai.jobs(focus DESC,priority DESC,added,frame)
                WHERE profile='{profile}' AND {RESULT[profile]} IS NULL AND attempts<{max_attempts} AND NOT held
        """)
    else:
        db.execute(f"""
            CREATE INDEX IF NOT EXISTS dispatch_jobs_{SEMANTIC_REVISIONS[profile]}
                ON luma_ai.jobs(profile,focus DESC,priority DESC,added,frame)
                WHERE profile='{profile}' AND vector IS NULL AND attempts<{max_attempts} AND NOT held
        """)
    if not scoped_reports(db):
        # Only the administrator can upgrade an old queue. Wait for fresh
        # reports before reserving formats on any previously selected node.
        db.execute("""
            DELETE FROM luma_ai.capabilities WHERE profile IS NULL;
            ALTER TABLE luma_ai.capabilities DROP CONSTRAINT capabilities_pkey,
                ADD COLUMN seen timestamptz, ADD PRIMARY KEY(device,profile)
        """)
    # Only the administrator's explicit enqueue installs or upgrades a profile.
    # Refresh its consent after a full clear without resetting the resource policy.
    db.execute("""
        INSERT INTO luma_ai.schedules(profile,approved_epoch)
        SELECT %s,max(epoch) FROM public.ai_policy
        ON CONFLICT(profile) DO UPDATE SET approved_epoch=excluded.approved_epoch
    """, (profile,))


def available(db):
    # An existing queue is upgraded by the administrator's next explicit enqueue.
    return bool(db.execute("""
        SELECT 1 FROM pg_attribute WHERE attrelid=to_regclass('luma_ai.jobs')
        AND attname='transferred' AND NOT attisdropped AND to_regclass('luma_ai.schedules') IS NOT NULL
    """).fetchone())


def retire_faces(db):
    """Under the policy lock, retire v1 without inheriting its model consent or observations."""
    retired = "face/YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
    db.execute("DELETE FROM luma_ai.capabilities WHERE profile=%s", (retired,))
    migrated = db.execute("""
        INSERT INTO luma_ai.schedules(profile,mode,start_hour,end_hour,node,sample,approved_epoch)
        SELECT %s,mode,start_hour,end_hour,node,sample,NULL FROM luma_ai.schedules
        WHERE profile=%s ON CONFLICT(profile) DO NOTHING
    """, (FACE_PROFILE, retired)).rowcount
    if migrated:
        # Keep user holds and unfinished manual requests only. The rating
        # journal will enroll eligible frames again after explicit approval.
        db.execute("""
            INSERT INTO luma_ai.jobs(profile,frame,priority,focus,target,held,rated,added)
            SELECT %s,frame,priority,focus,target,held,rated,added FROM luma_ai.jobs
            WHERE profile=%s AND (held OR (NOT rated AND faces IS NULL))
            ON CONFLICT(profile,frame) DO NOTHING
        """, (FACE_PROFILE, retired))
    removed = db.execute("DELETE FROM luma_ai.jobs WHERE profile=%s", (retired,)).rowcount
    db.execute("DELETE FROM luma_ai.schedules WHERE profile=%s", (retired,))
    if removed or migrated:
        db.execute("""
            DELETE FROM luma_ai.face_inputs WHERE NOT EXISTS (
                SELECT 1 FROM luma_ai.jobs j WHERE j.profile=%s AND j.frame=face_inputs.frame)
        """, (FACE_PROFILE,))


def retire_semantics(db):
    """Called under the policy lock on startup and after restoring a snapshot.

    The job store also holds pose and face data. Use only the exact retired
    recipes, never a wildcard that could match a staged Gemma revision.
    """
    revisions = ("75de2d55", "3f9f96cb", "787800c8")
    retired = [f"semantic/Siglip2-{revision}-sRGB2560-v1" for revision in revisions]
    remove_semantic_data(db, retired, ("", *("_" + r for r in revisions)))


def remove_semantic_data(db, retired, suffixes):
    # Only called with pinned recipe names and SQL identifiers.
    for table in ("jobs", "schedules", "capabilities", "cursors"):
        if db.execute("SELECT to_regclass(%s)", ("luma_ai." + table,)).fetchone()[0]:
            db.execute(f"DELETE FROM luma_ai.{table} WHERE profile=ANY(%s::text[])", (retired,))
    # The Base recipe predates versioned names. Dropping inputs removes
    # their triggers and indexes, and dropping deltas removes owned sequences.
    for suffix in suffixes:
        db.execute(f"""
            DROP TABLE IF EXISTS luma_ai.inputs{suffix}, luma_ai.delta{suffix};
            DROP FUNCTION IF EXISTS luma_ai.changed{suffix}();
            DROP INDEX IF EXISTS luma_ai.pending_jobs{suffix}, luma_ai.dispatch_jobs{suffix};
        """)


def upgrade(db):
    """Adding routing metadata never activates a profile or renews its consent."""
    if not db.execute("SELECT to_regclass('luma_ai.jobs')").fetchone()[0]:
        return
    import protection
    protection.head(db, writing=True)
    retire_semantics(db)
    if not available(db):
        return
    import rated_jobs
    rated_jobs.upgrade(db)
    columns = {name for name, in db.execute("""
        SELECT attname FROM pg_attribute WHERE attrelid=to_regclass('luma_ai.jobs')
        AND attname IN ('smb_lease','target') AND NOT attisdropped
    """)}
    # A direct read is opt-in for one lease, never a capability inherited
    # by the next attempt (including after a device-service rollback).
    if "smb_lease" not in columns:
        db.execute("ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS smb_lease uuid")
    if "target" not in columns:
        # No backfill. Old rows have no named worker. The constraint also
        # refuses a wrong lease if only the device service is rolled back.
        db.execute("""
            ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS target uuid;
            ALTER TABLE luma_ai.jobs ADD CONSTRAINT job_target_lease CHECK (
                target IS NULL OR expires IS NULL OR device IS NOT DISTINCT FROM target) NOT VALID;
            ALTER TABLE luma_ai.capabilities ADD COLUMN IF NOT EXISTS surface boolean NOT NULL DEFAULT false
        """)
    if db.execute("SELECT to_regclass('luma_ai.face_inputs')").fetchone()[0]:
        retire_faces(db)
        import face_groups
        face_groups.install(db)


def task_queue(profile):
    return "pose" if profile in POSE_PROFILES else "face" if profile == FACE_PROFILE else "gemma"


def read(db, profile, dispatch=False, *, leased=False, enrolling=False, worker=None):
    mode, start, end, node, sample = db.execute("""
        SELECT mode,start_hour,end_hour,node::text,sample FROM luma_ai.schedules WHERE profile=%s
    """ + (" FOR UPDATE" if dispatch else ""), (profile,)).fetchone()
    hour = time.gmtime().tm_hour
    allowed = start == end or (hour - start) % 24 < (end - start) % 24
    disk = io_pressure()
    # Quotas count issued leases. The final lease is still subject to
    # manual pauses, allowed hours and live disk pressure.
    paused = (not leased and db.execute("SELECT to_regclass('luma_ai.rated_queue')").fetchone()[0]
              and db.execute("SELECT paused FROM luma_ai.rated_queue").fetchone()[0])
    if not leased and not enrolling and not paused:
        paused = db.execute("""
            SELECT 1 FROM luma_ai.task_pauses WHERE (queue IN ('all',%s) AND frame='')
                OR (queue='node' AND frame=%s)
        """, (task_queue(profile), worker)).fetchone()
    reason = ("manual" if paused or mode == "paused" else "sample" if sample == 0 and not leased else "hours" if not allowed
              else "disk" if (disk or 0) >= IO_LIMIT else None)
    return dict(mode=mode, start=start, end=end, node=node, sample=sample,
                paused=reason is not None, reason=reason, disk=disk)


def scoped_reports(db):
    return bool(db.execute("""
        SELECT 1 FROM pg_attribute WHERE attrelid=to_regclass('luma_ai.capabilities')
        AND attname='seen' AND NOT attisdropped
    """).fetchone())


def nodes(db, profile, device=None, *, include_holds=True):
    # Until the first explicit enqueue after upgrade, a semantic-only queue
    # still uses the device heartbeat and its one capability report.
    seen = "c.seen" if scoped_reports(db) else "d.worker_seen"
    # A node hold affects new assignments, never an input or result already in flight.
    pressure = """CASE WHEN EXISTS (
        SELECT 1 FROM luma_ai.task_pauses WHERE queue='node' AND frame=d.id::text
    ) THEN 'manual' ELSE c.pressure END""" if include_holds else "c.pressure"
    rows = db.execute(f"""
        SELECT d.id::text,d.name,extract(epoch FROM {seen})::bigint,c.backend,c.extensions,{pressure},
               coalesce({seen}>now() - %s * interval '1 second',false),
               CASE WHEN c.device IS NOT NULL THEN c.backend IS NOT NULL END,
               coalesce(c.surface,false)
        FROM public.devices d LEFT JOIN luma_ai.capabilities c
          ON c.device=d.id AND (c.profile=%s OR c.profile IS NULL)
        WHERE d.revoked IS NULL AND d.role='worker' AND (%s::text IS NULL OR d.id::text=%s)
        ORDER BY d.name,d.id
    """, (WORKER_TTL, profile, device, device))
    return [dict(id=key, name=name, seen=stamp, backend=backend, extensions=extensions, surface=surface,
                 pressure=pressure if online else None, online=online, compatible=compatible)
            for key, name, stamp, backend, extensions, pressure, online, compatible, surface in rows]


def module_nodes(db, profile):
    """A shared pose schedule shows each worker once, preferring a live SAM report."""
    if profile != POSE_PROFILE:
        return nodes(db, profile)
    workers = {n["id"]: n for n in nodes(db, POSE_V4)}
    for n in nodes(db, POSE_PROFILE):
        sam = workers.get(n["id"])
        if not sam or (not (sam["online"] and sam["compatible"]) and
                       (n["online"] and n["compatible"] or (n.get("seen") or 0) > (sam.get("seen") or 0))):
            workers[n["id"]] = n
    return list(workers.values())


def preferred(db, node, profile):
    return next(((n["extensions"], n["pressure"]) for n in nodes(db, profile, node)
                 if n["online"] and n["compatible"]), None)


def report(db, device, profile, backend=None, extensions=None, pressure=None, surface=False):
    if scoped_reports(db):
        db.execute("""
            INSERT INTO luma_ai.capabilities(device,profile,backend,extensions,pressure,seen,surface)
            VALUES (%s,%s,%s,%s,%s,clock_timestamp(),%s)
            ON CONFLICT(device,profile) DO UPDATE SET backend=excluded.backend,
                extensions=excluded.extensions,pressure=excluded.pressure,seen=excluded.seen,surface=excluded.surface
        """, (device, profile, backend, extensions, pressure, surface))
    else:
        db.execute("""
            INSERT INTO luma_ai.capabilities(device,profile,backend,extensions,pressure) VALUES (%s,%s,%s,%s,%s)
            ON CONFLICT(device) DO UPDATE SET profile=excluded.profile,backend=excluded.backend,
                extensions=excluded.extensions,pressure=excluded.pressure
        """, (device, profile if backend else None, backend, extensions, pressure))


def heartbeat(db, device, profile):
    if scoped_reports(db):
        db.execute("UPDATE luma_ai.capabilities SET seen=clock_timestamp() WHERE device=%s AND profile=%s",
                   (device, profile))


def pause_node(db, device, profile, pressure):
    # Only a pressure signal matching this module's worker can defer a lease.
    # Make a pinned node's formats available to its peers before it sleeps.
    if pressure not in STOP or not available(db):
        return False
    if pressure == "unavailable":
        # This engine could not start. Do not advertise it until the worker
        # has rechecked it. Other engines on the same device remain available.
        return db.execute("""
            DELETE FROM luma_ai.capabilities WHERE device=%s AND profile=%s AND backend IN ('cuda','mac')
        """, (device, profile)).rowcount == 1
    backends = ["mac"] if pressure in ("battery", "editing") else ["cpu", "cuda"]
    if pressure == "manual":
        backends.append("mac")
    return db.execute("""
        UPDATE luma_ai.capabilities SET pressure=%s
        WHERE device=%s AND profile=%s AND backend=ANY(%s::text[])
    """, (pressure, device, profile, backends)).rowcount == 1


def configure(db, profile, data):
    mode, start, end, node = (data.get(k) for k in ("mode", "start", "end", "node"))
    sample = data.get("sample")
    if sample is not None and (type(sample) != int or not 1 <= sample <= 1000):
        raise ValueError
    if mode not in ("paused", "eco", "balanced", "full") or any(
            type(h) != int or not 0 <= h < 24 for h in (start, end)):
        raise ValueError
    # The setting is shared. Actual reservations in admit() still require
    # the exact requested engine, so a SAM node never blocks Vision work.
    choices = (POSE_V4, POSE_PROFILE) if profile == POSE_PROFILE else (profile,)
    if node is not None and (not isinstance(node, str) or not any(preferred(db, node, p) for p in choices)):
        raise ValueError
    db.execute("""
        UPDATE luma_ai.schedules SET mode=%s,start_hour=%s,end_hour=%s,
            node=CASE WHEN %s THEN %s::uuid ELSE node END,sample=%s WHERE profile=%s
    """, (mode, start, end, "node" in data, node, sample, profile))


def disk_busy():
    return (io_pressure() or 0) >= IO_LIMIT


def io_pressure():
    # Linux PSI. Hosts without PSI have no disk reading.
    try:
        with open(os.getenv("LUMA_IO_PRESSURE", "/proc/pressure/io"), encoding="ascii") as stats:
            for line in stats:
                if line.startswith("some "):
                    return float(dict(field.split("=") for field in line.split()[1:])["avg10"])
    except (OSError, ValueError, KeyError):
        return None


def admit(db, device, payload, profile, *, probe=False):
    if not probe and not available(db):
        return dict(state="disabled")
    backend = payload.get("backend", "other")
    extensions = payload.get("extensions")
    pressure = payload.get("pressure", "")
    if (payload.get("profile") != profile or backend not in ("mac", "cpu", "cuda", "other")
            or (profile == FACE_PROFILE and (backend not in ("mac", "cuda")
                                            or extensions is None or "surface" in payload))
            or (profile in POSE_PROFILES and backend != ("cuda" if profile in CUDA_POSES else "mac")
                and (profile != POSE_V4 or backend != "mac"))
            or pressure not in ("", "battery", "game", "foreground", "editing", "manual")
            or (extensions is not None and not valid_extensions(profile, extensions))):
        # Invalidate only this module's previous capability report.
        report(db, device, profile)
        return dict(state="incompatible")
    report(db, device, profile, backend, extensions, pressure,
           surface=profile == POSE_V4 and payload.get("surface") is True)
    rule = read(db, policy_profile(profile), dispatch=not probe, worker=device)
    if rule["paused"] or pressure in STOP:
        return dict(state="paused")
    delay = {"eco": 2, "balanced": .25, "full": 0}[rule["mode"]]
    decision = dict(delay=3 if pressure == "foreground" else delay)
    if "batch" in payload and not probe:
        # read(dispatch=True) holds the shared module's schedule row until
        # all successful leases have been charged to the sample.
        size = payload["batch"]
        if (not pressure and backend in ("cuda", "mac") and profile in AUTOMATIC
                and rule["mode"] in ("balanced", "full")):
            if payload.get("pipeline") == 16:
                size = decision["pipeline"] = 16 if rule["mode"] == "full" else 4
            decision["batch"] = min(size, rule["sample"] or size)
        else:
            decision["batch"] = 1
    if not rule["node"] and pressure == "foreground" and backend == "mac":
        # Let an idle peer take only the formats it can actually decode.
        # Explicit targets remain authoritative in candidates().
        peers = [n for n in nodes(db, profile) if n["id"] != str(device) and n["online"]
                 and n["compatible"] and not n["pressure"]]
        if peers:
            decision["reserved"] = sorted({ext for n in peers for ext in n["extensions"] or []}) \
                if all(n["extensions"] for n in peers) else []
    if rule["node"] and rule["node"] != device:
        # A manual assignment reserves only formats the chosen node can read.
        pinned = preferred(db, rule["node"], profile)
        if pinned and not pinned[1] and not db.execute("""
            SELECT 1 FROM luma_ai.jobs WHERE device=%s AND expires>now() LIMIT 1
        """, (rule["node"],)).fetchone():
            # Empty means all formats reserved for automatic jobs. The
            # caller may still have work explicitly assigned to this device.
            decision["reserved"] = pinned[0] or []
    return decision


def prioritize(db, profile):
    # Re-evaluate at each explicit enrollment. Keep this work off the rating
    # path and make dispatch an ordered index scan, including large backlogs.
    db.execute(f"""
        WITH ranked AS (
            SELECT j.frame, CASE
              WHEN j.added < now() - interval '7 days' THEN 3
              WHEN j.added > s.enrolled AND j.added > now() - interval '1 day' THEN 2
              WHEN EXISTS (
                  SELECT FROM public.rating_events r WHERE r.active AND r.field='rating'
                  AND r.photo=split_part(j.frame,'.',1)
                  AND jsonb_path_exists(r.edit->'after'->'choices', '$.* ? (@ > 0)')
              ) THEN 1 ELSE 0 END AS score
            FROM luma_ai.jobs j JOIN luma_ai.schedules s USING(profile)
            WHERE j.profile=%s AND j.{RESULT[profile]} IS NULL AND NOT j.focus
        )
        UPDATE luma_ai.jobs j SET priority=r.score FROM ranked r
        WHERE j.profile=%s AND j.frame=r.frame AND j.priority<>r.score
    """, (profile, profile))
