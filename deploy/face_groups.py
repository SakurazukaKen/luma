"""Incremental LVFace candidates, independent of the manual people journal."""
import hashlib
import json
import math
import re
import struct
import uuid
from itertools import groupby
from operator import mul
from typing import NamedTuple

import dispatch_jobs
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


def assign(vectors, representatives):
    """One fixed exemplar per group. Require a clear first choice in both directions."""
    if not vectors:
        return []
    best = [(-2., -2., None, False)] * len(vectors)
    for group, exemplar, *flags in representatives:
        managed = flags[0] if flags else False
        scores = [dot(vector, exemplar) for vector in vectors]
        top = max(scores)
        runner = max((score for score in scores if score != top), default=-2.)
        unique = top >= runner + FRAME_MARGIN and scores.count(top) == 1
        for i, score in enumerate(scores):
            first, second, prior, reviewed = best[i]
            if score > first:
                best[i] = score, first, group if score == top and unique else None, managed
            elif score > second:
                best[i] = first, score, prior, reviewed
    return [group if (first >= .55 and first >= second + .08 if managed else clear_choice(first, second))
            else None for first, second, group, managed in best]


PAGES = {"list", "members", "search", "similar"}
FIELDS = {
    "list": set(), "members": {"group"}, "search": {"groups"}, "similar": {"group"},
    "cover": {"group", "member"}, "rename": {"group", "name"},
    "merge": {"groups"}, "split": {"group", "members"},
}
HANDLE = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")


def valid(data, *, native=False):
    if not isinstance(data, dict):
        return False
    action = data.get("action")
    if not isinstance(action, str) or action not in FIELDS:
        return False
    required = {"action"} | FIELDS[action]
    optional = set()
    if native:
        required.update(("token", "inventory"))
    if action != "list":
        required.add("version")
    else:
        optional.update(("q", "version"))
    if action in PAGES:
        optional.update(("limit", "offset"))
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
    for key in ("group", "member"):
        if key in data and not (isinstance(data[key], str) and HANDLE.fullmatch(data[key])):
            return False
    for key, low, high in (("groups", 2 if action == "merge" else 1, 12), ("members", 1, 1000)):
        if key in data:
            values = data[key]
            if not (isinstance(values, list) and low <= len(values) <= high
                    and all(isinstance(v, str) and HANDLE.fullmatch(v) for v in values)
                    and len(values) == len(set(values))):
                return False
    offset, limit = data.get("offset", 0), data.get("limit", 48)
    return (type(offset) is int and 0 <= offset < 2**31 and type(limit) is int and 1 <= limit <= 80
            and data.get("mode", "all") in ("all", "any"))


def mac(db, device, payload):
    if not valid(payload, native=True):
        return dict(state="invalid")
    if error := dispatch_jobs.mac_authorization(db, device, payload):
        return error
    return request(db, payload, native=True)


def keys(digest, detections):
    """Within one frame retain only unique, exact upright pixel + face box matches."""
    values = [hashlib.sha256(digest.encode() + struct.pack("<4d", *d["box"])).digest() for d in detections]
    return [value if values.count(value) == 1 else None for value in values]


