"""NAS enrollment and controls for the rated photos queue."""
import os

import dispatch_jobs
import jobs
import people
import protection
import ratings
import scheduler
import views
from server import database


MODULES = ("pose", "gemma", "face")


def profiles(approved):
    return {name: jobs.POSE_V4 if name == "pose" else jobs.PROFILES[name]
            for name in MODULES if jobs.PROFILES.get(name) in approved}


def valid(payload):
    field = "backfillPaused" if "backfillPaused" in payload else "paused"
    return (not payload or (payload.keys() == {field, "policy"} and type(payload[field]) is bool
            and isinstance(payload["policy"], str) and 0 < len(payload["policy"]) <= 128))


def mac(db, device, payload):
    if not valid(payload):
        return dict(state="invalid")
    return control(db, payload)


def control(db, payload):
    epoch, _ = protection.head(db)
    approved = jobs.approvals(db)
    if not approved or not db.execute("SELECT to_regclass('luma_ai.rated_queue')").fetchone()[0]:
        return dict(state="disabled")
    if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
        return dict(state="offline")
    if payload:
        # Claims lock their module's schedule until the lease commits.
        # Serialize with them and other toggles without blocking ratings
        # or changing the AI policy, quota, worker target or working hours.
        db.execute("SELECT profile FROM luma_ai.schedules ORDER BY profile FOR UPDATE")
    paused, generation, backfill = db.execute("""
        SELECT paused,generation,backfill_paused FROM luma_ai.rated_queue
    """).fetchone()
    if payload:
        if payload["policy"] != f"{epoch}.{generation}":
            return dict(state="stale")
        if "backfillPaused" in payload:
            if jobs.GEMMA_PROFILE not in approved:
                return dict(state="disabled")
            if backfill != payload["backfillPaused"]:
                backfill, generation = db.execute("""
                    UPDATE luma_ai.rated_queue SET backfill_paused=%s,generation=generation+1
                    RETURNING backfill_paused,generation
                """, (payload["backfillPaused"],)).fetchone()
        elif paused != payload["paused"]:
            paused, generation = db.execute("""
                UPDATE luma_ai.rated_queue SET paused=%s,generation=generation+1 RETURNING paused,generation
            """, (payload["paused"],)).fetchone()
    enabled = profiles(approved)
    modules = []
    for name in MODULES:
        model = enabled.get(name)
        workers = scheduler.nodes(db, model) if model else []
        modules.append(dict(module=name, enabled=bool(model), total=0, waiting=0, active=0,
                            completed=0, held=0, failed=0,
                            workers=[dict(id=n["id"], name=n["name"], online=n["online"],
                                          pressure=n["pressure"], active=0, compatible=bool(n["compatible"]))
                                     for n in workers]))
    count = counts(db, enabled, modules)
    # Until readback there is no trustworthy frame or model input. Show
    # one shared transfer dependency per identity, never a claimable job.
    pending, verified = db.execute(f"""
        WITH originals AS (
            SELECT DISTINCT photo FROM public.rating_events WHERE active AND local_original
        ), progress AS (
            SELECT EXISTS(SELECT FROM public.nas_groups g WHERE g.photo=o.photo AND g.state='ready') AS ready
            FROM originals o WHERE {positive("o.photo")}
        )
        SELECT count(*) FILTER (WHERE NOT ready),count(*) FILTER (WHERE ready) FROM progress
    """).fetchone()
    if pending:
        count += pending
        for row in modules:
            if row["enabled"]:
                row["originals"] = pending
                row["originalsVerified"] = verified
                row["waiting"] += pending
                row["total"] += pending
    report = dict(state="ok", paused=paused, policy=f"{epoch}.{generation}", rated=count, modules=modules)
    # The Web process may not have the device listener's environment.
    # Its latest scan state also records whether automatic enrollment ran.
    if jobs.GEMMA_PROFILE in approved and (backfill or os.getenv("LUMA_GEMMA_AUTO_ENQUEUE") == "experimental"
            or db.execute("SELECT 1 FROM public.nas_scan WHERE enqueue<>'off'").fetchone()):
        report["backfillPaused"] = backfill
    if remaining := scheduler.selection_wait(db):
        report["selectionWait"] = remaining
    return report


def frame_format(photo, files):
    primary = ratings.primary(files)
    if primary and primary["sha256"] == photo:
        return (people.paired_jpeg(files) or primary)["path"].rpartition(".")[2].lower()


