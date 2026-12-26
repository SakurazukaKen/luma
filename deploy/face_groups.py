"""Incremental LVFace candidates, independent of the manual people journal."""
import hashlib
import json
import math
import re
import struct
import uuid
from collections import defaultdict
from itertools import groupby
from operator import mul
from typing import NamedTuple

import dispatch_jobs
import face_history
import ratings
from job_results import FACE_PROFILE, validate_faces
import jobs
import protection


# Anonymous candidates only. Model identity and confirmed samples have separate gates.
MIN_COSINE = .50
HIGH_COSINE = .65
FRAME_MARGIN = .08
SMALL_GROUP = 4
dot = getattr(math, "sumprod", lambda left, right: sum(map(mul, left, right)))


def clear_choice(first, second):
    return first >= MIN_COSINE and first >= second + (.01 if first >= HIGH_COSINE else .03)


def group_choice(first, second, managed, support):
    # Corroboration must come from a different frame in the same group.
    if not managed:
        return clear_choice(first, second)
    if support >= .48:
        return first >= .50 and first >= second + .04
    return first >= .55 and first >= second + .08


def appearance(vector, references, samples, center):
    """Original views stay authoritative. A single new neighbour cannot bridge two people."""
    top = second = -2.
    for reference in references:
        score = dot(vector, reference)
        if score > top:
            top, second = score, top
        else:
            second = max(second, score)
    if top < .32 or center is None:
        return top, second
    first = top
    for sample in samples:
        score = dot(vector, sample)
        second = max(second, min(first, score))
        first = max(first, score)
    if second >= .43:
        # Only fixed references can outrank a strong direct match.
        corroborated = max(min(first + .06, dot(vector, center)), (first + second) / 2)
        top = max(top, min(.55, corroborated))
    return top, second


def centroid(vectors):
    total = tuple(map(sum, zip(*vectors)))
    length = math.sqrt(dot(total, total))
    return tuple(x / length for x in total) if length > 1e-6 else None


def assign(vectors, representatives):
    """Rank distinct groups, checking the reverse match across the whole frame."""
    if not vectors:
        return []
    best = [(-2., -2., None, False, -2.)] * len(vectors)
    for group, exemplar, *flags in representatives:
        managed = flags[0] if flags else False
        others = flags[1] if len(flags) > 1 else ()
        samples = flags[2] if len(flags) > 2 else ()
        if others and samples:
            samples = [v for v in samples if v not in others]
        center = centroid([exemplar, *samples]) if samples else None
        scores, support = zip(*(appearance(vector, (exemplar, *others), samples, center)
                                for vector in vectors))
        top = max(scores)
        runner = max((score for score in scores if score != top), default=-2.)
        unique = top >= runner + FRAME_MARGIN and scores.count(top) == 1
        for i, score in enumerate(scores):
            first, second, prior, reviewed, evidence = best[i]
            if score > first:
                best[i] = score, first, group if score == top and unique else None, managed, support[i] if others else -2.
            elif score > second:
                best[i] = first, score, prior, reviewed, evidence
    return [group if group_choice(first, second, managed, evidence) else None
            for first, second, group, managed, evidence in best]


PAGES = {"references", "history", "list", "members", "search", "similar"}
FIELDS = {
    "history": set(), "undo": {"event"}, "references": {"groups"},
    "list": set(), "members": {"group"}, "search": {"groups"}, "similar": {"group"},
    "cover": {"group", "member"}, "rename": {"group", "name"},
    "move": {"group", "members", "target"},
    "ignore": {"group"}, "restore": {"group"}, "link": {"group", "model"},
    "merge": {"groups"}, "deny": {"groups"}, "split": {"group", "members"},
}
HANDLE = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")


def valid(data, *, native=False):
    if not isinstance(data, dict):
        return False
    action = data.get("action")
    if not isinstance(action, str) or action not in FIELDS:
        return False
    if action == "references" and not native:
        return False
    required = {"action"} | FIELDS[action]
    optional = set()
    if native:
        required.update(("token", "inventory"))
    if action in ("history", "references"):
        optional.add("version")
    elif action != "list":
        required.add("version")
    else:
        optional.update(("q", "version", "ignored"))
        if type(data.get("ignored", False)) is not bool:
            return False
        if native and "version" in data:
            optional.add("moveFrom")
    if action in PAGES and action != "references":
        optional.update(("limit", "offset"))
    if action in ("ignore", "restore"):
        optional.add("members")
    if action == "split":
        optional.add("name")
        if native:
            optional.add("newGroup")
    if action in ("move", "split"):
        optional.add("replacement")
    if action == "similar":
        optional.add("q")
    if action == "search":
        optional.add("mode")
    if not required <= data.keys() <= required | optional:
        return False
    for key in ("token", "inventory", "version"):
        if key in data and not (isinstance(data[key], str) and 0 < len(data[key]) <= 256 and data[key].isascii()
                                and data[key].isprintable()):
            return False
    for key in ("name", "q"):
        if key in data and not (isinstance(data[key], str) and len(data[key].strip()) <= 48
                                and (data[key].strip() or key == "q") and data[key].strip().isprintable()):
            return False
    for key in ("group", "member", "target", "replacement", "newGroup", "moveFrom", "model", "event"):
        if key in data and not (isinstance(data[key], str) and HANDLE.fullmatch(data[key])):
            return False
    for key, low, high in (("groups", 2 if action == "merge" else 1, 12), ("members", 1, 1000)):
        if key in data:
            values = data[key]
            if not (isinstance(values, list) and low <= len(values) <= high
                    and all(isinstance(v, str) and HANDLE.fullmatch(v) for v in values)
                    and len(values) == len(set(values))):
                return False
    if action == "deny" and len(data["groups"]) != 2:
        return False
    offset, limit = data.get("offset", 0), data.get("limit", 48)
    return (type(offset) is int and 0 <= offset < 2**31 and type(limit) is int and 1 <= limit <= 80
            and data.get("mode", "all") in ("all", "any"))


def directory_access(db, device, payload):
    """The Mac must have a completed grant, but unrelated imports can be newer.

    Directory reads resolve current visible copies on the server. Neither a
    claimed path nor an inventory revision supplied by the client is used.
    """
    if not protection.check(db, device, payload)["current"]:
        return dict(state="changed")
    if not db.execute("""
        SELECT 1 FROM public.mac_cursors WHERE device=%s AND token::text=%s
          AND revision=horizon AND checked=horizon
    """, (device, payload["inventory"])).fetchone():
        return dict(state="inventory")


def mac(db, device, payload):
    if not valid(payload, native=True):
        return dict(state="invalid")
    authorize = directory_access if payload["action"] in PAGES else dispatch_jobs.mac_authorization
    if error := authorize(db, device, payload):
        return error
    result = request(db, payload, native=True, device=device)
    if payload["action"] == "list" and result["state"] == "ok":
        result["liveReferences"] = True
    return result


def keys(digest, detections):
    """Within one frame retain only unique, exact upright pixel + face box matches."""
    values = [hashlib.sha256(digest.encode() + struct.pack("<4d", *d["box"])).digest() for d in detections]
    return [value if values.count(value) == 1 else None for value in values]


def install(db):
    """Called under the policy upgrade lock. Enrollment is still explicit."""
    face_history.install(db)
    if not db.execute("SELECT to_regclass('luma_ai.face_redirects')").fetchone()[0]:
        db.execute("""
            CREATE TABLE luma_ai.face_redirects(source uuid PRIMARY KEY, target uuid NOT NULL);
            CREATE INDEX face_redirect_target ON luma_ai.face_redirects(target);
            CREATE TABLE luma_ai.face_denials(source uuid, other uuid, PRIMARY KEY(source,other));
        """)
    if not db.execute("SELECT to_regclass('luma_ai.face_state')").fetchone()[0]:
        install_directory(db)
    db.execute("""
        ALTER TABLE luma_ai.face_clusters ADD COLUMN IF NOT EXISTS ignored boolean NOT NULL DEFAULT false;
        ALTER TABLE luma_ai.face_clusters ADD COLUMN IF NOT EXISTS profile uuid;
        ALTER TABLE luma_ai.face_members ADD COLUMN IF NOT EXISTS ignored boolean NOT NULL DEFAULT false;
    """)
    if db.execute("SELECT to_regclass('luma_ai.face_links')").fetchone()[0]:
        return
    db.execute("""
        ALTER TABLE luma_ai.face_clusters ADD COLUMN aliases text[] NOT NULL DEFAULT '{}',
            ADD COLUMN previous_covers uuid[] NOT NULL DEFAULT '{}';
        CREATE TABLE luma_ai.face_corrections(seq bigserial, member uuid, id uuid, action jsonb,
            PRIMARY KEY(member,id));
        CREATE TABLE luma_ai.face_edits(device uuid, id uuid, payload text, target uuid,
            PRIMARY KEY(device,id));
        CREATE TABLE luma_ai.face_links(device uuid, local_id text, cluster uuid,
            PRIMARY KEY(device,local_id));
    """)
    install_trigger(db)


def install_directory(db):
    db.execute(f"""
        CREATE TABLE luma_ai.face_state(
            singleton boolean PRIMARY KEY CHECK(singleton), generation uuid NOT NULL DEFAULT gen_random_uuid());
        INSERT INTO luma_ai.face_state(singleton) VALUES(true);
        CREATE TABLE luma_ai.face_clusters(
            id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL DEFAULT '',
            cover uuid, seed uuid, sample bytea, managed boolean NOT NULL DEFAULT false);
        CREATE TABLE luma_ai.face_members(
            seq bigserial PRIMARY KEY, id uuid UNIQUE NOT NULL DEFAULT gen_random_uuid(),
            cluster uuid NOT NULL REFERENCES luma_ai.face_clusters(id), frame text NOT NULL,
            slot smallint, box double precision[], tag bytea, UNIQUE(frame,cluster));
        CREATE INDEX face_by_cluster ON luma_ai.face_members(cluster,seq);
        CREATE INDEX face_reseed ON luma_ai.face_clusters(id) WHERE sample IS NULL;
        CREATE TABLE luma_ai.face_pending(frame text PRIMARY KEY);
        INSERT INTO luma_ai.face_pending SELECT frame FROM luma_ai.jobs
            WHERE profile='{FACE_PROFILE}' AND faces IS NOT NULL;

    """)


