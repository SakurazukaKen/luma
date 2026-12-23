"""Bounded NAS analysis requests shared by the paired Mac and the Web administrator."""
import json
import re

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
        if profile == jobs.PROFILE and data["target"] is None and not extensions.issubset(jobs.POSE_FORMATS):
            # Legacy Large workers can omit their format list. Only rule out
            # extra formats when every live compatible worker declares limits.
            formats = [n["extensions"] for n in scheduler.nodes(db, profile) if n["online"] and n["compatible"]]
            if formats and all(formats) and not extensions.issubset(set().union(*formats)):
                return dict(state="unsupported")
        if not available(db, profile, data["target"], extensions):
            return dict(state="unavailable")
        if pending and not schedule(db, profile, pending, data["target"]):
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
    placeholders = ",".join(["%s"] * len(revisions))
    return dict(db.execute(f"""
        SELECT revision,frame FROM luma_ai.surface_views
        WHERE profile=%s AND origin='mac' AND revision IN ({placeholders})
    """, (profile, *revisions)))


def schedule(db, profile, inputs, target):
    """Retarget waiting work only. An existing result or lease always wins."""
    frames = sorted({item[3] for item in inputs})
    if profile == jobs.POSE_V4:
        # A detached variant cannot supply its own consent. Protect local
        # RGBA-only results from enrollment through an unreviewed duplicate.
        if db.execute("""
            SELECT 1 FROM luma_ai.jobs j WHERE j.profile=ANY(%s::text[]) AND j.frame=ANY(%s::text[])
              AND (j.held OR NOT EXISTS (
                  SELECT 1 FROM luma_ai.jobs base WHERE base.profile=%s AND base.frame=j.frame))
        """, (list(jobs.POSE_PROFILES), frames, jobs.POSE_PROFILE)).fetchone():
            return False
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
    db.execute(f"""
        INSERT INTO luma_ai.jobs AS j(profile,frame,priority,focus,target)
        SELECT %s,unnest(%s::text[]),2,true,%s::uuid
        ON CONFLICT(profile,frame) DO UPDATE SET focus=true,rated=false,target=excluded.target,lease=NULL,expires=NULL
        WHERE j.{jobs.RESULT[profile]} IS NULL AND NOT j.held AND j.attempts<{jobs.MAX_ATTEMPTS}
          AND (j.expires IS NULL OR j.expires<=now())
          AND (j.rated OR NOT j.focus OR j.target IS DISTINCT FROM excluded.target)
    """, (profile, frames, target))
    return True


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