def upgrade(db):
    """Routing metadata only. Never approve a model or enroll a copy during installation."""
    db.execute("ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS backfill boolean NOT NULL DEFAULT false")
    db.execute("""
        ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS rerun boolean NOT NULL DEFAULT false;
        ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS archived boolean NOT NULL DEFAULT false;
        CREATE INDEX IF NOT EXISTS active_node_leases ON luma_ai.jobs(device,expires) WHERE expires IS NOT NULL;
        CREATE TABLE IF NOT EXISTS luma_ai.task_pauses(
            queue text NOT NULL, frame text NOT NULL, PRIMARY KEY(queue,frame));
        REVOKE ALL ON luma_ai.task_pauses FROM PUBLIC;
        ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS early boolean NOT NULL DEFAULT false;
        ALTER TABLE luma_ai.jobs ADD COLUMN IF NOT EXISTS early_by text[] NOT NULL DEFAULT '{}';
        CREATE INDEX IF NOT EXISTS dispatch_early ON luma_ai.jobs(
            profile,focus DESC,early DESC,priority DESC,added,frame) WHERE NOT held;
        CREATE TABLE IF NOT EXISTS luma_ai.early_originals(
            profile text NOT NULL, frame text NOT NULL, device uuid NOT NULL, PRIMARY KEY(profile,frame,device));
        REVOKE ALL ON luma_ai.early_originals FROM PUBLIC;
        CREATE INDEX IF NOT EXISTS early_photos ON luma_ai.early_originals(split_part(frame,'.',1));
    """)
    if db.execute("SELECT to_regclass('luma_ai.pose_inputs')").fetchone()[0]:
        db.execute(f"""
            CREATE INDEX IF NOT EXISTS dispatch_sam_jobs
                ON luma_ai.jobs(focus DESC,priority DESC,added,frame)
                WHERE profile='{jobs.POSE_V4}' AND pose IS NULL AND attempts<{jobs.MAX_ATTEMPTS} AND NOT held
        """)
    if db.execute("SELECT to_regclass('luma_ai.rated_queue')").fetchone()[0]:
        db.execute("""
            ALTER TABLE luma_ai.rated_queue ADD COLUMN IF NOT EXISTS backfill_paused boolean NOT NULL DEFAULT false;
            ALTER TABLE luma_ai.rated_queue ADD COLUMN IF NOT EXISTS initial_revision bigint;
            UPDATE luma_ai.rated_queue SET initial_revision=(SELECT coalesce(max(revision),0)
                FROM public.rating_events),models='{}' WHERE initial_revision IS NULL
        """)
        return
    db.execute("""
        ALTER TABLE luma_ai.jobs ADD COLUMN rated boolean NOT NULL DEFAULT false;
        ALTER TABLE luma_ai.capabilities ADD COLUMN last_claim timestamptz;
        CREATE TABLE luma_ai.rated_queue(
            singleton boolean PRIMARY KEY CHECK(singleton), paused boolean NOT NULL DEFAULT false,
            backfill_paused boolean NOT NULL DEFAULT false,
            generation bigint NOT NULL DEFAULT 0, journal bigint NOT NULL DEFAULT 0,
            inventory bigint NOT NULL DEFAULT 0, models text[] NOT NULL DEFAULT '{}',
            exclusions bigint NOT NULL DEFAULT 0, checked bigint NOT NULL DEFAULT 0,
            next_check timestamptz NOT NULL DEFAULT now(),initial_revision bigint NOT NULL);
        INSERT INTO luma_ai.rated_queue(singleton,exclusions,initial_revision)
            SELECT true,count(*),(SELECT coalesce(max(revision),0) FROM public.rating_events)
            FROM public.nas_exclusions WHERE ai;
        CREATE TABLE luma_ai.rated_inputs(
            revision bigint PRIMARY KEY, location text UNIQUE NOT NULL,
            frame text NOT NULL, supported boolean NOT NULL);
        CREATE INDEX rated_photos ON luma_ai.rated_inputs(split_part(frame,'.',1));
        CREATE INDEX rated_supported ON luma_ai.rated_inputs(revision) WHERE supported;
        REVOKE ALL ON luma_ai.rated_queue,luma_ai.rated_inputs FROM PUBLIC;
    """)


def reconcile(db, blocked, clearing):
    # Called under the exclusive permission lock. A narrowing must remove
    # even unsupported entries immediately. A widening replays prior ratings.
    if not db.execute("SELECT to_regclass('luma_ai.rated_queue')").fetchone()[0]:
        return
    previous, current = db.execute("""
        SELECT exclusions,(SELECT count(*) FROM public.nas_exclusions WHERE ai) FROM luma_ai.rated_queue
    """).fetchone()
    if clearing:
        db.execute("DELETE FROM luma_ai.early_originals")
    if blocked or clearing or previous != current:
        db.execute("DELETE FROM luma_ai.rated_inputs")
        db.execute("UPDATE luma_ai.rated_queue SET models='{}',exclusions=%s", (current,))
    db.execute("UPDATE luma_ai.rated_queue SET checked=0,next_check=now()")


def counts(db, enabled, modules):
    # One statement, one snapshot. The background task already resolved
    # exclusions and formats. Only inspect result presence, never bytes.
    if not enabled:
        return 0
    by_model = {enabled[m["module"]]: m for m in modules if m["enabled"]}
    complete = " OR ".join(f"(j.profile='{p}' AND j.{jobs.RESULT[p]} IS NOT NULL)" for p in by_model)
    joins = mesh = ""
    outputs = {}
    if jobs.POSE_V4 in by_model and jobs.surface_store.installed(db):
        # A local view published after automatic enrollment also satisfies
        # this frame. An explicit worker request on another copy is separate.
        joins = f"""LEFT JOIN (
                SELECT s.frame,bool_or(s.origin='mac') AS published FROM luma_ai.surface_views s
                JOIN frames f ON f.frame=s.frame AND f.supported GROUP BY s.frame
            ) v ON j.profile='{jobs.POSE_V4}' AND v.frame=j.frame
            LEFT JOIN luma_ai.surface_cameras c ON c.profile=j.profile AND c.frame=j.frame"""
        outputs[jobs.POSE_V4] = "v.frame IS NOT NULL"
        # A completed projection can still be collecting this lease's
        # bodies. A missed deadline must not count as a cached mesh.
        mesh = "WHEN j.rated AND v.published THEN 'completed' " + jobs.surface_store.progress_sql()
    if jobs.FACE_PROFILE in by_model and db.execute("SELECT to_regclass('luma_ai.face_members')").fetchone()[0]:
        # Indexing may lag processing. A retained manual assignment without
        # a current detection (NULL slot) is not a face result.
        joins += f""" LEFT JOIN (
                SELECT DISTINCT m.frame FROM luma_ai.face_members m
                JOIN frames f ON f.frame=m.frame AND f.supported WHERE m.slot IS NOT NULL
            ) a ON j.profile='{jobs.FACE_PROFILE}' AND a.frame=j.frame"""
        outputs[jobs.FACE_PROFILE] = "a.frame IS NOT NULL"
    present = " OR ".join(outputs.values()) or "false"
    rows = db.execute(f"""
        WITH frames AS MATERIALIZED (
            SELECT frame,bool_or(supported) AS supported FROM luma_ai.rated_inputs GROUP BY frame
        ), queue AS (
            SELECT j.profile,j.device,({present}) AS present,CASE {mesh} WHEN {complete} THEN 'completed'
                WHEN j.expires>now() THEN 'active' WHEN j.held THEN 'held'
                WHEN j.attempts>={jobs.MAX_ATTEMPTS} THEN 'failed' ELSE 'waiting' END AS state
            FROM frames r JOIN luma_ai.jobs j ON j.frame=r.frame {joins}
            WHERE r.supported AND j.profile=ANY(%s::text[])
        )
        SELECT profile,state,CASE WHEN state='active' THEN device::text END,count(*),
               count(*) FILTER (WHERE state='completed' AND present)
        FROM queue GROUP BY 1,2,3
        UNION ALL SELECT NULL,NULL,NULL,count(DISTINCT split_part(frame,'.',1)),NULL FROM frames
    """, (list(by_model),))
    for profile, state, device, count, available in rows:
        if profile is None:
            rated = count
            continue
        module = by_model[profile]
        module["total"] += count
        module[state] += count
        if state == "completed" and profile in outputs:
            module["outputs"] = available
        if device:
            for node in module["workers"]:
                if node["id"] == device:
                    node["active"] = count
    return rated


