"""Explicit NAS analysis batches. All worker calls use the device transaction."""
import argparse
import base64
import json
import os
import time
import uuid

from ai_paths import folded, parents
import ingest
import job_results
from job_input import PendingTransfer, source
from job_results import SEMANTIC_INPUTS, SEMANTIC_DELTA, REVISION, VECTOR
from job_results import SEMANTIC_TABLES, SEMANTIC_DELTAS, SEMANTIC_REVISIONS, VECTORS, GEMMA_PROFILE
from job_results import POSE_V2, POSE_V3, POSE_V4, POSE_PROFILES, policy_profile
from job_results import FACE_PROFILE, validate_guide
from job_results import PROFILE, POSE_PROFILE, POSE_FORMATS, WORKER_FORMATS, PROFILES, RESULT, encode, validate_pose
import mirror
import protection
from query_cpu import consistent_metadata
import scheduler
import surface_store
from server import database


# A copy reviewed for one module is not automatically in scope for another.
INPUTS = {**SEMANTIC_TABLES, **dict.fromkeys(POSE_PROFILES, "luma_ai.pose_inputs"),
          FACE_PROFILE: "luma_ai.face_inputs"}

MAX_ATTEMPTS = 3
# A first Windows request still needs the reviewed v1 row as its permission
# anchor. This is a routing reason with zero attempts, never a failed job.
WINDOWS_ONLY = "windows-only"


def queued(profile):
    """Select the actual scheduled row for each frame in the module."""
    if profile != POSE_PROFILE:
        return "j.profile=%s"
    return f"""((j.profile=%s AND j.reason IS DISTINCT FROM '{WINDOWS_ONLY}')
        OR (j.profile='{POSE_V4}' AND EXISTS (
            SELECT 1 FROM luma_ai.jobs base WHERE base.profile='{POSE_PROFILE}'
            AND base.frame=j.frame AND base.reason='{WINDOWS_ONLY}')))"""


def retryable(profile):
    return f"{RESULT[profile]} IS NULL AND attempts>={MAX_ATTEMPTS} AND (expires IS NULL OR expires<=now())"


def state_sql(db, profile=PROFILE, *, dispatch=False):
    held = "WHEN j.held THEN 'held'" if dispatch or scheduler.available(db) else ""
    failure = f"WHEN j.attempts>={MAX_ATTEMPTS} THEN " + ("'failed'" if dispatch else "j.reason")
    completed = "'completed'"
    if profile in (POSE_PROFILE, POSE_V4) and surface_store.installed(db):
        mesh = surface_store.progress_sql("failed" if dispatch else "mesh")
        completed = f"""coalesce((SELECT CASE {mesh} END FROM luma_ai.surface_cameras c
            WHERE c.frame=j.frame AND c.profile=j.profile),'completed')"""
    return f"""CASE WHEN j.{RESULT[profile]} IS NOT NULL AND NOT j.rerun THEN {completed}
                    WHEN j.expires>now() THEN 'active'
                    {held + " " + failure if dispatch else failure + " " + held} ELSE 'waiting' END"""


def snapshot_current(db):
    _, token = protection.head(db)
    return bool(db.execute("SELECT to_regclass('luma_ai.jobs')").fetchone()[0] and
                db.execute("SELECT 1 FROM luma_ai.approval WHERE token=%s", (token,)).fetchone())


def approvals(db):
    # A pre-scheduler approval belongs to an older encoder. Require an
    # explicit enrollment of this profile, also after every full clear.
    if not snapshot_current(db) or not scheduler.available(db):
        return set()
    return {p for p, in db.execute("""
        SELECT profile FROM luma_ai.schedules s WHERE (to_jsonb(s)->>'approved_epoch')::bigint >= (
            SELECT coalesce(max(epoch),0) FROM public.ai_policy WHERE clearing IS NOT NULL)
    """)}


def approved(db, profile=PROFILE):
    return profile in PROFILES.values() and profile in approvals(db)


def enabled(db, profile=PROFILE):
    return approved(db, policy_profile(profile))


def serving(db, profile):
    """Workers can prepare the next release while the old reader stays live."""
    authorized = approvals(db)
    previous = job_results.previous_gemma()
    return profile == GEMMA_PROFILE and profile in authorized and not (previous and previous[0] in authorized)


def promote_gemma(db):
    """Publish only a complete build under the same locks as permission changes.

    The prior deployment continues querying its own revision throughout staging.
    Revoking its schedule and exposing the new one share a single transaction.
    """
    previous = job_results.previous_gemma()
    if not previous:
        return dict(state="unchanged")
    prior, suffix = previous
    protection.head(db, writing=True)
    authorized = approvals(db)
    if GEMMA_PROFILE not in authorized:
        return dict(state="disabled")
    if prior not in authorized:
        return dict(state="unchanged")
    db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
    # Validate every (copy, revision, frame), including work that entered
    # the previous index after preparation started. Counts alone are unsafe.
    # A held and cleared frame is not part of the required coverage.
    missing = db.execute(f"""
        WITH required AS (
            SELECT i.location,i.revision,i.frame FROM luma_ai.inputs_{suffix} i
            JOIN luma_ai.jobs j ON j.frame=i.frame AND j.profile=%s
            WHERE NOT j.held OR j.vector IS NOT NULL
            UNION ALL
            SELECT i.location,i.revision,i.frame FROM {SEMANTIC_INPUTS} i
            LEFT JOIN luma_ai.jobs j ON j.frame=i.frame AND j.profile=%s
            WHERE j.held IS NOT TRUE OR j.vector IS NOT NULL
        ), ready AS ({visible(GEMMA_PROFILE)})
        SELECT 1 FROM required r WHERE NOT EXISTS (
            SELECT FROM ready v WHERE (v.location,v.revision,v.frame)=(r.location,r.revision,r.frame)
        ) LIMIT 1
    """, (prior, GEMMA_PROFILE)).fetchone()
    if missing:
        return dict(state="incomplete")
    scheduler.remove_semantic_data(db, [prior], ["_" + suffix])
    return dict(state="activated", profile=GEMMA_PROFILE)


def cleared_semantic_queue(db, profile):
    # Old workers and CLI scripts expect an empty queue after a full clear.
    return profile == PROFILE and snapshot_current(db) and scheduler.available(db) and bool(
        db.execute("SELECT 1 FROM luma_ai.schedules WHERE profile=%s", (profile,)).fetchone())


def stores(db):
    for profile in PROFILES.values():
        table = INPUTS[profile]
        if db.execute("SELECT to_regclass(%s)", (table,)).fetchone()[0]:
            yield profile, table


def install(db, profile=PROFILE):
    if profile == GEMMA_PROFILE:
        job_results.previous_gemma()  # Reject a storage alias before creating or modifying either index.
    # Serialize schema upgrades with old workers still reporting capabilities.
    _, token = protection.head(db, writing=True)
    # Pose uses the versioned input table as its empty schema template.
    template = PROFILE if profile == POSE_PROFILE else profile
    inputs = INPUTS[template]
    revision = "face" if profile == FACE_PROFILE else SEMANTIC_REVISIONS[template]
    db.execute(f"""
        CREATE TABLE IF NOT EXISTS luma_ai.approval(
            singleton boolean PRIMARY KEY CHECK(singleton), token uuid NOT NULL);
        CREATE TABLE IF NOT EXISTS {inputs}(
            location text PRIMARY KEY, parents text[] NOT NULL, revision bigint NOT NULL, frame text NOT NULL);
        CREATE INDEX IF NOT EXISTS input_frames_{revision} ON {inputs}(frame);
        CREATE TABLE IF NOT EXISTS luma_ai.jobs(
            profile text, frame text, device uuid, location text, revision bigint, epoch bigint,
            lease uuid UNIQUE, expires timestamptz, attempts int NOT NULL DEFAULT 0,
            reason text, vector bytea, PRIMARY KEY(profile,frame));
    """)
    if profile == FACE_PROFILE:
        db.execute("ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS faces bytea")
        revision = "face_v2"  # The old partial index only covers retired v1 jobs.
    elif profile == POSE_PROFILE:
        db.execute("ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS pose bytea")
        db.execute(f"CREATE TABLE IF NOT EXISTS luma_ai.pose_inputs (LIKE {SEMANTIC_INPUTS} INCLUDING ALL)")
        surface_store.install(db)
    else:
        mirror.install(db, profile)
    db.execute(f"""
        CREATE INDEX IF NOT EXISTS pending_jobs_{revision} ON luma_ai.jobs(profile,expires)
            WHERE profile='{template}' AND {RESULT[template]} IS NULL AND attempts<{MAX_ATTEMPTS}
    """)
    scheduler.install(db, profile, MAX_ATTEMPTS)
    db.execute("INSERT INTO luma_ai.approval VALUES(true,%s) ON CONFLICT DO NOTHING", (token,))
    if not enabled(db, profile):
        raise RuntimeError("Analysis snapshot does not match core permissions. Keep it quarantined.")


