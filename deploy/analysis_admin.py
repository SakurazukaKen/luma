"""Single-admin Web actions on explicitly approved NAS analysis profiles."""
import asyncio
import os
import stat

from aiohttp import web

from ai_paths import folded
import dispatch_jobs
import rated_jobs
import ingest
import jobs
import protection
from query_cpu import consistent_metadata
import scheduler
import surface_store
from server import database


def selection(data):
    if "revisions" in data:
        ids = data["revisions"]
        if ("folder" in data or not isinstance(ids, list) or not 1 <= len(ids) <= 100 or
                any(not isinstance(i, str) or not i.isascii() or not i.isdecimal() or
                    not 1 <= len(i) <= 18 for i in ids)):
            raise ValueError
        return "g.revision=ANY(%s::bigint[])", [int(i) for i in ids]
    folder = data.get("folder", "." if data["action"] in ("configure", "status") else "")
    if not isinstance(folder, str) or not folder or "\x00" in folder:
        raise ValueError
    return "%s=ANY(i.parents)", folded(folder)


def update(db, action, frames, params):
    target = " WHERE profile=%s AND frame IN (" + frames + ")"
    profile = params[0]
    args = (profile, *params)
    scheduled = " WHERE " + jobs.queued(profile) + " AND j.frame IN (" + frames + ")"
    if profile == jobs.POSE_PROFILE and action in ("clear", "rebuild", "retry"):
        # Keep the non-dispatched permission row in sync with its Windows job.
        failed = (f" AND frame IN (SELECT frame FROM luma_ai.jobs WHERE profile='{jobs.POSE_V4}'"
                  + " AND " + jobs.retryable(profile) + ")") if action == "retry" else ""
        db.execute("UPDATE luma_ai.jobs SET held=%s" + target + " AND reason=%s" + failed,
                   (action == "clear", *args, jobs.WINDOWS_ONLY))
    if action in ("focus", "unfocus"):
        db.execute("UPDATE luma_ai.jobs AS j SET focus=%s" + scheduled, (action == "focus", *args))
    elif action in ("hold", "resume"):
        db.execute("UPDATE luma_ai.jobs SET held=%s" + target, (action == "hold", *args))
        if profile == jobs.POSE_PROFILE:
            for variant in jobs.POSE_PROFILES[1:]:
                db.execute("UPDATE luma_ai.jobs SET held=%s" + target, (action == "hold", variant, *params))
    elif action == "retry":
        if profile == jobs.POSE_PROFILE:
            surface_store.retry_missing(db, frames, params)
        db.execute("UPDATE luma_ai.jobs AS j SET attempts=0,reason=NULL,lease=NULL,expires=NULL,held=false,rated=false"
                   + scheduled + " AND " + jobs.retryable(profile), args)
    elif action in ("rebuild", "clear"):
        # Explicit scope actions apply to the entire selected frame, including
        # independently published Mac views, even while Windows is still queued.
        if profile == jobs.POSE_PROFILE and surface_store.installed(db):
            db.execute("DELETE FROM luma_ai.surface_views WHERE frame IN (" + frames + ")", params)
        affected = db.execute(f"""
            UPDATE luma_ai.jobs AS j SET {jobs.RESULT[profile]}=NULL,lease=NULL,expires=NULL,device=NULL,started=NULL,
              seconds=NULL,location=NULL,revision=NULL,epoch=NULL,transferred=0,input_bytes=0,
              attempts=0,reason=NULL,held=%s,rated=false
        """ + scheduled, (action == "clear", *args)).rowcount
        if profile == jobs.POSE_PROFILE:
            for variant in jobs.POSE_PROFILES[1:]:
                db.execute("DELETE FROM luma_ai.jobs AS j" + target + " AND NOT " + jobs.queued(profile),
                           (variant, *params, profile))
        if affected and profile in jobs.SEMANTIC_TABLES:
            db.execute(f"""UPDATE {jobs.SEMANTIC_DELTAS[profile]} SET seq=DEFAULT WHERE location IN (
                SELECT location FROM {jobs.SEMANTIC_TABLES[profile]} WHERE frame IN (""" + frames + "))", params)
        if affected and action == "clear":
            # Prevent restoring a pre-clear AI snapshot against the new core.
            previous = protection.epoch(db)
            if profile == jobs.GEMMA_PROFILE:
                # A returning Mac must discard pre-clear vectors even after
                # the queue was resumed while the Mac was disconnected.
                db.execute("""
                    INSERT INTO public.ai_gemma_invalidations(frame,epoch)
                    SELECT DISTINCT frame,%s FROM (""" + frames + """) cleared
                    ON CONFLICT(frame) DO UPDATE SET epoch=excluded.epoch
                """, (previous + 1, *params))
            protection.advance(db, previous)
    else:
        raise ValueError


