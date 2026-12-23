"""Human decisions only. Never keep features, paths, boxes or copies of annotations."""
import uuid

import ratings
from psycopg.types.json import Jsonb


def install(db):
    db.execute("""
        CREATE TABLE IF NOT EXISTS luma_ai.face_history(
            seq bigserial PRIMARY KEY, id uuid UNIQUE NOT NULL DEFAULT gen_random_uuid(),
            device uuid, operation uuid, target uuid NOT NULL, action text NOT NULL,
            original bigint, corrected bigint, base bigint, intent jsonb NOT NULL,
            outcome text NOT NULL, prior jsonb, result jsonb, undone uuid);
        CREATE INDEX IF NOT EXISTS face_changes ON luma_ai.face_history(target,action,seq);
    """)


def head(db):
    return db.execute("SELECT coalesce(max(seq),0) FROM luma_ai.face_history").fetchone()[0]


def record(db, change, target, *, device=None, envelope=None, corrected=None, outcome="applied", prior=None):
    intent = {k: v for k, v in change.items() if k not in ("token", "inventory", "version")}
    if envelope is None:
        corrected = ratings.now_ms()
        envelope = dict(at=corrected, base=head(db))
    result = snapshot(db, change) if prior and change["action"] != "merge" else None
    return db.execute("""
        INSERT INTO luma_ai.face_history(device,operation,target,action,original,corrected,base,intent,outcome,prior,result)
        VALUES(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s) RETURNING id
    """, (device, envelope.get("id", uuid.uuid4()), target, change["action"], envelope.get("at"),
          corrected, envelope.get("base"), Jsonb(intent), outcome, Jsonb(prior) if prior else None,
          Jsonb(result) if result else None)).fetchone()[0]


def competing(db, change, envelope, corrected, device, horizon):
    action = change["action"]
    if action == "link":
        current = db.execute("SELECT profile::text FROM luma_ai.face_clusters WHERE id=%s",
                             (change["group"],)).fetchone()
        if current and current[0] and current[0] != change["model"]:
            prior = db.execute("""
                SELECT seq,device FROM luma_ai.face_history WHERE target=%s AND action='link'
                AND outcome='applied' AND undone IS NULL ORDER BY seq DESC LIMIT 1
            """, (change["group"],)).fetchone()
            if not prior or prior[0] > envelope.get("base", 0) and prior[1] != device:
                return "models"
        return None
    if action not in ("cover", "rename") or "base" not in envelope:
        return None
    group = change["group"]
    eligible, args = "", []
    if action == "cover":
        # A cover moved by a split or hidden since the user chose it
        # cannot outrank a still-visible choice for the original group.
        from face_groups import visible
        rows, args = visible(db, horizon, [group])
        eligible = f"AND EXISTS (SELECT FROM ({rows}) v WHERE v.id=(h.intent->>'member')::uuid)"
    last = db.execute(f"""
        SELECT corrected FROM luma_ai.face_history h WHERE target=%s AND action=%s
        AND seq>%s AND device IS DISTINCT FROM %s AND outcome='applied' AND undone IS NULL
        {eligible} ORDER BY seq DESC LIMIT 1
    """, (group, action, envelope["base"], device, *args)).fetchone()
    if not last or (corrected is not None and last[0] is not None and corrected > last[0]):
        return None
    if action == "rename":
        db.execute("""UPDATE luma_ai.face_clusters SET aliases=array_append(aliases,%s)
                      WHERE id=%s AND name<>%s AND NOT %s=ANY(aliases)""",
                   (change["name"], group, change["name"], change["name"]))
    return "clock" if corrected is None or last[0] is None or corrected == last[0] else "superseded"


def receipt(group, outcome):
    response = dict(state="ok", group=str(group))
    if outcome and outcome not in ("applied", "superseded"):
        response["review"] = outcome
    return response