def reconcile(db, previous, blocked, clearing):
    # The caller holds the exclusive policy lock. An unrelated restored AI
    # archive cannot be re-authorized by applying a later policy delta to it.
    _, token = protection.head(db)
    changed = db.execute("""
        UPDATE luma_ai.approval SET token=%s
        WHERE token=(SELECT token FROM public.ai_policy WHERE epoch=%s)
    """, (token, previous)).rowcount
    if not changed:
        return
    import rated_jobs
    rated_jobs.reconcile(db, blocked, clearing)
    if clearing:
        db.execute("DELETE FROM luma_ai.jobs")
        # Full administrative erasure invalidates even opaque detector keys.
        # Keep the decisions for review, without silently restoring old bindings.
        if db.execute("SELECT to_regclass('luma_ai.face_links')").fetchone()[0]:
            db.execute("UPDATE luma_ai.face_members SET tag=NULL WHERE slot IS NULL")
        surface_store.discard_stale(db, clear=True)
        for _, inputs in stores(db):
            db.execute(f"DELETE FROM {inputs}")
        # A user-requested full erasure also covers the retired tables.
        for table in (*SEMANTIC_DELTAS.values(), "luma_ai.inputs", "luma_ai.delta"):
            if db.execute("SELECT to_regclass(%s)", (table,)).fetchone()[0]:
                db.execute(f"DELETE FROM {table}")
        return
    # No descriptor may return after the final permitted copy was
    # withdrawn. Other verified copies need not have been scheduled.
    for profile, inputs in stores(db):
        if profile == FACE_PROFILE:
            if not db.execute("SELECT to_regclass('luma_ai.face_links')").fetchone()[0]:
                continue
        elif profile != GEMMA_PROFILE:
            continue
        removed = {frame for frame, in db.execute(f"""
            DELETE FROM {inputs} i
            WHERE (%s::text IS NOT NULL AND %s=ANY(i.parents))
               OR EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=i.location
                  AND d.frame=i.frame AND d.revision=i.revision AND d.action<>'restore')
            RETURNING i.frame
        """, (blocked, folded(blocked) if blocked else None))}
        if removed:
            siblings = db.execute("""
                SELECT location,revision,photo,files FROM public.nas_groups
                WHERE state='ready' AND photo=ANY(%s::text[])
            """, ([frame.split(".")[0] for frame in removed],)).fetchall()
            matches = [item for item in eligible_inputs(db, siblings, exclusions(db)) if item[3] in removed]
            if matches:
                register_inputs(db, matches, profile)
            prune(db, profile)
    if blocked:
        for profile, inputs in stores(db):
            db.execute(f"DELETE FROM {inputs} WHERE %s=ANY(parents)", (folded(blocked),))
            prune(db, profile)
    surface_store.discard_stale(db)
    expire(db)
    db.execute("""UPDATE luma_ai.jobs SET lease=NULL,expires=NULL,location=NULL,
                       device=CASE WHEN expires IS NULL THEN device ELSE NULL END,
                       attempts=CASE WHEN expires IS NULL THEN attempts ELSE attempts-1 END
                  WHERE lease IS NOT NULL""")


def expire(db, now=None):
    """Only the final permanent deletion starts the 30 day clock."""
    if not snapshot_current(db):
        return
    cutoff = (now if now is not None else time.time()) - 30 * 86400
    for profile, inputs in stores(db):
        db.execute(f"""
            WITH expired AS (
                SELECT split_part(frame,'.',1) AS photo FROM public.ai_deletions
                WHERE action <> 'restore' GROUP BY 1
                HAVING bool_and(action='purge') AND max(purged) <= %s
            ), gone AS (
                SELECT i.frame FROM {inputs} i
                JOIN expired e ON split_part(i.frame,'.',1)=e.photo
                LEFT JOIN public.ai_deletions d ON i.location=d.location AND i.frame=d.frame
                  AND d.action<>'restore' AND d.revision=i.revision
                WHERE NOT EXISTS (SELECT FROM public.nas_groups g WHERE g.state='ready' AND g.photo=e.photo)
                GROUP BY i.frame HAVING bool_and(coalesce(d.action='purge',false))
            ), discarded AS (
                DELETE FROM {inputs} WHERE frame IN (SELECT frame FROM gone)
            )
            DELETE FROM luma_ai.jobs WHERE profile=ANY(%s::text[]) AND frame IN (SELECT frame FROM gone)
        """, (cutoff, list(POSE_PROFILES) if profile == POSE_PROFILE else [profile]))


def scanned(db):
    """Only a completed scan may establish that a copy has gone missing."""
    if not snapshot_current(db):
        return
    for profile, inputs in stores(db):
        if profile == GEMMA_PROFILE:
            mirror.reuse_copies(db)
        db.execute(f"""
            DELETE FROM {inputs} i USING public.nas_groups g
            WHERE g.location=i.location AND g.revision<>i.revision AND (
                g.state='missing' OR (g.state='ready' AND (
                  split_part(i.frame,'.',1)<>g.photo OR
                  (strpos(i.frame,'.')>0 AND NOT EXISTS (
                        SELECT FROM jsonb_array_elements(g.files) f WHERE f->>'sha256'=split_part(i.frame,'.',2)
                  )))))
            AND NOT EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=i.location
                            AND d.frame=i.frame AND d.action<>'restore' AND d.revision=i.revision)
        """)
        prune(db, profile)
    surface_store.discard_stale(db)


def prune(db, profile=PROFILE):
    if profile == POSE_PROFILE:
        db.execute("""DELETE FROM luma_ai.jobs j WHERE profile=ANY(%s::text[]) AND NOT EXISTS
                      (SELECT 1 FROM luma_ai.pose_inputs i WHERE i.frame=j.frame)""", (list(POSE_PROFILES[1:]),))
    missing = f"j.profile=%s AND NOT EXISTS (SELECT 1 FROM {INPUTS[profile]} i WHERE i.frame=j.frame)"
    if scheduler.available(db):
        # Preserve a user's hold across a temporary disappearance or move.
        # Without a permitted input, discard any derived data and lease.
        db.execute(f"""
            UPDATE luma_ai.jobs j SET {RESULT[profile]}=NULL, device=NULL, location=NULL, revision=NULL,
                epoch=NULL, lease=NULL, expires=NULL, attempts=0, reason=NULL, started=NULL,
                seconds=NULL, transferred=0, input_bytes=0, focus=false, target=NULL
            WHERE held AND ({RESULT[profile]} IS NOT NULL OR device IS NOT NULL OR started IS NOT NULL
                OR attempts<>0 OR focus OR target IS NOT NULL OR reason=%s) AND """ + missing, (WINDOWS_ONLY, profile))
        missing += " AND NOT held"
    db.execute("DELETE FROM luma_ai.jobs j WHERE " + missing, (profile,))