def progress(db, scope, params, nodes):
    profile = params[0]
    state_query = jobs.state_sql(db, profile)
    # Use the same member digest as claim. Any approved copy in this
    # scope with a supported extension is sufficient for a shared frame.
    supported, args = "true", params
    if profile in (jobs.POSE_PROFILE, jobs.FACE_PROFILE):
        supported = f"""bool_or(j.{jobs.RESULT[profile]} IS NOT NULL OR EXISTS (
            SELECT FROM jsonb_array_elements(g.files) f
            WHERE f->>'sha256'=split_part(j.frame,'.',-1)
              AND lower(split_part(f->>'path','.',-1))=ANY(
                CASE WHEN j.profile='{jobs.POSE_PROFILE}' THEN %s::text[] ELSE %s::text[] END)
        ))"""
        args = (list(jobs.POSE_FORMATS), list(jobs.WORKER_FORMATS), *params)
    rows = db.execute(f"""
        SELECT grouping(device), device::text, state,count(*),count(seconds),avg(seconds),sum(bytes),
               count(*) FILTER (WHERE focus),sum(transferred)::bigint,sum(input_bytes)::bigint,
               count(*) FILTER (WHERE NOT supported)
        FROM (
            SELECT j.frame,j.device,j.focus,j.seconds,j.transferred,j.input_bytes,
                   octet_length(j.{jobs.RESULT[profile]}) AS bytes,{state_query} AS state,
                   {supported} AS supported
            {scope} GROUP BY j.profile,j.frame
        ) s GROUP BY GROUPING SETS ((state), (device,state))
    """, args)
    report = dict(total=0, waiting=0, completed=0, active=0, held=0, samples=0, resultBytes=0,
                  secondsPerFrame=None, failures={}, failed=[], focused=0)
    if profile in (jobs.POSE_PROFILE, jobs.FACE_PROFILE):
        report["unsupported"] = 0
    by_id = {node["id"]: node for node in nodes}
    for node in nodes:
        node.update(completed=0, samples=0, secondsPerFrame=None, resultBytes=0, active=0, failures={},
                    transferred=0, inputBytes=0)
    for overall, device, state, count, samples, mean, size, focused, transferred, total, unsupported in rows:
        if not overall:
            if device in by_id:
                node = by_id[device]
                if state == "completed":
                    node.update(completed=count, samples=samples, secondsPerFrame=mean, resultBytes=size)
                elif state == "active":
                    node.update(active=count, transferred=transferred, inputBytes=total)
                elif state not in ("held", "waiting"):
                    node["failures"][state] = count
            continue
        report["total"] += count
        report["focused"] += focused
        if state == "waiting" and unsupported:
            report["unsupported"] = unsupported
        if state == "completed":
            report.update(samples=samples, secondsPerFrame=mean, resultBytes=size)
        if state in ("completed", "active", "waiting", "held"):
            report[state] = count
        else:
            report["failures"][state] = count
    if profile in jobs.SEMANTIC_TABLES:
        # Older Web panels expect vectorBytes even when no vectors exist.
        for row in [report, *nodes]:
            row["vectorBytes"] = row["resultBytes"]
    if report["failures"]:
        report["failed"] = [dict(revision=str(revision), location=path, reason=reason, frame=frame)
                            for frame, revision, path, reason in db.execute(f"""
            SELECT DISTINCT ON (frame) frame,revision,location,reason FROM (
                SELECT j.frame,g.revision,i.location,{state_query} AS reason {scope}
            ) failed WHERE reason=ANY(%s::text[])
            ORDER BY frame,location LIMIT 100
        """, (*params, list(report["failures"])))]
    return report