def page(db, data):
    offset, limit = data.get("offset", 0), data.get("limit", 48)
    rows = db.execute("""
        SELECT h.id::text,h.action,h.operation::text,h.target::text,h.device IS NULL,
               h.original,h.intent,h.outcome,h.undone IS NOT NULL,c.name
        FROM luma_ai.face_history h LEFT JOIN luma_ai.face_redirects r ON r.source=h.target
        LEFT JOIN luma_ai.face_clusters c ON c.id=coalesce(r.target,h.target)
        ORDER BY h.seq DESC LIMIT %s OFFSET %s
    """, (limit+1, offset)).fetchall()
    entries = []
    for key, action, operation, target, web, stamp, intent, outcome, undone, name in rows[:limit]:
        entries.append(dict(id=key, operation=operation, action=action, group=target,
                            source="Web" if web else "Mac", at=stamp, name=intent.get("name", name or ""),
                            model=intent.get("model"), review=receipt(target, outcome).get("review"),
                            undone=undone, canUndo=not undone and outcome=="applied" and action not in ("deny", "undo")))
    return dict(entries=entries, more=len(rows)>limit)


def snapshot(db, change):
    """Capture group decisions, with member provenance only for destructive changes."""
    action = change["action"]
    if action in ("deny", "undo"):
        return None
    groups = change.get("groups") or [change["group"]]
    if action == "move":
        groups = [*groups, change["target"]]
    state = dict(groups=dict(db.execute("""
        SELECT id::text,jsonb_build_object('name',name,'cover',cover,'seed',seed,'aliases',aliases,
                 'previous',previous_covers,'profile',profile,'ignored',ignored)
        FROM luma_ai.face_clusters WHERE id=ANY(%s::uuid[])
    """, (groups,))))
    if action in ("ignore", "restore"):
        state["hidden"] = [key for key, in db.execute("""
            SELECT id::text FROM luma_ai.face_members WHERE cluster=%s AND ignored
        """, (change["group"],))]
    if action == "merge":
        state["members"] = dict(db.execute("""
            SELECT id::text,cluster::text FROM luma_ai.face_members WHERE cluster=ANY(%s::uuid[])
        """, (groups,)))
        state["redirects"] = db.execute("""
            SELECT source::text,target::text FROM luma_ai.face_redirects WHERE target=ANY(%s::uuid[])
        """, (groups[1:],)).fetchall()
        state["links"] = db.execute("""
            SELECT device::text,local_id,cluster::text FROM luma_ai.face_links WHERE cluster=ANY(%s::uuid[])
        """, (groups[1:],)).fetchall()
        state["denied"] = db.execute("""
            SELECT source::text,other::text FROM luma_ai.face_denials WHERE source=ANY(%s::uuid[])
        """, (groups,)).fetchall()
    return state