def changed(profile):
    return f"""
        SELECT g.location,g.revision,g.photo,g.files FROM public.nas_groups g
        LEFT JOIN {INPUTS[profile]} i USING(location)
        WHERE state='ready' AND g.revision IS DISTINCT FROM i.revision
    """


def exclusions(db):
    return {folded(f) for f, in db.execute("SELECT folder FROM public.nas_exclusions WHERE ai")}


def eligible_inputs(db, rows, blocked):
    removed = protection.removed(db, [r[0] for r in rows])
    allowed = []
    for location, revision, photo, files in rows:
        folders = parents(location)
        if not blocked.isdisjoint(folders) or any(f.get("aiExcluded") for f in files):
            continue
        frame = protection.frame(photo, files)
        if (location, frame) not in removed:
            allowed.append((location, folders, revision, frame))
    return allowed


def register_inputs(db, allowed, profile=PROFILE):
    # Replaying an enrollment must not publish a spurious mirror delta.
    with db.cursor() as cur:
        cur.executemany(f"""
            INSERT INTO {INPUTS[profile]} AS i VALUES(%s,%s,%s,%s)
            ON CONFLICT(location) DO UPDATE SET revision=excluded.revision,frame=excluded.frame
            WHERE i.revision <> excluded.revision OR i.frame <> excluded.frame
        """, allowed)
    return [row[3] for row in allowed]


def prioritize_inputs(db, inputs, profile):
    """Enroll only the reviewed inputs, preserving all prior job state."""
    frames = register_inputs(db, inputs, profile)
    priority = scheduler.SINGLE_SHOT if len(frames) == 1 else 2
    db.execute(f"""
        INSERT INTO luma_ai.jobs AS j(profile,frame,priority,focus)
        SELECT DISTINCT %s,frame,{priority},true FROM unnest(%s::text[]) frame ORDER BY frame
        ON CONFLICT (profile,frame) DO UPDATE SET focus=true,rated=false,priority=greatest(j.priority,excluded.priority)
        WHERE NOT j.focus OR j.rated OR j.priority<excluded.priority
    """, (profile, frames))


def backfill_paused(db):
    return db.execute("SELECT backfill_paused FROM luma_ai.rated_queue").fetchone()[0]


def backfill_only():
    # Manual and rated requests can share this frame without inheriting
    # the lower priority request's pause.
    import rated_jobs
    return f"""(j.backfill AND NOT j.early AND NOT j.rerun AND NOT j.focus AND j.target IS NULL
        AND NOT (j.rated AND coalesce({rated_jobs.positive("split_part(j.frame,'.',1)")},false)))"""


def backfill_inputs(db, rows):
    """Only verified, permitted, worker-readable originals can create a Gemma request."""
    import rated_jobs
    supported = [row for row in rows if rated_jobs.frame_format(row[2], row[3]) in WORKER_FORMATS]
    allowed = eligible_inputs(db, supported, exclusions(db))
    frames = register_inputs(db, sorted(allowed), GEMMA_PROFILE)
    if frames:
        return db.execute("""
            INSERT INTO luma_ai.jobs AS j(profile,frame,priority,backfill)
            SELECT DISTINCT %s,frame,-3,true FROM unnest(%s::text[]) frame ORDER BY frame
            ON CONFLICT(profile,frame) DO UPDATE SET backfill=true
            WHERE j.rated AND NOT j.backfill AND j.vector IS NULL
        """, (GEMMA_PROFILE, frames)).rowcount
    return 0


def backfill_verified(db, location):
    # Publication is already durable. A concurrent policy change, replacement
    # or deletion must be rechecked before registering this copy.
    if not approved(db) or backfill_paused(db) or scheduler.read(db, GEMMA_PROFILE, enrolling=True)["paused"]:
        return
    if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
        return
    rows = db.execute(changed(GEMMA_PROFILE) + " AND g.location=%s FOR SHARE OF g", (location,)).fetchall()
    if rows:
        backfill_inputs(db, rows)


def auto_enqueue():
    # A completed scan already pruned invalid inputs. Publish only changes,
    # releasing the policy and inventory locks between batches. Never install
    # a profile, refresh consent or reset an existing job in the background.
    with database() as db:
        after = 0
        while True:
            if not approved(db):
                return "uninitialized"
            if backfill_paused(db):
                return "manual"
            rule = scheduler.read(db, PROFILE, enrolling=True)
            if rule["paused"]:
                return rule["reason"]
            db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
            if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
                return "offline"
            rows = db.execute(changed(PROFILE) + " AND g.revision>%s ORDER BY g.revision LIMIT 1000", (after,)).fetchall()
            if not rows:
                break
            backfill_inputs(db, rows)
            if len(rows) < 1000:
                break
            after = rows[-1][1]
            db.commit()
        # The rating queue may have registered the very same revisions
        # first. Record the independent request without issuing another job.
        db.execute(f"""
            UPDATE luma_ai.jobs AS j SET backfill=true
            WHERE j.profile=%s AND j.rated AND NOT j.backfill AND j.vector IS NULL
              AND EXISTS (SELECT FROM {INPUTS[PROFILE]} i JOIN public.nas_groups g
                  ON g.location=i.location AND g.revision=i.revision AND g.state='ready'
                  WHERE i.frame=j.frame)
        """, (PROFILE,))
        return "ok"


def enqueue(db, profile=PROFILE):
    protection.head(db)
    db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
    blocked = exclusions(db)
    with db.cursor(name="inventory") as inventory:
        inventory.execute(changed(profile))
        while rows := inventory.fetchmany(1000):
            register_inputs(db, eligible_inputs(db, rows, blocked), profile)
    prune(db, profile)
    db.execute(f"""INSERT INTO luma_ai.jobs AS j(profile,frame)
                  SELECT DISTINCT %s,frame FROM {INPUTS[profile]}
                  ON CONFLICT(profile,frame) DO UPDATE SET rated=false WHERE j.rated""", (profile,))
    scheduler.prioritize(db, profile)


def current(profile):
    return f"""
        FROM luma_ai.jobs j JOIN {INPUTS[profile]} i USING(frame)
        JOIN public.nas_groups g ON g.location=i.location AND g.revision=i.revision AND g.state='ready'
    """


CURRENT = current(PROFILE)

# Use only within the caller's policy-locked transaction. A replacement or
# missing original invalidates the association even without a policy change.
def visible(profile):
    size = VECTORS[profile].size
    return ("SELECT i.location,i.revision,j.frame,j.profile,j.vector " + current(profile)
            + f" WHERE j.profile='{profile}' AND octet_length(j.vector)={size}")


VISIBLE = visible(PROFILE)


def status(db, profile=PROFILE):
    states = dict(db.execute(f"""
        SELECT state,count(*) FROM (
            SELECT DISTINCT j.frame,{state_sql(db, profile)} AS state
        """ + current(profile) + " WHERE " + queued(profile) + ") s GROUP BY state", (profile,)))
    return dict(profile=profile, waiting=states.pop("waiting", 0), active=states.pop("active", 0),
                completed=states.pop("completed", 0), held=states.pop("held", 0), failures=states)


def retry(db, profile=PROFILE):
    if profile == POSE_PROFILE:
        surface_store.retry_missing(db, "SELECT j.frame " + current(profile) + " WHERE " + queued(profile), (profile,))
    db.execute("""
        UPDATE luma_ai.jobs AS j SET attempts=0,reason=NULL,lease=NULL,expires=NULL,rated=false
        WHERE """ + queued(profile) + " AND " + retryable(profile), (profile,))