def pose3d(db, inputs, files, action, paused, *, deferred=False, target=None):
    from people import paired_jpeg
    from ratings import primary

    # Only the reviewed copy of this exact frame can expose a shared job.
    # Read presence flags, never pose bytes or originals. The comparison
    # endpoint rechecks the source and selects the actual projection.
    if len(inputs) != 1:
        return {}
    location, _, revision, frame = inputs[0]
    main = primary(files)
    if not main or main["sha256"] != frame.partition(".")[0]:
        return {}
    extension = (paired_jpeg(files) or main)["path"].rpartition(".")[2].lower()
    row = db.execute("""
        SELECT CASE WHEN v4.pose IS NOT NULL THEN 'completed'
                    WHEN v4.expires>now() THEN 'active'
                    WHEN j.held OR v4.held THEN 'held'
                    WHEN v4.attempts>=%s THEN 'failed'
                    WHEN v4.frame IS NULL THEN 'available'
                    ELSE 'waiting' END,
               j.pose IS NULL AND (v3.pose IS NOT NULL OR v4.pose IS NOT NULL), v4.reason
    """ + jobs.current(jobs.POSE_PROFILE) + """
        LEFT JOIN luma_ai.jobs v3 ON v3.frame=j.frame AND v3.profile=%s
        LEFT JOIN luma_ai.jobs v4 ON v4.frame=j.frame AND v4.profile=%s
        WHERE j.profile=%s AND i.location=%s AND i.revision=%s AND j.frame=%s
    """, (jobs.MAX_ATTEMPTS, jobs.POSE_V3, jobs.POSE_V4, jobs.POSE_PROFILE, location, revision, frame)).fetchone()
    if row and surface_store.has_local(db, revision, frame):
        row = ("completed", True, surface_store.MAC)
    elif extension not in jobs.WORKER_FORMATS:
        return {}
    elif row and row[2] == surface_store.MAC:
        # A previous release could leave another copy enrolled without its
        # own view. Make it possible to approve the worker job there too.
        row = ("available", False, None)
    online = any(n.get("online") is True and n.get("compatible") is True and n.get("backend") in ("cuda", "mac")
                 and n.get("pressure") not in scheduler.STOP and (not target or n["id"] == target)
                 and extension in (n.get("extensions") or jobs.POSE_FORMATS)
                 for n in scheduler.nodes(db, jobs.POSE_V4))
    if target and not online:
        return {}
    if not row:
        # Never expose results from an unreviewed copy or adopt a detached
        # upgrade. A distinct action explicitly authorizes this first copy.
        if action not in ("status", "start3d") or (not online and not deferred) or paused or db.execute("""
            SELECT 1 FROM luma_ai.jobs other WHERE frame=%s AND profile IN (%s,%s,%s,%s)
              AND (other.held OR NOT EXISTS (
                  SELECT 1 FROM luma_ai.jobs base WHERE base.profile=%s AND base.frame=other.frame))
        """, (frame, *jobs.POSE_PROFILES, jobs.POSE_PROFILE)).fetchone():
            return {}
        if action == "status":
            return dict(canStart3d=True)
        queued = jobs.start_sam3d(db, inputs)
        if queued is None:
            return {}
        # This copy may now share a previously approved frame's live result.
        extra = pose3d(db, inputs, files, "status", paused)
        if queued and extra:
            extra["queued3d"] = True
        return extra
    state, has_result, _ = row
    extra = {}
    if action == "enqueue3d" and state in ("available", "failed"):
        # The exclusive policy lock covers both this check and the insert.
        if not jobs.enqueue_sam3d(db, revision):
            return {}
        extra["queued3d"] = True
        state = "waiting"
    extra["pose3d"] = dict(state=state, online=online)
    if has_result:
        extra["hasPoseResult"] = True
    return extra


def storage():
    with database() as db:
        report = dict(backupBytes=None, checked=None)
        if db.execute("SELECT to_regclass('public.backup_usage')").fetchone()[0]:
            row = db.execute("SELECT core,ai,extract(epoch FROM checked)::bigint FROM public.backup_usage").fetchone()
            if row:
                report.update(backupBytes=row[0]+row[1], core=row[0], ai=row[1], checked=row[2])
    sizes = {"preview": 0, "thumb": 0}
    with os.scandir(os.getenv("WEB_PREVIEWS", "/cache/previews")) as files:
        for entry in files:
            kind = entry.name.split("-")[1] if entry.name.startswith("v1-") else ""
            if kind in sizes:
                try:
                    info = entry.stat(follow_symlinks=False)
                except FileNotFoundError:
                    continue
                if stat.S_ISREG(info.st_mode):
                    sizes[kind] += info.st_size
    return dict(report, **sizes)


def selection_activity(payload):
    with database() as db:
        return scheduler.selection(db, None, payload)