def install(db):
    """Called under the policy upgrade lock. Enrollment is still explicit."""
    if db.execute("SELECT to_regclass('luma_ai.face_state')").fetchone()[0]:
        return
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

        -- Every erasure path, including purge, hold, scan and an old server
        -- clearing a result, must remove the index in the same transaction.
        CREATE FUNCTION luma_ai.face_change() RETURNS trigger LANGUAGE plpgsql AS $$
        DECLARE
            affected uuid[];
            rebuilding boolean := false;
        BEGIN
            IF TG_OP <> 'DELETE' AND NEW.profile = '{FACE_PROFILE}' AND NEW.faces IS NOT NULL THEN
                INSERT INTO luma_ai.face_pending VALUES(NEW.frame) ON CONFLICT DO NOTHING;
            END IF;
            IF TG_OP = 'INSERT' OR OLD.profile <> '{FACE_PROFILE}' THEN RETURN NULL; END IF;
            IF TG_OP <> 'DELETE' THEN
                IF NEW.frame=OLD.frame AND NEW.profile=OLD.profile AND NEW.faces IS NOT NULL
                   AND OLD.faces IS NULL THEN RETURN NULL; END IF;
                rebuilding := OLD.faces IS NOT NULL AND NEW.faces IS NULL AND NOT NEW.held
                              AND NEW.profile=OLD.profile AND NEW.frame=OLD.frame;
            END IF;
            IF TG_OP = 'DELETE' OR NEW.profile <> OLD.profile OR NEW.frame <> OLD.frame OR NEW.faces IS NULL THEN
                DELETE FROM luma_ai.face_pending WHERE frame=OLD.frame;
            END IF;
            SELECT array_agg(cluster) INTO affected FROM luma_ai.face_members WHERE frame=OLD.frame;
            IF affected IS NULL THEN RETURN NULL; END IF;
            UPDATE luma_ai.face_state SET generation=gen_random_uuid();
            UPDATE luma_ai.face_clusters c SET sample=NULL
                FROM luma_ai.face_members m WHERE m.frame=OLD.frame AND c.id=m.cluster AND c.seed=m.id;
            -- For an explicit rebuild only, save the user's exact associations
            -- without boxes or vectors. Never remap by a new detector ordinal.
            IF rebuilding THEN
                UPDATE luma_ai.face_members m SET box=NULL,slot=NULL FROM luma_ai.face_clusters c
                    WHERE m.frame=OLD.frame AND c.id=m.cluster AND c.managed AND m.tag IS NOT NULL;
            END IF;
            DELETE FROM luma_ai.face_members
                WHERE frame=OLD.frame AND (NOT rebuilding OR slot IS NOT NULL);
            DELETE FROM luma_ai.face_clusters c WHERE c.id=ANY(affected)
                AND NOT EXISTS(SELECT FROM luma_ai.face_members m WHERE m.cluster=c.id);
            RETURN NULL;
        END $$;
        CREATE TRIGGER face_change AFTER INSERT OR DELETE OR UPDATE OF faces,profile,frame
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
    # Only the first exemplar is compared. A run of slightly similar faces
    # must not drift through a chain, and cover edits must not change matching.
    allowed, params = copies(db)
    with db.cursor(name="face_exemplars", binary=True) as cursor:
        cursor.execute(f"""
            SELECT c.id,c.sample,c.managed OR c.name<>'' FROM luma_ai.face_clusters c
            JOIN luma_ai.face_members m ON m.id=c.seed AND m.cluster=c.id
            WHERE c.sample IS NOT NULL AND EXISTS (SELECT FROM ({allowed}) a WHERE a.frame=m.frame)
              AND NOT EXISTS (SELECT FROM luma_ai.face_members r WHERE r.frame=%s AND r.cluster=c.id)
        """, (*params, frame))
        for group, sample, managed in cursor:
            yield group, struct.unpack("<512f", sample), managed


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


def index(db, frame, result):
    """Serialize only commits to the index, never the worker's image read or inference."""
    db.execute("SELECT generation FROM luma_ai.face_state FOR UPDATE")
    db.execute("DELETE FROM luma_ai.face_pending WHERE frame=%s", (frame,))
    detections = result["detections"]
    prior = {tag: (identifier, group) for tag, identifier, group in db.execute("""
        SELECT tag,id,cluster FROM luma_ai.face_members WHERE frame=%s AND slot IS NULL
    """, (frame,))}
    pending = []
    for slot, tag in enumerate(keys(result["digest"], detections)):
        if tag is not None and tag in prior:
            identifier, _ = prior.pop(tag)
            db.execute("UPDATE luma_ai.face_members SET seq=DEFAULT,slot=%s,box=%s WHERE id=%s",
                       (slot, list(map(float, detections[slot]["box"])), identifier))
        else:
            pending.append((slot, tag))
    if prior:
        db.execute("DELETE FROM luma_ai.face_members WHERE frame=%s AND slot IS NULL", (frame,))
        db.execute("""
            DELETE FROM luma_ai.face_clusters c WHERE c.id=ANY(%s::uuid[])
            AND NOT EXISTS(SELECT FROM luma_ai.face_members m WHERE m.cluster=c.id)
        """, ([group for _, group in prior.values()],))
    if not detections:
        return
    reseed(db)
    if not pending:
        return
    # Exact restorations still compete for the reverse match. Only unplaced
    # detections can consume an assignment, indexed by this run's slot.
    groups = assign([face["vector"] for face in detections], representatives(db, frame))
    for slot, tag in pending:
        group = groups[slot]
        face = detections[slot]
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
                or jobs.scheduler.read(db, FACE_PROFILE)["paused"]):
            return False
        allowed, params = copies(db)
        rows = db.execute(f"""
            SELECT p.frame,j.faces FROM luma_ai.face_pending p
            JOIN luma_ai.jobs j ON j.frame=p.frame AND j.profile=%s
            WHERE EXISTS(SELECT FROM ({allowed}) a WHERE a.frame=p.frame)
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

    def __init__(self, state):
        self.state = state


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


def visible(db, horizon, groups=None):
    allowed, params = copies(db)
    selector = " AND m.cluster=ANY(%s::uuid[])" if groups else ""
    return (f"""
        SELECT m.seq,m.id,m.cluster,m.box,a.location,a.revision,m.frame
        FROM luma_ai.face_members m
        JOIN LATERAL (SELECT location,revision FROM ({allowed}) x
                      WHERE x.frame=m.frame ORDER BY revision LIMIT 1) a ON true
        WHERE m.slot IS NOT NULL AND m.seq<=%s{selector}
    """, [*params, horizon] + ([groups] if groups else []))


def page(db, data, horizon, native):
    single = data.get("group")
    rows, params = visible(db, horizon, [single] if single else None)
    result = db.execute(f"""
        WITH records AS MATERIALIZED ({rows}), counts AS (
            SELECT c.id,c.name,count(*) AS size,min(r.seq) AS first_seen,
                   coalesce(min(r.seq) FILTER(WHERE r.id=c.cover),min(r.seq)) AS chosen
            FROM luma_ai.face_clusters c JOIN records r ON r.cluster=c.id
            WHERE strpos(lower(c.name),lower(%s))>0 GROUP BY c.id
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
    if not single:
        return dict(total=result[0][0], groups=groups)
    if not groups:
        raise Refused("stale")
    items = db.execute(f"""
        SELECT id,box,location,revision,frame FROM ({rows}) v ORDER BY seq LIMIT %s OFFSET %s
    """, (*params, data.get("limit", 48), data.get("offset", 0))).fetchall()
    verify(db, [row[-3:] for row in items])
    return dict(total=groups[0]["count"], group=groups[0], members=[member(row, native) for row in items])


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
            SELECT c.id,count(*) FILTER (WHERE r.seq<=%s) AS size,min(r.seq) AS first_seen,
                   coalesce(min(r.seq) FILTER (WHERE r.id=c.cover AND r.seq<=%s),min(r.seq)) AS chosen,
                   coalesce(min(r.seq) FILTER (WHERE r.id=c.seed AND r.seq<=%s),min(r.seq)) AS exemplar
            FROM luma_ai.face_clusters c JOIN records r ON r.cluster=c.id
            WHERE c.id=%s OR strpos(lower(c.name),lower(%s))>0
            GROUP BY c.id HAVING bool_and(r.ready) AND min(r.seq)<=%s
        ), conflicts AS (
            SELECT b.cluster FROM luma_ai.face_members a
            JOIN luma_ai.face_members b ON b.frame=a.frame AND b.cluster<>a.cluster
            WHERE a.cluster=%s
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
          horizon, target, FACE_PROFILE))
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
                       AND bool_or(r.id=c.seed) AND bool_and(r.ready) AS eligible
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