def install_trigger(db):
    db.execute(f"""
        -- Every erasure path, including purge, hold, scan and an old server
        -- clearing a result, must remove the index in the same transaction.
        CREATE OR REPLACE FUNCTION luma_ai.face_change() RETURNS trigger LANGUAGE plpgsql AS $$
        DECLARE
            affected uuid[];
        BEGIN
            IF TG_OP <> 'DELETE' AND NEW.profile = '{FACE_PROFILE}' AND NEW.faces IS NOT NULL THEN
                INSERT INTO luma_ai.face_pending VALUES(NEW.frame) ON CONFLICT DO NOTHING;
            END IF;
            IF TG_OP = 'INSERT' OR OLD.profile <> '{FACE_PROFILE}' THEN RETURN NULL; END IF;
            IF TG_OP <> 'DELETE' THEN
                IF NEW.frame=OLD.frame AND NEW.profile=OLD.profile AND NEW.faces IS NOT NULL
                   AND OLD.faces IS NULL THEN RETURN NULL; END IF;
            END IF;
            IF TG_OP = 'DELETE' OR NEW.profile <> OLD.profile OR NEW.frame <> OLD.frame OR NEW.faces IS NULL THEN
                DELETE FROM luma_ai.face_pending WHERE frame=OLD.frame;
            END IF;
            SELECT array_agg(cluster) INTO affected FROM luma_ai.face_members WHERE frame=OLD.frame;
            IF affected IS NULL THEN RETURN NULL; END IF;
            UPDATE luma_ai.face_state SET generation=gen_random_uuid();
            UPDATE luma_ai.face_clusters c SET sample=NULL
                FROM luma_ai.face_members m WHERE m.frame=OLD.frame AND c.id=m.cluster AND c.seed=m.id;
            -- Retain only an opaque tag for managed decisions. A hidden
            -- assignment cannot supply a descriptor, preview or search hit.
            UPDATE luma_ai.face_members m SET box=NULL,slot=NULL FROM luma_ai.face_clusters c
                WHERE m.frame=OLD.frame AND c.id=m.cluster AND c.managed AND m.tag IS NOT NULL;
            DELETE FROM luma_ai.face_members WHERE frame=OLD.frame AND slot IS NOT NULL;
            DELETE FROM luma_ai.face_clusters c WHERE c.id=ANY(affected)
                AND NOT EXISTS(SELECT FROM luma_ai.face_members m WHERE m.cluster=c.id);
            RETURN NULL;
        END $$;
        CREATE OR REPLACE TRIGGER face_change AFTER INSERT OR DELETE OR UPDATE OF faces,profile,frame
            ON luma_ai.jobs FOR EACH ROW EXECUTE FUNCTION luma_ai.face_change()
    """)


def copies(db):
    """Current, reviewed copies of exact v2 results. Filtering is always per copy."""
    return ("""
        SELECT i.frame,i.revision,i.location FROM luma_ai.face_inputs i
        JOIN public.nas_groups n ON n.location=i.location AND n.revision=i.revision
        JOIN luma_ai.jobs j ON j.frame=i.frame AND j.profile=%s
        WHERE n.state='ready' AND n.photo=split_part(i.frame,'.',1) AND j.faces IS NOT NULL
          AND NOT (i.parents && %s::text[])
          AND NOT EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=i.location
              AND d.frame=i.frame AND d.revision=i.revision AND d.action<>'restore')
    """, [FACE_PROFILE, sorted(jobs.exclusions(db))])


def representatives(db, frame):
    # Only original seeds of explicit, still-applied merges may expand the
    # reference set. Read live placements, never old vectors or cover choices.
    allowed, params = copies(db)
    extras = defaultdict(list)
    for group, slot, raw in db.execute(f"""
        WITH seeds AS (
            SELECT DISTINCT coalesce(r.target,h.target) AS target,(item.value->>'seed')::uuid AS member
            FROM luma_ai.face_history h
            LEFT JOIN luma_ai.face_redirects r ON r.source=h.target
            CROSS JOIN LATERAL jsonb_each(h.prior->'groups') item
            WHERE h.action='merge' AND h.outcome='applied' AND h.undone IS NULL
        )
        SELECT c.id,m.slot,j.faces FROM seeds s
        JOIN luma_ai.face_members m ON m.id=s.member AND m.cluster=s.target
        JOIN luma_ai.face_clusters c ON c.id=m.cluster
        JOIN luma_ai.jobs j ON j.frame=m.frame AND j.profile=%s
        WHERE m.slot IS NOT NULL AND NOT m.ignored AND NOT c.ignored AND m.id<>c.seed
          AND EXISTS (SELECT FROM ({allowed}) a WHERE a.frame=m.frame)
          AND NOT EXISTS (SELECT FROM luma_ai.face_pending p WHERE p.frame=m.frame)
    """, (FACE_PROFILE, *params)):
        extras[group].append(validate_faces(json.loads(raw))["detections"][slot]["vector"])
    with db.cursor(name="face_exemplars", binary=True) as cursor:
        cursor.execute(f"""
            SELECT c.id,c.sample,c.managed OR c.name<>'' FROM luma_ai.face_clusters c
            JOIN luma_ai.face_members m ON m.id=c.seed AND m.cluster=c.id
            WHERE c.sample IS NOT NULL AND m.slot IS NOT NULL
              AND EXISTS (SELECT FROM ({allowed}) a WHERE a.frame=m.frame)
              AND NOT EXISTS (SELECT FROM luma_ai.face_pending p WHERE p.frame=m.frame)
              AND NOT EXISTS (SELECT FROM luma_ai.face_members r WHERE r.frame=%s AND r.cluster=c.id)
        """, (*params, frame))
        for group, sample, managed in cursor:
            yield group, struct.unpack("<512f", sample), managed, extras.get(group, ())


def match_frame(db, frame, vectors):
    """Shortlist by immutable views, then compare several observations across the group's life."""
    if not vectors:
        return []
    rows = list(representatives(db, frame))
    shortlist = set()
    for vector in vectors:
        ranked = [(max(dot(vector, v) for v in (seed, *views)), key) for key, seed, _, views in rows]
        shortlist.update(key for score, key in sorted(ranked, reverse=True)[:8] if score >= .32)
    if not shortlist:
        return [None] * len(vectors)
    allowed, params = copies(db)
    samples = defaultdict(list)
    # Select only eligible live members, using a bounded number of observation
    # slots. Nothing derived is persisted across a split, revocation or undo.
    for key, slot, raw in db.execute(f"""
        WITH ranked AS (
            SELECT m.cluster,m.frame,m.slot,
                ntile(8) OVER (PARTITION BY m.cluster ORDER BY m.seq) AS bucket,m.seq
            FROM luma_ai.face_members m JOIN luma_ai.face_clusters c ON c.id=m.cluster
            WHERE m.cluster=ANY(%s::uuid[]) AND m.slot IS NOT NULL AND m.id<>c.seed
              AND NOT m.ignored AND NOT c.ignored
              AND NOT EXISTS (SELECT FROM luma_ai.face_pending p WHERE p.frame=m.frame)
              AND EXISTS (SELECT FROM ({allowed}) a WHERE a.frame=m.frame)
        )
        SELECT r.cluster,r.slot,j.faces FROM (
            SELECT DISTINCT ON (cluster,bucket) * FROM ranked ORDER BY cluster,bucket,seq
        ) r JOIN luma_ai.jobs j ON j.frame=r.frame AND j.profile=%s
    """, (list(shortlist), *params, FACE_PROFILE)):
        samples[key].append(validate_faces(json.loads(raw))["detections"][slot]["vector"])
    return assign(vectors, ((*row, samples.get(row[0], ())) for row in rows))


def reseed(db):
    """After a split or removal, copy at most one eligible exemplar per affected group."""
    allowed, params = copies(db)
    rows = db.execute(f"""
        SELECT c.id,r.id,r.slot,j.faces FROM luma_ai.face_clusters c
        CROSS JOIN LATERAL (
            SELECT m.id,m.slot,m.frame FROM luma_ai.face_members m
            WHERE m.cluster=c.id AND m.slot IS NOT NULL
              AND EXISTS (SELECT FROM ({allowed}) a WHERE a.frame=m.frame)
            ORDER BY (m.id=c.seed) DESC, m.seq LIMIT 1
        ) r JOIN luma_ai.jobs j ON j.frame=r.frame AND j.profile=%s
        WHERE c.sample IS NULL
    """, (*params, FACE_PROFILE))
    for group, member, slot, data in rows:
        detection = validate_faces(json.loads(data))["detections"][slot]
        db.execute("UPDATE luma_ai.face_clusters SET seed=%s,sample=%s WHERE id=%s",
                   (member, struct.pack("<512f", *detection["vector"]), group))


def cluster_paused(db, frame):
    return bool(db.execute("""
        SELECT 1 FROM luma_ai.task_pauses WHERE queue IN ('all','cluster') AND frame IN ('',%s)
    """, (frame,)).fetchone())


def annotation_frame(frame):
    """Map a trusted SQL frame expression to the corresponding annotation key."""
    # Face inputs use a full-file digest. Only an exact, verified paired
    # member can supply the metadata-independent JPEG digest used by people.
    return f"""CASE WHEN position('.' IN {frame})=0 THEN {frame} ELSE coalesce((
        SELECT g.photo || '.' || (f->>'frame')
        FROM luma_ai.face_inputs i JOIN public.nas_groups g
            ON g.location=i.location AND g.revision=i.revision
        CROSS JOIN LATERAL jsonb_array_elements(g.files) f
        WHERE i.frame={frame} AND g.state='ready' AND f->>'frame' IS NOT NULL
          AND g.photo || '.' || (f->>'sha256')=i.frame
        LIMIT 1), {frame}) END"""


