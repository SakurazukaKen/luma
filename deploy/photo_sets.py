"""Day-set decisions. Each request runs in the authenticated device transaction."""
from datetime import date
import json
import re
import uuid

from psycopg.types.json import Jsonb

import protection
import ratings


def install(db):
    db.execute("""
        CREATE TABLE IF NOT EXISTS public.photo_set_events (
            seq bigserial PRIMARY KEY, id uuid UNIQUE NOT NULL,
            edit jsonb NOT NULL, corrected bigint, records jsonb NOT NULL, status text NOT NULL, reversible boolean NOT NULL
        );
        CREATE TABLE IF NOT EXISTS public.photo_set_heads (
            entity text PRIMARY KEY, record jsonb NOT NULL, corrected bigint, moved boolean NOT NULL
        );
        CREATE INDEX IF NOT EXISTS photo_set_members ON public.photo_set_heads ((record #>> '{value,setID}'));
        REVOKE ALL ON public.photo_set_events,public.photo_set_heads FROM PUBLIC
    """)


def identifier(value):
    return isinstance(value, str) and str(uuid.UUID(value)).upper() == value


def set_id(value):
    return isinstance(value, str) and re.fullmatch(r"(auto:)?[0-9a-f]{32}", value)


def valid(edit):
    try:
        if (not isinstance(edit, dict)
                or set(edit) - {"id", "at", "offset", "base", "moved", "after", "undoOf", "following"}
                or not identifier(edit["id"]) or "at" not in edit or not ratings.valid_clock(edit)
                or ("undoOf" in edit and not identifier(edit["undoOf"]))
                or set(edit["after"]) - {"members", "sets", "links"}):
            return False
        if "links" in edit["after"]:
            links = edit["after"]["links"]
            if (not isinstance(links, dict) or len(links) != 1 or edit["after"]["members"] != {}
                    or edit["after"]["sets"] != {} or edit["moved"] != [] or "undoOf" in edit
                    or "following" in edit or edit.get("automatic")):
                return False
            photo, record = next(iter(links.items()))
            value = record["value"]
            return (ratings._digest(photo) and set(record) == {"version", "value"} and record["version"] == edit["id"]
                    and set(value) == {"source", "linked"} and type(value["linked"]) is bool
                    and ratings._digest(value["source"]) and value["source"] != photo
                    and isinstance(edit["base"], dict) and set(edit["base"]).issubset(links)
                    and all(map(identifier, edit["base"].values())))
        members, sets = edit["after"]["members"], edit["after"]["sets"]
        if (not isinstance(members, dict) or not isinstance(sets, dict)
                or not isinstance(edit["moved"], list) or not set(edit["moved"]).issubset(members)
                or not isinstance(edit["base"], dict) or not set(edit["base"]).issubset(members.keys() | sets.keys())
                or not all(map(identifier, edit["base"].values()))
                or not all(map(ratings._digest, members)) or not all(map(set_id, sets))):
            return False
        if "following" in edit:
            following = edit["following"]
            if (not isinstance(following, dict) or not edit["moved"] or "undoOf" in edit
                    or not set(following).issubset(members.keys() - set(edit["moved"]))
                    or not all(map(identifier, following.values()))
                    or any(members[photo]["value"]["adjusted"] for photo in following)):
                return False
        for record in (*members.values(), *sets.values()):
            if (not isinstance(record, dict) or set(record) - {"version", "value"}
                    or record["version"] != edit["id"]
                    or "value" not in record and "undoOf" not in edit):
                return False
        for record in members.values():
            if "value" not in record:
                continue
            value = record["value"]
            if (set(value) - {"adjusted", "day", "setID"} or type(value["adjusted"]) is not bool
                    or "day" in value and date.fromisoformat(value["day"]).isoformat() != value["day"]
                    or "setID" in value and not set_id(value["setID"])):
                return False
        for record in sets.values():
            if "value" not in record:
                continue
            value = record["value"]
            if (set(value) - {"cover", "locked"} or type(value["locked"]) is not bool
                    or "cover" in value and not ratings._digest(value["cover"])):
                return False
        return True
    except (KeyError, TypeError, ValueError):
        return False