def update_scope(db, action, frames, params):
    target = " WHERE profile=%s AND frame IN (" + frames + ")"
    profile = params[0]
    args = (profile, *params)
    scheduled = " WHERE " + queued(profile) + " AND j.frame IN (" + frames + ")"
    if profile == POSE_PROFILE and action in ("clear", "rebuild", "retry"):
        # Keep the non-dispatched permission row in sync with its Windows job.
        failed = (f" AND frame IN (SELECT frame FROM luma_ai.jobs WHERE profile='{POSE_V4}'"
                  + " AND " + retryable(profile) + ")") if action == "retry" else ""
        db.execute("UPDATE luma_ai.jobs SET held=%s" + target + " AND reason=%s" + failed,
                   (action == "clear", *args, WINDOWS_ONLY))
    if action in ("focus", "unfocus"):
        db.execute("UPDATE luma_ai.jobs AS j SET focus=%s" + scheduled, (action == "focus", *args))
    elif action in ("hold", "resume"):
        db.execute("UPDATE luma_ai.jobs SET held=%s" + target, (action == "hold", *args))
        if profile == POSE_PROFILE:
            for variant in POSE_PROFILES[1:]:
                db.execute("UPDATE luma_ai.jobs SET held=%s" + target, (action == "hold", variant, *params))
    elif action == "retry":
        if profile == POSE_PROFILE:
            surface_store.retry_missing(db, frames, params)
        db.execute("UPDATE luma_ai.jobs AS j SET attempts=0,reason=NULL,lease=NULL,expires=NULL,held=false,rated=false"
                   + scheduled + " AND " + retryable(profile), args)
    elif action in ("rebuild", "clear"):
        # Explicit scope actions apply to the entire selected frame, including
        # independently published Mac views, even while Windows is still queued.
        if profile == POSE_PROFILE and surface_store.installed(db):
            db.execute("DELETE FROM luma_ai.surface_views WHERE frame IN (" + frames + ")", params)
        affected = db.execute(f"""
            UPDATE luma_ai.jobs AS j SET {RESULT[profile]}=NULL,lease=NULL,expires=NULL,device=NULL,started=NULL,
              seconds=NULL,location=NULL,revision=NULL,epoch=NULL,transferred=0,input_bytes=0,
              attempts=0,reason=%s,held=%s,rated=false,rerun=false,archived=false
        """ + scheduled, ("cleared" if action == "clear" else None, action == "clear", *args)).rowcount
        if profile == POSE_PROFILE:
            for variant in POSE_PROFILES[1:]:
                db.execute("DELETE FROM luma_ai.jobs AS j" + target + " AND NOT " + queued(profile),
                           (variant, *params, profile))
        if affected and profile in SEMANTIC_TABLES:
            db.execute(f"""UPDATE {SEMANTIC_DELTAS[profile]} SET seq=DEFAULT WHERE location IN (
                SELECT location FROM {SEMANTIC_TABLES[profile]} WHERE frame IN (""" + frames + "))", params)
        if affected and action == "clear":
            # Prevent restoring a pre-clear AI snapshot against the new core.
            previous = protection.epoch(db)
            if profile == GEMMA_PROFILE:
                # A returning Mac must discard pre-clear vectors even after
                # the queue was resumed while the Mac was disconnected.
                db.execute("""
                    INSERT INTO public.ai_gemma_invalidations(frame,epoch)
                    SELECT DISTINCT frame,%s FROM (""" + frames + """) cleared
                    ON CONFLICT(frame) DO UPDATE SET epoch=excluded.epoch
                """, (previous + 1, *params))
            protection.advance(db, previous)
        return affected
    else:
        raise ValueError


def check(db, device, payload):
    # Credential and scheduler preflight only. No model, capability or lease.
    profile = payload.get("profile")
    if policy_profile(profile) not in PROFILES.values() or (profile == GEMMA_PROFILE and not consistent_metadata(payload)):
        return dict(state="incompatible")
    if not enabled(db, profile) or not scheduler.available(db):
        return dict(state="disabled")
    return dict(state="paused" if scheduler.read(db, policy_profile(profile), worker=device)["paused"] else "ready")


def skipped_revisions(payload):
    # A worker can only narrow this request. Never persist a local exclusion
    # or filter by frame, since a second copy may be accessible.
    skip = payload.get("skip", [])
    if isinstance(skip, list) and len(skip) <= 512 and all(type(r) is int and 0 < r < 2**63 for r in skip):
        return skip


def demand(db, device, payload, *, offer=None):
    skip = skipped_revisions(payload)
    items = scheduler.capabilities({k: v for k, v in payload.items() if k != "skip"})
    if items is None or skip is None or (skip and any(item["backend"] != "mac" for item in items.values())):
        return dict(state="incompatible")
    approved_modules = approvals(db)
    if not approved_modules or not scheduler.scoped_reports(db):
        return dict(state="disabled")
    active = {p: items[p] for p in scheduler.AUTOMATIC if p in items and policy_profile(p) in approved_modules}
    # Removing a model, stopping or failing warmup must withdraw its heartbeat
    # immediately. Leave Vision and other legacy reports untouched.
    withdrawn = [p for p in scheduler.AUTOMATIC if p not in active]
    if withdrawn:
        db.execute("DELETE FROM luma_ai.capabilities WHERE device=%s AND profile=ANY(%s::text[])",
                   (device, withdrawn))
    if not active:
        return dict(state="disabled" if items else "paused")
    reports = {p: scheduler.admit(db, device, item, p, probe=True) for p, item in active.items()}
    idle = "paused"
    choices = {}
    for profile, result in reports.items():
        if "state" in result:
            continue
        idle = "waiting"
        item = active[profile]
        reserved = result.get("reserved")
        if surface_offer(profile, item, reserved, offer):
            return dict(state="ready", profile=profile, surface=True)
        rows = candidates(db, profile, device, item["extensions"], reserved, probe=True,
                          surface=item.get("surface") is True, skip=skip)
        if rows:
            choices[profile] = rows[0]
    if choices:
        import rated_jobs
        prior = db.execute("""
            SELECT profile FROM luma_ai.capabilities WHERE device=%s AND last_claim IS NOT NULL
            ORDER BY last_claim DESC LIMIT 1
        """, (device,)).fetchone() if len(choices) > 1 else None
        return dict(state="ready", profile=rated_jobs.choose(choices, prior[0] if prior else None), surface=False)
    return dict(state=idle)


def surface_offer(profile, payload, reserved, offer):
    if offer and profile == POSE_V4 and payload.get("surface") is True:
        extensions = payload["extensions"]
        if reserved is None:
            return offer(extensions)
        # The live relay alone knows whether this request names the worker.
        return offer(dict(target=extensions, automatic=[e for e in extensions if reserved and e not in reserved]))
    return False


def manual_request(profile):
    """SQL for the shared job row j. Priority alone never grants an exception."""
    if profile == PROFILE:  # Legacy unattended scan also creates non-rated rows.
        return "(j.early OR j.rerun OR (NOT j.rated AND (j.focus OR j.target IS NOT NULL)))"
    return "(j.early OR j.rerun OR NOT j.rated)"