# Same settled stars as the gallery, including an undo with an empty set
# of choices and multiple concurrent versions with the same positive value.
def positive(photo):
    return f"""(SELECT {views.ACTIVE_VALUES} FROM public.rating_events r
                WHERE r.active AND r.field='rating' AND r.photo={photo}) IN (2,4,8,16,32)"""


def is_rated(db, frame):
    return bool(db.execute("SELECT " + positive("%s"), (frame.partition(".")[0],)).fetchone()[0])


def enroll(db, model, inputs):
    if not inputs:
        return
    frames = sorted({row[3] for row in inputs})
    if model == jobs.POSE_V4:
        # Never turn an orphaned upgrade into its own permission. A completed
        # Mac placeholder is not permission to dispatch another copy.
        blocked = {frame for frame, in db.execute("""
            SELECT j.frame FROM luma_ai.jobs j
            WHERE j.profile=ANY(%s::text[]) AND j.frame=ANY(%s::text[])
            AND (j.reason=%s OR NOT EXISTS (
                SELECT FROM luma_ai.jobs base WHERE base.profile=%s AND base.frame=j.frame))
        """, (list(jobs.POSE_PROFILES), frames, jobs.surface_store.MAC, jobs.POSE_PROFILE))}
        frames = [frame for frame in frames if frame not in blocked]
        inputs = [row for row in inputs if row[3] not in blocked]
        if not frames:
            return
        db.execute("""
            INSERT INTO luma_ai.jobs(profile,frame,reason)
            SELECT %s,unnest(%s::text[]),%s ON CONFLICT(profile,frame) DO NOTHING
        """, (jobs.POSE_PROFILE, frames, jobs.WINDOWS_ONLY))
    jobs.register_inputs(db, inputs, model)
    # A pending original has only a primary identity. Upon readback move
    # its item hold to the exact paired frame that will be claimed.
    queue = jobs.scheduler.task_queue(model)
    db.execute("""
        WITH pending AS (
            DELETE FROM luma_ai.task_pauses WHERE queue=%s AND frame IN (
                SELECT split_part(value,'.',1) FROM unnest(%s::text[]) value WHERE value LIKE '%%.%%')
            RETURNING frame
        ) INSERT INTO luma_ai.task_pauses SELECT %s,value FROM unnest(%s::text[]) value
          WHERE split_part(value,'.',1) IN (SELECT frame FROM pending) ON CONFLICT DO NOTHING
    """, (queue, frames, queue, frames))
    # Preserve holds on older SAM permission rows too, including a user's
    # explicit "clear" before the first automatic v4 job was created.
    held = "false"
    if model == jobs.POSE_V4:
        held = f"""EXISTS (SELECT FROM luma_ai.jobs base
                   WHERE base.profile='{jobs.POSE_PROFILE}' AND base.frame=f.frame AND base.held)"""
    changed = db.execute(f"""
        INSERT INTO luma_ai.jobs AS j(profile,frame,rated,held,priority)
        SELECT %s,f.frame,true,{held},CASE WHEN EXISTS (
            SELECT FROM public.rating_events r WHERE r.photo=split_part(f.frame,'.',1)
                AND r.active AND r.field='rating' AND r.edit->>'initial'='false'
                AND r.revision>(SELECT initial_revision FROM luma_ai.rated_queue)
            ) THEN -1 ELSE -2 END
        FROM unnest(%s::text[]) f(frame)
        ON CONFLICT(profile,frame) DO UPDATE SET priority=excluded.priority,rated=true
        WHERE (j.rated OR (j.backfill AND NOT j.focus AND j.target IS NULL))
            AND j.priority<>excluded.priority
    """, (model, frames)).rowcount
    if model == jobs.POSE_V4:
        jobs.surface_store.enroll_missing(db, frames)
    return changed


def early_inputs(db, photos):
    rows = db.execute("""
        SELECT location,revision,photo,files FROM public.nas_groups
        WHERE state='ready' AND photo=ANY(%s::text[]) ORDER BY location
    """, (photos,)).fetchall()
    allowed = jobs.eligible_inputs(db, [r for r in rows if frame_format(r[2], r[3]) in jobs.WORKER_FORMATS],
                                   jobs.exclusions(db))
    return {r[2] for r in rows}, allowed