def matching_frames(db, data, horizon):
    groups = data["groups"]
    require_groups(db, groups, horizon)
    # UNIQUE(frame,cluster) makes a count of selected groups an exact
    # co-occurrence test. Never combine different renderings of one RAW.
    threshold = 1 if data.get("mode") == "any" else len(groups)
    return ("""
        SELECT frame,min(seq) AS chosen FROM luma_ai.face_members
        WHERE cluster=ANY(%s::uuid[]) AND slot IS NOT NULL AND seq<=%s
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


def request(db, data, *, native=False):
    if not valid(data, native=native):
        return dict(state="invalid")
    action = data["action"]
    try:
        version, horizon = snapshot(db, data.get("version"), write=action not in PAGES)
        if action == "search":
            result = search(db, data, horizon, native)
        elif action == "similar":
            result = similar(db, data, horizon, native)
        elif action in PAGES:
            result = page(db, data, horizon, native)
        else:
            group = edit(db, data, horizon)
            db.execute("UPDATE luma_ai.face_state SET generation=gen_random_uuid()")
            # Renames and covers are applied in place by the client. Don't let
            # concurrent arrivals change group ordering or existing matches.
            version, _ = snapshot(db, horizon=horizon if action in ("rename", "cover") else None)
            result = dict(group=str(group))
        return dict(state="ok", version=version, **result)
    except Refused as error:
        return dict(state=error.state)


def edit(db, data, horizon):
    """All existence, scope and same-frame checks precede the first write."""
    action = data["action"]
    groups = data["groups"] if action == "merge" else [data["group"]]
    target = groups[0]
    require_groups(db, groups, horizon)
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
            raise Refused("invalid")
        pin_covers(db, [target], horizon)
        db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE cluster=ANY(%s::uuid[])", (target, groups[1:]))
        db.execute("DELETE FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])", (groups[1:],))
        db.execute("UPDATE luma_ai.face_clusters SET managed=true WHERE id=%s", (target,))
        return target
    if action == "rename":
        db.execute("UPDATE luma_ai.face_clusters SET name=%s,managed=true WHERE id=%s",
                   (data["name"].strip(), target))
        return target

    selected = data["members"] if action == "split" else [data["member"]]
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
    keep = db.execute(f"""
        SELECT id FROM ({rows}) v WHERE NOT (id=ANY(%s::uuid[])) ORDER BY seq LIMIT 1
    """, (*params, selected)).fetchone()
    if not keep:
        raise Refused("invalid")
    # Move an explicit cover with its member. The remaining group keeps
    # its stable id/name and chooses the first permitted substitute.
    group, = db.execute("""
        INSERT INTO luma_ai.face_clusters(cover,managed)
        SELECT CASE WHEN cover=ANY(%s::uuid[]) THEN cover ELSE %s END,true
        FROM luma_ai.face_clusters WHERE id=%s RETURNING id
    """, (selected, found[0][0], target)).fetchone()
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
