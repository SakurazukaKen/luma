"""NAS analysis permissions. All operations run inside the caller's transaction."""
import base64
import json
import math
import time
import unicodedata
import uuid

import people
import ai_paths


def install(db):
    db.execute("""
        CREATE TABLE IF NOT EXISTS public.ai_policy(
            epoch bigint PRIMARY KEY, token uuid UNIQUE NOT NULL DEFAULT gen_random_uuid(),
            blocked text, clearing uuid UNIQUE);
        INSERT INTO public.ai_policy(epoch) VALUES (0) ON CONFLICT DO NOTHING;
        CREATE TABLE IF NOT EXISTS public.ai_deletions(
            id uuid, location text, frame text NOT NULL, files text[] NOT NULL,
            action text NOT NULL, purged double precision, seq bigserial UNIQUE,
            PRIMARY KEY(id,location));
        ALTER TABLE public.ai_deletions ADD COLUMN IF NOT EXISTS revision bigint;
        ALTER TABLE public.ai_deletions ADD COLUMN IF NOT EXISTS stamps jsonb;
        CREATE INDEX IF NOT EXISTS ai_removed ON public.ai_deletions(location) WHERE action <> 'restore';
        CREATE TABLE IF NOT EXISTS public.ai_gemma_invalidations(frame text PRIMARY KEY, epoch bigint NOT NULL);
        CREATE TABLE IF NOT EXISTS public.ai_receipts(device uuid PRIMARY KEY, token uuid NOT NULL)
    """)


def head(db, writing=False):
    # Serialize permission changes with claim, result commit and acknowledgement.
    db.execute("LOCK TABLE public.ai_policy IN " + ("SHARE ROW EXCLUSIVE" if writing else "SHARE") + " MODE")
    return db.execute("SELECT epoch,token::text FROM public.ai_policy ORDER BY epoch DESC LIMIT 1").fetchone()


def epoch(db):
    return head(db)[0]


def expire(db, now=None):
    """Return the number of legacy results whose final copy expired."""
    head(db)
    if not db.execute("SELECT to_regclass('luma_ai.results_v1')").fetchone()[0]:
        return 0
    cutoff = (time.time() if now is None else now) - 30 * 86400
    return db.execute("""
        WITH expired AS (
            SELECT split_part(frame,'.',1) AS photo FROM public.ai_deletions
            WHERE action <> 'restore' GROUP BY 1
            HAVING bool_and(action='purge') AND max(purged) <= %s
        ), discarded AS (
            SELECT unnest(string_to_array(d.frame,'.')) AS digest
            FROM public.ai_deletions d JOIN expired e ON split_part(d.frame,'.',1)=e.photo
            WHERE d.action='purge' AND NOT EXISTS (
                SELECT FROM public.nas_groups g WHERE g.state='ready' AND g.photo=e.photo)
        )
        DELETE FROM luma_ai.results_v1 r WHERE r.sha256 IN (SELECT digest FROM discarded)
        AND NOT EXISTS (SELECT FROM public.nas_groups g, jsonb_array_elements(g.files) f
                        WHERE g.state='ready' AND f->>'sha256'=r.sha256)
    """, (cutoff,)).rowcount


def advance(db, previous, blocked=None, clearing=None):
    db.execute("INSERT INTO public.ai_policy(epoch,blocked,clearing) VALUES (%s,%s,%s)",
               (previous + 1, blocked, clearing))
    if db.execute("SELECT to_regclass('luma_ai.photo_set_suggestions')").fetchone()[0]:
        db.execute("DELETE FROM luma_ai.photo_set_suggestions")
    # The original restore-compatible store is tied to a single file path.
    if db.execute("SELECT to_regclass('luma_ai.results_v1')").fetchone()[0]:
        if clearing:
            db.execute("DELETE FROM luma_ai.results_v1")
        elif blocked:
            ai_paths.prune(db, [blocked])
        elif not blocked:
            expire(db)
    if db.execute("SELECT to_regclass('luma_ai.jobs')").fetchone()[0]:
        import jobs
        jobs.reconcile(db, previous, blocked, clearing)
    # Optional derived stores implement this hook inside the same transaction.
    if db.execute("SELECT to_regprocedure('public.ai_reconcile(bigint)')").fetchone()[0]:
        db.execute("SELECT public.ai_reconcile(%s::bigint)", (previous + 1,))