def index(db, frame, result):
    """Serialize only commits to the index, never the worker's image read or inference."""
    # The detector trigger already journalled this frame. Leave it pending
    # until the grouping queue can resume, including across a NAS restart.
    if cluster_paused(db, frame):
        return
    db.execute("SELECT generation FROM luma_ai.face_state FOR UPDATE")
    db.execute("DELETE FROM luma_ai.face_pending WHERE frame=%s", (frame,))
    detections = result["detections"]
    prior = {tag: (identifier, group) for tag, identifier, group in db.execute("""
        SELECT tag,id,cluster FROM luma_ai.face_members WHERE frame=%s AND slot IS NULL AND tag IS NOT NULL
    """, (frame,))}
    pending = []
    for slot, tag in enumerate(keys(result["digest"], detections)):
        if tag is not None and tag in prior:
            identifier, _ = prior.pop(tag)
            db.execute("UPDATE luma_ai.face_members SET seq=DEFAULT,slot=%s,box=%s WHERE id=%s",
                       (slot, list(map(float, detections[slot]["box"])), identifier))
        else:
            pending.append((slot, tag))
    # Unmatched prior records stay hidden and await review. They also
    # prevent a similar but non-unique detection from claiming the group.
    if not detections:
        return
    reseed(db)
    if prior or not pending:
        return
    # Exact restorations still compete for the reverse match. Only unplaced
    # detections can consume an assignment, indexed by this run's slot.
    groups = match_frame(db, frame, [face["vector"] for face in detections])
    annotations = db.execute(f"""
        SELECT model::text,edit->'person' FROM public.people_events, (SELECT %s::text AS source) input
        WHERE frame={annotation_frame("input.source")} AND active AND model IS NOT NULL AND edit->'person'->>'role' IN ('primary','secondary')
    """, (frame,)).fetchall()
    if annotations:
        decisions = model_decisions(db, [str(group) for group in groups if group])
    for slot, tag in pending:
        group = groups[slot]
        face = detections[slot]
        if group and annotations:
            models = {model for model, person in annotations if owns(face["box"], person)}
            confirmed, rejected = decisions[str(group)]
            if len(models | confirmed) > 1 or models & rejected:
                group = None
        member = uuid.uuid4()
        if group is None:
            group, = db.execute("""
                INSERT INTO luma_ai.face_clusters(cover,seed,sample) VALUES(%s,%s,%s) RETURNING id
            """, (member, member, struct.pack("<512f", *face["vector"]))).fetchone()
        db.execute("""
            INSERT INTO luma_ai.face_members(id,cluster,frame,slot,box,tag) VALUES(%s,%s,%s,%s,%s,%s)
        """, (member, group, frame, slot, list(map(float, face["box"])), tag))


def advance():
    """Bounded upgrade for v2 rows written before this release or by a rolling upgrade."""
    from server import database
    with database() as db:
        if (not jobs.approved(db, FACE_PROFILE)
                or not db.execute("SELECT to_regclass('luma_ai.face_pending')").fetchone()[0]
                or db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,)
                or not db.execute("SELECT 1 FROM luma_ai.face_pending LIMIT 1").fetchone()
                or jobs.scheduler.read(db, FACE_PROFILE, enrolling=True)["paused"]):
            return False
        allowed, params = copies(db)
        rows = db.execute(f"""
            SELECT p.frame,j.faces FROM luma_ai.face_pending p
            JOIN luma_ai.jobs j ON j.frame=p.frame AND j.profile=%s
            WHERE NOT EXISTS(SELECT FROM luma_ai.task_pauses t
                WHERE t.queue IN ('all','cluster') AND t.frame IN ('',p.frame))
              AND EXISTS(SELECT FROM ({allowed}) a WHERE a.frame=p.frame)
            ORDER BY p.frame LIMIT 4 FOR UPDATE OF j SKIP LOCKED
        """, (FACE_PROFILE, *params)).fetchall()
        for frame, data in rows:
            try:
                result = validate_faces(json.loads(data))
            except (ValueError, RecursionError):
                db.execute("DELETE FROM luma_ai.face_pending WHERE frame=%s", (frame,))
                continue
            index(db, frame, result)
        return len(rows) == 4


class Refused(Exception):
    """A rejected group filter must never be replaced with an unrestricted search."""

    def __init__(self, state, reason=None):
        self.state = state
        self.reason = reason


def snapshot(db, version=None, *, write=False, horizon=None):
    """Invalidate on review, permission or inventory changes, never on ordinary appends."""
    if not jobs.approved(db, FACE_PROFILE):
        raise Refused("disabled")
    if not db.execute("SELECT to_regclass('luma_ai.face_state')").fetchone()[0]:
        raise Refused("unavailable")
    db.execute("LOCK TABLE public.nas_groups IN SHARE MODE")
    if db.execute("SELECT online FROM public.nas_volume FOR SHARE").fetchone() != (True,):
        raise Refused("offline")
    generation, = db.execute("SELECT generation FROM luma_ai.face_state FOR " +
                             ("UPDATE" if write else "SHARE")).fetchone()
    inventory, latest = db.execute("""
        SELECT (SELECT coalesce(max(revision),0) FROM public.nas_groups),
               (SELECT coalesce(max(seq),0) FROM luma_ai.face_members)
    """).fetchone()
    if horizon is None:
        horizon = latest
    if version is not None:
        n = version.partition(".")[0]
        if not re.fullmatch("[0-9]{1,19}", n) or int(n) > latest:
            raise Refused("stale")
        horizon = int(n)
    key = f"{generation}:{protection.epoch(db)}:{inventory}:{horizon}"
    current = f"{horizon}." + hashlib.sha256(key.encode()).hexdigest()[:32]
    if version is not None and current != version:
        raise Refused("stale")
    return current, horizon


def verify(db, rows):
    """Recheck the exact copy actually being returned, without reading its pixels."""
    epoch = protection.epoch(db)
    for location, revision, frame in set(rows):
        try:
            with jobs.source(db, location, revision, frame, epoch):
                pass
        except (OSError, ValueError, StopIteration):
            raise Refused("stale") from None


def member(row, native):
    identifier, box, _, revision, frame = row
    return dict(id=str(identifier), box=box, revision=str(revision), **({"frame": frame} if native else {}))


def visible(db, horizon, groups=None, *, ignored=False):
    allowed, params = copies(db)
    selector = " AND m.cluster=ANY(%s::uuid[])" if groups else ""
    return (f"""
        SELECT m.seq,m.id,m.cluster,m.box,a.location,a.revision,m.frame
        FROM luma_ai.face_members m
        JOIN LATERAL (SELECT location,revision FROM ({allowed}) x
                      WHERE x.frame=m.frame ORDER BY revision LIMIT 1) a ON true
        JOIN luma_ai.face_clusters g ON g.id=m.cluster
        WHERE m.slot IS NOT NULL AND m.seq<=%s{selector} AND (g.ignored OR m.ignored) IS {str(ignored).upper()}
    """, [*params, horizon] + ([groups] if groups else []))


def stamp_membership(db, groups, horizon):
    """Only fingerprint visible frames of the requested groups, never names or covers."""
    if not groups:
        return
    rows, params = visible(db, horizon, [g["id"] for g in groups])
    stamps = dict(db.execute(f"""
        SELECT cluster::text, md5(string_agg(frame, ',' ORDER BY frame))
        FROM ({rows}) members GROUP BY cluster
    """, params).fetchall())
    for group in groups:
        group["membership"] = stamps.get(group["id"], "")


def page(db, data, horizon, native):
    single = data.get("group")
    rows, params = visible(db, horizon, [single] if single else None, ignored=data.get("ignored", False))
    result = db.execute(f"""
        WITH records AS MATERIALIZED ({rows}), counts AS (
            SELECT c.id,c.name,count(*) AS size,min(r.seq) AS first_seen,
                   coalesce(min(r.seq) FILTER(WHERE r.id=c.cover),min(r.seq)) AS chosen
            FROM luma_ai.face_clusters c JOIN records r ON r.cluster=c.id
            WHERE strpos(lower(concat_ws(' ',c.name,array_to_string(c.aliases,' '))),lower(%s))>0 GROUP BY c.id
        ), slice AS (
            SELECT * FROM counts ORDER BY size DESC,first_seen LIMIT %s OFFSET %s
        )
        SELECT t.total,s.id,s.name,s.size,r.id,r.box,r.location,r.revision,r.frame
        FROM (SELECT count(*) AS total FROM counts) t LEFT JOIN slice s ON true
        LEFT JOIN records r ON r.seq=s.chosen ORDER BY s.size DESC,s.first_seen
    """, (*params, data.get("q", "").strip(), 1 if single else data.get("limit", 48),
          0 if single else data.get("offset", 0))).fetchall()
    verify(db, [row[-3:] for row in result if row[1]])
    groups = [dict(id=str(group), name=name, count=size, cover=member(cover, native))
              for _, group, name, size, *cover in result if group]
    if groups:
        by_id = {group["id"]: group for group in groups}
        for key, profile in db.execute("""
                SELECT id::text,profile::text FROM luma_ai.face_clusters
                WHERE id=ANY(%s::uuid[]) AND profile IS NOT NULL
        """, (list(by_id),)):
            by_id[key]["profile"] = profile
    if origin := data.get("moveFrom"):
        # Return only intersections, scoped to this page and snapshot. A
        # cover alone cannot rule out another face in the same rendering.
        require_groups(db, [origin], horizon)
        indexed = {g["id"]: g for g in groups if g["id"] != origin}
        if indexed:
            intersections = db.execute(f"""
                SELECT m.cluster::text,v.location,v.revision,v.frame
                FROM ({rows}) v JOIN luma_ai.face_members m ON m.frame=v.frame
                WHERE v.cluster=%s AND m.cluster=ANY(%s::uuid[]) AND m.slot IS NOT NULL AND m.seq<=%s
            """, (*params, origin, list(indexed), horizon)).fetchall()
            verify(db, [row[-3:] for row in intersections])
            for key, _, _, frame in intersections:
                indexed[key].setdefault("sharedFrames", []).append(frame)
    if not single:
        if native and not data.get("ignored") and not data.get("moveFrom"):
            stamp_membership(db, groups, horizon)
        return dict(total=result[0][0], groups=groups)
    if not groups:
        raise Refused("stale")
    items = db.execute(f"""
        SELECT id,box,location,revision,frame FROM ({rows}) v ORDER BY seq LIMIT %s OFFSET %s
    """, (*params, data.get("limit", 48), data.get("offset", 0))).fetchall()
    verify(db, [row[-3:] for row in items])
    members = [member(row, native) for row in items]
    if profile := groups[0].get("profile"):
        decisions = model_decisions(db, [], [m["id"] for m in members], per_member=True)
        for item in members:
            confirmed, rejected = decisions[item["id"]]
            if not confirmed and profile not in rejected:
                item["candidate"] = profile
    return dict(total=groups[0]["count"], group=groups[0], members=members)