def release_early(db, photos, models):
    # Only exact frame matches can promote pending work. Use the same
    # approved inputs and pose prerequisite as normal enrollment.
    requests = db.execute("""
        SELECT profile,frame FROM luma_ai.early_originals
        WHERE split_part(frame,'.',1)=ANY(%s::text[]) AND profile=ANY(%s::text[])
    """, (photos, models)).fetchall()
    if not requests:
        return
    _, allowed = early_inputs(db, photos)
    for model in models:
        inputs = [row for row in allowed if (model, row[3]) in requests]
        if not inputs:
            continue
        enroll(db, model, inputs)
        db.execute(f"""
            WITH released AS (
                DELETE FROM luma_ai.early_originals WHERE profile=%s AND frame=ANY(%s::text[])
                RETURNING frame,device::text || ':photo' AS reason
            ), reasons AS (SELECT frame,array_agg(reason) AS owners FROM released GROUP BY frame)
            UPDATE luma_ai.jobs j SET early=true,
                early_by=ARRAY(SELECT DISTINCT unnest(j.early_by || reasons.owners))
            FROM reasons WHERE j.profile=%s AND j.frame=reasons.frame AND j.{jobs.RESULT[model]} IS NULL
        """, (model, [row[3] for row in inputs], model))


def early(db, device, payload):
    frames, module = payload.get("frames"), payload.get("module")
    cancel = payload.get("cancel", False)
    if (payload.keys() - {"module", "frames", "token", "cancel"} or type(cancel) is not bool
            or module not in (*MODULES, "all") or ("frames" in payload and
            (module == "all" or not device or not isinstance(frames, list) or not 1 <= len(frames) <= 100
             or not all(isinstance(f, str) and f.count(".") <= 1 and all(map(ratings._digest, f.split(".")))
                        for f in frames)))):
        return dict(state="invalid")
    if device and not protection.check(db, device, dict(token=payload.get("token")))["current"]:
        return dict(state="changed")
    enabled = profiles(jobs.approvals(db))
    if not enabled or (module != "all" and module not in enabled):
        return dict(state="disabled")
    db.execute("SELECT singleton FROM luma_ai.rated_queue FOR UPDATE")
    owner = str(device or "web") + ":" + ("photo" if frames else module)
    if not frames:
        changed = 0
        for name, model in enabled.items():
            if module not in (name, "all"):
                continue
            if cancel:
                changed += db.execute("""
                    UPDATE luma_ai.jobs SET early_by=array_remove(early_by,%s),
                        early=cardinality(array_remove(early_by,%s))>0
                    WHERE profile=%s AND %s=ANY(early_by)
                """, (owner, owner, model, owner)).rowcount
            elif scheduler.selection_wait(db) and not scheduler.read(db, jobs.policy_profile(model))["paused"]:
                # A snapshot of currently waiting work, never a persistent
                # switch for future arrivals or a way to extend a lease.
                changed += db.execute(f"""
                    UPDATE luma_ai.jobs j SET early=true,early_by=array_append(early_by,%s) WHERE profile=%s
                      AND NOT %s=ANY(early_by) AND NOT j.rerun AND (j.rated OR j.backfill) AND NOT held
                      AND NOT EXISTS(SELECT FROM luma_ai.task_pauses p
                                     WHERE p.queue='{scheduler.task_queue(model)}' AND p.frame=j.frame)
                      AND j.{jobs.RESULT[model]} IS NULL AND attempts<{jobs.MAX_ATTEMPTS}
                      AND (expires IS NULL OR expires<=now())
                      AND ((j.backfill AND NOT (SELECT backfill_paused FROM luma_ai.rated_queue))
                           OR {positive("split_part(j.frame,'.',1)")})
                      AND EXISTS (SELECT FROM {jobs.INPUTS[model]} i JOIN public.nas_groups g
                          ON g.location=i.location AND g.revision=i.revision
                          WHERE i.frame=j.frame AND g.state='ready')
                """, (owner, model, owner)).rowcount
        return dict(state="ok", changed=changed)
    model = enabled[module]
    db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
    if cancel:
        db.execute("DELETE FROM luma_ai.early_originals WHERE device=%s AND profile=%s AND frame=ANY(%s::text[])",
                   (device, model, frames))
        db.execute("""
            UPDATE luma_ai.jobs SET early_by=array_remove(early_by,%s),early=cardinality(array_remove(early_by,%s))>0
            WHERE profile=%s AND frame=ANY(%s::text[]) AND %s=ANY(early_by)
        """, (owner, owner, model, frames, owner))
    else:
        photos = [f.partition(".")[0] for f in frames]
        present, inputs = early_inputs(db, photos)
        allowed = {row[3] for row in inputs}
        if any(photo in present and frame not in allowed for photo, frame in zip(photos, frames)):
            return dict(state="unavailable")
        db.execute("""
            INSERT INTO luma_ai.early_originals SELECT %s,unnest(%s::text[]),%s ON CONFLICT DO NOTHING
        """, (model, frames, device))
        release_early(db, photos, [model])
    return dict(state="ok")