def exclude(db, folder, remove):
    previous = head(db, True)[0]
    sql = ("DELETE FROM public.nas_exclusions WHERE folder=%s AND ai" if remove else
           "INSERT INTO public.nas_exclusions VALUES (%s,true) ON CONFLICT DO NOTHING")
    if db.execute(sql, (folder,)).rowcount:
        advance(db, previous, blocked=None if remove else folder)


def authorize(db, location, revision, expected_epoch):
    """Return only current, eligible members. Never accept a client-provided file path."""
    if epoch(db) != expected_epoch:
        return None
    row = db.execute("""
        SELECT files FROM public.nas_groups
        WHERE location=%s AND revision=%s AND state='ready'
        AND (SELECT online FROM public.nas_volume) FOR SHARE
    """, (location, revision)).fetchone()
    if not row or any(f.get("aiExcluded") for f in row[0]):
        return None
    parents = set(ai_paths.parents(location))
    if any(ai_paths.folded(folder) in parents
           for folder, in db.execute("SELECT folder FROM public.nas_exclusions WHERE ai")):
        return None
    return row[0]


def frame(photo, files):
    jpg = people.paired_jpeg(files)
    return photo + "." + jpg["sha256"] if jpg else photo


def removed(db, locations):
    return set(db.execute("""
        SELECT d.location,d.frame FROM public.ai_deletions d JOIN public.nas_groups g USING(location)
        WHERE d.location=ANY(%s) AND d.action <> 'restore' AND d.revision=g.revision
    """, (list(locations),)))


def deleted_stamps(db, locations):
    return list(db.execute("""
        SELECT location,frame,stamps FROM public.ai_deletions WHERE location=ANY(%s) AND action <> 'restore'
    """, (list(locations),)))


def publish(db, record):
    identifier = uuid.UUID(record["id"])
    path, source = record["location"], record["frame"]
    action, files = record["action"], record["files"]
    purged = record.get("purgedAt")
    if (not path or len(path.encode()) > 4096 or any(not p or p.startswith('.') for p in path.split('/'))
            or len(source.split('.')) > 2 or any(len(base64.b64decode(d, validate=True)) != 32 for d in source.split('.'))
            or action not in ('soft','purge','restore') or not isinstance(files, list) or not files
            or any('/' in name or not name or name.startswith('.') or
                   unicodedata.normalize("NFC", name.rpartition('.')[0].lower()) != path.rpartition('/')[2]
                   for name in files)
            or (action == 'purge') != (purged is not None)
            or purged is not None and (not math.isfinite(purged) or purged < 0)):
        raise ValueError("Invalid recycle record")
    changed = db.execute("""
        INSERT INTO public.ai_deletions AS d(id,location,frame,files,action,purged,revision,stamps)
        SELECT %s,%s,%s,%s,%s,%s,coalesce(%s,g.revision,0),g.stamps
        FROM (SELECT 1) seed LEFT JOIN public.nas_groups g ON g.location=%s AND g.revision=coalesce(%s, g.revision)
        ON CONFLICT(id,location) DO UPDATE SET action=excluded.action,purged=excluded.purged
        WHERE d.action='soft' AND excluded.action <> 'soft' AND d.frame=excluded.frame
    """, (identifier, path, source, files, action, min(purged, time.time()) if purged else purged,
         record.get("revision"), path, record.get("revision")))
    if not changed.rowcount:
        return False
    # Never re-instate a restored path here. The read-only scanner must first verify it.
    if action != 'restore':
        group = db.execute("""SELECT photo,files FROM public.nas_groups
                              WHERE location=%s AND state='ready' AND revision=(
                                  SELECT revision FROM public.ai_deletions WHERE id=%s AND location=%s
                              ) FOR UPDATE""", (path, identifier, path)).fetchone()
        if group and frame(*group) == source:
            db.execute("""UPDATE public.nas_groups SET state='removed',photo=NULL,files='[]',capture=NULL,
                          revision=DEFAULT WHERE location=%s""", (path,))
    return True