def restore_merge(db, seq, target, prior, device):
    from face_groups import Refused, model_decisions, reseed, review_rows

    rows, params = review_rows(db)
    live = db.execute(f"SELECT id::text,ready FROM ({rows}) v WHERE cluster=%s", (*params, target)).fetchall()
    if not live or not all(ready for _, ready in live):
        raise Refused("stale")
    owners = prior["members"]
    groups = prior["groups"]
    arrived = {key for key, _ in live} - owners.keys()
    # A later explicit move/merge establishes membership. Unassigned arrivals
    # need an independent confirmed identity before we can choose an old group.
    for action, intent, before in db.execute("""
        SELECT action,intent,prior FROM luma_ai.face_history WHERE seq>%s AND target=%s
        AND action IN ('move','merge') AND outcome='applied' AND undone IS NULL
    """, (seq, target)):
        assigned = (intent["members"] if action == "move" else
                    [key for key, old in before["members"].items() if old != target])
        arrived.difference_update(assigned)
        for key in assigned:
            owners.pop(key, None)
    for group, meta in groups.items():
        if group == target:
            continue
        if not db.execute("DELETE FROM luma_ai.face_redirects WHERE source=%s AND target=%s",
                          (group, target)).rowcount:
            raise Refused("stale")
        db.execute("""
            INSERT INTO luma_ai.face_clusters(id,name,managed,cover,seed,aliases,previous_covers,profile,ignored)
            VALUES(%s,%s,true,%s,%s,%s,%s::uuid[],%s,%s)
        """, (group, meta["name"], meta["cover"], meta["seed"], meta["aliases"], meta["previous"],
              meta["profile"], meta["ignored"]))
        returning = [key for key, owner in owners.items() if owner == group]
        db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE cluster=%s AND id=ANY(%s::uuid[])",
                   (group, target, returning))
    for source, old in prior["redirects"]:
        db.execute("UPDATE luma_ai.face_redirects SET target=%s WHERE source=%s AND target=%s",
                   (old, source, target))
    for actor, local, old in prior["links"]:
        db.execute("UPDATE luma_ai.face_links SET cluster=%s WHERE device=%s AND local_id=%s AND cluster=%s",
                   (old, actor, local, target))
    for source, other in prior["denied"]:
        if source != target and [target, other] not in prior["denied"]:
            db.execute("DELETE FROM luma_ai.face_denials WHERE (source=%s AND other=%s) OR (source=%s AND other=%s)",
                       (target, other, other, target))
        db.execute("INSERT INTO luma_ai.face_denials VALUES(%s,%s),(%s,%s) ON CONFLICT DO NOTHING",
                   (source, other, other, source))
    original = groups[target]
    if not original["profile"] and any(meta["profile"] for meta in groups.values()):
        db.execute("""
            UPDATE luma_ai.face_clusters SET profile=NULL WHERE id=%s AND NOT EXISTS(
                SELECT FROM luma_ai.face_history WHERE seq>%s AND target=%s AND action='link'
                AND outcome='applied' AND undone IS NULL)
        """, (target, seq, target))
    absorbed = {label for key, meta in groups.items() if key != target for label in [meta["name"], *meta["aliases"]]}
    db.execute("""
        UPDATE luma_ai.face_clusters c SET aliases=ARRAY(
            SELECT item FROM unnest(c.aliases) item WHERE NOT item=ANY(%s::text[])),
            previous_covers=%s::uuid[], sample=NULL,
            cover=CASE WHEN EXISTS(SELECT FROM luma_ai.face_members WHERE cluster=c.id AND id=c.cover)
                       THEN cover ELSE %s END WHERE c.id=%s
    """, (list(absorbed.difference(original["aliases"])), original["previous"], original["cover"], target))
    if arrived:
        db.execute("SELECT pg_advisory_xact_lock(260069)")
        decisions = model_decisions(db, list(groups), per_member=True)
        models = {g: {meta["profile"]} if meta["profile"] else set() for g, meta in groups.items()}
        for key, owner in owners.items():
            models[owner].update(decisions[key][0])
        for key in arrived:
            confirmed = decisions[key][0]
            matches = [g for g in models if confirmed and models[g] == confirmed]
            if len(matches) == 1:
                destination = matches[0]
            else:
                destination = str(uuid.uuid4())
                db.execute("""
                    INSERT INTO luma_ai.face_clusters(id,name,cover,managed)
                    VALUES(%s,'待核对',%s,true)
                """, (destination, key))
                record(db, dict(action="review", member=key), destination, device=device, outcome="membership")
            db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE id=%s", (destination, key))
    reseed(db)


def undo(db, event, horizon, device):
    from face_groups import Refused, require_groups

    row = db.execute("""
        SELECT seq,target::text,action,prior,intent,result FROM luma_ai.face_history
        WHERE id=%s AND undone IS NULL AND outcome='applied' AND prior IS NOT NULL FOR UPDATE
    """, (event,)).fetchone()
    if not row:
        raise Refused("invalid")
    seq, target, action, prior, intent, result = row
    require_groups(db, [target], horizon)
    if action == "merge":
        restore_merge(db, seq, target, prior, device)
    elif action in ("split", "move"):
        target = restore_transfer(db, action, target, intent, prior, result, horizon)
    elif action in ("rename", "cover", "link", "ignore", "restore"):
        restore_field(db, target, action, prior, result)
    else:
        raise Refused("invalid")
    reversal = record(db, dict(action="undo", event=event), target, device=device)
    db.execute("UPDATE luma_ai.face_history SET undone=%s WHERE id=%s", (reversal, event))
    return target