def candidates(db, profile, device, extensions, reserved, *, probe, skip, limit=1, surface=False, repair=False, pipeline=False):
    """One ordered pass, one eligible copy per frame. Only a claim locks rows."""
    # Check both demand and the final claim. A worker may have loaded its
    # model while another client resumed browsing.
    manual_only = scheduler.selection_wait(db, claim=not probe) > 0
    if manual_only and repair:
        return []
    # An orphaned upgrade cannot authorize work on its own.
    completed = "AND base.pose IS NOT NULL" if profile == POSE_V2 else ""
    prerequisite = f"""AND EXISTS (
        SELECT 1 FROM luma_ai.jobs base WHERE base.profile='{POSE_PROFILE}'
        AND base.frame=j.frame {completed} AND NOT base.held
    )""" if profile in POSE_PROFILES[1:] else ""
    if profile == POSE_PROFILE:
        prerequisite = f"AND j.reason IS DISTINCT FROM '{WINDOWS_ONLY}'"
    if profile == GEMMA_PROFILE and (backfill_paused(db) or db.execute(
            "SELECT 1 FROM public.mac_cursors WHERE exchanging_until>now() LIMIT 1").fetchone()):
        prerequisite += " AND NOT " + backfill_only()
    manual = "false" if repair else manual_request(profile)
    if manual_only:
        prerequisite += " AND " + manual
    has_surfaces = profile == POSE_V4 and surface_store.installed(db)
    copy_check = ""
    if has_surfaces:
        # A Mac-only publication is not consent to send that copy to any worker.
        copy_check = """ AND NOT EXISTS (
            SELECT 1 FROM luma_ai.surface_views v WHERE v.origin='mac'
            AND (v.revision=i.revision OR (j.rated AND v.frame=j.frame))
        )"""
    # A committed clear, undo or conflict must take effect before the next
    # lease even if the background enrollment cursor has not caught up.
    import rated_jobs
    copy_check += f" AND (NOT j.rated OR j.backfill OR j.early OR j.rerun OR {rated_jobs.positive('g.photo')})"
    fields = (f"j.focus,j.priority,j.added,NOT {manual}" if probe else
              f"j.frame,chosen.location,chosen.revision,(j.rated AND NOT j.early AND NOT j.focus AND j.target IS NULL),({manual})")
    if pipeline:
        fields += ",j.focus,j.early,j.rerun,j.priority,j.target"
    lock = "" if probe else " FOR UPDATE OF j SKIP LOCKED"
    pending = f"(j.{RESULT[profile]} IS NULL OR j.rerun) AND j.attempts<{MAX_ATTEMPTS}"
    cameras = ""
    if repair:
        # Separate indexed pass: leave the normal dispatch index usable
        # even when almost every SAM pose has already been computed.
        cameras = "JOIN luma_ai.surface_cameras c ON c.profile=j.profile AND c.frame=j.frame"
        # A partial set belongs to its original revision. A repair must not
        # silently change the copy or adopt an independent Mac publication.
        pending = "c.stage='pending' AND j.pose IS NOT NULL"
        copy_check += f""" AND {rated_jobs.positive("g.photo")}
            AND NOT EXISTS (SELECT FROM luma_ai.surface_views v WHERE v.frame=j.frame
                AND (v.origin='mac' OR i.revision IS DISTINCT FROM j.revision))"""
        if probe:
            fields = "false,-1,j.added,true"
    # The model is a server-owned identifier (RESULT / INPUTS). A literal
    # keeps the partial dispatch index usable with prepared statements.
    rows = db.execute(f"""
        SELECT {fields} FROM luma_ai.jobs j {cameras}
        JOIN LATERAL (
            SELECT i.location,i.revision FROM {INPUTS[profile]} i
            JOIN public.nas_groups g ON g.location=i.location AND g.revision=i.revision AND g.state='ready'
            WHERE i.frame=j.frame AND i.revision<>ALL(%s::bigint[]) {copy_check}
              AND ((%s::text[] IS NULL AND (j.target IS NOT NULL OR %s::text[] IS NULL)) OR EXISTS (
                  SELECT FROM jsonb_array_elements(g.files) f
                  WHERE f->>'sha256'=split_part(j.frame,'.',-1)
                    AND (%s::text[] IS NULL OR lower(split_part(f->>'path','.',-1))=ANY(%s::text[]))
                    AND (j.target IS NOT NULL OR %s::text[] IS NULL OR lower(split_part(f->>'path','.',-1))<>ALL(%s::text[]))
              ))
            ORDER BY (j.location IS NOT DISTINCT FROM i.location),i.location
            LIMIT 1
        ) chosen ON true
        WHERE j.profile='{profile}' AND {pending}
          AND (j.expires IS NULL OR j.expires<=now())
          AND (SELECT online FROM public.nas_volume)
          AND (j.target IS NULL OR j.target=%s)
          AND (j.target IS NOT NULL OR %s::text[] IS NULL OR cardinality(%s::text[])>0)
          AND NOT j.held {prerequisite}
          AND NOT EXISTS(SELECT FROM luma_ai.task_pauses p
                         WHERE p.queue='{scheduler.task_queue(profile)}' AND p.frame=j.frame)
        ORDER BY j.focus DESC,j.early DESC,j.priority DESC,j.added,j.frame
        LIMIT %s
    """ + lock, (skip, extensions, reserved, extensions, extensions, reserved, reserved,
                 device, reserved, reserved, limit)).fetchall()
    if not rows and surface and has_surfaces:
        return candidates(db, profile, device, extensions, reserved, probe=probe, skip=skip, repair=True, pipeline=pipeline)
    return rows


def claim(db, device, payload, *, offer=None):
    batch = payload.get("batch")
    requested = payload.get("profile")
    skip = skipped_revisions(payload)
    if (skip is None or (skip and (payload.get("backend") != "mac" or payload.get("direct") != "smb-v1"))
            or ("pipeline" in payload and (batch != 4 or type(payload["pipeline"]) is not int
                                          or payload["pipeline"] != 16))
            or ("batch" in payload and (type(batch) != int or not 2 <= batch <= 4))
            or ("direct" in payload and payload["direct"] != "smb-v1")
            or (("batch" in payload or "direct" in payload) and requested not in scheduler.AUTOMATIC)):
        return dict(state="incompatible")
    if (not isinstance(requested, str) or requested not in RESULT
            or (requested == GEMMA_PROFILE and not consistent_metadata(payload))):
        return dict(state="incompatible")
    profile = requested
    if not enabled(db, profile):
        return dict(state="waiting" if cleared_semantic_queue(db, profile) else "disabled")
    if (profile in POSE_PROFILES or profile == GEMMA_PROFILE) and payload.get("extensions") is None:
        payload = dict(payload, extensions=list(POSE_FORMATS))
    extensions = payload.get("extensions")
    decision = scheduler.admit(db, device, payload, profile)
    if "state" in decision:
        return decision
    reserved = decision.pop("reserved", None)
    if surface_offer(profile, payload, reserved, offer):
        return dict(state="waiting", surface=True)
    limit = decision.pop("batch", 1)
    window = decision.pop("pipeline", None)
    surface = payload.get("surface") is True and profile == POSE_V4
    rows = candidates(db, profile, device, extensions, reserved, probe=False, skip=skip, limit=limit,
                      surface=surface, pipeline=bool(window))
    if not rows:
        return dict(state="waiting")
    epoch = protection.epoch(db)
    capture = surface and surface_store.installed(db)
    direct = payload.get("direct") == "smb-v1"
    leases = []
    for row in rows:
        frame, location, revision, automatic, manual = row[:5]
        # Never merge priority classes, manual/automatic work, or destinations.
        # Early requests, explicit single shots and reruns get a turn of their own.
        if window:
            if row[4:] != rows[0][4:]:
                break
            focus, early, rerun, priority, _ = row[5:]
            single = early or rerun or (focus and priority == scheduler.SINGLE_SHOT)
        else:
            single = not automatic
        if leases and single:
            break
        reply = issue(db, device, profile, frame, location, revision, epoch, direct=direct, capture=capture)
        if reply["state"] == "leased":
            if window and "direct" in reply:
                # An independently granted lease can reuse previously verified
                # bytes only for this policy generation and inventory revision.
                reply["copyKey"] = f"{epoch}/{revision}"
            if manual:
                reply["manual"] = True
            reply["delay"] = 0 if leases else decision["delay"]
            leases.append(reply)
        if single or len(leases) == limit:
            break
    if not leases:
        return reply
    db.execute("UPDATE luma_ai.schedules SET sample=sample-%s WHERE profile=%s AND sample>0",
               (len(leases), policy_profile(profile)))
    db.execute("UPDATE luma_ai.capabilities SET last_claim=clock_timestamp() WHERE device=%s AND profile=%s",
               (device, profile))
    if batch is not None:
        leases[0]["batch"] = leases[1:]
        if window:
            leases[0]["pipeline"] = window
    return leases[0]