def refresh(db, photos, models):
    release_early(db, photos, models)
    rows = db.execute(f"""
        SELECT g.location,g.revision,g.photo,g.files FROM public.nas_groups g
        WHERE g.state='ready' AND g.photo=ANY(%s::text[]) AND {positive("g.photo")}
        ORDER BY g.location
    """, (photos,)).fetchall()
    formats = {revision: frame_format(photo, files) for _, revision, photo, files in rows}
    verified = [row for row in rows if formats[row[1]]]
    allowed = jobs.eligible_inputs(db, verified, jobs.exclusions(db))
    # The worker may claim TIFF only after advertising support for that extension.
    # Report other rated identities, without creating permanently unclaimable jobs.
    supported = [row for row in allowed if formats[row[2]] in jobs.WORKER_FORMATS]
    old = {frame for frame, in db.execute("""
        DELETE FROM luma_ai.rated_inputs WHERE split_part(frame,'.',1)=ANY(%s::text[]) RETURNING frame
    """, (photos,))}
    with db.cursor() as cur:
        # A rating page may overtake the inventory page for a replacement.
        cur.executemany("""
            INSERT INTO luma_ai.rated_inputs VALUES(%s,%s,%s,%s)
            ON CONFLICT(location) DO UPDATE SET revision=excluded.revision,frame=excluded.frame,
                supported=excluded.supported
        """, [(rev, path, frame, formats[rev] in jobs.WORKER_FORMATS) for path, _, rev, frame in allowed])
    removed = sorted(old - {row[3] for row in supported})
    for model in models:
        if removed:
            if model == jobs.GEMMA_PROFILE:
                db.execute("""
                    UPDATE luma_ai.jobs SET rated=false,priority=-3
                    WHERE profile=%s AND frame=ANY(%s::text[]) AND rated AND backfill
                """, (model, removed))
            # Retire only pending automatic requests. Keep user holds,
            # failed attempts, live leases, completed jobs and Mac views.
            protect = ""
            if model == jobs.POSE_V4 and jobs.surface_store.installed(db):
                protect = " AND NOT EXISTS (SELECT FROM luma_ai.surface_views v WHERE v.frame=j.frame)"
            db.execute(f"""
                DELETE FROM luma_ai.jobs j WHERE j.profile=%s AND j.frame=ANY(%s::text[])
                AND j.rated AND NOT j.early AND NOT j.held AND j.target IS NULL AND j.{jobs.RESULT[model]} IS NULL
                AND j.attempts<{jobs.MAX_ATTEMPTS} AND (j.expires IS NULL OR j.expires<=now())
            """ + protect, (model, removed))
        enroll(db, model, supported)


PAGE = 256


def repair(db, models, after):
    # Missing jobs can also result from an explicit scoped clear or a
    # disappearing Mac publication. Inspect one indexed page when idle.
    # Never re-register a rejected source merely because its input is gone.
    page = db.execute("""
        SELECT i.revision,CASE WHEN EXISTS (
            SELECT FROM unnest(%s::text[]) m(profile) WHERE NOT EXISTS (
                SELECT FROM luma_ai.jobs j WHERE j.profile=m.profile AND j.frame=i.frame)
        ) THEN split_part(i.frame,'.',1) END
        FROM luma_ai.rated_inputs i WHERE i.supported AND i.revision>%s ORDER BY i.revision LIMIT %s
    """, (models, after, PAGE)).fetchall()
    if after or page:
        db.execute("""
            UPDATE luma_ai.rated_queue SET checked=%s,next_check=now()+%s*interval '1 second'
        """, (page[-1][0] if len(page) == PAGE else 0, 5 if len(page) == PAGE else 60))
    return sorted({photo for _, photo in page if photo})


def advance():
    """Apply one bounded page from both ordered journals. True means more work."""
    with database() as db:
        db.execute("SET LOCAL lock_timeout='250ms'")
        approved = jobs.approvals(db)
        models = sorted(profiles(approved).values())
        if not models or not db.execute("SELECT to_regclass('luma_ai.rated_queue')").fetchone()[0]:
            return False
        state = db.execute("""
            SELECT journal,inventory,models,checked,next_check<=now() FROM luma_ai.rated_queue
            FOR UPDATE SKIP LOCKED
        """).fetchone()
        if not state or db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
            return False
        journal, inventory, previous, checked, due = state
        # The common idle pass only probes the two revision indexes. Take
        # the scan lock before advancing either cursor, never on idle polls.
        if previous == models and not db.execute("""
            SELECT 1 WHERE EXISTS (SELECT FROM public.nas_groups WHERE revision>%s)
                OR EXISTS (SELECT FROM public.rating_events WHERE revision>%s)
        """, (inventory, journal)).fetchone():
            if due and (photos := repair(db, models, checked)):
                db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
                refresh(db, photos, models)
            return False
        db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
        if previous != models:
            # Existing ratings are the smaller source of the initial backfill.
            # Future inventory revisions catch verified copies arriving later.
            journal = 0
            inventory, = db.execute("SELECT coalesce(max(revision),0) FROM public.nas_groups").fetchone()
        edits = db.execute("""
            SELECT revision,CASE WHEN field='rating' AND accepted THEN photo END
            FROM public.rating_events WHERE revision>%s ORDER BY revision LIMIT %s
        """, (journal, PAGE)).fetchall()
        changes = db.execute("""
            SELECT revision,photo,location FROM public.nas_groups WHERE revision>%s ORDER BY revision LIMIT %s
        """, (inventory, PAGE)).fetchall()
        if changes:
            db.execute("DELETE FROM luma_ai.rated_inputs WHERE location=ANY(%s::text[])",
                       ([row[2] for row in changes],))
        photos = sorted({row[1] for row in edits + changes if row[1]})
        if photos:
            refresh(db, photos, models)
        if edits or changes or previous != models:
            db.execute("""
                UPDATE luma_ai.rated_queue SET journal=%s,inventory=%s,models=%s
            """, (edits[-1][0] if edits else journal, changes[-1][0] if changes else inventory, models))
        return len(edits) == PAGE or len(changes) == PAGE


def choose(offers, loaded):
    """Keep interactive SAM priority; drain one automatic model before warming the next."""
    def rank(profile):
        focused, priority, added, rated = offers[profile]
        if focused and priority == scheduler.SINGLE_SHOT:
            return (-1, profile != jobs.POSE_V4, added, profile)
        if rated and not focused:
            return (2, -priority, profile != loaded, scheduler.AUTOMATIC.index(profile))
        return (0 if focused else 1, profile != jobs.POSE_V4, -priority, added, profile)
    return min(offers, key=rank)