def inverse_matches(db, edit, heads):
    """Only restore exactly the target's base. A later batch that modified
    even one of its covers invalidates the whole inverse, including siblings."""
    target = db.execute("""
        SELECT edit FROM public.photo_set_events WHERE id=%s AND reversible
    """, (edit["undoOf"],)).fetchone()
    if not target:
        return False
    original = target[0]
    if edit["moved"] != original["moved"]:
        return False
    following = original.get("following", {})
    if len(matching_links(db, following)) != len(following):
        return False
    ids = set(original["base"].values()) | set(edit["base"].values())
    history = {str(key).upper(): (records, undo) for key, records, undo in db.execute("""
        SELECT id,records,edit->>'undoOf' FROM public.photo_set_events WHERE id=ANY(%s::uuid[])
    """, (list(ids),))}
    for kind, records in edit["after"].items():
        if records.keys() != original["after"][kind].keys():
            return False
        for key, record in records.items():
            if key not in heads:
                return False
            current = heads[key][0]
            if current["version"] != edit["base"].get(key):
                return False
            # Consecutive undo gestures restore values under new versions.
            if current["version"] != original["id"] and not history[current["version"]][1]:
                return False
            if current.get("value") != original["after"][kind][key].get("value"):
                return False
            base = original["base"].get(key)
            old = history[base][0][kind][key].get("value") if base else None
            if record.get("value") != old:
                return False
    return True


def matching_links(db, following):
    if not following:
        return {}
    return {photo: source for photo, version, source in db.execute("""
        SELECT substr(entity,6),record->>'version',record #>> '{value,source}' FROM public.photo_set_heads
        WHERE entity=ANY(%s) AND record #>> '{value,linked}'='true'
    """, (["link:" + key for key in following],)) if following[photo] == version}


def carry_edits(db, edit, current, accepted):
    """Carry an export only while its observed link and the original's
    destination still hold. A standalone placement always takes precedence."""
    sources = matching_links(db, edit.get("following"))
    after = edit["after"]["members"]
    while sources:
        ready = {key for key, source in sources.items() if source in accepted}
        if not ready:
            break
        for key in ready:
            source = sources.pop(key)
            if key in current and current[key][0].get("value", {}).get("adjusted"):
                continue
            if all(after[key]["value"].get(field) == accepted[source]["value"].get(field)
                   for field in ("day", "setID")):
                accepted[key] = after[key]


def merge(db, edit, current, corrected):
    after = edit["after"]
    moved = set(edit["moved"])
    patch = dict(members={}, sets={})
    for key, record in after["members"].items():
        if key in edit.get("following", {}):
            continue
        # Retaining a suggestion protects the remaining group. It cannot
        # reclaim a photo independently moved on another device.
        if key in current:
            head, time, explicit = current[key]
            if key not in moved:
                # Undo may have restored automatic placement. The next
                # gesture can retain that member again after seeing the undo.
                if "value" not in head and edit["base"].get(key) == head["version"]:
                    patch["members"][key] = record
                continue
            # An observed head always loses, even across a clock rollback.
            # For siblings, equal or uncertain clocks use first receipt order.
            if (explicit and edit["base"].get(key) != head["version"]
                    and time is not None and corrected is not None and time > corrected):
                continue
        patch["members"][key] = record
    if moved and moved.isdisjoint(patch["members"]):
        return dict(members={}, sets={})
    if moved:
        carry_edits(db, edit, current, patch["members"])
    affected = set(after["sets"])
    for key in patch["members"]:
        if key in current:
            previous = current[key][0].get("value", {}).get("setID")
            if previous:
                affected.add(previous)
    # A concurrent move may have created an additional source on the NAS.
    # Check both the proposed cover and the current one after merging members.
    groups = {key: record for key, record in db.execute("""
        SELECT entity,record FROM public.photo_set_heads WHERE entity=ANY(%s)
    """, (list(affected),))}
    members = dict(db.execute("""
        SELECT entity,record FROM public.photo_set_heads WHERE record #>> '{value,setID}'=ANY(%s)
    """, (list(affected),)).fetchall())
    members.update(patch["members"])
    for key in affected:
        prior = groups.get(key, {}).get("value", {})
        proposed = after["sets"].get(key, {}).get("value", {})
        valid = {p for p, r in members.items() if r.get("value", {}).get("setID") == key}
        cover = next((c for c in (prior.get("cover"), proposed.get("cover")) if c in valid), None)
        value = dict(locked=prior.get("locked", False) or proposed.get("locked", False))
        if cover:
            value["cover"] = cover
        if key in after["sets"] or value != prior:
            patch["sets"][key] = dict(version=edit["id"], value=value)

    return patch

def merge_link(db, edit, corrected):
    # Links and placements on the same digest have independent version histories.
    photo, record = next(iter(edit["after"]["links"].items()))
    current = db.execute("""
        SELECT record,corrected FROM public.photo_set_heads WHERE entity=%s
    """, ("link:" + photo,)).fetchone()
    if current and current[0]["version"] != edit["base"].get(photo):
        if current[1] is not None and corrected is not None and current[1] > corrected:
            return dict(members={}, sets={})
    if record["value"]["linked"]:
        # Two Macs can make opposing links before either sees the other.
        visited = {photo}
        source = record["value"]["source"]
        while source:
            if source in visited:
                return dict(members={}, sets={})
            visited.add(source)
            parent = db.execute("""
                SELECT record #>> '{value,source}' FROM public.photo_set_heads
                WHERE entity=%s AND record #>> '{value,linked}'='true'
            """, ("link:" + source,)).fetchone()
            source = parent[0] if parent else None
    return edit["after"]