def smb_path(path):
    # Never reinterpret a POSIX filename as a drive, stream, or UNC path.
    return (all(ord(c) >= 32 and c not in '\\:*?"<>|' for c in path)
            and all(p and not p.startswith(".") and not p.endswith((" ", ".")) for p in path.split("/")))


def issue(db, device, profile, frame, location, revision, epoch, *, direct, capture):
    try:
        with source(db, location, revision, frame, epoch) as (member, _):
            size = member["size"]
    except PendingTransfer:
        return dict(state="waiting")
    except ingest.Changed:
        db.execute(f"DELETE FROM {INPUTS[profile]} WHERE location=%s AND revision=%s", (location, revision))
        return dict(state="stale")
    except OSError:
        # No confirmed inventory change. Retain coverage and prefer another copy on retry.
        attempts, = db.execute("""
            UPDATE luma_ai.jobs SET device=%s,location=%s,lease=NULL,expires=NULL,
                attempts=attempts+1,reason='read' WHERE profile=%s AND frame=%s RETURNING attempts
        """, (device, location, profile, frame)).fetchone()
        # A repair keeps the original pose, so it is outside the normal
        # retry counter. Consume its one attempt even on a failed open.
        if profile == POSE_V4 and surface_store.installed(db) and db.execute("""
            UPDATE luma_ai.surface_cameras SET stage='repair'
            WHERE profile=%s AND frame=%s AND stage='pending'
        """, (profile, frame)).rowcount:
            return dict(state="failed")
        return dict(state="failed" if attempts >= MAX_ATTEMPTS else "retry")
    lease = uuid.uuid4()
    direct = direct and smb_path(member["path"])
    db.execute("""
        UPDATE luma_ai.jobs SET device=%s,location=%s,revision=%s,epoch=%s,lease=%s,smb_lease=%s,
            started=clock_timestamp(),expires=clock_timestamp()+%s * interval '1 second',transferred=0,
            input_bytes=%s,attempts=attempts+1,reason='timeout'
        WHERE profile=%s AND frame=%s
    """, (device, location, revision, epoch, lease, lease if direct else None,
          int(os.getenv("LUMA_LEASE_SECONDS", "300")), size, profile, frame))
    reply = dict(state="leased", profile=profile, frame=frame, lease=str(lease))
    if direct:
        reply["direct"] = dict(path=member["path"], size=size)
    if capture:
        surface_store.capture(db, frame, lease)
        reply["surfaceSession"] = True
    return reply


def leased(db, device, payload, replay=None, *, smb_size=None):
    profile = payload.get("profile")
    if (profile == GEMMA_PROFILE and not consistent_metadata(payload)) or not enabled(db, profile):
        return None
    try:
        lease = uuid.UUID(payload["lease"])
    except (KeyError, ValueError, AttributeError, TypeError):
        return None
    params = (device, lease, profile, replay)
    direct = ""
    if smb_size is not None:
        # An SMB confirmation cannot replace part of an ordinary transfer.
        # Preserve exact result replays after a dropped submit response.
        direct = """AND smb_lease=lease AND input_bytes=%s AND
            ((expires IS NOT NULL AND transferred=0) OR (expires IS NULL AND transferred=input_bytes))"""
        params += (smb_size,)
    elif replay is not None and profile in scheduler.AUTOMATIC:
        # Opting into SMB adds a receipt requirement. The conventional
        # route clears it only after the complete sequential input read.
        direct = "AND smb_lease IS DISTINCT FROM lease"
    import rated_jobs
    row = db.execute(f"""
        SELECT location,revision,frame,epoch,
            (rated AND NOT early AND NOT rerun AND NOT backfill AND expires IS NOT NULL) AS rating_only
        FROM luma_ai.jobs
        WHERE device=%s AND lease=%s AND profile=%s
          AND (expires>clock_timestamp() OR (expires IS NULL AND {RESULT[profile]}=%s)) {direct} FOR UPDATE
    """, params).fetchone()
    if not row:
        return None
    if row[4] and not rated_jobs.is_rated(db, row[2]):
        # Stop at the next input block or submission. A clear is not a
        # failed attempt. Completed replays and independent requests survive.
        db.execute("""
            UPDATE luma_ai.jobs SET lease=NULL,expires=NULL,attempts=greatest(0,attempts-1)
            WHERE lease=%s
        """, (lease,))
        return None
    return row[:4]


def read(db, device, payload):
    row = leased(db, device, payload)
    offset = payload.get("offset")
    if not row or type(offset) != int or offset < 0:
        return dict(state="stale")
    try:
        with source(db, *row) as (member, fd):
            if offset >= member["size"]:
                return dict(state="stale")
            data = os.pread(fd, 2 * 1024 * 1024, offset)
    except OSError:
        return dict(state="stale")
    if not data:
        return dict(state="stale")
    # Credit contiguous bytes once. Replays and arbitrary offsets never keep a
    # lease alive. Even continuous progress has an absolute four-period limit.
    if scheduler.available(db):
        period = int(os.getenv("LUMA_LEASE_SECONDS", "300"))
        progressed = db.execute("""
            UPDATE luma_ai.jobs SET transferred=%s,
                smb_lease=CASE WHEN input_bytes=%s THEN NULL ELSE smb_lease END,
                expires=least(clock_timestamp()+%s * interval '1 second', started+%s * interval '1 second')
            WHERE lease=%s AND transferred=%s AND expires>clock_timestamp()
        """, (offset+len(data), offset+len(data), period, 4*period, payload["lease"], offset)).rowcount
        if not progressed and not leased(db, device, payload):
            return dict(state="stale")
    scheduler.heartbeat(db, device, payload["profile"])
    result = dict(state="ok", size=member["size"], digest=member["sha256"],
                  extension=member["path"].rpartition(".")[2].lower())
    if payload.get("encoding") == "binary-v1":
        return dict(result, encoding="binary-v1", data=data, offset=offset, length=len(data))
    return dict(result, data=base64.b64encode(data).decode())


def fail(db, device, payload):
    reason = payload.get("reason")
    if reason not in ("decode", "encode", "digest", "size", "interrupted"):
        return dict(state="invalid")
    source_row = leased(db, device, payload)
    if not source_row:
        return dict(state="stale")
    pressure = payload.get("pressure")
    if pressure == "unavailable" and (reason != "interrupted" or not db.execute("""
            SELECT 1 FROM luma_ai.jobs WHERE lease=%s AND transferred=0
    """, (payload["lease"],)).fetchone()):
        return dict(state="invalid")
    # "manual" is the fallback for older servers. A local copy restriction
    # returns only this attempt and leaves the rest of the module available.
    restricted = (reason == "interrupted" and pressure == "manual" and payload.get("restricted") is True
                  and payload["profile"] in scheduler.AUTOMATIC and db.execute("""
                      SELECT 1 FROM luma_ai.capabilities
                      WHERE device=%s AND profile=%s AND backend='mac'
                  """, (device, payload["profile"])).fetchone() is not None)
    returned = restricted or (reason == "interrupted" and scheduler.pause_node(
        db, device, payload["profile"], pressure))
    row = db.execute(f"""
        UPDATE luma_ai.jobs SET reason=%s,attempts=attempts-%s,lease=NULL,expires=NULL
        WHERE lease=%s AND expires>clock_timestamp() RETURNING attempts,{RESULT[payload["profile"]]} IS NOT NULL AND NOT rerun
    """, (None if returned else reason, int(returned), payload["lease"])).fetchone()
    if not row:
        return dict(state="stale")
    attempts, repair = row
    if restricted:
        if repair:
            db.execute("""
                UPDATE luma_ai.surface_cameras SET stage='pending'
                WHERE profile=%s AND frame=%s AND lease=%s AND stage='repair'
            """, (payload["profile"], source_row[2], payload["lease"]))
        return dict(state="retry", revision=source_row[1])
    if repair:
        return dict(state="failed")
    return dict(state="failed" if attempts >= MAX_ATTEMPTS else "retry")