def sync(db, device, payload):
    records = payload.get("records", [])
    if not isinstance(records, list) or len(records) > 200:
        raise ValueError("Expected at most 200 recycle records")
    current, token = head(db, bool(records))
    if payload.get("token") and not db.execute(
            "SELECT 1 FROM public.ai_policy WHERE token::text=%s AND epoch=%s",
            (payload["token"], payload.get("epoch"))).fetchone():
        return dict(rollback=True)
    if records:
        changed = False
        for record in records:
            changed = publish(db, record) or changed
        if changed:
            advance(db, current)
            current, token = head(db)
    folders, history, deletions, restored, invalid = [], {}, [], [], {}
    offset = int(payload.get("after", 0))
    # Sizes include escaped Unicode. Leave room for envelope and separators.
    more = None
    budget = 3 * 1024 * 1024
    with db.cursor(name="policy_rows") as rows:
        rows.execute("""
            SELECT kind, item FROM (
                SELECT 0 AS kind, folder AS key, to_jsonb(folder) AS item FROM public.nas_exclusions WHERE ai
                UNION ALL
                SELECT 1, blocked, jsonb_build_array(blocked, max(epoch))
                FROM public.ai_policy WHERE blocked IS NOT NULL GROUP BY blocked
                UNION ALL
                SELECT 2, seq::text, jsonb_build_object(
                    'id',id, 'location',location, 'frame',frame, 'files',files,
                    'action',action, 'purgedAt',purged, 'revision',revision)
                FROM public.ai_deletions
                UNION ALL
                SELECT 3, frame, jsonb_build_array(frame,epoch) FROM public.ai_gemma_invalidations
            ) AS entries ORDER BY kind, key OFFSET %s
        """, (offset,))
        for kind, item in rows:
            size = len(json.dumps(item)) + 4
            if size > budget or len(deletions) + len(restored) == 200:
                if not (folders or history or deletions or restored or invalid):
                    raise ValueError("Protection record exceeds transport budget")
                more = offset
                break
            budget -= size
            offset += 1
            if kind == 0:
                folders.append(item)
            elif kind == 1:
                history[item[0]] = item[1]
            elif kind == 2:
                (restored if item["action"] == "restore" else deletions).append(item)
            else:
                invalid[item[0]] = item[1]
    cleared, = db.execute("SELECT coalesce(max(epoch),0) FROM public.ai_policy WHERE clearing IS NOT NULL").fetchone()
    # A new credential can belong to an existing library restored from an
    # offline backup. Its verified policy, not the pairing date, dates the
    # cached results. Only a first sync has no earlier policy to reconcile.
    if device and cleared and payload.get("initialSync", not payload.get("token")) is True:
        joined, = db.execute("SELECT joined_epoch FROM public.devices WHERE id=%s", (device,)).fetchone()
        if cleared <= joined:
            cleared = 0
    return dict(epoch=current, token=token, folders=folders, history=history, cleared=cleared,
                deletions=deletions, restored=restored, invalidGemma=invalid, more=more, surfacePublish=1, gemmaPublish=1)


def clear(db, device, payload):
    request = uuid.UUID(payload["id"])
    previous, _ = head(db, True)
    if not db.execute("SELECT 1 FROM public.ai_policy WHERE clearing=%s", (request,)).fetchone():
        advance(db, previous, clearing=request)
    return sync(db, device, {})