def review_rows(db):
    """Include every arrival, even past the page horizon, to veto unsafe merges."""
    allowed, params = copies(db)
    return f"""
        SELECT m.*,a.location,a.revision,
               m.slot IS NOT NULL AND a.frame IS NOT NULL AND p.frame IS NULL AS ready
        FROM luma_ai.face_members m
        LEFT JOIN (SELECT DISTINCT ON (frame) frame,location,revision
                   FROM ({allowed}) copies ORDER BY frame,revision) a ON a.frame=m.frame
        LEFT JOIN luma_ai.face_pending p ON p.frame=m.frame
        WHERE EXISTS(SELECT FROM luma_ai.face_members live WHERE live.cluster=m.cluster AND live.slot IS NOT NULL)
    """, params


def rank_similar(target, rows):
    """No gate for manual review. Ties retain first-seen order."""
    samples = dict(rows)
    if target not in samples:
        raise Refused("stale")
    reference = samples.pop(target)
    return sorted(samples, key=lambda group: dot(reference, samples[group]), reverse=True)


def similar(db, data, horizon, native):
    target = data["group"]
    rows, params = review_rows(db)
    result = db.execute(f"""
        WITH records AS MATERIALIZED ({rows}), choices AS (
            SELECT c.id,count(*) FILTER (WHERE r.seq<=%s AND NOT r.ignored) AS size,min(r.seq) AS first_seen,
                   coalesce(min(r.seq) FILTER (WHERE r.id=c.cover AND r.seq<=%s AND NOT r.ignored),min(r.seq) FILTER (WHERE NOT r.ignored)) AS chosen,
                   coalesce(min(r.seq) FILTER (WHERE r.id=c.seed AND r.seq<=%s),min(r.seq)) AS exemplar
            FROM luma_ai.face_clusters c JOIN records r ON r.cluster=c.id
            WHERE c.id=%s OR strpos(lower(concat_ws(' ',c.name,array_to_string(c.aliases,' '))),lower(%s))>0
            GROUP BY c.id HAVING NOT c.ignored AND bool_and(r.ready) AND min(r.seq) FILTER (WHERE NOT r.ignored)<=%s
        ), conflicts AS (
            SELECT b.cluster FROM luma_ai.face_members a
            JOIN luma_ai.face_members b ON b.frame=a.frame AND b.cluster<>a.cluster
            WHERE a.cluster=%s
            UNION SELECT other FROM luma_ai.face_denials WHERE source=%s
        )
        SELECT c.id,c.name,t.size,r.id,r.box,r.location,r.revision,r.frame,
               CASE WHEN e.id=c.seed THEN c.sample END,e.slot,j.faces
        FROM choices t JOIN luma_ai.face_clusters c ON c.id=t.id
        JOIN records r ON r.seq=t.chosen JOIN records e ON e.seq=t.exemplar
        LEFT JOIN luma_ai.jobs j ON j.frame=e.frame AND j.profile=%s
              AND (c.sample IS NULL OR e.id IS DISTINCT FROM c.seed)
        WHERE NOT EXISTS (SELECT FROM conflicts f WHERE f.cluster=t.id)
        ORDER BY t.first_seen
    """, (*params, horizon, horizon, horizon, target, data.get("q", "").strip(),
          horizon, target, target, FACE_PROFILE))
    cards = {}

    def exemplars():
        for group, name, size, *fields, sample, slot, raw in result:
            key = str(group)
            cards[key] = name, size, tuple(fields)
            # Immediately after an explicit split there may be no cached
            # sample. Use the first remaining member without writing a seed.
            if sample is None:
                vector = validate_faces(json.loads(raw))["detections"][slot]["vector"]
            else:
                vector = struct.unpack("<512f", sample)
            yield key, vector

    ordered = rank_similar(target, exemplars())
    decisions = model_decisions(db, list(cards))
    ordered = [key for key in ordered if not model_conflict(decisions, [target, key])]
    start = data.get("offset", 0)
    page_ids = ordered[start:start + data.get("limit", 48)]
    verify(db, [cards[key][2][-3:] for key in [target, *page_ids]])
    return dict(total=len(ordered), groups=[
        dict(id=key, name=cards[key][0], count=cards[key][1], cover=member(cards[key][2], native))
        for key in page_ids])


class CandidateGroup(NamedTuple):
    key: uuid.UUID
    size: int
    seed: tuple
    frames: set
    observations: list


def compatible(group, seed, frames, first):
    if not group.frames.isdisjoint(frames) or len(group.observations) != group.size:
        return False
    large = group.size > SMALL_GROUP
    if large and first < HIGH_COSINE:
        return False
    total = 0.
    for vector, rivals in group.observations:
        score = dot(vector, seed)
        if score < MIN_COSINE or any(score < dot(other, seed) + FRAME_MARGIN for other in rivals):
            return False
        total += score
    return not large or total >= group.size * HIGH_COSINE


def plan_consolidation(groups):
    """Consume largest/oldest first. Only surviving seeds can recruit later groups."""
    anchors = {}
    moves = {}
    sizes = {}
    eligible = singletons = moved = 0
    large_groups = large_merges = 0
    minimum = None
    for group in groups:
        key = group.key
        sizes[key] = group.size
        singletons += group.size == 1
        large_groups += group.size > SMALL_GROUP
        if group.seed is None:
            continue
        eligible += 1
        first = second = -2.
        target = None
        for other, (seed, _) in anchors.items():
            score = dot(group.seed, seed)
            if score > first:
                first, second, target = score, first, other
            elif score > second:
                second = score
        if target is not None and clear_choice(first, second):
            seed, frames = anchors[target]
            if compatible(group, seed, frames, first):
                moves[key] = target
                large_merges += group.size > SMALL_GROUP
                sizes[target] += sizes.pop(key)
                moved += group.size
                frames.update(group.frames)
                minimum = first if minimum is None else min(first, minimum)
                continue
        anchors[key] = group.seed, set(group.frames)
    return moves, dict(groups=len(sizes) + len(moves), members=sum(sizes.values()), eligible=eligible,
                       large_groups=large_groups, large_merges=large_merges,
                       singletons=singletons, merges=len(moves), moved=moved, remaining=len(sizes),
                       remaining_singletons=sum(n == 1 for n in sizes.values()),
                       min_seed_cosine=minimum, largest=max(sizes.values(), default=0))


def consolidation_inputs(db):
    """Stream one approved group at a time. Redact ineligible groups down to counts."""
    rows, params = review_rows(db)
    with db.cursor(name="face_consolidation", binary=True) as cursor:
        cursor.execute(f"""
            WITH records AS MATERIALIZED ({rows}), counts AS (
                SELECT c.id,count(*) AS size,min(r.seq) AS first_seen,
                       NOT c.managed AND c.name='' AND c.sample IS NOT NULL
                       AND bool_or(r.id=c.seed) AND bool_and(r.ready)
                       AND NOT bool_or(EXISTS(SELECT FROM public.people_events e
                                              WHERE e.frame={annotation_frame("r.frame")} AND e.active AND e.model IS NOT NULL)) AS eligible
                FROM luma_ai.face_clusters c JOIN records r ON r.cluster=c.id
                GROUP BY c.id
            )
            SELECT t.id,t.size,r.frame,r.slot,CASE WHEN r.id=c.seed THEN c.sample END,j.faces
            FROM counts t JOIN luma_ai.face_clusters c ON c.id=t.id
            LEFT JOIN records r ON t.eligible AND r.cluster=t.id
            LEFT JOIN luma_ai.jobs j ON j.frame=r.frame AND j.profile=%s AND
                (r.id<>c.seed OR EXISTS (SELECT FROM luma_ai.face_members b
                                         WHERE b.frame=r.frame AND b.id<>r.id))
            ORDER BY t.size DESC,t.first_seen,r.seq
        """, (*params, FACE_PROFILE))
        for key, records in groupby(cursor, key=lambda row: row[0]):
            seed = None
            frames = set()
            observations = []
            for _, size, frame, slot, sample, raw in records:
                if frame is None:
                    continue
                frames.add(frame)
                if sample is not None:
                    seed = struct.unpack("<512f", sample)
                if raw is None:
                    # A single-face seed is already cached, no job payload needed.
                    if sample is None:
                        raise Refused("stale")
                    observations.append((seed, ()))
                else:
                    detections = validate_faces(json.loads(raw))["detections"]
                    observations.append((detections[slot]["vector"],
                                         [d["vector"] for i, d in enumerate(detections) if i != slot]))
            yield CandidateGroup(key, size, seed, frames, observations)


def pin_covers(db, targets, horizon):
    """After whole-group eligibility checks, pin the page's fallback before moving older members."""
    db.execute("""
        UPDATE luma_ai.face_clusters c SET cover=(
            SELECT m.id FROM luma_ai.face_members m
            WHERE m.cluster=c.id AND m.seq<=%s ORDER BY m.seq LIMIT 1
        ) WHERE c.id=ANY(%s::uuid[]) AND NOT EXISTS (
            SELECT FROM luma_ai.face_members m WHERE m.cluster=c.id AND m.id=c.cover AND m.seq<=%s
        )
    """, (horizon, targets, horizon))


