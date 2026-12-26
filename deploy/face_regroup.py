"""Offline maintenance for existing LVFace groups. No pixels or embeddings leave the service."""
import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass, field
import hashlib
import json
import struct
import uuid

import numpy as np

import face_groups as fg
from server import database


@dataclass
class Group:
    key: object
    fixed: bool
    seed: object
    cover: object
    ids: list = field(default_factory=list)
    frames: list = field(default_factory=list)
    vectors: list = field(default_factory=list)
    rivals: dict = field(default_factory=dict)

    def center(self):
        mean = np.mean(self.vectors, axis=0)
        return mean / max(np.linalg.norm(mean), 1e-6)


def load(db, include_imports=False):
    """Skip entire incomplete groups. Only fetch payloads from approved copies."""
    rows, params = fg.review_rows(db)
    groups = {}
    totals = Counter()
    with db.cursor(name="regroup", binary=True) as cursor:
        cursor.itersize = 128
        cursor.execute(f"""
            WITH records AS MATERIALIZED ({rows}), eligible AS (
                SELECT r.cluster, count(*) AS n,
                    bool_and(r.ready AND NOT r.ignored) AND NOT bool_or(EXISTS (
                        SELECT FROM luma_ai.face_corrections f WHERE f.member=r.id)) AS usable
                FROM records r GROUP BY r.cluster
            )
            SELECT c.id,e.n,c.name<>'' OR c.profile IS NOT NULL OR cardinality(c.aliases)>0 OR
                cardinality(c.previous_covers)>0 OR
                EXISTS (SELECT FROM luma_ai.face_history h WHERE h.target=c.id
                        OR h.intent->>'group'=c.id::text OR h.intent->>'target'=c.id::text
                        OR jsonb_exists(h.prior->'groups',c.id::text)) OR
                EXISTS (SELECT FROM luma_ai.face_edits x WHERE x.target=c.id) OR
                (CASE WHEN EXISTS (SELECT FROM luma_ai.face_links l WHERE l.cluster=c.id) THEN NOT %s ELSE c.managed END) OR
                EXISTS (SELECT FROM luma_ai.face_denials d WHERE d.source=c.id OR d.other=c.id),
                c.seed,c.cover,r.id,r.frame,r.slot,j.faces
            FROM eligible e JOIN luma_ai.face_clusters c ON c.id=e.cluster
            LEFT JOIN records r ON r.cluster=c.id AND e.usable AND NOT c.ignored
            LEFT JOIN luma_ai.jobs j ON j.frame=r.frame AND j.profile=%s
            ORDER BY c.id,r.seq
        """, (*params, include_imports, fg.FACE_PROFILE))
        for key, size, fixed, seed, cover, member, frame, slot, raw in cursor:
            totals[key] = size
            if member is None:
                continue
            group = groups.setdefault(key, Group(key, fixed, seed, cover))
            faces = fg.validate_faces(json.loads(raw))["detections"]
            group.ids.append(member)
            group.frames.append(frame)
            group.vectors.append(np.asarray(faces[slot]["vector"], dtype=np.float32))
            if len(faces) > 1:
                group.rivals[member] = np.asarray([f["vector"] for i, f in enumerate(faces) if i != slot],
                                                 dtype=np.float32)
    # Annotated groups retain all their members, including ambiguous overlaps.
    if db.execute("SELECT 1 FROM public.people_events WHERE active AND model IS NOT NULL LIMIT 1").fetchone():
        for key, in db.execute(f"""
            SELECT DISTINCT m.cluster FROM luma_ai.face_members m
            JOIN public.people_events e ON e.frame={fg.annotation_frame("m.frame")}
            WHERE e.active AND e.model IS NOT NULL
        """):
            if key in groups:
                groups[key].fixed = True
    return [g for g in groups.values() if g.seed in g.ids and len(g.ids) == totals[g.key]], totals