def ack(db, device, payload):
    if head(db) != (payload.get("epoch"), payload.get("token")):
        return dict(accepted=False)
    db.execute("""INSERT INTO public.ai_receipts VALUES (%s,%s)
                  ON CONFLICT(device) DO UPDATE SET token=excluded.token""", (device, payload["token"]))
    return dict(accepted=True)


def check(db, device, payload):
    _, token = head(db)
    done = db.execute("SELECT 1 FROM public.ai_receipts WHERE device=%s AND token=%s",
                      (device, token)).fetchone()
    reply = dict(current=bool(done) and token == payload.get("token"))
    if reply["current"] and payload.get("early") is True:
        import rated_jobs
        import jobs
        models = list(rated_jobs.profiles(jobs.approvals(db)).values())
        reply["early"] = [frame for frame, in db.execute("""
            SELECT DISTINCT frame FROM luma_ai.early_originals
            WHERE device=%s AND profile=ANY(%s::text[]) ORDER BY frame LIMIT 1000
        """, (device, models))] if models else []
    if reply["current"] and "checkInventory" in payload:
        # A no-op poll must not rotate the cursor underlying active face
        # selections and task submissions.
        reply["thumbnails"] = 1
        reply["inventoryCurrent"] = current_inventory(db, device, payload["checkInventory"])
        if reply["inventoryCurrent"] and payload.get("checkPeople") is True:
            # Only a paired Mac with a live people search needs the current
            # horizon. No names, membership or pixels leave this check.
            import face_groups
            try:
                reply["peopleVersion"], _ = face_groups.snapshot(db)
            except face_groups.Refused:
                pass
    if reply["current"] and payload.get("capabilities") is True:
        import jobs
        import surface_store

        # The sync protocol advertises support, never permission. Require a
        # current per-module decision before even sending a result. Withhold
        # the legacy flags too so older clients cannot send disabled modules.
        pose = jobs.approved(db, jobs.POSE_PROFILE) and surface_store.installed(db)
        gemma = jobs.approved(db, jobs.GEMMA_PROFILE) and bool(db.execute(
            "SELECT to_regclass(%s)", (jobs.SEMANTIC_DELTAS[jobs.GEMMA_PROFILE],)).fetchone()[0])
        reply.update(surfaceApproved=pose, gemmaApproved=gemma)
        if jobs.approved(db, jobs.FACE_PROFILE) and db.execute(
                "SELECT to_regclass('luma_ai.face_links')").fetchone()[0]:
            reply["faceExchange"] = 1
            reply["faceManifest"] = 1
        if pose:
            reply["surfacePublish"] = 1
        if gemma:
            reply["gemmaPublish"] = 1
            reply["gemmaManifest"] = 1
            reply["gemmaPriority"] = 1
            if db.execute("SELECT to_regclass('luma_ai.photo_set_suggestions')").fetchone()[0]:
                reply["setSuggestions"] = 1
    return reply


def current_inventory(db, device, cursor):
    """Match this device's completed inventory and pin it through the exchange."""
    if not isinstance(cursor, str) or not cursor or "\0" in cursor:
        return False
    db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
    return bool(db.execute("""
        SELECT 1 FROM public.mac_cursors WHERE device=%s AND token::text=%s
        AND revision=horizon AND checked=horizon
        AND horizon=(SELECT coalesce(max(revision),0) FROM public.nas_groups)
    """, (device, cursor)).fetchone())


def receipts(db):
    token = head(db)[1]
    return [dict(name=name, role=role, cleanup="revoked" if revoked else "processed" if done else "pending", id=str(identifier))
            for name, role, revoked, done, identifier in db.execute("""
        SELECT name,role,revoked,token=%s,id FROM public.devices
        LEFT JOIN public.ai_receipts ON device=id ORDER BY name,id
    """, (token,))]


def status(db, device, payload):
    after = payload.get("after", 0)
    page = []
    budget = 3 * 1024 * 1024
    for row in receipts(db)[after:]:
        budget -= len(json.dumps(row)) + 2
        if budget < 0:
            return dict(devices=page, more=after + len(page))
        page.append(row)
    return dict(devices=page)