def consolidate(db, *, dry_run=True, version=None, plan=None):
    """Maintenance only, inside the caller's transaction. Never invoked by workers or HTTP."""
    if type(dry_run) is not bool or (not dry_run and not (version and plan)) or db.autocommit:
        return dict(state="invalid")
    try:
        # A maintenance ticket covers the latest arrivals as well as the
        # generation, inventory and permission epoch of an ordinary page.
        current, horizon = snapshot(db, write=not dry_run)
        if version is not None and version != current:
            raise Refused("stale")
        moves, counts = plan_consolidation(consolidation_inputs(db))
        digest = hashlib.sha256(current.encode())
        for source, target in moves.items():
            digest.update(source.bytes + target.bytes)
        ticket = digest.hexdigest()
        if plan is not None and plan != ticket:
            raise Refused("stale")
        if not dry_run and moves:
            # Flat disjoint mapping, one update. Member ids, slots, order,
            # anchor seeds, covers and the automatic status all survive.
            with db.transaction():
                pin_covers(db, list(set(moves.values())), horizon)
                changed = db.execute("""
                    UPDATE luma_ai.face_members m SET cluster=p.target
                    FROM unnest(%s::uuid[],%s::uuid[]) AS p(source,target)
                    WHERE m.cluster=p.source
                """, (list(moves), list(moves.values()))).rowcount
                removed = db.execute("""
                    DELETE FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[]) AND NOT managed AND name=''
                """, (list(moves),)).rowcount
                if changed != counts["moved"] or removed != len(moves):
                    raise Refused("stale")
                db.execute("UPDATE luma_ai.face_state SET generation=gen_random_uuid()")
                current, _ = snapshot(db)
        return dict(state="ok", dry_run=dry_run, version=current, plan=ticket, **counts)
    except Refused as error:
        return dict(state=error.state)


def require_groups(db, groups, horizon):
    # Even in "any" mode a missing group invalidates the entire request.
    allowed, params = copies(db)
    missing = db.execute(f"""
        SELECT 1 FROM unnest(%s::uuid[]) AS wanted(id) WHERE NOT EXISTS (
            SELECT FROM luma_ai.face_members m WHERE m.cluster=wanted.id
            AND m.seq<=%s AND m.slot IS NOT NULL
            AND EXISTS(SELECT FROM ({allowed}) x WHERE x.frame=m.frame))
    """, (groups, horizon, *params)).fetchone()
    if missing is not None:
        raise Refused("stale")


def resolve_groups(db, groups):
    redirects = dict(db.execute("""
        SELECT source::text,target::text FROM luma_ai.face_redirects WHERE source=ANY(%s::uuid[])
    """, (groups,)).fetchall())
    return [redirects.get(group, group) for group in groups]


def matching_frames(db, data, horizon):
    groups = list(dict.fromkeys(resolve_groups(db, data["groups"])))
    if data.get("mode") != "any" and len(groups) != len(data["groups"]):
        raise Refused("stale")
    require_groups(db, groups, horizon)
    # UNIQUE(frame,cluster) makes a count of selected groups an exact
    # co-occurrence test. Never combine different renderings of one RAW.
    threshold = 1 if data.get("mode") == "any" else len(groups)
    return ("""
        SELECT frame,min(seq) AS chosen FROM luma_ai.face_members m
        JOIN luma_ai.face_clusters c ON c.id=m.cluster
        WHERE cluster=ANY(%s::uuid[]) AND slot IS NOT NULL AND seq<=%s AND NOT m.ignored AND NOT c.ignored
        GROUP BY frame HAVING count(*)>=%s
    """, [groups, horizon, threshold])


def search(db, data, horizon, native):
    frames, params = matching_frames(db, data, horizon)
    allowed, extra = copies(db)
    hits = db.execute(f"""
        WITH hits AS (
            SELECT m.id,m.box,a.location,a.revision,m.frame
            FROM ({frames}) f JOIN luma_ai.face_members m ON m.seq=f.chosen
            JOIN LATERAL (SELECT location,revision FROM ({allowed}) x
                          WHERE x.frame=m.frame ORDER BY revision LIMIT 1) a ON true
        )
        SELECT t.total,h.id,h.box,h.location,h.revision,h.frame
        FROM (SELECT count(*) AS total FROM hits) t LEFT JOIN (
            SELECT * FROM hits ORDER BY revision LIMIT %s OFFSET %s
        ) h ON true ORDER BY h.revision
    """, (*params, *extra, data.get("limit", 48), data.get("offset", 0))).fetchall()
    verify(db, [row[-3:] for row in hits if row[1]])
    return dict(total=hits[0][0], matches=[member(row[1:], native) for row in hits if row[1]])


def request(db, data, *, native=False, device=None):
    if not valid(data, native=native):
        return dict(state="invalid")
    action = data["action"]
    try:
        version, horizon = snapshot(db, data.get("version"), write=action not in PAGES)
        if action == "references":
            # Keep input order and duplicates so the client can detect when
            # two required people have become the same group.
            ids = resolve_groups(db, data["groups"])
            require_groups(db, ids, horizon)
            names = dict(db.execute("""
                SELECT id::text,name FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])
            """, (ids,)).fetchall())
            result = dict(groups=[dict(id=group, name=names[group]) for group in ids])
            stamp_membership(db, result["groups"], horizon)
        elif action == "search":
            result = search(db, data, horizon, native)
        elif action == "history":
            result = face_history.page(db, data)
        elif action == "similar":
            result = similar(db, data, horizon, native)
            if native:
                stamp_membership(db, result["groups"], horizon)
        elif action in PAGES:
            result = page(db, data, horizon, native)
        else:
            if action == "undo":
                with db.transaction():
                    group = face_history.undo(db, data["event"], horizon, device)
            else:
                prior = face_history.snapshot(db, data)
                group = edit(db, data, horizon)
                face_history.record(db, data, group, device=device, prior=prior)
            db.execute("UPDATE luma_ai.face_state SET generation=gen_random_uuid()")
            # Renames and covers are applied in place by the client. Don't let
            # concurrent arrivals change group ordering or existing matches.
            version, _ = snapshot(db, horizon=horizon if action in ("rename", "cover") else None)
            result = dict(group=str(group))
        return dict(state="ok", version=version, **result)
    except Refused as error:
        return dict(state=error.state, reason=error.reason) if error.reason else dict(state=error.state)


def model_decisions(db, groups, members=(), *, per_member=False):
    """Batch the same confirmed annotations and rejections for ranking and edits."""
    decisions = defaultdict(lambda: (set(), set()))
    key = "m.id" if per_member else "m.cluster"
    for group, box, model, person in db.execute(f"""
        SELECT {key},m.box,e.model,e.edit->'person' FROM luma_ai.face_members m
        JOIN public.people_events e ON e.frame={annotation_frame("m.frame")} AND e.active AND e.model IS NOT NULL
        WHERE (m.cluster=ANY(%s::uuid[]) OR m.id=ANY(%s::uuid[])) AND m.slot IS NOT NULL
          AND e.edit->'person'->>'role' IN ('primary','secondary')
    """, (groups, list(members))):
        if owns(box, person):
            decisions[str(group)][0].add(str(model))
    for group, model in db.execute(f"""
        SELECT {key},lower(c.action->'reject'->>'_0')
        FROM luma_ai.face_members m JOIN luma_ai.face_corrections c ON c.member=m.id
        WHERE (m.cluster=ANY(%s::uuid[]) OR m.id=ANY(%s::uuid[])) AND c.action ? 'reject'
    """, (groups, list(members))):
        decisions[str(group)][1].add(model)
    return decisions


def owns(box, person):
    x, y, u, v = box
    a, b, c, d = person["box"]
    overlap = max(0, min(u, c) - max(x, a)) * max(0, min(v, d) - max(y, b))
    return overlap >= .65 * (u - x) * (v - y)


def model_conflict(decisions, groups):
    confirmed, rejected = set(), set()
    for group in groups:
        models, denials = decisions[group]
        confirmed.update(models)
        rejected.update(denials)
    if len(confirmed) > 1:
        return "models"
    if confirmed & rejected:
        return "denied"


def conflicting_models(db, groups, members=()):
    db.execute("SELECT pg_advisory_xact_lock(260069)")
    decisions = model_decisions(db, groups, members)
    return model_conflict(decisions, decisions)