def cluster(groups, *, cold=False):
    """Density-ordered spherical clustering. No previous automatic partition or dates."""
    fixed = [] if cold else [g for g in groups if g.fixed]
    observations = sorted((m, f, v, g.rivals.get(m)) for g in groups if cold or not g.fixed
                          for m, f, v in zip(g.ids, g.frames, g.vectors))
    if not observations:
        return fixed
    vectors = np.stack([v for _, _, v, _ in observations])
    # Estimate local density on a deterministic subsample. Start with well
    # supported views, not the first imported frame, an outlier or a profile.
    pool = vectors[::max(1, (len(vectors)+2047)//2048)]
    density = np.concatenate([(vectors[i:i+256] @ pool.T >= .62).sum(axis=1)
                              for i in range(0, len(vectors), 256)])
    result = [Group(g.key, True, g.seed, g.cover, g.ids.copy(), g.frames.copy(),
                    g.vectors.copy(), g.rivals.copy()) for g in fixed]
    occupied = [set(g.frames) for g in fixed]
    capacity = len(fixed) + len(observations)
    centers = np.empty((capacity, vectors.shape[1]), np.float32)
    anchors = np.empty_like(centers)
    totals = np.zeros_like(centers)
    for i, g in enumerate(fixed):
        centers[i] = anchors[i] = g.center()
    for idx in np.argsort(-density, kind="stable"):
        member, frame, vector, rivals = observations[idx]
        n = len(result)
        chosen = None
        if n:
            scores = centers[:n] @ vector
            j = int(scores.argmax())
            value, scores[j] = float(scores[j]), -2.
            margin = .06 if j < len(fixed) else .035
            # Competing identities are a veto, never try the runner-up.
            if (value >= (.53 if j < len(fixed) else .50) and value >= scores.max() + margin
                    and frame not in occupied[j] and vector @ anchors[j] >= .32
                    and (rivals is None or value >= (rivals @ centers[j]).max() + fg.FRAME_MARGIN)):
                chosen = j
        if chosen is None:
            chosen = n
            anchors[n] = vector
            result.append(Group(member, False, member, member))
            occupied.append(set())
        g = result[chosen]
        g.ids.append(member)
        g.frames.append(frame)
        g.vectors.append(vector)
        if rivals is not None:
            g.rivals[member] = rivals
        occupied[chosen].add(frame)
        # Freeze human centers for this pass. Keep the initial view as a
        # second bound on how far an evolving mean can drift.
        if not g.fixed:
            totals[chosen] += vector
            centers[chosen] = totals[chosen] / np.linalg.norm(totals[chosen])
    return refine(result)


def refine(groups):
    """Join fragments to a larger nearest neighbour. Every original face must support the destination."""
    # A marginal face may have formed its own group before two views
    # converged. Treat other similar views as competitors unless they
    # also agree with the proposed destination. Never chain through one edge.
    for _ in range(12):
        if len(groups) < 2:
            break
        centers = np.stack([g.center() for g in groups])
        sizes = np.array([len(g.ids) for g in groups])
        fixed = np.array([g.fixed for g in groups])
        # Larger groups can accept multiple fragments. Fixed centers never
        # compete as sources. Limit matrix memory for very sparse libraries.
        candidates = []
        for base in range(0, len(groups), 256):
            scores = centers[base:base+256] @ centers.T
            for i, row in enumerate(scores, base):
                if fixed[i]:
                    continue
                row[i] = -2
                j = int(row.argmax())
                value = float(row[j])
                if value < .58 or (not fixed[j] and sizes[i] > sizes[j]):
                    continue
                candidates.append((-value, i, j))
        removed, targets = set(), set()
        for neg, i, j in sorted(candidates):
            if i in removed or j in removed or i in targets:
                continue
            a, b = groups[i], groups[j]
            if not set(a.frames).isdisjoint(b.frames):
                continue
            # Reject close independent competitors, including any other
            # protected group. Two mutually similar fragments may share a core.
            rivals = np.flatnonzero(centers @ centers[i] >= -neg - (.06 if b.fixed else .035))
            if any(k != i and k != j and (fixed[k] or centers[k] @ centers[j] < .65)
                   for k in rivals):
                continue
            values = np.stack(a.vectors) @ centers[j]
            if values.min() < .34 or values.mean() < (.50 if b.fixed else .46):
                continue
            if any(m in a.rivals and v < (a.rivals[m] @ centers[j]).max() + fg.FRAME_MARGIN
                   for m, v in zip(a.ids, values)):
                continue
            b.ids.extend(a.ids)
            b.frames.extend(a.frames)
            b.vectors.extend(a.vectors)
            b.rivals.update(a.rivals)
            removed.add(i)
            targets.add(j)
        if not removed:
            break
        groups = [g for i, g in enumerate(groups) if i not in removed]
    return groups


def reconcile(groups, generated, reserved=()):
    """Assign persistent IDs only after clustering. An old ID follows its seed."""
    owners = {m: i for i, g in enumerate(generated) for m in g.ids}
    prior = {g.key: g for g in groups}
    keys = {i: g.key for i, g in enumerate(generated) if g.fixed}
    for old in sorted(groups, key=lambda g: (-len(g.ids), g.key)):
        keys.setdefault(owners[old.seed], old.key)
    used = set(reserved) | set(prior)
    redirects = {g.key: keys[owners[g.seed]] for g in groups if keys[owners[g.seed]] != g.key}
    seeds = {}
    for i, g in enumerate(generated):
        if g.fixed:
            continue
        if i not in keys:
            salt = 0
            while True:
                keys[i] = uuid.uuid5(g.seed, f"Luma/face-group/{salt}")
                if keys[i] not in used:
                    break
                salt += 1
            used.add(keys[i])
        key = keys[i]
        old = prior.get(key)
        # A central actual face remains a legal, revocable cached reference.
        medoid = int(np.argmax(np.asarray(g.vectors) @ g.center()))
        g.seed = g.ids[medoid]
        g.cover = old.cover if old and old.cover in g.ids else g.seed
        g.key = key
        seeds[key] = (g.seed, g.cover, struct.pack("<512f", *g.vectors[medoid]))
    moves = {m: keys[owners[m]] for g in groups for m in g.ids if keys[owners[m]] != g.key}
    return moves, redirects, seeds


def daily(db, groups, moves):
    """Reporting only. EXIF dates never enter load, references or plan."""
    allowed, params = fg.copies(db)
    days = dict(db.execute(f"""
        SELECT a.frame,min(g.capture->>'day') FROM ({allowed}) a
        JOIN public.nas_groups g ON g.location=a.location AND g.revision=a.revision
        GROUP BY a.frame HAVING count(DISTINCT g.capture->>'day')=1
    """, params).fetchall())
    by_day = defaultdict(Counter)
    for g in groups:
        for member, frame in zip(g.ids, g.frames):
            if frame in days:
                by_day[days[frame]][moves.get(member, g.key)] += 1
    counts = [sum(n >= 10 for n in row.values()) for row in by_day.values()]
    return dict(days=len(counts), over_five=sum(n > 5 for n in counts), peak=max(counts, default=0),
                frequent=sum(counts))


def replay(db, groups, generated, benchmark):
    """Hold out non-seed members from explicit merges. Compare single vs multiple seeds."""
    merged = defaultdict(set)
    held = set()
    for target, prior in db.execute("""
        SELECT coalesce(r.target,h.target),h.prior FROM luma_ai.face_history h
        LEFT JOIN luma_ai.face_redirects r ON r.source=h.target
        WHERE h.action='merge' AND h.outcome='applied' AND h.undone IS NULL AND h.prior IS NOT NULL
    """):
        for meta in prior["groups"].values():
            if meta.get("seed"):
                merged[target].add(meta["seed"])
        held.update(prior["members"])
    held -= {str(g.seed) for g in groups}.union(*merged.values())
    examples = [(g.key, v) for g in groups for m, v in zip(g.ids, g.vectors)
                if g.key in merged and str(m) in held and m not in g.rivals]
    if not examples:
        return dict(held=0)

    def evaluate(multi, candidates):
        refs = [[v for m, v in zip(g.ids, g.vectors)
                 if m == g.seed or multi and str(m) in merged.get(g.key, ())]
                for g in candidates]
        matrix = np.concatenate(refs)
        offsets = np.cumsum([0] + [len(r) for r in refs])
        correct = other = other_fixed = 0
        for base in range(0, len(examples), 128):
            batch = examples[base:base+128]
            values = np.asarray([v for _, v in batch]) @ matrix.T
            scores = np.maximum.reduceat(values, offsets[:-1], axis=1)
            for i, (expected, _) in enumerate(batch):
                j = int(scores[i].argmax())
                first, scores[i, j] = float(scores[i, j]), -2
                local = values[i, offsets[j]:offsets[j+1]]
                support = np.partition(local, -2)[-2] if len(local) > 1 else -2
                g = candidates[j]
                if fg.group_choice(first, scores[i].max(), g.fixed, support):
                    if expected == g.key:
                        correct += 1
                    else:
                        other += 1
                        other_fixed += int(g.fixed)
        return dict(correct=correct, other=other, other_fixed=other_fixed)
    report = dict(held=len(examples), single=evaluate(False, groups), multi=evaluate(True, groups),
                  new_seeds=evaluate(True, generated))
    if benchmark:
        # Match the online short list and ntile(8) sampling after removing
        # all held observations. No held vector may serve as a reference.
        order = {m: seq for m, seq in db.execute("SELECT id,seq FROM luma_ai.face_members")}
        rows = []
        for g in generated:
            items = sorted((order[m], m, v) for m, v in zip(g.ids, g.vectors) if str(m) not in held)
            seed = next(v for _, m, v in items if m == g.seed)
            others = [v.tolist() for _, m, v in items if m != g.seed and str(m) in merged.get(g.key, ())]
            pool = [v for _, m, v in items if m != g.seed]
            q, rem = divmod(len(pool), 8)
            samples = [pool[q*i + min(i, rem)].tolist() for i in range(min(8, len(pool)))]
            rows.append((g.key, seed.tolist(), g.fixed, others, samples))
        refs = [[seed, *extra] for _, seed, _, extra, _ in rows]
        matrix = np.concatenate(refs).astype(np.float32)
        offsets = np.cumsum([0] + [len(row) for row in refs])
        fixed = {g.key for g in generated if g.fixed}
        correct = other = other_fixed = 0
        for base in range(0, len(examples), 128):
            batch = examples[base:base+128]
            scores = np.maximum.reduceat(np.stack([v for _, v in batch]) @ matrix.T, offsets[:-1], axis=1)
            for (expected, vector), row in zip(batch, scores):
                # The ninth unchanged score also competes for runner-up.
                chosen = np.argsort(-row, kind="stable")[:9]
                options = [rows[j] if k < 8 and row[j] >= .32 else rows[j][:4]
                           for k, j in enumerate(chosen)]
                hit, = fg.assign([vector.tolist()], options)
                if hit == expected:
                    correct += 1
                elif hit is not None:
                    other += 1
                    other_fixed += int(hit in fixed)
        report["incremental"] = dict(correct=correct, other=other, other_fixed=other_fixed)
    return report


def agreement(db, groups, cold):
    """Compare same/different pairs only among members of still-applied merges."""
    history = defaultdict(set)
    for target, prior in db.execute("""
        SELECT coalesce(r.target,h.target),h.prior FROM luma_ai.face_history h
        LEFT JOIN luma_ai.face_redirects r ON r.source=h.target
        WHERE h.action='merge' AND h.outcome='applied' AND h.undone IS NULL AND h.prior IS NOT NULL
    """):
        history[target].update(prior['members'])
    labels = {m: g.key for g in groups if g.key in history for m in g.ids if str(m) in history[g.key]}
    actual, predicted, both = Counter(), Counter(), Counter()
    for i, g in enumerate(cold):
        for m in g.ids:
            if m in labels:
                actual[labels[m]] += 1
                predicted[i] += 1
                both[labels[m], i] += 1

    def pairs(c):
        return sum(n * (n-1)//2 for n in c.values())
    return dict(labeled=len(labels), sources=len(actual), split_into=len(predicted),
                same=pairs(actual), together=pairs(both), conflicts=pairs(predicted)-pairs(both))


def write(db, groups, moves, redirects, seeds, horizon):
    original = {g.key for g in groups if not g.fixed}
    if not set(redirects).issubset(original) or set(seeds).intersection(redirects):
        raise fg.Refused("stale")
    # Snapshot has a write lock. Stage changing members under temporary IDs
    # so swapping two faces in one frame cannot trip the uniqueness constraint.
    fresh = list(set(seeds) - original)
    if fresh:
        db.execute("INSERT INTO luma_ai.face_clusters(id) SELECT unnest(%s::uuid[])", (fresh,))
    if moves:
        targets = set(moves.values())
        fg.pin_covers(db, [g.key for g in groups if g.fixed and g.key in targets], horizon)
        staged = {key: uuid.uuid4() for key in targets}
        db.execute("INSERT INTO luma_ai.face_clusters(id) SELECT unnest(%s::uuid[])", (list(staged.values()),))
        changed = db.execute("""
            UPDATE luma_ai.face_members m SET cluster=p.target
            FROM unnest(%s::uuid[],%s::uuid[]) p(member,target)
            WHERE m.id=p.member AND m.cluster=ANY(%s::uuid[]) AND NOT m.ignored AND m.slot IS NOT NULL
        """, (list(moves), [staged[k] for k in moves.values()], list(original))).rowcount
        if changed != len(moves):
            raise fg.Refused("stale")
        db.execute("""UPDATE luma_ai.face_members m SET cluster=p.target
                      FROM unnest(%s::uuid[],%s::uuid[]) p(temp,target) WHERE m.cluster=p.temp""",
                   (list(staged.values()), list(staged)))
        db.execute("DELETE FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])", (list(staged.values()),))
    if redirects:
        pairs = (list(redirects), list(redirects.values()))
        for table, column in (("face_redirects", "target"), ("face_links", "cluster")):
            db.execute(f"""UPDATE luma_ai.{table} r SET {column}=p.target
                           FROM unnest(%s::uuid[],%s::uuid[]) p(source,target) WHERE r.{column}=p.source""", pairs)
        db.execute("INSERT INTO luma_ai.face_redirects SELECT * FROM unnest(%s::uuid[],%s::uuid[])", pairs)
        deleted = db.execute("""DELETE FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])
                                AND name='' AND NOT ignored""", (list(redirects),)).rowcount
        if deleted != len(redirects):
            raise fg.Refused("stale")
    if seeds:
        db.execute("""UPDATE luma_ai.face_clusters c SET seed=p.seed,cover=p.cover,sample=p.sample
                      FROM unnest(%s::uuid[],%s::uuid[],%s::uuid[],%s::bytea[]) p(id,seed,cover,sample)
                      WHERE c.id=p.id""", (list(seeds), *map(list, zip(*seeds.values()))))
    if moves or seeds or redirects:
        db.execute("UPDATE luma_ai.face_state SET generation=gen_random_uuid()")


def regroup(db, apply=None, *, include_imports=False, benchmark=False):
    if db.autocommit:
        raise ValueError("transaction required")
    db.execute("SET LOCAL statement_timeout='90s'")
    db.execute("SET LOCAL lock_timeout='3s'")
    db.execute("SELECT pg_advisory_xact_lock(260069)")
    version, horizon = fg.snapshot(db, write=apply is not None)
    groups, counts = load(db, include_imports)
    generated = cluster(groups)
    reserved = {k for k, in db.execute("SELECT source FROM luma_ai.face_redirects UNION SELECT id FROM luma_ai.face_clusters")}
    moves, redirects, seeds = reconcile(groups, generated, reserved)
    ticket = hashlib.sha256(version.encode())
    ticket.update(bytes([include_imports]))
    for key, (seed, cover, _) in sorted(seeds.items()):
        ticket.update(key.bytes + seed.bytes + cover.bytes)
    for member, target in sorted(moves.items()):
        ticket.update(member.bytes + target.bytes)
    for source, target in sorted(redirects.items()):
        ticket.update(source.bytes + target.bytes)
    if apply is not None and apply != ticket.hexdigest():
        raise fg.Refused("stale")
    after = counts.copy()
    for g in groups:
        for m in g.ids:
            if m in moves:
                after[g.key] -= 1
                after[moves[m]] += 1
    fixed = {g.key for g in groups if g.fixed}
    def stats(c, changes):
        return dict(groups=sum(n > 0 for n in c.values()), singletons=sum(n == 1 for n in c.values()),
                    largest=max(c.values(), default=0), daily=daily(db, groups, changes))
    result = dict(plan=ticket.hexdigest(), applied=apply is not None, members=sum(counts.values()),
                  before=stats(counts, {}), after=stats(after, moves), replay=replay(db, groups, generated, benchmark),
                  moved=len(moves), to_reviewed=sum(k in fixed for k in moves.values()),
                  redirects=len(redirects), skipped=len(counts)-len(groups))
    if benchmark:
        cold = cluster(groups, cold=True)
        result["cold_start"] = dict(groups=len(cold), singletons=sum(len(g.ids)==1 for g in cold),
                                    daily=daily(db, cold, {}), pairs=agreement(db, groups, cold))
    if apply is not None:
        prior = {g.key: (g.seed, g.cover) for g in groups}
        seeds = {k: item for k, item in seeds.items() if prior.get(k) != item[:2]}
        with db.transaction():
            write(db, groups, moves, redirects, seeds, horizon)
            actual = dict(db.execute("""SELECT cluster,count(*) FROM luma_ai.face_members
                                        GROUP BY cluster HAVING count(slot)>0""").fetchall())
            if actual != +after:
                raise fg.Refused("stale")
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", metavar="PLAN")
    parser.add_argument("--include-imports", action="store_true")
    parser.add_argument("--benchmark", action="store_true")
    args = parser.parse_args()
    with database() as connection:
        result = regroup(connection, args.apply, include_imports=args.include_imports, benchmark=args.benchmark)
    print(json.dumps(result))
