"""Selected SAM bodies, scoped to an approved NAS copy and its exact analysis frame."""

import base64
from collections import Counter
import hashlib
import json
from statistics import median
import struct

from job_results import POSE_PROFILE, POSE_V4, validate_guide, validate_pose
import people
import protection


TOPOLOGY = "f2ac1f031a34dc4fd475b5d735904a65c2cd1b76a37c77ff2c44cb77597a5c36"


def valid_surface(mesh, pose):
    if (not isinstance(mesh, dict) or mesh.keys() != {"format", "width", "height", "vertices", "faces"}
            or mesh["format"] != "mhr-lod1-v1"
            or any(type(mesh[k]) != int or mesh[k] != pose[k] for k in ("width", "height"))):
        return False

    def decode(key, size):
        value = mesh[key]
        if not isinstance(value, str) or len(value) != 4*((size+2)//3):
            raise ValueError
        raw = base64.b64decode(value, validate=True)
        if len(raw) != size or base64.b64encode(raw).decode() != value:
            raise ValueError
        return raw

    try:
        faces = decode("faces", 36874*3*2)
        if hashlib.sha256(faces).hexdigest() != TOPOLOGY:
            return False
        vertices = decode("vertices", 18439*3*4)
    except ValueError:
        return False
    depths = []
    for x, y, z in struct.iter_unpack("<fff", vertices):
        if not (abs(x) <= 16 and abs(y) <= 16 and 0 < z <= 16):
            return False
        depths.append(z)
    return median(depths) == 1


def unique_guide(pose, guide):
    # Mac cache hits require exact equality AND no competing person within
    # the worker's tolerance. A detection index is not an identity.
    try:
        validate_guide(guide)
    except ValueError:
        return False
    candidates = [b["guide"] for b in pose["bodies"] if "guide" in b]
    return guide in candidates and sum(
        all(abs(a-b) <= 1e-5 for name, ray in guide.items() for a, b in zip(ray, other[name]))
        for other in candidates) == 1


def bounds(body, width, height):
    points = [(p["x"]*width, p["y"]*height) for p in body["joints"].values() if p["confidence"] >= .3]
    if len(points) < 3:
        return None
    x, y = zip(*points)
    if max(y) == min(y):
        return None
    pad = .1 * max(max(x)-min(x), max(y)-min(y))
    return max(0, min(x)-pad), max(0, min(y)-pad), min(width, max(x)+pad), min(height, max(y)+pad)


def overlaps(a, b):
    if b is None:
        return False
    width = min(a[2], b[2]) - max(a[0], b[0])
    height = min(a[3], b[3]) - max(a[1], b[1])
    area = sum((right-left)*(bottom-top) for left, top, right, bottom in (a, b))
    return width > 0 and height > 0 and width*height >= (area - width*height)*.5


def assignments(pose, edits):
    # Match SubjectPose.swift in pixel space, before excluding incomplete
    # detections. A competing body must never make a match seem unique.
    w, h = pose["width"], pose["height"]
    candidates = [bounds(body, w, h) for body in pose["bodies"]]
    hits, uses, hidden = {}, Counter(), set()
    for row in edits:
        left, top, right, bottom = row["person"]["box"]
        box = left*w, top*h, right*w, bottom*h
        matches = [i for i, area in enumerate(candidates) if overlaps(box, area)]
        if row["person"]["role"] not in ("primary", "secondary"):
            hidden.update(matches)
        hits[row["id"]] = matches
        uses.update(matches)
    return {m[0]: key for key, m in hits.items() if len(m) == 1 and uses[m[0]] == 1}, hidden


def cache_guides(pose, edits, stored=()):
    # Apply the Web menu's background / ignored masking. Ambiguity is
    # checked against ALL detections, never just the remaining visible set.
    _, hidden = assignments(pose, edits)
    return [body["guide"] for index, body in enumerate(pose["bodies"])
            if index not in hidden and unique_guide(pose, body.get("guide"))
            and person(body["guide"]) not in stored]


FORMAT = "mhr-lod1-v1"
MAC = "mac-surface"


def install(db):
    """Incremental upgrade under the same policy lock as pose installation."""
    db.execute("""
        CREATE TABLE IF NOT EXISTS luma_ai.surface_cameras(
            profile text, frame text, lease uuid NOT NULL,
            focal35 double precision CHECK(focal35 BETWEEN 1 AND 65535), retained_until timestamptz,
            PRIMARY KEY(profile,frame),
            FOREIGN KEY(profile,frame) REFERENCES luma_ai.jobs(profile,frame) ON DELETE CASCADE);
        CREATE TABLE IF NOT EXISTS luma_ai.surface_topology(
            format text PRIMARY KEY, faces bytea NOT NULL CHECK(octet_length(faces)=221244));
        CREATE TABLE IF NOT EXISTS luma_ai.surface_views(
            revision bigint NOT NULL, profile text NOT NULL, frame text NOT NULL,
            origin text NOT NULL CHECK(origin IN ('mac','worker')),
            focal35 double precision CHECK(focal35 BETWEEN 1 AND 65535),
            pose bytea NOT NULL, version bytea NOT NULL UNIQUE CHECK(octet_length(version)=32),
            PRIMARY KEY(revision,origin),
            FOREIGN KEY(profile,frame) REFERENCES luma_ai.jobs(profile,frame) ON DELETE CASCADE);
        CREATE INDEX IF NOT EXISTS surface_frames ON luma_ai.surface_views(frame);
        CREATE TABLE IF NOT EXISTS luma_ai.surface_meshes(
            version bytea REFERENCES luma_ai.surface_views(version) ON DELETE CASCADE,
            person bytea CHECK(octet_length(person)=32),
            format text NOT NULL REFERENCES luma_ai.surface_topology(format),
            vertices bytea NOT NULL CHECK(octet_length(vertices)=221268),
            seal bytea NOT NULL CHECK(octet_length(seal)=32),
            PRIMARY KEY(version,person));
        REVOKE ALL ON luma_ai.surface_cameras,luma_ai.surface_views,luma_ai.surface_meshes,luma_ai.surface_topology FROM PUBLIC;
        CREATE OR REPLACE FUNCTION luma_ai.drop_surface_copy() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            DELETE FROM luma_ai.surface_views WHERE revision=OLD.revision;
            RETURN NULL;
        END $$;
        CREATE OR REPLACE TRIGGER drop_surface_copy AFTER DELETE OR UPDATE OF frame, revision
            ON luma_ai.pose_inputs FOR EACH ROW EXECUTE FUNCTION luma_ai.drop_surface_copy();
    """)
    install_reset(db)
    db.execute("""
        CREATE OR REPLACE TRIGGER reset_surfaces AFTER UPDATE OF pose ON luma_ai.jobs
            FOR EACH ROW WHEN (OLD.pose IS NOT NULL AND OLD.pose IS DISTINCT FROM NEW.pose)
            EXECUTE FUNCTION luma_ai.reset_surfaces()
    """)


def install_reset(db):
    # A worker projection is frame-wide. A Mac projection belongs only to
    # its approved revision and is independent of any worker computation.
    db.execute("""
        ALTER TABLE luma_ai.surface_cameras
            ALTER COLUMN lease DROP NOT NULL,
            ADD COLUMN IF NOT EXISTS stage text,
            ADD COLUMN IF NOT EXISTS requested bytea[];
        ALTER TABLE luma_ai.surface_meshes ADD COLUMN IF NOT EXISTS automatic boolean NOT NULL DEFAULT false;
        CREATE INDEX IF NOT EXISTS pending_surface_repairs ON luma_ai.surface_cameras(frame)
            WHERE stage='pending';
        CREATE OR REPLACE FUNCTION luma_ai.reset_surfaces() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            DELETE FROM luma_ai.surface_views WHERE profile=OLD.profile AND frame=OLD.frame AND origin='worker';
            DELETE FROM luma_ai.surface_cameras WHERE profile=OLD.profile AND frame=OLD.frame;
            RETURN NULL;
        END $$
    """)


def installed(db):
    return bool(db.execute("SELECT to_regclass('luma_ai.surface_views')").fetchone()[0])


def progress_sql(failure="failed"):
    """A stored projection can still have outstanding work for this frame."""
    return f"""WHEN c.stage='collecting' THEN CASE WHEN c.retained_until>now() THEN 'active' ELSE '{failure}' END
               WHEN c.stage='pending' THEN CASE WHEN j.held THEN 'held' ELSE 'waiting' END
               WHEN c.stage='repair' THEN CASE WHEN j.expires>now() THEN 'active' ELSE '{failure}' END"""


def retry_missing(db, frames, params):
    """Reopen a failed mesh once. Keep the projection, rating gate and original assignment."""
    import rated_jobs

    if installed(db):
        return db.execute(f"""
            UPDATE luma_ai.surface_cameras c SET stage='pending'
            FROM luma_ai.jobs j WHERE c.profile=j.profile AND c.frame=j.frame AND j.profile=%s
              AND j.pose IS NOT NULL AND NOT j.held AND j.frame IN ({frames})
              AND CASE {progress_sql()} END='failed'
              AND {rated_jobs.positive("split_part(j.frame,'.',1)")}
        """, (POSE_V4, *params)).rowcount


def upgrade(db):
    # Do not install, reapprove or re-enroll any module during a restart.
    if db.execute("SELECT to_regclass('luma_ai.pose_inputs')").fetchone()[0]:
        protection.head(db, writing=True)
        if installed(db):
            install_reset(db)
        else:
            install(db)


def has_local(db, revision, frame):
    return installed(db) and bool(db.execute("""
        SELECT 1 FROM luma_ai.surface_views
        WHERE revision=%s AND profile=%s AND frame=%s AND origin='mac'
    """, (revision, POSE_V4, frame)).fetchone())


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def digest(value):
    return hashlib.sha256(value).digest()


def version(revision, result):
    # Include the full observation, pixel digest and lens, not only image size.
    return digest(encode([revision, result["frame"], result["profile"], FORMAT, "focal35-v1",
                          result.get("origin", "worker"), result.get("focal35"), result["pose"]]))


def person(guide):
    # Treat 1 and 1.0 as the same ray across JSON implementations.
    return digest(encode({name: [float(v) for v in ray] for name, ray in guide.items()}))


def valid_focal(data):
    return ("focal35" not in data or
            (type(data["focal35"]) in (int, float) and 1 <= data["focal35"] <= 65535))


def save(db, revision, result, guide, mesh, *, automatic=False):
    key, selected = version(revision, result), person(guide)
    vertices, faces = (base64.b64decode(mesh[k], validate=True) for k in ("vertices", "faces"))
    db.execute("""
        INSERT INTO luma_ai.surface_topology AS t VALUES(%s,%s)
        ON CONFLICT(format) DO UPDATE SET faces=excluded.faces WHERE t.faces<>excluded.faces
    """, (FORMAT, faces))
    db.execute("""
        INSERT INTO luma_ai.surface_views VALUES(%s,%s,%s,%s,%s,%s,%s)
        ON CONFLICT(revision,origin) DO NOTHING
    """, (revision, POSE_V4, result["frame"], result.get("origin", "worker"), result.get("focal35"),
          encode(result["pose"]), key))
    # An incompatible view or concurrent replacement must not adopt this person's geometry.
    stored = db.execute("""
        SELECT version FROM luma_ai.surface_views WHERE revision=%s AND origin=%s FOR SHARE
    """, (revision, result.get("origin", "worker"))).fetchone()
    if stored != (key,):
        return False
    seal = digest(key + selected + vertices)
    inserted = db.execute("""
        INSERT INTO luma_ai.surface_meshes(version,person,format,vertices,seal,automatic)
        VALUES(%s,%s,%s,%s,%s,%s)
        ON CONFLICT(version,person) DO NOTHING
    """, (key, selected, FORMAT, vertices, seal, automatic)).rowcount
    if not inserted and db.execute("""
        SELECT seal,vertices FROM luma_ai.surface_meshes WHERE version=%s AND person=%s
    """, (key, selected)).fetchone() != (seal, vertices):
        return False
    if result.get("origin", "worker") == "worker":
        finish_meshes(db, revision, result, key)
    return True


def relocate_views(db, old_revision, new_revision):
    """Rekey a renamed copy before updating pose_inputs fires drop_surface_copy."""
    if not installed(db):
        return
    views = db.execute("""
        SELECT profile,frame,origin,focal35,pose,version FROM luma_ai.surface_views
        WHERE revision=%s FOR UPDATE
    """, (old_revision,))
    for profile, frame, origin, focal35, pose, key in views:
        result = dict(profile=profile, frame=frame, origin=origin, focal35=focal35, pose=json.loads(pose))
        if version(old_revision, result) != key:
            raise ValueError("Inconsistent surface version")
        # Move both ends of the foreign key in one statement. A bad seal
        # leaves a reference to the old key, aborting the move instead of
        # certifying damaged geometry under the new revision.
        db.execute("""
            WITH moved AS (
                UPDATE luma_ai.surface_views SET revision=%s, version=%s
                WHERE version=%s RETURNING version
            )
            UPDATE luma_ai.surface_meshes m
            SET version=moved.version, seal=sha256(moved.version || m.person || m.vertices)
            FROM moved WHERE m.version=%s AND m.seal=sha256(m.version || m.person || m.vertices)
        """, (new_revision, version(new_revision, result), key, key))


def finish_meshes(db, revision, result, key):
    """A manual submission can also fill the last gap in this exact worker view."""
    row = db.execute("""
        SELECT c.requested FROM luma_ai.surface_cameras c JOIN luma_ai.jobs j USING(profile,frame)
        WHERE c.profile=%s AND c.frame=%s AND j.revision=%s AND c.stage IN ('pending','repair','collecting')
        FOR UPDATE OF c
    """, (POSE_V4, result["frame"], revision)).fetchone()
    if not row:
        return
    stored = known_people(db, key)
    if row[0]:
        if not stored.issuperset(row[0]):
            return
    else:
        # A projection-only repair may fail before the first offer. Use
        # the same background/ignored exclusions as the manual selection.
        photo, files = db.execute("SELECT photo,files FROM public.nas_groups WHERE revision=%s", (revision,)).fetchone()
        if cache_guides(result["pose"], subject_edits(db, photo, files), stored):
            return
    db.execute("UPDATE luma_ai.surface_cameras SET stage='ready' WHERE profile=%s AND frame=%s",
               (POSE_V4, result["frame"]))


def shared_key(db, revision, result, selected):
    """Only the automatic worker layer can be shared between authorized copies."""
    import jobs
    import rated_jobs

    frame = result["frame"]
    if result.get("origin", "worker") != "worker" or not rated_jobs.is_rated(db, frame):
        return None
    row = db.execute("""
        SELECT v.revision, v.version, origin.location, target.location
        FROM luma_ai.surface_cameras c
        JOIN luma_ai.jobs j USING(profile,frame)
        JOIN luma_ai.surface_views v ON v.frame=c.frame AND v.profile=c.profile AND v.origin='worker'
            AND v.revision=j.revision
        JOIN luma_ai.surface_meshes m ON m.version=v.version AND m.automatic AND m.person=%s
        JOIN luma_ai.pose_inputs origin ON origin.frame=c.frame AND origin.revision=v.revision
        JOIN luma_ai.pose_inputs target ON target.frame=c.frame AND target.revision=%s
        WHERE c.profile=%s AND c.frame=%s AND %s=ANY(c.requested) AND v.revision<>target.revision
          AND NOT EXISTS (SELECT FROM luma_ai.surface_views m WHERE m.revision=target.revision AND m.origin='mac')
    """, (selected, revision, POSE_V4, frame, selected)).fetchone()
    if not row or row[1] != version(row[0], result) or not jobs.approved(db, POSE_PROFILE):
        return None
    epoch = protection.epoch(db)
    try:
        with jobs.source(db, row[2], row[0], frame, epoch), jobs.source(db, row[3], revision, frame, epoch):
            return row[1]
    except OSError:
        return None


def load(db, revision, result, guide):
    if not installed(db) or not unique_guide(result["pose"], guide):
        return None
    key, selected = version(revision, result), person(guide)
    sql = """
        SELECT m.vertices,m.seal,t.faces FROM luma_ai.surface_meshes m
        JOIN luma_ai.surface_topology t USING(format)
        WHERE m.version=%s AND m.person=%s AND m.format=%s
    """
    row = db.execute(sql, (key, selected, FORMAT)).fetchone()
    if not row:
        key = shared_key(db, revision, result, selected)
        if not key:
            return None
        row = db.execute(sql, (key, selected, FORMAT)).fetchone()
        if not row:
            return None
    vertices, seal, faces = row
    if digest(key + selected + vertices) != seal:
        return None
    pose = result["pose"]
    mesh = dict(format=FORMAT, width=pose["width"], height=pose["height"],
                vertices=base64.b64encode(vertices).decode(), faces=base64.b64encode(faces).decode())
    return mesh if valid_surface(mesh, pose) else None


def local(db, revision, frame):
    if not installed(db):
        return None
    row = db.execute("""
        SELECT pose,focal35,version FROM luma_ai.surface_views
        WHERE revision=%s AND frame=%s AND profile=%s AND origin='mac' FOR SHARE
    """, (revision, frame, POSE_V4)).fetchone()
    if not row:
        return None
    try:
        pose = validate_pose(json.loads(row[0]), POSE_V4)
        result = dict(frame=frame, profile=POSE_V4, pose=pose, origin="mac")
        if row[1] is not None:
            result["focal35"] = row[1]
        if valid_focal(result) and version(revision, result) == row[2]:
            return result
    except (ValueError, TypeError, RecursionError):
        pass
    return None


def publish(db, device, payload):
    import jobs

    if payload.get("profile") != POSE_V4:
        return dict(state="incompatible")
    required = {"profile", "token", "inventory", "location", "frame", "pose", "guide", "mesh"}
    if (not required <= payload.keys() <= required | {"focal35"} or not valid_focal(payload)
            or any(not isinstance(payload[k], str) or not payload[k] or "\0" in payload[k]
                   for k in ("token", "inventory", "location", "frame"))):
        return dict(state="invalid")
    try:
        pose = validate_pose(payload["pose"], POSE_V4)
    except (TypeError, ValueError, KeyError):
        return dict(state="invalid")
    guide, mesh = payload["guide"], payload["mesh"]
    if not unique_guide(pose, guide) or not valid_surface(mesh, pose):
        return dict(state="invalid")
    if not protection.check(db, device, payload)["current"]:
        return dict(state="changed")
    if not jobs.approved(db, jobs.POSE_PROFILE) or not installed(db):
        return dict(state="disabled")
    if not protection.current_inventory(db, device, payload["inventory"]):
        return dict(state="inventory")
    location, frame = payload["location"], payload["frame"]
    rows = db.execute("""
        SELECT location,revision,photo,files FROM public.nas_groups WHERE location=%s AND state='ready'
    """, (location,))
    inputs = jobs.eligible_inputs(db, list(rows), jobs.exclusions(db))
    if not inputs or inputs[0][3] != frame:
        return dict(state="stale")
    revision = inputs[0][2]
    epoch = protection.epoch(db)
    # The post-read source check and all inserts share a savepoint. Even a
    # change during the last write rolls back enrollment as well as the mesh.
    try:
        with db.transaction(), jobs.source(db, location, revision, frame, epoch):
            register(db, device, payload, inputs, epoch)
    except (ValueError, OSError):
        return dict(state="stale")
    return dict(state="accepted")


def register(db, device, payload, inputs, epoch):
    import jobs

    _, _, revision, frame = inputs[0]
    pose = payload["pose"]
    # Serialize competing first registrations without allowing a prior
    # orphaned variant to supply the permission row.
    db.execute("SELECT pg_advisory_xact_lock(hashtextextended(%s, 260070))", (frame,))
    rows = db.execute("""
        SELECT profile, held OR expires>clock_timestamp() FROM luma_ai.jobs
        WHERE frame=%s AND profile=ANY(%s::text[]) ORDER BY profile FOR UPDATE
    """, (frame, list(jobs.POSE_PROFILES))).fetchall()
    if any(busy for _, busy in rows) or (rows and not any(p == jobs.POSE_PROFILE for p, _ in rows)):
        raise ValueError
    result = dict(profile=POSE_V4, frame=frame, pose=pose, origin="mac")
    if "focal35" in payload:
        result["focal35"] = float(payload["focal35"])
    existing = db.execute("""
        SELECT version FROM luma_ai.surface_views WHERE revision=%s AND origin='mac' FOR SHARE
    """, (revision,)).fetchone()
    if existing and existing[0] != version(revision, result):
        raise ValueError
    # Add only this reviewed copy and a completed result. No Vision job,
    # GPU lease, batch enrollment or implicit activation of either module.
    jobs.register_inputs(db, inputs, jobs.POSE_PROFILE)
    db.execute("""
        INSERT INTO luma_ai.jobs(profile,frame,reason) VALUES(%s,%s,%s)
        ON CONFLICT(profile,frame) DO NOTHING
    """, (jobs.POSE_PROFILE, frame, jobs.WINDOWS_ONLY))
    # An existing Windows queue belongs to a separately approved copy.
    # Never replace its waiting or retry state with the Mac placeholder.
    db.execute("""
        INSERT INTO luma_ai.jobs(profile,frame,reason,pose,device,revision,epoch)
        VALUES(%s,%s,%s,%s,%s,%s,%s)
        ON CONFLICT(profile,frame) DO NOTHING
    """, (POSE_V4, frame, MAC, encode(pose), device, revision, epoch))
    if not save(db, revision, result, payload["guide"], payload["mesh"]):
        raise ValueError


def discard_stale(db, *, clear=False):
    if not installed(db):
        return
    if clear:
        # Called after jobs and their dependent views have been erased.
        db.execute("DELETE FROM luma_ai.surface_topology")
        return
    # The point queue has a separate recycle retention policy. A selected
    # mesh, unlike that queue, is invalidated immediately by a changed copy.
    db.execute("""
        DELETE FROM luma_ai.surface_views v WHERE NOT EXISTS (
            SELECT 1 FROM public.nas_groups g WHERE g.revision=v.revision AND g.state='ready')
    """)
    db.execute("""
        DELETE FROM luma_ai.jobs j WHERE j.profile=%s AND j.reason=%s AND NOT EXISTS (
            SELECT 1 FROM luma_ai.surface_views v WHERE v.frame=j.frame AND v.origin='mac')
    """, (POSE_V4, MAC))


def worker_submission(payload):
    required = {"profile", "lease", "pose"}
    if (payload.get("profile") != POSE_V4 or not required <= payload.keys() <= required | {"focal35", "retained"}
            or not valid_focal(payload) or payload.get("retained", True) is not True):
        raise ValueError
    return {k: payload[k] for k in required}


def worker_metadata(db, frame, payload, accepted):
    if not installed(db):
        return not ("focal35" in payload or "retained" in payload)
    params = (POSE_V4, frame, payload["lease"])
    if accepted and ("focal35" in payload or "retained" in payload):
        db.execute("""
            INSERT INTO luma_ai.surface_cameras AS c(profile,frame,lease,focal35,retained_until)
            VALUES(%s,%s,%s,%s,CASE WHEN %s THEN clock_timestamp()+interval '90 seconds' END)
            ON CONFLICT(profile,frame) DO UPDATE SET lease=excluded.lease,
                focal35=excluded.focal35,retained_until=excluded.retained_until,
                requested=CASE WHEN c.lease=excluded.lease THEN c.requested END,
                stage=CASE WHEN c.lease=excluded.lease THEN c.stage END
        """, (*params, payload.get("focal35"), "retained" in payload))
    if accepted and "retained" not in payload:
        db.execute("""
            UPDATE luma_ai.surface_cameras SET stage=NULL
            WHERE profile=%s AND frame=%s AND stage='capture'
        """, params[:2])
    # A replay may not change projection or renew a reuse window.
    if not accepted:
        previous = db.execute("""
            SELECT focal35,retained_until IS NOT NULL FROM luma_ai.surface_cameras
            WHERE profile=%s AND frame=%s AND lease=%s
        """, params).fetchone()
        return (previous or (None, False)) == (payload.get("focal35"), "retained" in payload)
    return True


def worker_lens(db, frame):
    if installed(db):
        row = db.execute("""
            SELECT c.focal35 FROM luma_ai.surface_cameras c
            WHERE c.profile=%s AND c.frame=%s AND c.focal35 IS NOT NULL
        """, (POSE_V4, frame)).fetchone()
        if row:
            return row[0]


def reusable(db, device, source):
    if not installed(db):
        return None
    row = db.execute("""
        SELECT j.lease::text FROM luma_ai.jobs j
        JOIN luma_ai.surface_cameras c USING(profile,frame,lease)
        WHERE j.profile=%s AND j.device=%s AND j.location=%s AND j.revision=%s AND j.frame=%s AND j.epoch=%s
          AND j.pose IS NOT NULL AND j.expires IS NULL AND j.transferred=j.input_bytes AND j.input_bytes>0
          AND c.retained_until>clock_timestamp()
    """, (POSE_V4, device, *source)).fetchone()
    return row[0] if row else None


def capture(db, frame, lease):
    """Remember that this lease actually opted into the detached SAM session."""
    db.execute("""
        INSERT INTO luma_ai.surface_cameras AS c(profile,frame,lease,stage)
        VALUES(%s,%s,%s,'capture')
        ON CONFLICT(profile,frame) DO UPDATE SET lease=excluded.lease,retained_until=NULL,
            requested=CASE WHEN c.stage='pending' THEN c.requested END,
            stage=CASE WHEN c.stage='pending' THEN 'repair' ELSE 'capture' END
    """, (POSE_V4, frame, lease))


def authorized_guides(db, device, source, pose):
    """Repeat the live permission and subject checks when accepting each body."""
    import rated_jobs
    import scheduler

    location, revision, frame, _ = source
    # Synchronize with Web and Mac journals, including edits not yet enrolled.
    db.execute("SELECT pg_advisory_xact_lock_shared(260044)")
    if not rated_jobs.is_rated(db, frame) or scheduler.read(db, POSE_PROFILE, leased=True)["paused"]:
        return []
    nodes = scheduler.nodes(db, POSE_V4, device)
    if (not nodes or not nodes[0]["surface"] or nodes[0]["backend"] not in ("cuda", "mac")
            or nodes[0]["pressure"] in scheduler.STOP):
        return []
    row = db.execute("""
        SELECT g.photo,g.files FROM luma_ai.pose_inputs i
        JOIN public.nas_groups g USING(location,revision)
        JOIN luma_ai.jobs base ON base.frame=i.frame AND base.profile=%s AND NOT base.held
        JOIN luma_ai.jobs sam ON sam.frame=i.frame AND sam.profile=%s AND NOT sam.held
        WHERE i.location=%s AND i.revision=%s AND i.frame=%s AND g.state='ready'
          AND NOT EXISTS (SELECT FROM luma_ai.surface_views v WHERE v.revision=i.revision AND v.origin='mac')
        FOR SHARE OF i,g
    """, (POSE_PROFILE, POSE_V4, location, revision, frame)).fetchone()
    if not row or protection.frame(*row) != frame:
        return []
    return cache_guides(pose, subject_edits(db, *row))


def subject_edits(db, photo, files):
    db.execute("SELECT pg_advisory_xact_lock_shared(260069)")
    return [edit for edit, in db.execute("""
        SELECT edit FROM public.people_events WHERE active AND frame=%s
    """, (people.frame(photo, files),))]


def known_people(db, key):
    return {p for p, in db.execute("SELECT person FROM luma_ai.surface_meshes WHERE version=%s", (key,))}


def worker_request(db, device, source, payload, accepted):
    """Offer only missing people, never grant new authority on submit replay."""
    if not payload.get("retained") or reusable(db, device, source) != payload["lease"]:
        return []
    _, revision, frame, _ = source
    stage, requested = db.execute("""
        SELECT stage,requested FROM luma_ai.surface_cameras WHERE profile=%s AND frame=%s AND lease=%s
    """, (POSE_V4, frame, payload["lease"])).fetchone()
    if accepted and stage not in ("capture", "repair") or not accepted and not requested:
        return []
    pose = payload["pose"]
    result = dict(profile=POSE_V4, frame=frame, pose=pose)
    if "focal35" in payload:
        result["focal35"] = float(payload["focal35"])
    stored = known_people(db, version(revision, result))
    guides = authorized_guides(db, device, source, pose)
    if requested:
        guides = [g for g in guides if person(g) in requested]
    missing = [g for g in guides if person(g) not in stored]
    if accepted and (guides or stage != "repair"):
        # Keep previously stored people in the authorized set, but never
        # request their geometry again or add people on replay.
        db.execute("""
            UPDATE luma_ai.surface_cameras SET stage=%s,requested=%s
            WHERE profile=%s AND frame=%s AND lease=%s
        """, ("collecting" if missing else "ready" if guides else None, [person(g) for g in guides] or None,
              POSE_V4, frame, payload["lease"]))
    return missing


def accept_mesh(db, device, lease, guide, mesh):
    import jobs

    if not jobs.enabled(db, POSE_V4) or not installed(db):
        return "stale"
    row = db.execute("""
        SELECT j.location,j.revision,j.frame,j.epoch,j.pose,c.focal35
        FROM luma_ai.jobs j JOIN luma_ai.surface_cameras c USING(profile,frame,lease)
        WHERE j.profile=%s AND j.device=%s AND j.lease=%s AND j.expires IS NULL
          AND j.pose IS NOT NULL AND c.retained_until>clock_timestamp() AND %s=ANY(c.requested)
        FOR UPDATE OF j,c
    """, (POSE_V4, device, lease, person(guide))).fetchone()
    if not row:
        return "stale"
    source = row[:4]
    try:
        pose = validate_pose(json.loads(row[4]), POSE_V4)
        if not unique_guide(pose, guide):
            return "stale"
        if not valid_surface(mesh, pose):
            return "invalid"
        result = dict(profile=POSE_V4, frame=row[2], pose=pose)
        if row[5] is not None:
            result["focal35"] = row[5]
        # This opens the pinned file only for identity and stamp checks.
        # No input bytes, original paths or new lease are returned.
        with db.transaction(), jobs.source(db, *source):
            if guide not in authorized_guides(db, device, source, pose):
                return "stale"
            if not save(db, row[1], result, guide, mesh, automatic=True):
                raise ValueError
            if reusable(db, device, source) != str(lease):
                raise ValueError
    except (OSError, ValueError, RecursionError):
        return "stale"
    return "accepted"


def repairable(pose):
    """No detections, ambiguous people and ordinary 2D points need no follow-up lease."""
    try:
        return bool(cache_guides(validate_pose(pose, POSE_V4), []))
    except (ValueError, TypeError, KeyError):
        return False


def enroll_missing(db, frames):
    """Offer at most one independent capture for a rated, projection-only worker result."""
    if not frames or not installed(db):
        return
    rows = db.execute("""
        SELECT j.frame,j.pose FROM luma_ai.jobs j
        LEFT JOIN luma_ai.surface_cameras c USING(profile,frame)
        WHERE j.profile=%s AND j.frame=ANY(%s::text[]) AND j.pose IS NOT NULL
            AND j.reason IS DISTINCT FROM %s AND j.expires IS NULL AND c.stage IS NULL
            AND NOT EXISTS (SELECT FROM luma_ai.surface_views v WHERE v.frame=j.frame)
        ORDER BY j.frame FOR UPDATE OF j
    """, (POSE_V4, frames, MAC))
    pending = []
    for frame, data in rows:
        try:
            if repairable(json.loads(data)):
                pending.append(frame)
        except (ValueError, RecursionError):
            continue
    if pending:
        db.execute("""
            INSERT INTO luma_ai.surface_cameras AS c(profile,frame,stage)
            SELECT %s,unnest(%s::text[]),'pending'
            ON CONFLICT(profile,frame) DO UPDATE SET stage='pending' WHERE c.stage IS NULL
        """, (POSE_V4, pending))


def repair_matches(db, payload, result):
    # Never overwrite an old successful observation just to try for a mesh.
    # The old and new guide coordinates and RGB digest must agree exactly.
    row = db.execute("""
        SELECT j.pose,c.focal35,EXISTS (SELECT FROM luma_ai.surface_views v
            WHERE v.revision=j.revision AND v.origin='worker')
        FROM luma_ai.jobs j JOIN luma_ai.surface_cameras c USING(profile,frame,lease)
        WHERE j.lease=%s AND j.expires IS NOT NULL AND j.pose IS NOT NULL
    """, (payload["lease"],)).fetchone()
    return not row or (payload.get("retained") and result == row[0] and
                       ((row[1] is None and not row[2]) or row[1] == payload.get("focal35")))