def submit(db, actor, edit, stamp, sent_at):
    if not valid(edit):
        return "invalid"
    prior = db.execute("SELECT edit,status FROM public.photo_set_events WHERE id=%s", (edit["id"],)).fetchone()
    if prior:
        return prior[1] if prior[0] == edit else "collision"
    after = edit["after"]
    photos = sorted(set(after["members"]) | {v["value"]["cover"] for v in after["sets"].values()
                                             if "cover" in v.get("value", {})})
    if "links" in after:
        photo, record = next(iter(after["links"].items()))
        photos = sorted([photo, record["value"]["source"]])
    for start in range(0, len(photos), 256):
        batch = photos[start:start+256]
        if ratings.match(db, actor, dict(photos=batch, protection=stamp)).get("known") != batch:
            return "unavailable"

    parents = set(edit["base"].values())
    if parents and db.execute("""
        SELECT count(*) FROM public.photo_set_events WHERE id=ANY(%s::uuid[])
    """, (list(parents),)).fetchone()[0] != len(parents):
        return "missing"
    corrected = ratings.corrected_time(edit, sent_at) if "offset" in edit else None
    keys = after["members"].keys() | after["sets"].keys()
    current = {key: (record, time, moved) for key, record, time, moved in db.execute("""
        SELECT entity,record,corrected,moved FROM public.photo_set_heads WHERE entity=ANY(%s)
    """, (list(keys),))}
    reversible = edit["base"] == {k: row[0]["version"] for k, row in current.items()}
    status = "accepted"
    if "links" in after:
        reversible = False
        patch = merge_link(db, edit, corrected)
    elif "undoOf" in edit:
        if reversible and inverse_matches(db, edit, current):
            patch = after
        else:
            status = "stale"
            patch = dict(members={}, sets={})
        reversible = False
    else:
        patch = merge(db, edit, current, corrected)

    moved = set(edit["moved"])
    for kind, records in patch.items():
        if kind == "links":
            records = {"link:" + photo: record for photo, record in records.items()}
        db.execute("""
            INSERT INTO public.photo_set_heads(entity,record,corrected,moved)
            SELECT key,value,%s,key=ANY(%s::text[]) FROM jsonb_each(%s)
            ON CONFLICT(entity) DO UPDATE SET record=excluded.record,
              corrected=excluded.corrected, moved=excluded.moved
        """, (corrected, list(moved), Jsonb(records)))
    db.execute("""
        INSERT INTO public.photo_set_events(id,edit,corrected,records,status,reversible) VALUES(%s,%s,%s,%s,%s,%s)
    """, (edit["id"], Jsonb(edit), corrected, Jsonb(patch), status, reversible))
    db.execute("NOTIFY luma_manual")
    return status


def sync(db, actor, payload):
    library = ratings.library(db)
    if payload.get("library") != library:
        return dict(state="wrong-library")
    stamp = payload.get("protection")
    if (not ratings._stamp(stamp) or not ratings._current(db, actor, stamp)
            or not protection.current_inventory(db, actor, payload.get("inventory"))):
        return dict(state="changed")
    # Lock before assigning receipt order so no cursor skips an uncommitted edit.
    db.execute("LOCK TABLE public.photo_set_events IN SHARE ROW EXCLUSIVE MODE")
    try:
        cursor = uuid.UUID(str(payload.get("cursor")))
    except ValueError:
        cursor = None
    row = db.execute("SELECT seq FROM public.photo_set_events WHERE id=%s", (cursor,)).fetchone()
    status = submit(db, actor, payload["edit"], stamp, payload.get("sentAt")) if "edit" in payload else None
    events, size, complete = [], 0, True
    for key, patch in db.execute("""
        SELECT id, records FROM public.photo_set_events WHERE seq>%s ORDER BY seq LIMIT 51
    """, (row[0] if row else 0,)):
        size += len(json.dumps(patch))
        if len(events) >= 50 or (events and size > 2_000_000):
            complete = False
            break
        events.append(dict(id=str(key).upper(), records=patch))
    return dict(library=library, events=events, reset=row is None, complete=complete, status=status,
                cursor=events[-1]["id"] if events else str(cursor).upper() if row else None)