def fill_missing(db, model, frames):
    # Discover only unregistered, verified originals. Never promote local
    # copies or unapproved models to satisfy a repair request.
    backfill = model == jobs.GEMMA_PROFILE and not jobs.backfill_paused(db)
    photos = [frame.partition(".")[0] for frame in frames] if frames else None
    after = total = 0
    while True:
        rows = db.execute(jobs.changed(model) + """
            AND g.revision>%s AND (%s::text[] IS NULL OR g.photo=ANY(%s::text[]))
        """ + ("" if backfill else " AND " + positive("g.photo")) + """
            ORDER BY g.revision LIMIT %s FOR SHARE OF g
        """, (after, photos, photos, PAGE)).fetchall()
        if not rows:
            return total
        after = rows[-1][1]
        if frames:
            rows = [r for r in rows if protection.frame(r[2], r[3]) in frames]
        if backfill:
            total += jobs.backfill_inputs(db, rows)
        else:
            supported = [r for r in rows if frame_format(r[2], r[3]) in jobs.WORKER_FORMATS]
            total += enroll(db, model, jobs.eligible_inputs(db, supported, jobs.exclusions(db))) or 0


def recover(db, device, model, frames, action):
    selected = "SELECT DISTINCT j.frame " + jobs.current(model) + """
        WHERE j.profile=%s AND (%s::text[] IS NULL OR j.frame=ANY(%s::text[]))
            AND NOT (i.parents && %s::text[])
            AND NOT EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=i.location
                AND d.frame=i.frame AND d.revision=i.revision AND d.action<>'restore')
    """
    args = (model, frames, frames, sorted(jobs.exclusions(db)))
    if action in ("clear", "rebuild"):
        # Pin the eligible frame set before invoking the existing admin
        # erasure transaction. It advances the policy and invalidates mirrors.
        targets = [row[0] for row in db.execute(selected + f"""
            AND ({jobs.state_sql(db, model, dispatch=True)})='completed'
        """, args)]
        if not targets:
            return 0
        return jobs.update_scope(
            db, action, "SELECT frame FROM luma_ai.jobs WHERE profile=%s AND frame=ANY(%s::text[])",
            (jobs.policy_profile(model), targets))
    if action == "rerun":
        return db.execute(f"""
            UPDATE luma_ai.jobs j SET rerun=true,archived=false,attempts=0,reason=NULL,lease=NULL,expires=NULL
            WHERE j.profile=%s AND ({jobs.state_sql(db, model, dispatch=True)})='completed'
            AND NOT j.held AND j.frame IN ({selected})
        """, (model, *args)).rowcount
    if action == "cancel":
        removed = db.execute("""
            DELETE FROM luma_ai.early_originals WHERE device=%s AND profile=%s
                AND (%s::text[] IS NULL OR frame=ANY(%s::text[]))
        """, (device, model, frames, frames)).rowcount
        owner = str(device) + ":photo"
        return removed + db.execute(f"""
            UPDATE luma_ai.jobs j SET early_by=array_remove(early_by,%s),
                early=cardinality(array_remove(early_by,%s))>0,rerun=false
            WHERE j.profile=%s AND (j.early OR j.rerun) AND (j.expires IS NULL OR j.expires<=now())
                AND j.frame IN ({selected})
        """, (owner, owner, model, *args)).rowcount
    if action == "missing":
        # Repeated scans must never reset a manual hold, a live lease or the retry budget.
        added = fill_missing(db, model, frames)
        if model == jobs.POSE_V4:
            db.execute(f"""
                UPDATE luma_ai.jobs SET held=false WHERE profile=%s AND reason=%s
                AND frame IN ({selected} AND j.reason='cleared')
            """, (jobs.POSE_PROFILE, jobs.WINDOWS_ONLY, *args))
        return added + db.execute(f"""
            UPDATE luma_ai.jobs j SET held=false,reason=NULL,archived=false
            WHERE j.profile=%s AND j.reason='cleared' AND j.{jobs.RESULT[model]} IS NULL
              AND j.frame IN ({selected})
        """, (model, *args)).rowcount
    if action == "history":
        # The same row anchors the derived clustering task until it is committed.
        if model == jobs.FACE_PROFILE:
            selected += " AND NOT EXISTS (SELECT FROM luma_ai.face_pending p WHERE p.frame=j.frame)"
        return db.execute(f"""
            UPDATE luma_ai.jobs j SET archived=true WHERE j.profile=%s AND NOT j.archived
            AND ({jobs.state_sql(db, model, dispatch=True)})='completed' AND j.frame IN ({selected})
        """, (model, *args)).rowcount
    changed = 0
    if model == jobs.POSE_V4:
        changed += jobs.surface_store.retry_missing(db, selected, args) or 0
    return changed + db.execute(f"""
        UPDATE luma_ai.jobs j SET attempts=0,reason=NULL,lease=NULL,expires=NULL,archived=false
        WHERE j.profile=%s AND NOT j.held AND j.attempts>={jobs.MAX_ATTEMPTS}
          AND (j.expires IS NULL OR j.expires<=now()) AND (j.rerun OR j.{jobs.RESULT[model]} IS NULL)
          AND j.frame IN ({selected})
    """, (model, *args)).rowcount