def edit(db, data, horizon):
    """All existence, scope and same-frame checks precede the first write."""
    action = data["action"]
    groups = data["groups"] if action in ("merge", "deny") else [data["group"]]
    target = groups[0]
    require_groups(db, groups, horizon)
    if action == "link":
        if not db.execute("SELECT 1 FROM public.people_events WHERE active AND frame IS NULL AND entity=%s",
                          (data["model"],)).fetchone():
            raise Refused("invalid")
        db.execute("UPDATE luma_ai.face_clusters SET managed=true,profile=%s WHERE id=%s", (data["model"], target))
        return target
    if action in ("ignore", "restore"):
        ignoring = action == "ignore"
        selected = data.get("members")
        if selected:
            rows, params = visible(db, horizon, groups, ignored=not ignoring)
            found = db.execute(f"""
                SELECT location,revision,frame FROM ({rows}) v WHERE id=ANY(%s::uuid[])
            """, (*params, selected)).fetchall()
            if len(found) != len(selected):
                raise Refused("invalid")
            verify(db, found)
            db.execute("UPDATE luma_ai.face_members SET ignored=%s WHERE id=ANY(%s::uuid[])", (ignoring, selected))
        elif not ignoring and not db.execute("SELECT ignored FROM luma_ai.face_clusters WHERE id=%s", (target,)).fetchone()[0]:
            rows, params = visible(db, horizon, groups, ignored=True)
            db.execute(f"UPDATE luma_ai.face_members SET ignored=false WHERE id IN (SELECT id FROM ({rows}) v)", params)
        else:
            db.execute("UPDATE luma_ai.face_clusters SET ignored=%s WHERE id=%s", (ignoring, target))
        db.execute("UPDATE luma_ai.face_clusters SET managed=true WHERE id=%s", (target,))
        return target
    if action == "deny":
        db.execute("INSERT INTO luma_ai.face_denials VALUES (%s,%s),(%s,%s) ON CONFLICT DO NOTHING",
                   (*groups, *reversed(groups)))
        db.execute("UPDATE luma_ai.face_clusters SET managed=true WHERE id=ANY(%s::uuid[])", (groups,))
        return target
    if action == "merge":
        # Don't move a hidden/revoked member, or silently resolve a collision
        # by dropping a detection. Include arrivals since the displayed page.
        allowed, params = copies(db)
        unavailable, conflict = db.execute(f"""
            WITH selected AS (SELECT frame,slot FROM luma_ai.face_members WHERE cluster=ANY(%s::uuid[]))
            SELECT EXISTS(SELECT FROM selected s WHERE slot IS NULL OR
                          EXISTS(SELECT FROM luma_ai.face_pending p WHERE p.frame=s.frame) OR
                          NOT EXISTS(SELECT FROM ({allowed}) a WHERE a.frame=s.frame)),
                   EXISTS(SELECT FROM selected GROUP BY frame HAVING count(*)>1)
        """, (groups, *params)).fetchone()
        if unavailable:
            raise Refused("stale")
        if conflict:
            raise Refused("invalid", "frame")
        if db.execute("""
            SELECT 1 FROM luma_ai.face_denials WHERE source=ANY(%s::uuid[]) AND other=ANY(%s::uuid[])
        """, (groups, groups)).fetchone():
            raise Refused("invalid", "denied")
        if reason := conflicting_models(db, groups):
            raise Refused("invalid", reason)
        profiles, visibility = db.execute("""
            SELECT array_agg(DISTINCT profile) FILTER(WHERE profile IS NOT NULL), count(DISTINCT ignored)
            FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])
        """, (groups,)).fetchone()
        if len(profiles or []) > 1:
            raise Refused("invalid", "models")
        if visibility != 1:
            raise Refused("invalid", "visibility")
        db.execute("""
            WITH moved AS (
                DELETE FROM luma_ai.face_denials WHERE source=ANY(%s::uuid[]) OR other=ANY(%s::uuid[])
                RETURNING source,other
            )
            INSERT INTO luma_ai.face_denials
            SELECT CASE WHEN source=ANY(%s::uuid[]) THEN %s ELSE source END,
                   CASE WHEN other=ANY(%s::uuid[]) THEN %s ELSE other END FROM moved
            ON CONFLICT DO NOTHING
        """, (groups[1:], groups[1:], groups[1:], target, groups[1:], target))
        pin_covers(db, [target], horizon)
        db.execute("""
            UPDATE luma_ai.face_clusters SET managed=true,profile=%s,
                aliases=ARRAY(SELECT DISTINCT item FROM luma_ai.face_clusters c,
                              unnest(c.aliases || ARRAY[c.name]) item
                              WHERE c.id=ANY(%s::uuid[]) AND item<>'' AND item<>face_clusters.name),
                previous_covers=ARRAY(SELECT DISTINCT item FROM luma_ai.face_clusters c,
                              unnest(c.previous_covers || ARRAY[c.cover]) item
                              WHERE c.id=ANY(%s::uuid[]) AND item IS NOT NULL AND item<>face_clusters.cover)
            WHERE id=%s
        """, (profiles[0] if profiles else None, groups, groups, target))
        for table, column in (("face_redirects", "target"), ("face_links", "cluster")):
            db.execute(f"UPDATE luma_ai.{table} SET {column}=%s WHERE {column}=ANY(%s::uuid[])",
                       (target, groups[1:]))
        db.execute("INSERT INTO luma_ai.face_redirects SELECT unnest(%s::uuid[]),%s", (groups[1:], target))
        db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE cluster=ANY(%s::uuid[])", (target, groups[1:]))
        db.execute("DELETE FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])", (groups[1:],))
        return target
    if action == "rename":
        db.execute("""UPDATE luma_ai.face_clusters SET
                   aliases=CASE WHEN name<>'' AND NOT name=ANY(aliases) THEN array_append(aliases,name)
                                ELSE aliases END,
                   name=%s,managed=true WHERE id=%s""",
                   (data["name"].strip(), target))
        return target

    selected = data["members"] if action in ("split", "move") else [data["member"]]
    rows, params = visible(db, horizon, groups)
    found = db.execute(f"""
        SELECT id,location,revision,frame FROM ({rows}) v WHERE id=ANY(%s::uuid[]) ORDER BY seq
    """, (*params, selected)).fetchall()
    if len(found) != len(selected):
        raise Refused("invalid")
    verify(db, [item[-3:] for item in found])
    if action == "cover":
        db.execute("UPDATE luma_ai.face_clusters SET cover=%s,managed=true WHERE id=%s", (selected[0], target))
        return target
    # Respect the first remaining member displayed on an offline Mac. Its
    # stable frame order can differ from the NAS ingestion order.
    replacement = data.get("replacement")
    keep = db.execute(f"""
        SELECT id,location,revision,frame FROM ({rows}) v
        WHERE NOT (id=ANY(%s::uuid[])) AND id=coalesce(%s::uuid,id) ORDER BY seq LIMIT 1
    """, (*params, selected, replacement)).fetchone()
    if not keep:
        raise Refused("invalid")
    verify(db, [keep[-3:]])
    if action == "move":
        group = data["target"]
        require_groups(db, [group], horizon)
        if group == target:
            raise Refused("invalid")
        if db.execute("SELECT 1 FROM luma_ai.face_members WHERE cluster=%s AND frame=ANY(%s)",
                      (group, [item[-1] for item in found])).fetchone():
            raise Refused("invalid", "frame")
        if db.execute("SELECT 1 FROM luma_ai.face_denials WHERE source=%s AND other=%s", (target, group)).fetchone():
            raise Refused("invalid", "denied")
        if reason := conflicting_models(db, [group], selected):
            raise Refused("invalid", reason)
        # Keep the destination's visible cover, even if the moved faces
        # arrived earlier or the old explicit cover is no longer visible.
        allowed, scope = visible(db, horizon, [group])
        db.execute(f"""
            UPDATE luma_ai.face_clusters c SET managed=true,cover=(
                SELECT id FROM ({allowed}) v ORDER BY (v.id=c.cover) DESC,seq LIMIT 1
            ) WHERE c.id=%s
        """, (*scope, group))
    else:
        group = data.get("newGroup", str(uuid.uuid4()))
        if db.execute("""
            SELECT 1 FROM luma_ai.face_clusters WHERE id=%s
            UNION ALL SELECT 1 FROM luma_ai.face_redirects WHERE source=%s
        """, (group, group)).fetchone():
            raise Refused("invalid")
        db.execute("""
            INSERT INTO luma_ai.face_clusters(id,name,cover,managed)
            SELECT %s,%s,CASE WHEN cover=ANY(%s::uuid[]) THEN cover ELSE %s END,true
            FROM luma_ai.face_clusters WHERE id=%s
        """, (group, data.get("name", "").strip(), selected, selected[0], target))
    db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE id=ANY(%s::uuid[])", (group, selected))
    db.execute("""
        UPDATE luma_ai.face_clusters SET managed=true,
            cover=CASE WHEN cover=ANY(%s::uuid[]) THEN %s ELSE cover END,
            sample=CASE WHEN seed=ANY(%s::uuid[]) THEN NULL ELSE sample END
        WHERE id=%s
    """, (selected, keep[0], selected, target))
    return group


def valid_filter(data):
    return (isinstance(data, dict) and data.keys() <= {"version", "groups", "mode"}
            and valid(dict(action="search", **data)))


def gallery_scope(db, data):
    if not valid_filter(data):
        raise Refused("invalid")
    _, horizon = snapshot(db, data["version"])
    frames, params = matching_frames(db, data, horizon)
    allowed, scope = copies(db)
    return (f"g.revision IN (SELECT a.revision FROM ({allowed}) a JOIN ({frames}) f USING(frame))",
            [*scope, *params])


def verify_gallery(db, revisions):
    if not revisions:
        return
    allowed, params = copies(db)
    rows = db.execute(f"""
        SELECT location,revision,frame FROM ({allowed}) a WHERE revision=ANY(%s::bigint[])
    """, (*params, revisions)).fetchall()
    if len(rows) != len(revisions):
        raise Refused("stale")
    verify(db, rows)


def face_manifest(db, horizon, after):
    """Opaque comparisons only. Exact requested rows still go through source verification."""
    allowed, params = copies(db)
    # Hash shared attributes once per group. A large merged group may have
    # hundreds of historical aliases and redirects.
    rows = db.execute(f"""
        WITH visible_frames AS MATERIALIZED (
            SELECT DISTINCT ON (a.frame) a.frame, a.revision,
                   encode(substr(sha256(convert_to(a.frame,'UTF8')),1,16),'base64') AS key
            FROM ({allowed}) a
            WHERE NOT EXISTS(SELECT FROM luma_ai.face_pending p WHERE p.frame=a.frame)
            ORDER BY a.frame,a.revision
        ), batch AS MATERIALIZED (
            SELECT * FROM visible_frames WHERE key COLLATE "C" > %s ORDER BY key COLLATE "C" LIMIT 20001
        ), attributes AS MATERIALIZED (
            SELECT c.id,md5(jsonb_build_array(c.name,c.aliases,c.managed,c.ignored,c.profile,
                ARRAY(SELECT source FROM luma_ai.face_redirects WHERE target=c.id ORDER BY source),
                ARRAY(SELECT other FROM luma_ai.face_denials WHERE source=c.id ORDER BY other),
                EXISTS(SELECT FROM luma_ai.face_history WHERE target=c.id
                       AND outcome NOT IN ('applied','superseded')))::text) AS stamp,
                c.cover,c.previous_covers FROM luma_ai.face_clusters c
        ), assignments AS (
            SELECT m.frame, jsonb_agg(jsonb_build_array(m.id,m.cluster,m.slot,m.box,m.ignored,
                m.tag IS NOT NULL,g.stamp,m.id=g.cover,m.id=ANY(g.previous_covers),
                (SELECT jsonb_agg(jsonb_build_array(e.id,e.action) ORDER BY e.seq)
                 FROM luma_ai.face_corrections e WHERE e.member=m.id)) ORDER BY m.seq) AS members
            FROM luma_ai.face_members m JOIN attributes g ON g.id=m.cluster
            WHERE m.seq<=%s GROUP BY m.frame
        )
        SELECT b.key, left(encode(sha256(j.faces),'hex'),32) ||
               md5(jsonb_build_array(b.revision,a.members)::text)
        FROM batch b JOIN luma_ai.jobs j ON j.frame=b.frame AND j.profile=%s
        LEFT JOIN assignments a ON a.frame=b.frame ORDER BY b.key COLLATE "C"
    """, (*params, after or "", horizon, FACE_PROFILE)).fetchall()
    return rows[:20000], len(rows) <= 20000