def submit(db, device, payload):
    profile = payload.get("profile")
    if not isinstance(profile, str) or profile not in RESULT:
        return dict(state="stale")
    payload = payload.copy()
    batch = "batch" in payload
    if batch and payload.pop("batch") is not True:
        return dict(state="invalid")
    direct = None
    if "direct" in payload:
        direct = payload.pop("direct")
        if (not isinstance(direct, dict) or direct.keys() != {"digest", "size"}
                or not isinstance(direct["digest"], str)
                or type(direct["size"]) != int or not 0 < direct["size"] < 2**63):
            return dict(state="invalid")
    try:
        result = encode(surface_store.worker_submission(payload) if profile == POSE_V4 else payload)
    except (ValueError, TypeError, KeyError):
        return dict(state="invalid")
    row = leased(db, device, payload, replay=result, smb_size=direct["size"] if direct else None)
    if not row:
        return dict(state="stale")
    try:
        with source(db, *row) as current:
            if direct:
                member, _ = current
                if (direct["size"] != member["size"] or direct["digest"] != member["sha256"]
                        or direct["digest"] != row[2].rpartition(".")[2]):
                    return dict(state="stale")
    except OSError:
        return dict(state="stale")
    if profile == POSE_V4 and ("focal35" in payload or "retained" in payload):
        if not surface_store.installed(db) or (not direct and not db.execute("""
            SELECT 1 FROM luma_ai.jobs WHERE lease=%s AND input_bytes>0 AND transferred=input_bytes
        """, (payload["lease"],)).fetchone()):
            return dict(state="stale")
    if profile == POSE_V4 and surface_store.installed(db) and not surface_store.repair_matches(db, payload, result):
        return dict(state="invalid")
    if profile == POSE_V2:
        base = db.execute("SELECT pose FROM luma_ai.jobs WHERE profile=%s AND frame=%s AND pose IS NOT NULL",
                          (POSE_PROFILE, row[2])).fetchone()
        if not base or not same_pixels(validate_pose(json.loads(base[0])), payload["pose"]):
            return dict(state="invalid")
    credit = "transferred=input_bytes," if direct else ""
    accepted = db.execute(f"""
        UPDATE luma_ai.jobs SET {credit} {RESULT[profile]}=%s, expires=NULL,rerun=false,archived=false,early=false,early_by=ARRAY[]::text[],
            seconds=extract(epoch FROM clock_timestamp()-started)
        WHERE lease=%s AND expires>clock_timestamp()
    """, (result, payload["lease"])).rowcount
    if accepted and profile == FACE_PROFILE:
        import face_groups
        face_groups.index(db, row[2], payload["faces"])
    if accepted and profile in SEMANTIC_TABLES:
        db.execute(f"""UPDATE {SEMANTIC_DELTAS[profile]} SET seq=DEFAULT WHERE location IN
                       (SELECT location FROM {INPUTS[profile]} WHERE frame=%s)""", (row[2],))
    if not accepted and not db.execute(f"""
        SELECT 1 FROM luma_ai.jobs WHERE lease=%s AND expires IS NULL AND {RESULT[profile]}=%s
    """, (payload["lease"], result)).fetchone():
        return dict(state="stale")
    reply = dict(state="accepted")
    if profile == POSE_V4:
        if not surface_store.worker_metadata(db, row[2], payload, accepted):
            return dict(state="stale")
        if guides := surface_store.worker_request(db, device, row, payload, accepted):
            reply["cache"] = guides
        if accepted and "retained" not in payload and surface_store.repairable(payload["pose"]):
            import rated_jobs
            if rated_jobs.is_rated(db, row[2]):
                surface_store.enroll_missing(db, [row[2]])
    # A batch may prefetch rated frames. Acknowledge the frame in flight,
    # then ask the worker to return the tail at its existing pause boundary.
    # Exhausting a sample alone must never discard issued work.
    if batch:
        if db.execute("""
            SELECT 1 FROM luma_ai.schedules s CROSS JOIN luma_ai.rated_queue q
            WHERE s.profile=%s AND (s.mode='paused' OR q.paused OR EXISTS (
                SELECT 1 FROM luma_ai.task_pauses WHERE queue='node' AND frame=%s
            ) OR EXISTS (
                SELECT 1 FROM luma_ai.task_pauses p WHERE p.queue IN ('all',%s) AND
                (p.frame='' OR EXISTS (SELECT 1 FROM luma_ai.jobs j WHERE j.device=%s
                    AND j.profile=%s AND j.frame=p.frame AND j.expires>clock_timestamp()))))
        """, (policy_profile(profile), device, scheduler.task_queue(profile), device, profile)).fetchone() or (scheduler.selection_wait(db) and db.execute(f"""
            SELECT 1 FROM luma_ai.jobs j WHERE j.lease=%s AND NOT {manual_request(profile)}
        """, (payload["lease"],)).fetchone()):
            reply["paused"] = True
    return reply


def mesh(db, device, payload):
    if (payload.keys() != {"profile", "lease", "guide", "mesh"} or payload["profile"] != POSE_V4
            or not isinstance(payload["lease"], str) or not isinstance(payload["mesh"], dict)):
        return dict(state="invalid")
    try:
        lease = uuid.UUID(payload["lease"])
        validate_guide(payload["guide"])
    except ValueError:
        return dict(state="invalid")
    return dict(state=surface_store.accept_mesh(db, device, lease, payload["guide"], payload["mesh"]))


def reviewed_pose(db, revision, *, enqueue=False, require_result=True, approval_only=False):
    if type(revision) is not int or not 0 < revision < 2**63 or not approved(db, POSE_PROFILE):
        return None
    lock = " AND NOT j.held FOR UPDATE OF j" if enqueue else " FOR SHARE OF j,i,g"
    row = db.execute("SELECT i.location,j.frame,j.pose " + current(POSE_PROFILE) + """
        WHERE j.profile=%s AND g.revision=%s
    """ + (" AND j.pose IS NOT NULL" if require_result else "") + lock, (POSE_PROFILE, revision)).fetchone()
    if not row:
        return None
    location, frame, data = row
    try:
        with source(db, location, revision, frame, protection.epoch(db)):
            return dict(profile=POSE_PROFILE, frame=frame, pose=validate_pose(json.loads(data)) if data is not None and not approval_only else None)
    except (OSError, ValueError):
        return None


def enqueue_pose_v2(db, revision):
    return enqueue_variant(db, revision, POSE_V2)


def enqueue_rtmpose(db, revision):
    return enqueue_variant(db, revision, POSE_V3)


def enqueue_sam3d(db, revision):
    return enqueue_variant(db, revision, POSE_V4)


def start_sam3d(db, inputs):
    """Under the panel lock return True for a new v4 job, False for reuse, None for a stale source."""
    (location, _, revision, frame), = inputs
    try:
        with source(db, location, revision, frame, protection.epoch(db)):
            pass
    except (OSError, ValueError):
        return None
    register_inputs(db, inputs, POSE_PROFILE)
    inserted = db.execute(f"""
        INSERT INTO luma_ai.jobs(profile,frame,reason,priority,focus)
        VALUES (%s,%s,%s,0,false), (%s,%s,NULL,{scheduler.SINGLE_SHOT},true)
        ON CONFLICT(profile,frame) DO NOTHING RETURNING profile
    """, (POSE_PROFILE, frame, WINDOWS_ONLY, POSE_V4, frame))
    return (POSE_V4,) in inserted.fetchall() or queue_after_mac(db, revision, frame)