def manage(db, device, payload):
    queue, action = payload.get("queue"), payload.get("action")
    frames = payload.get("frames", [""])
    if queue == "node" or action == "prefer":
        node = payload.get("node")
        if (payload.keys() != {"queue", "action", "node", "policy"}
                or not dispatch_jobs.valid_target(node)):
            return dict(state="invalid")
        if queue == "node":
            if action not in ("pause", "resume") or node is None:
                return dict(state="invalid")
            frames = [node]
        elif queue not in MODULES:
            return dict(state="invalid")
    elif (payload.keys() - {"queue", "action", "frames", "policy"} or queue not in (*MODULES, "cluster", "all")
            or action not in ("pause", "resume", "retry", "history", "missing", "rerun", "clear", "rebuild", "cancel")
            or (action in ("clear", "rebuild") and "frames" not in payload)
            or (queue in ("all", "cluster") and action not in ("pause", "resume"))
            or ("frames" in payload and (queue == "all" or not isinstance(frames, list)
                or not 1 <= len(frames) <= 100 or not all(isinstance(f, str) and f.count(".") <= 1
                and all(map(ratings._digest, f.split("."))) for f in frames)))):
        return dict(state="invalid")
    epoch, token = protection.head(db, writing=action in ("clear", "rebuild"))
    if not protection.check(db, device, dict(token=token))["current"]:
        return dict(state="changed")
    enabled = profiles(jobs.approvals(db))
    module = "face" if queue == "cluster" else queue
    if not enabled or (queue not in ("all", "node") and module not in enabled):
        return dict(state="disabled")
    # Same lock order as jobs.rated. A claim either commits first or sees
    # the new intent, even when its worker prefetched a demand response.
    db.execute("SELECT profile FROM luma_ai.schedules ORDER BY profile FOR UPDATE")
    generation, = db.execute("SELECT generation FROM luma_ai.rated_queue FOR UPDATE").fetchone()
    if payload.get("policy") != f"{epoch}.{generation}":
        return dict(state="stale")
    if queue == "node" and not db.execute("""
        SELECT 1 FROM public.devices WHERE role='worker' AND revoked IS NULL AND id::text=%s
    """, (node,)).fetchone():
        return dict(state="invalid")
    if action == "prefer":
        model = enabled[module]
        if node is not None and not scheduler.preferred(db, node, model):
            return dict(state="invalid")
        changed = db.execute("""
            UPDATE luma_ai.schedules SET node=%s WHERE profile=%s AND node IS DISTINCT FROM %s::uuid
        """, (node, jobs.policy_profile(model), node)).rowcount
    elif action not in ("pause", "resume"):
        if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
            return dict(state="offline")
        changed = recover(db, device, enabled[module], payload.get("frames"), action)
    elif action == "pause":
        changed = db.execute("""
            INSERT INTO luma_ai.task_pauses SELECT %s,unnest(%s::text[]) ON CONFLICT DO NOTHING
        """, (queue, frames)).rowcount
    else:
        changed = db.execute("DELETE FROM luma_ai.task_pauses WHERE queue=%s AND frame=ANY(%s::text[])",
                             (queue, frames)).rowcount
    if changed:
        db.execute("UPDATE luma_ai.rated_queue SET generation=generation+1")
    return dict(state="ok", changed=changed)


def routing(db, enabled, holds):
    """One entry per worker pairing, never the Mac's shared-library credential."""
    workers = {key: dict(id=key, name=name, seen=seen, online=online, models=[], pressures=[],
                         paused=("node", key) in holds, recent=0, seconds=None)
               for key, name, seen, online in db.execute("""
        SELECT id::text,name,extract(epoch FROM worker_seen)::bigint,
               coalesce(worker_seen>now() - %s * interval '1 second',false)
        FROM public.devices WHERE role='worker' AND revoked IS NULL ORDER BY name,id
    """, (scheduler.WORKER_TTL,))}
    preferred = {}
    for module, model in enabled.items():
        target = scheduler.read(db, jobs.policy_profile(model))["node"]
        if target in workers:
            preferred[module] = target
        for report in scheduler.nodes(db, model, include_holds=False):
            node = workers.get(report["id"])
            if not node:
                continue
            if report["compatible"] and (report["online"] or not node["online"]):
                node["models"].append(module)
            pressure = report["pressure"]
            if pressure and pressure not in node["pressures"]:
                node["pressures"].append(pressure)
    # Count only retained results with a measured, completed lease. Replaying
    # a submission cannot increase the count or reset its completion time.
    completed = " OR ".join(f"(profile='{model}' AND {jobs.RESULT[model]} IS NOT NULL)"
                            for model in enabled.values())
    for key, count, seconds in db.execute(f"""
        SELECT device::text,count(*),avg(seconds) FROM luma_ai.jobs
        WHERE expires IS NULL AND NOT rerun AND NOT held AND ({completed})
          AND started + seconds * interval '1 second' >= now() - interval '24 hours'
        GROUP BY device
    """):
        if key in workers:
            workers[key].update(recent=count, seconds=seconds)
    return dict(modules=list(enabled), preferred=preferred, nodes=list(workers.values()))