def sync(db, device, payload):
    """Paired Macs only. Return complete frames, never split a co-occurrence across pages."""
    if payload.get("profile") != FACE_PROFILE:
        return dict(state="incompatible")
    manifest = payload.get("manifest") is True
    frames, cached = payload.get("frames"), payload.get("cached", {})
    extra = {"manifest"} if manifest else {"frames", "cached"} if frames is not None else set()
    if (not payload.keys() <= {"profile", "token", "inventory", "version", "after"} | extra
            or not all(isinstance(payload.get(k, ""), str) and len(payload.get(k, "")) <= 256
                       and "\0" not in payload.get(k, "") for k in ("version", "after"))
            or not valid(dict(action="list", token=payload.get("token"), inventory=payload.get("inventory")),
                         native=True)):
        return dict(state="invalid")
    if manifest and payload.get("after") and not payload.get("version"):
        return dict(state="invalid")
    if frames is not None and (
            not isinstance(frames, list) or not 1 <= len(frames) <= 64 or "after" in payload
            or not payload.get("version") or not isinstance(cached, dict)
            or not all(isinstance(f, str) and len(f) in (44, 89) and "\0" not in f for f in frames)
            or len(set(frames)) != len(frames) or not cached.keys() <= set(frames)
            or not all(isinstance(v, str) and re.fullmatch("[0-9a-f]{32}", v) for v in cached.values())):
        return dict(state="invalid")
    if error := dispatch_jobs.mac_authorization(db, device, payload):
        return error
    try:
        after = payload.get("after")
        version, horizon = snapshot(db, payload.get("version") if after or frames else None)
        if manifest:
            unchanged = not after and payload.get("version") == version
            stamps, complete = ([], True) if unchanged else face_manifest(db, horizon, after)
            return dict(state="ok", profile=FACE_PROFILE, token=payload["token"], version=version,
                        stamps=stamps, complete=complete, unchanged=unchanged, head=face_history.head(db))
        rows = []
        if frames or after or payload.get("version") != version:
            allowed, params = copies(db)
            page = db.execute(f"""
                SELECT DISTINCT ON (a.frame) a.frame,a.location,a.revision,j.faces
                FROM ({allowed}) a JOIN luma_ai.jobs j ON j.frame=a.frame AND j.profile=%s
                WHERE a.frame>%s AND (%s::text[] IS NULL OR a.frame=ANY(%s::text[]))
                  AND NOT EXISTS(SELECT FROM luma_ai.face_pending p WHERE p.frame=a.frame)
                ORDER BY a.frame,a.revision LIMIT 65
            """, (*params, FACE_PROFILE, after or "", frames, frames)).fetchall()
            if frames and len(page) != len(frames):
                raise Refused("stale")
            size = 0
            for frame, location, revision, raw in page:
                size += len(raw)
                if len(rows) == 64 or (rows and size > 2_000_000):
                    break
                verify(db, [(location, revision, frame)])
                members = [dict(id=str(member_id), group=str(group), name=name, cover=cover, box=box,
                                aliases=aliases, previousCover=previous, managed=managed, corrections=records or [],
                                redirects=redirects, denied=denied, ignored=ignored, groupIgnored=hidden, profile=profile)
                           for member_id, group, name, cover, box, managed, aliases, previous, records, redirects, denied, ignored, hidden, profile in db.execute("""
                    SELECT m.id,c.id,c.name,coalesce(m.id=c.cover,false),m.box,c.managed,c.aliases,m.id=ANY(c.previous_covers),
                           (SELECT jsonb_agg(jsonb_build_object('id',e.id,'action',e.action) ORDER BY e.seq)
                            FROM luma_ai.face_corrections e WHERE e.member=m.id),
                           ARRAY(SELECT source::text FROM luma_ai.face_redirects WHERE target=c.id),
                           ARRAY(SELECT other::text FROM luma_ai.face_denials WHERE source=c.id),m.ignored,c.ignored,c.profile::text
                    FROM luma_ai.face_members m JOIN luma_ai.face_clusters c ON m.cluster=c.id
                    WHERE m.frame=%s AND m.slot IS NOT NULL AND m.seq<=%s
                """, (frame, horizon))]
                review, decisions = db.execute("""
                    SELECT count(*) FILTER(WHERE m.slot IS NULL AND m.tag IS NOT NULL),
                           bool_or(m.slot IS NOT NULL AND EXISTS(
                               SELECT FROM luma_ai.face_history h WHERE h.target=m.cluster
                               AND h.outcome NOT IN ('applied','superseded')))
                    FROM luma_ai.face_members m WHERE m.frame=%s
                """, (frame,)).fetchone()
                reuse = frame in cached and hashlib.sha256(raw).hexdigest()[:32] == cached[frame]
                rows.append(dict(frame=frame, revision=str(revision), faces=None if reuse else validate_faces(json.loads(raw)),
                                 members=members, review=review, decisionReview=bool(decisions)))
            complete = len(rows) == len(page)
        else:
            complete = True
        return dict(state="ok", profile=FACE_PROFILE, token=payload["token"], version=version,
                    rows=rows, complete=complete, head=face_history.head(db))
    except Refused as error:
        return dict(state=error.state)


def publication(payload):
    if payload.keys() != {"token", "inventory", "profile", "row"} or not valid(
            dict(action="list", token=payload["token"], inventory=payload["inventory"]), native=True):
        raise ValueError
    row = payload["row"]
    if (not isinstance(row, dict) or row.keys() - {"corrections"} != {"frame", "faces", "revision", "choices"}
            or not isinstance(row["frame"], str) or len(row["frame"]) not in (44, 89)
            or not isinstance(row["revision"], str) or not re.fullmatch("[1-9][0-9]{0,18}", row["revision"])
            or int(row["revision"]) >= 2**63):
        raise ValueError
    detections = validate_faces(row["faces"])["detections"]
    corrections = row.get("corrections", [])
    if not isinstance(corrections, list) or len(corrections) > 1024:
        raise ValueError
    for record in corrections:
        if (not isinstance(record, dict) or record.keys() != {"id", "action", "box"}
                or not isinstance(record["id"], str) or not HANDLE.fullmatch(record["id"])
                or sum(face["box"] == record["box"] for face in detections) != 1
                or not isinstance(record["action"], dict) or len(record["action"]) != 1):
            raise ValueError
        kind, value = next(iter(record["action"].items()))
        if kind in ("split", "merge", "ignore") and value == {}:
            continue
        if not isinstance(value, dict) or value.keys() != {"_0"} or not isinstance(value["_0"], str):
            raise ValueError
        if kind == "rename" and 0 < len(value["_0"]) <= 80 and value["_0"].isprintable():
            continue
        if kind == "reject" and HANDLE.fullmatch(value["_0"].lower()):
            continue
        raise ValueError
    choices = row["choices"]
    if not isinstance(choices, list) or len(choices) > len(detections):
        raise ValueError
    seen = set()
    for choice in choices:
        if (not isinstance(choice, dict)
                or choice.keys() - {"ignored", "groupIgnored", "profile", "denied"} != {"box", "local", "name", "cover"}
                or any(type(choice.get(k, False)) is not bool for k in ("ignored", "groupIgnored"))
                or ("profile" in choice and (not isinstance(choice["profile"], str)
                                             or not HANDLE.fullmatch(choice["profile"])))
                or not isinstance(choice.get("denied", []), list)
                or not all(isinstance(x, str) and re.fullmatch("[0-9a-f]{32}", x) for x in choice.get("denied", []))
                or not isinstance(choice["local"], str) or not re.fullmatch("[0-9a-f]{32}", choice["local"])
                or choice["local"] in seen or type(choice["cover"]) is not bool
                or not isinstance(choice["name"], str) or len(choice["name"]) > 48
                or not choice["name"].isprintable()
                or sum(face["box"] == choice["box"] for face in detections) != 1):
            raise ValueError
        seen.add(choice["local"])
    return row


def overlaps(left, right):
    def area(box):
        return (box[2]-box[0]) * (box[3]-box[1])
    common = max(0, min(left[2], right[2])-max(left[0], right[0])) * max(
        0, min(left[3], right[3])-max(left[1], right[1]))
    return common >= .75 * max(area(left), area(right))