def restore_field(db, group, action, before, after):
    from face_groups import Refused

    current = snapshot(db, dict(action=action, group=group))
    column = {"rename":"name", "cover":"cover", "link":"profile", "ignore":"ignored", "restore":"ignored"}[action]
    old, saved = before["groups"][group], after["groups"][group]
    if current["groups"][group][column] != saved[column]:
        raise Refused("invalid")
    if column == "cover" and old[column] and not db.execute("""
        SELECT 1 FROM luma_ai.face_members WHERE id=%s AND cluster=%s AND slot IS NOT NULL
    """, (old[column], group)).fetchone():
        raise Refused("invalid")
    if old[column] != saved[column]:
        db.execute(f"UPDATE luma_ai.face_clusters SET {column}=%s WHERE id=%s", (old[column], group))
    if action == "rename":
        db.execute("UPDATE luma_ai.face_clusters SET aliases=array_remove(aliases,%s) WHERE id=%s",
                   (old[column], group))
    if column == "ignored":
        hidden = set(before["hidden"])
        changed = hidden.symmetric_difference(after["hidden"])
        if any((key in current["hidden"]) == (key in hidden) for key in changed):
            raise Refused("invalid")
        for value in (True, False):
            keys = [key for key in changed if (key in hidden) == value]
            if keys and db.execute("""
                UPDATE luma_ai.face_members SET ignored=%s WHERE cluster=%s AND id=ANY(%s::uuid[])
                AND slot IS NOT NULL
            """, (value, group, keys)).rowcount != len(keys):
                raise Refused("invalid")


def restore_transfer(db, action, target, intent, before, after, horizon):
    from face_groups import Refused, conflicting_models, require_groups, reseed, review_rows

    origin = intent["group"]
    require_groups(db, [origin], horizon)
    rows, params = review_rows(db)
    returning = db.execute(f"""
        SELECT v.id::text,v.ready,EXISTS(SELECT FROM luma_ai.face_members m WHERE m.cluster=%s AND m.frame=v.frame)
        FROM ({rows}) v WHERE v.cluster=%s AND v.id=ANY(%s::uuid[])
    """, (origin, *params, target, intent["members"])).fetchall()
    if not returning or not all(ready and not collision for _, ready, collision in returning):
        raise Refused("invalid")
    members = [key for key, _, _ in returning]
    if db.execute("SELECT 1 FROM luma_ai.face_denials WHERE source=%s AND other=%s", (origin, target)).fetchone():
        raise Refused("invalid", "denied")
    if reason := conflicting_models(db, [origin], members):
        raise Refused("invalid", reason)
    db.execute("UPDATE luma_ai.face_members SET cluster=%s WHERE id=ANY(%s::uuid[])", (origin, members))
    for group, meta in before["groups"].items():
        db.execute("""
            UPDATE luma_ai.face_clusters SET sample=NULL,
                cover=CASE WHEN cover IS NOT DISTINCT FROM %s::uuid THEN %s ELSE cover END
            WHERE id=%s
        """, (after["groups"][group]["cover"], meta["cover"], group))
    db.execute("""
        UPDATE luma_ai.face_clusters SET sample=NULL,
            cover=CASE WHEN cover=ANY(%s::uuid[]) THEN (
                SELECT id FROM luma_ai.face_members WHERE cluster=%s ORDER BY seq LIMIT 1
            ) ELSE cover END WHERE id=%s
    """, (members, target, target))
    if action == "split":
        db.execute("""DELETE FROM luma_ai.face_clusters WHERE id=%s AND NOT EXISTS(
                      SELECT FROM luma_ai.face_members WHERE cluster=%s)""", (target, target))
    reseed(db)
    return origin