def overview(db, device, payload):
    """Read current dispatch rows, including manual and backfill work, never enrolling a photo."""
    cursor = payload.get("after", "")
    if (payload.keys() - {"after", "badge"} or not isinstance(cursor, str)
            or len(cursor) > 128 or "\0" in cursor or type(payload.get("badge", False)) is not bool):
        return dict(state="invalid")
    epoch, token = protection.head(db)
    enabled = profiles(jobs.approvals(db))
    if not enabled:
        return dict(state="disabled")
    if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
        return dict(state="offline")
    badge = payload.get("badge")
    if not badge and not protection.check(db, device, dict(token=token))["current"]:
        return dict(state="changed")
    blocked = sorted(jobs.exclusions(db))
    wait = scheduler.selection_wait(db)
    generation, = db.execute("SELECT generation FROM luma_ai.rated_queue").fetchone()
    holds = set(db.execute("SELECT queue,frame FROM luma_ai.task_pauses")) if not badge else set()
    paused = sorted(q for q, frame in holds if not frame)
    rows = []
    running = failed = 0
    more = None
    for module, model in sorted(enabled.items()):
        if not badge and cursor and cursor.partition(":")[0] > module:
            continue
        after = cursor.partition(":")[2] if cursor.startswith(module + ":") else ""
        state = jobs.state_sql(db, model, dispatch=True)
        if module == "pose" and jobs.surface_store.installed(db):
            state = f"""CASE WHEN j.rated AND EXISTS (SELECT FROM luma_ai.surface_views s
                WHERE s.frame=j.frame AND s.origin='mac') THEN 'completed' ELSE {state} END"""
        if module == "gemma" and jobs.backfill_paused(db):
            state = f"""CASE WHEN {jobs.backfill_only()} AND ({state})='waiting'
                        THEN 'held' ELSE {state} END"""
        query = f"""
            SELECT j.frame,j.device::text,j.transferred,j.input_bytes,j.reason,
                   NOT {jobs.manual_request(model)} AS automatic,{state} AS state,j.early OR j.rerun
            FROM luma_ai.jobs j
            WHERE j.profile=%s AND j.frame>%s AND (NOT j.archived OR ({state})<>'completed')
              AND (NOT j.rated OR j.early OR j.backfill OR j.{jobs.RESULT[model]} IS NOT NULL
                   OR j.expires>now() OR {positive("split_part(j.frame,'.',1)")})
              AND EXISTS(
                SELECT FROM {jobs.INPUTS[model]} i JOIN public.nas_groups g
                    ON g.location=i.location AND g.revision=i.revision
                WHERE i.frame=j.frame AND g.state='ready' AND g.photo=split_part(i.frame,'.',1)
                    AND NOT (i.parents && %s::text[])
                    AND NOT EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=i.location
                        AND d.frame=i.frame AND d.revision=i.revision AND d.action<>'restore'))
        """
        # semantic.publish uses the same result store as inference. The
        # publishing Mac is recorded as the writer, never as a worker.
        if module == "gemma":
            query += """ AND (j.vector IS NULL OR NOT EXISTS (
                SELECT FROM public.devices d WHERE d.id=j.device AND d.role='mac'))"""
        params = (model, after, blocked)
        if badge:
            active, errors = db.execute(f"""
                SELECT count(*) FILTER (WHERE state='active'),count(*) FILTER (WHERE state='failed')
                FROM ({query}) t
            """, params).fetchone()
            running += active
            failed += errors
            continue
        records = db.execute(query + " ORDER BY j.frame LIMIT 501", params).fetchall()
        schedule = scheduler.read(db, jobs.policy_profile(model))
        nodes = scheduler.nodes(db, model)
        available = any(node["online"] and node["compatible"] and node["pressure"] not in scheduler.STOP
                        for node in nodes)
        names = {node["id"]: node["name"] for node in nodes}
        pending = set()
        cluster = module == "face" and db.execute("SELECT to_regclass('luma_ai.face_pending')").fetchone()[0]
        if cluster:
            cluster_hold = scheduler.read(db, jobs.FACE_PROFILE, enrolling=True)["paused"] or "all" in paused
            pending = {frame for frame, in db.execute(
                "SELECT frame FROM luma_ai.face_pending WHERE frame=ANY(%s::text[])",
                ([record[0] for record in records],))}
        for frame, worker, offset, size, reason, automatic, status, early in records[:500]:
            if status == "waiting":
                if (module, frame) in holds:
                    status, reason = "held", "manual"
                elif schedule["paused"]:
                    status, reason = "held", schedule["reason"]
                elif automatic and wait:
                    status = "selection"
                elif not available:
                    status = "node"
            task = dict(frame=frame, queue=module, state=status)
            if early and status not in ("completed", "active"):
                task["early"] = True
            if (module, frame) in holds:
                task["paused"] = True
            if status in ("active", "completed", "failed") and worker:
                task.update(device=worker, node=names.get(worker))
            if status == "active":
                task.update(transferred=offset, inputBytes=size)
            if status in ("held", "failed"):
                task["reason"] = reason
            rows.append(task)
            if cluster and status == "completed":
                independent = ("cluster", frame) in holds
                blocked_cluster = cluster_hold or "cluster" in paused or independent
                rows.append(dict(frame=frame, queue="cluster", node="NAS", paused=independent,
                                 state="completed" if frame not in pending else
                                 "held" if blocked_cluster else "waiting"))
        if len(records) > 500:
            more = module + ":" + records[499][0]
            break
    if badge:
        return dict(state="ok", running=running, failed=failed)
    if more is None:
        after = cursor.partition(":")[2] if cursor.startswith("since:") else ""
        pending = db.execute(f"""
            WITH waiting AS (
                SELECT DISTINCT photo AS frame,NULL::text AS profile FROM public.rating_events o
                WHERE active AND local_original AND photo>%s AND {positive("o.photo")}
                  AND NOT EXISTS(SELECT FROM public.nas_groups g WHERE g.photo=o.photo AND g.state='ready')
                UNION SELECT split_part(frame,'.',1),profile FROM luma_ai.early_originals
                WHERE split_part(frame,'.',1)>%s AND device=%s
            ) SELECT frame,array_agg(profile) FROM waiting GROUP BY frame ORDER BY frame LIMIT 501
        """, (after, after, device)).fetchall()
        for frame, requests in pending[:500]:
            for module, model in enabled.items():
                if None in requests or model in requests:
                    independent = (module, frame) in holds
                    held = independent or module in paused or "all" in paused
                    rows.append(dict(queue=module, frame=frame, state="held" if held else "original",
                                     early=model in requests, paused=independent))
        if len(pending) > 500:
            more = "since:" + pending[499][0]
    return dict(state="ok", policy=f"{epoch}.{generation}", paused=paused, tasks=rows, after=more,
                selectionWait=wait, routing=None if cursor else routing(db, enabled, holds))
