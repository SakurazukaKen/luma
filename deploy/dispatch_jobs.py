"""Bounded NAS analysis requests shared by the paired Mac and the Web administrator."""
import json
import re

import ai_paths
from job_results import validate_faces
import jobs
import protection
import scheduler


PROFILES = dict(jobs.PROFILES, pose=jobs.POSE_V4)


def valid_target(target):
    return target is None or (isinstance(target, str)
        and bool(re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", target)))


def valid_scope(data, *, mac, limit):
    if mac and any(not isinstance(data[k], str) or not 1 <= len(data[k]) <= 256 or "\0" in data[k]
                   for k in ("token", "inventory")):
        return False
    ids = data["revisions"]
    return (isinstance(ids, list) and 1 <= len(ids) <= limit
            and all(isinstance(i, str) and re.fullmatch("[1-9][0-9]{0,17}", i) for i in ids)
            and len(set(ids)) == len(ids))


def valid_request(data, *, mac, write):
    fields = {"module", "revisions"}
    if mac:
        fields.update(("token", "inventory"))
    if write:
        fields.update(("profile", "policy", "target"))
    if (data.keys() != fields or not isinstance(data["module"], str) or data["module"] not in PROFILES
            or (write and (not valid_target(data["target"]) or not isinstance(data["policy"], str)
                           or data["profile"] != PROFILES[data["module"]]))):
        return False
    return valid_scope(data, mac=mac, limit=100)


def mac_status(db, device, payload):
    return mac_request(db, device, payload, write=False)


def mac_enqueue(db, device, payload):
    return mac_request(db, device, payload, write=True)


def mac_authorization(db, device, payload):
    if not protection.check(db, device, payload)["current"]:
        return dict(state="changed")
    if not protection.current_inventory(db, device, payload["inventory"]):
        return dict(state="inventory")


def mac_request(db, device, payload, *, write):
    if not valid_request(payload, mac=True, write=write):
        return dict(state="invalid")
    if write:
        protection.head(db, writing=True)
    if error := mac_authorization(db, device, payload):
        return error
    return selected(db, payload, write=write)


def valid_folder(payload):
    fields = {"token", "inventory", "folder", "action"}
    action = payload.get("action")
    if action == "analyze":
        fields.add("modules")
        modules = payload.get("modules")
        if (not isinstance(modules, list) or not 1 <= len(modules) <= len(PROFILES)
                or not all(isinstance(m, str) and m in PROFILES for m in modules)
                or len(set(modules)) != len(modules)):
            return False
    elif action not in ("exclude", "include"):
        return False
    if payload.keys() != fields or any(not isinstance(payload[key], str)
                                       for key in ("folder", "token", "inventory")):
        return False
    folder = payload["folder"]
    return (0 < len(payload["token"]) <= 256 and len(payload["inventory"]) <= 256
            and "\0" not in payload["token"] + payload["inventory"]
            and folder.isprintable() and len(folder.encode()) <= 4096
            and "\\" not in folder and ":" not in folder
            and all(p and not p.startswith(".") and len(p.encode()) <= 255 for p in folder.split("/")))


def mac_folder(db, device, payload):
    """A shared directory rule outlives inventory changes. Dispatch uses a pinned inventory."""
    if not valid_folder(payload):
        return dict(state="invalid")
    protection.head(db, writing=True)
    if not protection.check(db, device, payload)["current"]:
        return dict(state="changed")
    action, folder = payload["action"], payload["folder"]
    if action == "exclude":
        # Persist the exact requested rule even if a parent was excluded
        # while this Mac was offline. Removing that parent must not undo it.
        protection.exclude(db, folder, False)
        return dict(state="ok")
    rules = [f for f, in db.execute("SELECT folder FROM public.nas_exclusions WHERE ai")]
    blocked = {ai_paths.folded(f) for f in rules}
    if not blocked.isdisjoint(ai_paths.parents(folder)):
        return dict(state="parent")
    direct = [f for f in rules if ai_paths.folded(f) == ai_paths.folded(folder)]
    if action == "include":
        # Never widen an include to an ancestor or remove an independent child rule.
        for rule in direct:
            protection.exclude(db, rule, True)
        return dict(state="ok")
    if direct:
        return dict(state="excluded")
    if not protection.current_inventory(db, device, payload["inventory"]):
        return dict(state="inventory")
    if db.execute("SELECT online FROM public.nas_volume FOR SHARE").fetchone() != (True,):
        return dict(state="offline")

    import rated_jobs
    approved = rated_jobs.profiles(jobs.approvals(db))
    disabled = [m for m in payload["modules"] if m not in approved]
    if len(disabled) == len(payload["modules"]):
        return dict(state="disabled", disabled=disabled)

    # Read only the same verified metadata as automatic enrollment. Workers
    # revalidate source files on claim. Never open a client-supplied path.
    inputs = []
    with db.cursor(name="folder_inputs") as cursor:
        cursor.execute("""
            SELECT location,revision,photo,files FROM public.nas_groups
            WHERE state='ready' AND starts_with(location,%s) ORDER BY location
        """, (folder + "/",))
        while rows := cursor.fetchmany(1000):
            supported = [r for r in rows if rated_jobs.frame_format(r[2], r[3]) in jobs.WORKER_FORMATS]
            inputs.extend(jobs.eligible_inputs(db, supported, blocked))
    counts = {}
    for module in payload["modules"]:
        if module in approved:
            profile = approved[module]
            local = published(db, profile, [item[2] for item in inputs])
            pending = [item for item in inputs if item[2] not in local]
            counts[module] = schedule(db, profile, pending, None, folder=True) if pending else 0
    return dict(state="ok", counts=counts, disabled=disabled)


def selection(db, data):
    """Caller has serialized policy and inventory changes. All requested copies must pass."""
    if db.execute("SELECT online FROM public.nas_volume FOR SHARE").fetchone() != (True,):
        return "offline", []
    revisions = [int(i) for i in data["revisions"]]
    rows = db.execute("""
        SELECT location,revision,photo,files FROM public.nas_groups
        WHERE state='ready' AND revision=ANY(%s::bigint[]) ORDER BY revision
    """, (revisions,)).fetchall()
    allowed = jobs.eligible_inputs(db, rows, jobs.exclusions(db))
    if len(allowed) != len(revisions):
        return "stale", []
    inputs = {item[2]: item for item in allowed}
    return None, [inputs[rev] for rev in revisions]


def mac_faces(db, device, payload):
    """Native only. A pending or unreviewed copy cannot reveal a duplicate's descriptor."""
    profile = jobs.FACE_PROFILE
    if payload.get("profile") != profile:
        return dict(state="incompatible")
    # Four frames × 64 faces × 512 long JSON numbers stay below the 4 MiB wire limit.
    if (payload.keys() != {"profile", "token", "inventory", "revisions"}
            or not valid_scope(payload, mac=True, limit=4)):
        return dict(state="invalid")
    if error := mac_authorization(db, device, payload):
        return error
    if not jobs.approved(db, profile):
        return dict(state="disabled")
    error, inputs = selection(db, payload)
    if error:
        return dict(state=error)
    epoch = protection.epoch(db)
    records = {revision: (frame, faces) for revision, frame, faces in db.execute(
        "SELECT i.revision,j.frame,j.faces " + jobs.current(profile) + """
        WHERE j.profile=%s AND i.revision=ANY(%s::bigint[]) AND j.faces IS NOT NULL
        FOR SHARE OF i,j
    """, (profile, [item[2] for item in inputs]))}
    rows = []
    for path, _, revision, frame in inputs:
        if revision not in records:
            continue
        stored, encoded = records[revision]
        if stored != frame:
            return dict(state="stale")
        try:
            # Verify both primary and paired JPEG stamps, without reading pixels.
            with jobs.source(db, path, revision, frame, epoch):
                faces = validate_faces(json.loads(encoded))
        except (OSError, ValueError, RecursionError):
            return dict(state="stale")
        rows.append(dict(revision=str(revision), frame=frame, faces=faces))
    return dict(state="ok", profile=profile, token=payload["token"], rows=rows)


def selected(db, data, *, write):
    profile = PROFILES[data["module"]]
    if not jobs.enabled(db, profile):
        return dict(state="disabled")
    epoch = protection.epoch(db)
    if write and data["policy"] != str(epoch):
        return dict(state="stale")
    error, ordered = selection(db, data)
    if error:
        return dict(state=error)
    if write:
        local = published(db, profile, [item[2] for item in ordered])
        pending = [item for item in ordered if item[2] not in local]
        try:
            extensions = set()
            for location, _, revision, frame in pending:
                with jobs.source(db, location, revision, frame, epoch) as (member, _):
                    extensions.add(member["path"].rpartition(".")[2].lower())
        except (OSError, ValueError):
            return dict(state="stale")
        if profile in (jobs.POSE_V4, jobs.FACE_PROFILE, jobs.GEMMA_PROFILE) and not extensions.issubset(jobs.WORKER_FORMATS):
            return dict(state="unsupported")
        if not available(db, profile, data["target"], extensions):
            return dict(state="unavailable")
        if pending and schedule(db, profile, pending, data["target"]) is None:
            return dict(state="stale")
    return dict(state="ok", profile=profile, policy=str(epoch),
                schedule=scheduler.read(db, jobs.policy_profile(profile)), **report(db, profile, ordered))


def available(db, profile, target, extensions):
    if target is None:
        return True
    return any(n["online"] and n["compatible"] and n["pressure"] not in scheduler.STOP
               and (not n["extensions"] or extensions.issubset(n["extensions"]))
               for n in scheduler.nodes(db, profile, target))


def published(db, profile, revisions):
    if profile != jobs.POSE_V4 or not revisions or not jobs.surface_store.installed(db):
        return {}
    return dict(db.execute("""
        SELECT revision,frame FROM luma_ai.surface_views
        WHERE profile=%s AND origin='mac' AND revision=ANY(%s::bigint[])
    """, (profile, list(revisions))))


def schedule(db, profile, inputs, target, *, folder=False):
    """Return changed jobs, or None for a stale selection. Folder actions preserve explicit routing."""
    frames = sorted({item[3] for item in inputs})
    if profile == jobs.POSE_V4:
        # A detached variant cannot supply its own consent. Protect local
        # RGBA-only results from enrollment through an unreviewed duplicate.
        blocked = {frame for frame, in db.execute("""
            SELECT j.frame FROM luma_ai.jobs j WHERE j.profile=ANY(%s::text[]) AND j.frame=ANY(%s::text[])
              AND (j.held OR NOT EXISTS (
                  SELECT 1 FROM luma_ai.jobs base WHERE base.profile=%s AND base.frame=j.frame))
        """, (list(jobs.POSE_PROFILES), frames, jobs.POSE_PROFILE))}
        if blocked:
            if not folder:
                return None
            frames = [frame for frame in frames if frame not in blocked]
            inputs = [item for item in inputs if item[3] not in blocked]
            if not frames:
                return 0
        # Only separately approved worker copies can open a shared job.
        # The independent Mac publication remains scoped to its revision.
        by_frame = {item[3]: item[2] for item in inputs}
        for frame, in db.execute("""
            SELECT frame FROM luma_ai.jobs WHERE profile=%s AND reason=%s AND frame=ANY(%s::text[])
        """, (profile, jobs.surface_store.MAC, frames)):
            jobs.queue_after_mac(db, by_frame[frame], frame)
        db.execute("""
            INSERT INTO luma_ai.jobs(profile,frame,reason)
            SELECT %s,unnest(%s::text[]),%s ON CONFLICT(profile,frame) DO NOTHING
        """, (jobs.POSE_PROFILE, frames, jobs.WINDOWS_ONLY))
    jobs.register_inputs(db, inputs, profile)
    # A single interactive request goes ahead of a previously queued folder.
    priority = scheduler.SINGLE_SHOT if not folder and len(frames) == 1 else 2
    return db.execute(f"""
        INSERT INTO luma_ai.jobs AS j(profile,frame,priority,focus,target)
        SELECT %s,unnest(%s::text[]),{priority},true,%s::uuid
        ON CONFLICT(profile,frame) DO UPDATE SET focus=true,rated=false,target=excluded.target,lease=NULL,expires=NULL,
            priority=greatest(j.priority,excluded.priority)
        WHERE j.{jobs.RESULT[profile]} IS NULL AND NOT j.held AND j.attempts<{jobs.MAX_ATTEMPTS}
          AND (j.expires IS NULL OR j.expires<=now())
          AND (NOT %s OR j.target IS NULL)
          AND (j.rated OR NOT j.focus OR j.target IS DISTINCT FROM excluded.target OR j.priority<excluded.priority)
    """, (profile, frames, target, folder)).rowcount


def report(db, profile, inputs):
    """Only a registered, current copy exposes another copy's job. No paths or image data."""
    revisions = {revision: frame for _, _, revision, frame in inputs}
    rows = {}
    if revisions:
        local = published(db, profile, revisions)
        ids = ",".join(["%s"] * len(revisions))
        anchor = ""
        if profile == jobs.POSE_V4:
            anchor = f""" AND EXISTS (SELECT 1 FROM luma_ai.jobs base WHERE base.frame=j.frame
                          AND base.profile='{jobs.POSE_PROFILE}')"""
        records = db.execute(f"""
            SELECT i.revision,j.frame,j.target,j.device,j.transferred,j.input_bytes,j.reason,
                   {jobs.state_sql(db, profile, dispatch=True)}
        """ + jobs.current(profile) + f" WHERE j.profile=%s AND i.revision IN ({ids})" + anchor,
            (profile, *revisions))
        for revision, frame, target, device, offset, size, reason, state in records:
            if frame != revisions[revision]:
                continue
            if local.get(revision) == frame:
                state, device, target = "completed", None, None
            elif profile == jobs.POSE_V4 and reason == jobs.surface_store.MAC:
                continue
            rows[revision] = dict(revision=str(revision), state=state, target=str(target) if target else None,
                                  device=str(device) if device and state in ("active", "completed") else None,
                                  transferred=offset if state == "active" else 0, inputBytes=size if state == "active" else 0)
    nodes = scheduler.nodes(db, profile)
    for node in nodes:
        for key, attr, state in (("active", "device", "active"), ("assigned", "target", "waiting")):
            node[key] = len({revisions[i] for i,row in rows.items()
                             if row[attr] and row[attr] == node["id"] and row["state"] == state})
    tasks = [rows.get(rev, dict(revision=str(rev), state="missing", target=None, device=None,
                                transferred=0, inputBytes=0)) for rev in revisions]
    return dict(dispatchProfile=profile, dispatchNodes=nodes, tasks=tasks)