def queue_after_mac(db, revision, frame):
    # Replace the non-dispatched frame placeholder, never the independently
    # versioned Mac view. Only an explicit request on a different copy qualifies.
    if not surface_store.installed(db) or surface_store.has_local(db, revision, frame):
        return False
    return bool(db.execute("""
        UPDATE luma_ai.jobs SET pose=NULL, reason=NULL, device=NULL, revision=NULL, epoch=NULL,
            attempts=0, priority=2, focus=true
        WHERE profile=%s AND frame=%s AND reason=%s AND NOT held
    """, (POSE_V4, frame, surface_store.MAC)).rowcount)


def enqueue_variant(db, revision, profile):
    # Serialize with clear/rebuild. Never install, refresh approval or register inputs.
    protection.head(db, writing=True)
    base = reviewed_pose(db, revision, enqueue=True, require_result=profile == POSE_V2)
    if not base:
        return False
    key = (profile, base["frame"])
    if db.execute("""
        INSERT INTO luma_ai.jobs(profile,frame,focus,priority) VALUES(%s,%s,true,%s)
        ON CONFLICT(profile,frame) DO NOTHING
    """, (*key, scheduler.SINGLE_SHOT)).rowcount:
        return True
    if profile == POSE_V4 and queue_after_mac(db, revision, base["frame"]):
        return True
    return bool(db.execute("""
        UPDATE luma_ai.jobs SET attempts=0,reason=NULL,lease=NULL,expires=NULL,rated=false,focus=true,priority=%s
        WHERE profile=%s AND frame=%s AND NOT held AND """ + retryable(profile), (scheduler.SINGLE_SHOT, *key)).rowcount)


def same_pixels(a, b):
    return all(a[key] == b[key] for key in ("width", "height", "digest"))


def pose_for_revision(db, revision, *, selectable=None, sam_only=False):
    """All variants require the approved source, only v2 requires Vision pixels."""
    base = reviewed_pose(db, revision, require_result=False, approval_only=sam_only)
    if not base:
        return None
    if sam_only and (local := surface_store.local(db, revision, base["frame"])):
        return local
    empty = None
    for profile in ((POSE_V4,) if sam_only else (POSE_V4, POSE_V3, POSE_V2)):
        if profile == POSE_V2 and not base["pose"]:
            continue
        row = db.execute("SELECT j.pose,j.reason " + current(profile) + """
            WHERE j.profile=%s AND g.revision=%s AND j.frame=%s AND j.pose IS NOT NULL
            FOR SHARE OF j,i,g
        """, (profile, revision, base["frame"])).fetchone()
        if not row or row[1] == surface_store.MAC:
            continue
        try:
            pose = validate_pose(json.loads(row[0]), profile)
        except ValueError:
            continue
        if profile == POSE_V2 and not same_pixels(base["pose"], pose):
            continue
        candidate = dict(profile=profile, frame=base["frame"], pose=pose)
        if sam_only and (lens := surface_store.worker_lens(db, base["frame"])) is not None:
            candidate["focal35"] = lens
        if profile == POSE_V2 or (pose["bodies"] and (selectable is None or selectable(pose))):
            return candidate
        empty = empty or candidate
    return base if base["pose"] else empty


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("enqueue").add_argument("--experimental", action="store_true", required=True)
    commands.add_parser("status")
    commands.add_parser("retry")
    for name, command in commands.choices.items():
        modules = [key for key in PROFILES if name != "enqueue" or key != "face"]
        command.add_argument("--module", choices=modules, default="gemma")
    setup = commands.add_parser("init-pose", help="enable manual pose tasks without enrolling any photos")
    setup.add_argument("--experimental", action="store_true", required=True)
    gemma = commands.add_parser("init-gemma", help="enable Gemma sync and manual tasks without enrolling any photos")
    gemma.add_argument("--experimental", action="store_true", required=True)
    promote = commands.add_parser("promote-gemma", help="switch only after the replacement covers every reviewed frame")
    promote.add_argument("--experimental", action="store_true", required=True)
    face = commands.add_parser("init-face", help="enable face tasks without enrolling any photos")
    face.add_argument("--experimental", action="store_true", required=True)
    variants = {"pose-v2": enqueue_pose_v2, "pose-v3": enqueue_rtmpose, "pose-v4": enqueue_sam3d}
    for name in variants:
        single = commands.add_parser(name)
        single.add_argument("--experimental", action="store_true", required=True)
        single.add_argument("--revision", type=int, required=True)
    args = parser.parse_args()
    if args.action == "promote-gemma":
        with database() as db:
            result = promote_gemma(db)
        print(json.dumps(result))
        raise SystemExit
    if args.action in ("init-gemma", "init-face"):
        profile, label = (FACE_PROFILE, "face") if args.action == "init-face" else (GEMMA_PROFILE, "Gemma")
        with database() as db:
            protection.head(db, writing=True)
            if not db.execute("SELECT to_regnamespace('luma_ai')").fetchone()[0]:
                parser.error("Create schema luma_ai as documented in ARCHIVES.md first")
            scheduler.upgrade(db)  # Also works before the upgraded device service starts.
            existing = approved(db, profile)
            if not existing:
                has_jobs = db.execute("SELECT to_regclass('luma_ai.jobs')").fetchone()[0]
                # v1 handoff keeps user holds and pending requests with no model approval.
                # Only this explicit command may activate them on a current snapshot.
                handoff = profile == FACE_PROFILE and scheduler.available(db) and db.execute("""
                    SELECT 1 FROM luma_ai.schedules WHERE profile=%s AND approved_epoch IS NULL
                """, (profile,)).fetchone()
                if has_jobs and (not snapshot_current(db) or (not handoff and db.execute(
                        "SELECT FROM luma_ai.jobs WHERE profile=%s LIMIT 1", (profile,)).fetchone())):
                    parser.error(f"Review the previous analysis snapshot and {label} permissions first")
                table = INPUTS[profile]
                if not handoff and db.execute("SELECT to_regclass(%s)", (table,)).fetchone()[0] and db.execute(
                        f"SELECT FROM {table} LIMIT 1").fetchone():
                    parser.error(f"Review previous {label} inputs first")
                install(db, profile)
        print(json.dumps(dict(state="unchanged" if existing else "initialized")))
        raise SystemExit
    if args.action == "init-pose":
        with database() as db:
            protection.head(db, writing=True)
            if not approved(db, PROFILE) or not scheduler.scoped_reports(db):
                parser.error("A current, approved Gemma queue is required")
            existing = approved(db, POSE_PROFILE)
            if not existing:
                if db.execute("""
                    SELECT to_regclass('luma_ai.pose_inputs') IS NOT NULL
                        OR EXISTS (SELECT FROM luma_ai.schedules WHERE profile LIKE 'pose/%')
                        OR EXISTS (SELECT FROM luma_ai.jobs WHERE profile LIKE 'pose/%')
                """).fetchone()[0]:
                    parser.error("Pose was already configured. Review prior permissions before enabling it again")
                install(db, POSE_PROFILE)
        print(json.dumps(dict(state="unchanged" if existing else "initialized")))
        raise SystemExit
    if args.action in variants:
        with database() as db:
            queued = variants[args.action](db, args.revision)
        print(json.dumps(dict(state="queued" if queued else "unchanged")))
        raise SystemExit
    profile = PROFILES[args.module]
    with database() as db:
        if args.action == "enqueue":
            if not db.execute("SELECT to_regnamespace('luma_ai')").fetchone()[0]:
                parser.error("Create schema luma_ai as documented in ARCHIVES.md first")
            install(db, profile)
            enqueue(db, profile)
        elif args.action == "retry" and enabled(db, profile):
            retry(db, profile)
        available = enabled(db, profile) or cleared_semantic_queue(db, profile)
        print(json.dumps(status(db, profile) if available else dict(state="disabled")))