def panel(data):
    if not isinstance(data, dict) or "action" not in data:
        raise ValueError
    action = data["action"]
    if action == "early":
        with database() as db:
            return rated_jobs.early(db, None, {k: v for k, v in data.items() if k != "action"})
    if action == "rated":
        payload = {k: v for k, v in data.items() if k != "action"}
        if not rated_jobs.valid(payload):
            return dict(state="invalid")
        with database() as db:
            return rated_jobs.control(db, payload)
    if "target" in data and (action not in ("dispatch", "start3d", "enqueue3d")
                             or not dispatch_jobs.valid_target(data["target"])):
        raise ValueError
    if action == "storage":
        return storage()
    if action == "dispatch":
        request = {key: item for key, item in data.items() if key != "action"}
        if not dispatch_jobs.valid_request(request, mac=False, write=True):
            raise ValueError
        with database() as db:
            protection.head(db, writing=True)
            db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
            response = dispatch_jobs.selected(db, request, write=True)
            if response["state"] == "ok":
                response["profile"] = jobs.PROFILES[data["module"]]
            return response
    if action == "enqueue" and "revisions" not in data:
        raise ValueError
    module = data.get("module", "gemma")
    if not isinstance(module, str) or module not in jobs.PROFILES:
        raise ValueError
    profile = data.get("profile", jobs.PROFILES[module])
    if profile not in jobs.PROFILES.values() or ("module" in data and profile != jobs.PROFILES[module]):
        raise ValueError
    if profile == jobs.GEMMA_PROFILE and not consistent_metadata(data):
        raise ValueError
    condition, value = selection(data)
    windows = action in ("enqueue3d", "start3d")
    if windows and (
            data.keys() - {"target"} != {"action", "module", "profile", "policy", "revisions"} or module != "pose"
            or not isinstance(data["policy"], str) or len(value) != 1 or data["revisions"][0].startswith("0")):
        raise ValueError
    scope = jobs.current(profile) + " WHERE " + jobs.queued(profile) + " AND " + condition
    with database() as db:
        if action == "clear" or windows:
            protection.head(db, writing=True)
        if not jobs.approved(db, profile):
            return dict(state="disabled", total=0, ingest=ingest.progress(db))
        if action != "status":
            if data.get("profile") != profile:
                raise ValueError
            if (action == "enqueue" or "policy" in data) and data.get("policy") != str(protection.epoch(db)):
                return dict(state="stale", ingest=ingest.progress(db))
        if "revisions" in data or action != "status":
            db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
        if "revisions" in data:
            if db.execute("SELECT online FROM public.nas_volume FOR SHARE").fetchone() != (True,):
                return dict(state="offline", ingest=ingest.progress(db))
            rows = db.execute("""
                SELECT location,revision,photo,files FROM public.nas_groups
                WHERE state='ready' AND revision=ANY(%s::bigint[])
                ORDER BY revision
            """, (value,)).fetchall()
            if len(rows) != len(set(value)):
                return dict(state="stale", ingest=ingest.progress(db))
            inputs = jobs.eligible_inputs(db, rows, jobs.exclusions(db))
            value = [revision for _, _, revision, _ in inputs]
        params = (profile, value)
        if action != "status" and not windows:
            if action == "configure":
                scheduler.configure(db, profile, data)
            elif action == "enqueue":
                jobs.prioritize_inputs(db, inputs, profile)
            else:
                update(db, action, "SELECT j.frame " + scope, params)
        rule = scheduler.read(db, profile)
        extra = {}
        if module == "pose" and len(data.get("revisions", ())) == 1:
            extra = pose3d(db, inputs, rows[0][3], action, rule["paused"],
                           deferred="target" in data, target=data.get("target"))
            if windows and not extra:
                return dict(state="stale", ingest=ingest.progress(db))
            if "target" in data and extra.get("queued3d"):
                db.execute("UPDATE luma_ai.jobs SET target=%s WHERE profile=%s AND frame=%s",
                           (data["target"], jobs.POSE_V4, inputs[0][3]))
        nodes = scheduler.nodes(db, profile) if "revisions" in data else scheduler.module_nodes(db, profile)
        report = progress(db, scope, params, nodes)
        if "revisions" in data:
            eligible = len({frame for _, _, _, frame in inputs})
            report.update(eligible=eligible, missing=eligible - report["total"])
            dispatch_profile = jobs.POSE_V4 if profile == jobs.POSE_PROFILE else profile
            report.update(dispatch_jobs.report(db, dispatch_profile, inputs))
        return dict(state="ok", profile=profile, policy=str(protection.epoch(db)), nodes=nodes, **report, **extra,
                    disk=rule.pop("disk"), schedule=rule, ingest=ingest.progress(db))


async def analysis(request):
    try:
        return web.json_response(await asyncio.to_thread(panel, await request.json()))
    except ValueError:
        raise web.HTTPBadRequest()