def import_choices(db, device, row, existing, new):
    """Only a mutually unique box on the same rendering establishes a cross-device link."""
    if not jobs.same_pixels(existing, row["faces"]):
        return len(row["choices"]) or 1
    members = db.execute("""
        SELECT m.id,m.cluster,m.box,c.managed,c.name,c.cover,c.aliases,c.previous_covers
        FROM luma_ai.face_members m JOIN luma_ai.face_clusters c ON c.id=m.cluster
        WHERE m.frame=%s AND m.slot IS NOT NULL
    """, (row["frame"],)).fetchall()
    review = 0
    changed = False
    def match(box):
        candidates = [m for m in members if overlaps(box, m[2])]
        if len(candidates) == 1 and sum(overlaps(d["box"], candidates[0][2])
                                         for d in row["faces"]["detections"]) == 1:
            return candidates[0]

    for record in row.get("corrections", []):
        located = match(record["box"])
        if not located:
            review += 1
            continue
        if db.execute("""
            INSERT INTO luma_ai.face_corrections(member,id,action) VALUES(%s,%s,%s::jsonb)
            ON CONFLICT DO NOTHING
        """, (located[0], record["id"], json.dumps(record["action"]))).rowcount:
            db.execute("UPDATE luma_ai.face_clusters SET managed=true WHERE id=%s", (located[1],))
            changed = True
    for choice in row["choices"]:
        located = match(choice["box"])
        if not located:
            review += 1
            continue
        member, group, _, managed, name, cover, aliases, old_covers = located
        link = db.execute("SELECT cluster FROM luma_ai.face_links WHERE device=%s AND local_id=%s",
                          (device, choice["local"])).fetchone()
        if link and group != link[0]:
            if managed or db.execute("SELECT 1 FROM luma_ai.face_members WHERE cluster=%s AND frame=%s",
                                     (link[0], row["frame"])).fetchone():
                review += 1
                continue
            prior = db.execute("""
                SELECT managed,name,cover,aliases,previous_covers FROM luma_ai.face_clusters WHERE id=%s
            """, link).fetchone()
            if not prior:
                review += 1
                continue
            managed, name, cover, aliases, old_covers = prior
            target = link[0]
        elif not link and ((new and (managed or db.execute(
                "SELECT 1 FROM luma_ai.face_members WHERE cluster=%s AND id<>%s", (group, member)).fetchone()))
                or db.execute("SELECT 1 FROM luma_ai.face_links WHERE device=%s AND cluster=%s",
                              (device, group)).fetchone()):
            # Two separately curated local groups must never collapse on similarity.
            if managed and not new:
                review += 1
                continue
            target, = db.execute("""
                INSERT INTO luma_ai.face_clusters(cover) VALUES(%s) RETURNING id
            """, (member,)).fetchone()
            managed, name, cover, aliases, old_covers = False, "", member, [], []
        else:
            target = group
        if target != group:
            db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE id=%s", (target, member))
            db.execute("UPDATE luma_ai.face_clusters SET sample=NULL WHERE id=%s AND seed=%s", (group, member))
            db.execute("""DELETE FROM luma_ai.face_clusters WHERE id=%s AND NOT EXISTS (
                          SELECT FROM luma_ai.face_members WHERE cluster=%s)""", (group, group))
            changed = True
        if not link:
            db.execute("INSERT INTO luma_ai.face_links VALUES(%s,%s,%s)", (device, choice["local"], target))
        if choice.get("ignored"):
            changed |= bool(db.execute("UPDATE luma_ai.face_members SET ignored=true WHERE id=%s AND NOT ignored",
                                       (member,)).rowcount)
        if choice.get("groupIgnored"):
            changed |= bool(db.execute("UPDATE luma_ai.face_clusters SET ignored=true WHERE id=%s AND NOT ignored",
                                       (target,)).rowcount)
        if model := choice.get("profile"):
            if not db.execute("""
                    UPDATE luma_ai.face_clusters SET profile=%s WHERE id=%s AND (profile IS NULL OR profile=%s)
                    AND EXISTS(SELECT FROM public.people_events WHERE entity=%s AND active AND frame IS NULL)
            """, (model, target, model, model)).rowcount:
                review += 1
            else:
                changed = True
        # Both endpoints submit their own denials, so the second publication
        # can resolve the pair regardless of upload order.
        if denied := choice.get("denied"):
            for other, in db.execute("""
                SELECT cluster FROM luma_ai.face_links WHERE device=%s AND local_id=ANY(%s)
            """, (device, denied)):
                if other == target:
                    review += 1
                    continue
                changed |= bool(db.execute("""
                    INSERT INTO luma_ai.face_denials VALUES (%s,%s),(%s,%s) ON CONFLICT DO NOTHING
                """, (target, other, other, target)).rowcount)
        label = choice["name"]
        if label and label != name and label not in aliases:
            if name:
                aliases.append(label)
            else:
                name = label
            changed = True
        if choice["cover"] and cover != member and member not in old_covers:
            if managed and cover:
                old_covers.append(member)
            else:
                cover = member
            changed = True
        if changed or not managed:
            db.execute("""UPDATE luma_ai.face_clusters SET managed=true,name=%s,cover=%s,
                          aliases=%s,previous_covers=%s WHERE id=%s""",
                       (name, cover, aliases, old_covers, target))
            changed = True
    if changed:
        reseed(db)
        db.execute("UPDATE luma_ai.face_state SET generation=gen_random_uuid()")
    return review


def publish(db, device, payload):
    if payload.get("profile") != FACE_PROFILE:
        return dict(state="incompatible")
    try:
        row = publication(payload)
    except (TypeError, ValueError):
        return dict(state="invalid")
    epoch, _ = protection.head(db, writing=True)
    if error := dispatch_jobs.mac_authorization(db, device, payload):
        return error
    try:
        snapshot(db, write=True)
        inputs = db.execute("""
            SELECT location,revision,photo,files FROM public.nas_groups WHERE state='ready' AND revision=%s
        """, (int(row["revision"]),)).fetchall()
        allowed = jobs.eligible_inputs(db, inputs, jobs.exclusions(db))
        if len(allowed) != 1 or allowed[0][3] != row["frame"]:
            raise Refused("stale")
        path, _, revision, frame = allowed[0]
        verify(db, [(path, revision, frame)])
        prior = db.execute("""
            SELECT faces,held OR coalesce(expires>clock_timestamp(),false) FROM luma_ai.jobs
            WHERE profile=%s AND frame=%s FOR UPDATE
        """, (FACE_PROFILE, frame)).fetchone()
        if (prior and prior[1]) or ((not prior or prior[0] is None) and cluster_paused(db, frame)):
            raise Refused("held")
        jobs.register_inputs(db, allowed, FACE_PROFILE)
        new = not prior or prior[0] is None
        if new:
            db.execute("""
                INSERT INTO luma_ai.jobs AS j(profile,frame,device,location,revision,epoch,faces)
                VALUES(%s,%s,%s,%s,%s,%s,%s)
                ON CONFLICT(profile,frame) DO UPDATE SET device=excluded.device, location=excluded.location,
                    revision=excluded.revision,epoch=excluded.epoch,faces=excluded.faces,lease=NULL,expires=NULL,
                    early=false,early_by=ARRAY[]::text[],attempts=0,reason=NULL,started=NULL,seconds=NULL,transferred=0,input_bytes=0
            """, (FACE_PROFILE, frame, device, path, revision, epoch, json.dumps(row["faces"]).encode()))
            index(db, frame, row["faces"])
        existing = row["faces"] if new else validate_faces(json.loads(prior[0]))
        review = import_choices(db, device, row, existing, new)
        return dict(state="ok", review=review)
    except Refused as error:
        return dict(state=error.state)


def apply(db, device, payload):
    """Replay a durable Mac edit against live permissions with an atomic receipt."""
    change = payload.get("change")
    identifier = payload.get("id")
    required = {"token", "inventory", "id", "change"}
    if (not required <= payload.keys() <= required | {"at", "offset", "sentAt", "base"}
            or not ratings.valid_clock(payload)
            or any(type(payload[k]) is not int or not 0 <= payload[k] < 2**53
                   for k in ("base", "sentAt") if k in payload)
            or not isinstance(identifier, str) or not HANDLE.fullmatch(identifier)
            or not isinstance(change, dict) or change.get("action") not in ("rename", "cover", "split", "move", "merge", "deny", "ignore", "restore", "link")
            or "version" in change or "token" in change or "inventory" in change
            or not valid(dict(change, token=payload["token"], inventory=payload["inventory"], version="pending"),
                         native=True)):
        return dict(state="invalid")
    if error := dispatch_jobs.mac_authorization(db, device, payload):
        return error
    try:
        version, horizon = snapshot(db, write=True)
        text = json.dumps({k: payload[k] for k in ("change", "at", "offset", "base") if k in payload}
                          if "at" in payload or "base" in payload else change, sort_keys=True)
        previous = db.execute("""SELECT e.payload,e.target,h.outcome FROM luma_ai.face_edits e
            LEFT JOIN luma_ai.face_history h ON h.device=e.device AND h.operation=e.id
            WHERE e.device=%s AND e.id=%s""",
                              (device, identifier)).fetchone()
        if previous:
            if previous[0] != text:
                return dict(state="invalid")
            return face_history.receipt(previous[1], previous[2])
        change = change.copy()
        if "groups" in change:
            change["groups"] = list(dict.fromkeys(resolve_groups(db, change["groups"])))
        for key in ("group", "target"):
            if key in change:
                change[key], = resolve_groups(db, [change[key]])
        corrected = ratings.corrected_time(payload, payload.get("sentAt"))
        group = (change.get("groups") or [change.get("group")])[0]
        outcome = "applied"
        prior = None
        try:
            require_groups(db, change.get("groups", [group]), horizon)
            if change["action"] == "deny" and len(change["groups"]) < 2:
                raise Refused("invalid", "denied")
            if change["action"] == "merge" and len(change["groups"]) == 1:
                outcome = "superseded"
            elif conflict := face_history.competing(db, change, payload, corrected, device, horizon):
                outcome = conflict
            else:
                prior = face_history.snapshot(db, change)
                group = edit(db, change, horizon)
        except Refused as error:
            if "base" not in payload:
                raise
            outcome = error.reason or error.state
        face_history.record(db, change, group, device=device, envelope=payload, corrected=corrected,
                            outcome=outcome, prior=prior if outcome == "applied" else None)
        db.execute("INSERT INTO luma_ai.face_edits VALUES(%s,%s,%s,%s)", (device, identifier, text, group))
        db.execute("UPDATE luma_ai.face_state SET generation=gen_random_uuid()")
        return face_history.receipt(group, outcome)
    except Refused as error:
        return dict(state=error.state)
