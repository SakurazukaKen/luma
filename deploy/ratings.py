"""Versioned rating journal. Call inside the authenticated request transaction."""
import base64
import json
import time
import uuid
import unicodedata

from psycopg.types.json import Jsonb


def install(db):
    db.execute("""
        CREATE TABLE IF NOT EXISTS public.rating_events(
            revision bigserial PRIMARY KEY, id uuid UNIQUE NOT NULL,
            photo text NOT NULL, field text NOT NULL, actor text NOT NULL,
            edit jsonb NOT NULL, active boolean NOT NULL, accepted boolean NOT NULL);
        ALTER TABLE public.rating_events ADD COLUMN IF NOT EXISTS corrected bigint;
        ALTER TABLE public.rating_events ADD COLUMN IF NOT EXISTS retired uuid[];
        ALTER TABLE public.rating_events ADD COLUMN IF NOT EXISTS local_original boolean NOT NULL DEFAULT false;
        CREATE INDEX IF NOT EXISTS rating_originals ON public.rating_events(photo) WHERE active AND local_original;
        CREATE TABLE IF NOT EXISTS public.rating_library(
            singleton boolean PRIMARY KEY CHECK(singleton), id uuid NOT NULL DEFAULT gen_random_uuid());
        INSERT INTO public.rating_library(singleton) VALUES(true) ON CONFLICT DO NOTHING;
        REVOKE ALL ON public.rating_library FROM PUBLIC;
        CREATE INDEX IF NOT EXISTS rating_heads ON public.rating_events(photo, field) WHERE active;
        CREATE INDEX IF NOT EXISTS rating_copies ON public.nas_groups USING gin(files jsonb_path_ops)
            WHERE state='ready';
        REVOKE ALL ON public.rating_events FROM PUBLIC
    """)


def library(db):
    return db.execute("SELECT id::text FROM public.rating_library WHERE singleton").fetchone()[0]


def now_ms():
    return time.time_ns() // 1_000_000


def corrected_time(edit, sent_at):
    # Capture the correction once. A missing legacy timestamp, clock jump,
    # large skew or operation in the future cannot order concurrent branches.
    stamp = edit.get("at")
    if stamp is None:
        return None
    now = now_ms()
    drift = now - sent_at if type(sent_at) is int else 0
    offset = edit.get("offset", drift)
    if abs(offset) > 300_000 or abs(offset - drift) > 5_000 or stamp + offset > now + 1000:
        return None
    return stamp + offset


def current(db, photos, field="rating"):
    """Active versions per identity, including equal concurrent results."""
    result = {photo: [] for photo in photos}
    for photo, edit in db.execute("""
        SELECT photo,edit FROM public.rating_events
        WHERE photo=ANY(%s) AND field=%s AND active ORDER BY id
    """, (list(result), field)):
        result[photo].append(edit)
    return result


def mark_field(field):
    if field == "favorite":
        return True
    if not isinstance(field, str):
        return False
    kind, _, name = field.partition(":")
    return (kind in ("tag", "album") and 1 <= len(name) <= 80 and name.isprintable()
            and name.strip() == name and unicodedata.is_normalized("NFC", name))


def valid_clock(edit):
    if "at" in edit and (type(edit["at"]) is not int or not 0 < edit["at"] < 2**53):
        return False
    if "offset" in edit and ("at" not in edit or type(edit["offset"]) is not int or abs(edit["offset"]) >= 2**53):
        return False
    if "device" in edit:
        try:
            value = edit["device"]
            return isinstance(value, str) and str(uuid.UUID(value)) == value.lower()
        except ValueError:
            return False
    return True


def valid(edit):
    def identifier(value):
        return isinstance(value, str) and str(uuid.UUID(value)).upper() == value.upper()

    def label(value):
        return isinstance(value, str) and 1 <= len(value) <= 128 and value.isprintable()

    try:
        if edit["field"] != "rating" and not mark_field(edit["field"]):
            return False
        highest = 5 if edit["field"] == "rating" else 1
        if (set(edit) - {"photo", "id", "field", "initial", "base", "source", "before", "after", "undoOf",
                         "at", "offset", "device"}
                or not valid_clock(edit)
                or not identifier(edit["id"]) or not label(edit["source"])
                or type(edit["initial"]) is not bool
                or len(base64.b64decode(edit["photo"], validate=True)) != 32
                or not isinstance(edit["base"], list) or len(edit["base"]) != len(set(edit["base"]))
                or not all(identifier(i) for i in edit["base"]) or len(json.dumps(edit)) > 20000):
            return False
        for state in (edit["before"], edit["after"]):
            if (set(state) != {"choices"} or not isinstance(state["choices"], dict)
                    or not all(label(k) and type(v) is int and 0 <= v <= highest
                               for k, v in state["choices"].items())):
                return False
        if "undoOf" in edit:
            return identifier(edit["undoOf"]) and len(edit["base"]) == 1
        return list(edit["after"]["choices"]) == [edit["source"]]
    except (TypeError, KeyError, ValueError):
        return False


RAW = set("arw raf cr2 cr3 nef nrw dng orf rw2 srw pef rwl 3fr".split())


def primary(files):
    """Same primary file as the Mac photo group, not a sidecar or paired JPEG."""
    for types in (RAW, {"jpg", "jpeg"}, {"heic", "heif", "png", "tif", "tiff", "avif"}):
        for member in sorted(files, key=lambda f: f["path"]):
            if member["path"].rpartition(".")[2].lower() in types:
                return member
    return None


def identity(files):
    member = primary(files)
    return member["sha256"] if member else None


def _stamp(stamp):
    return (isinstance(stamp, dict) and set(stamp) == {"epoch", "token"}
            and type(stamp["epoch"]) is int and stamp["epoch"] >= 0
            and isinstance(stamp["token"], str) and bool(stamp["token"]))


def _current(db, device, stamp):
    import protection
    return stamp["epoch"] == protection.epoch(db) and protection.check(db, device, stamp)["current"]


def _digest(value):
    if not isinstance(value, str) or len(value) != 44:
        return False
    try:
        raw = base64.b64decode(value, validate=True)
        return len(raw) == 32 and base64.b64encode(raw).decode() == value
    except ValueError:
        return False


def match(db, device, payload):
    """Check the primary identity index without reading files or rotating an inventory cursor."""
    photos = payload.get("photos")
    if (set(payload) != {"photos", "protection"} or not _stamp(payload["protection"])
            or not isinstance(photos, list) or not 1 <= len(photos) <= 256
            or not all(map(_digest, photos)) or len(set(photos)) != len(photos)):
        return {"state": "invalid"}
    if not _current(db, device, payload["protection"]):
        return {"state": "changed"}
    if db.execute("SELECT online FROM public.nas_volume").fetchone() != (True,):
        return {"state": "offline"}
    # An indexed companion or a location that has since been removed does
    # not identify a live primary. AI exclusions do not prohibit rating.
    known = {photo for photo, files in db.execute("""
        SELECT g.photo,g.files FROM public.nas_groups g
        WHERE g.state='ready' AND g.photo=ANY(%s)
          AND NOT EXISTS (SELECT FROM public.ai_deletions d WHERE d.location=g.location
              AND d.action<>'restore' AND d.revision=g.revision)
    """, (photos,)) if identity(files) == photo}
    return dict(state="ok", known=[p for p in photos if p in known])


def submit(db, actor, edit, sent_at=None, *, local=False):
    if not valid(edit):
        return "invalid"
    edit = dict(edit, id=edit["id"].upper(), base=sorted(i.upper() for i in edit["base"]))
    if "undoOf" in edit:
        edit["undoOf"] = edit["undoOf"].upper()
    prior = db.execute("SELECT edit,accepted FROM public.rating_events WHERE id=%s", (edit["id"],)).fetchone()
    if prior:
        if prior[0] != edit:
            return "collision"
        return "accepted" if prior[1] else "stale"
    key = edit["photo"], edit["field"]
    # Look up the indexed primary identity, then verify the actual file
    # group. A companion digest or a mismatched inventory cannot authorize it.
    copies = db.execute("""
        SELECT files FROM public.nas_groups WHERE state='ready' AND photo=%s
    """, (key[0],))
    if not local and not any(identity(files) == key[0] for files, in copies):
        return "unavailable"
    if edit["base"]:
        parents = db.execute("""
            SELECT edit FROM public.rating_events
            WHERE photo=%s AND field=%s AND id=ANY(%s::uuid[])
        """, (*key, edit["base"])).fetchall()
        if len(parents) != len(edit["base"]):
            return "missing"
        if edit["initial"] and any(not parent["initial"] for parent, in parents):
            return "invalid"
    accepted = True
    # A receipt is evidence of a historical positive, never a new edit.
    # A Web clear can race the Mac's final pull. Acknowledge that attempt
    # as inactive so a retry cannot introduce a second live head.
    if (edit["field"] == "rating" and edit["initial"] and edit["source"] == "旧版回执"
            and not edit["base"] and "undoOf" not in edit and current(db, [key[0]])[key[0]]):
        accepted = False
    if "undoOf" in edit:
        target = db.execute("""
            SELECT edit FROM public.rating_events
            WHERE photo=%s AND field=%s AND id=%s AND accepted
        """, (*key, edit["undoOf"])).fetchone()
        heads = current(db, [key[0]], key[1])[key[0]]
        accepted = bool(target and target[0]["before"] == edit["after"]
                        and [head["id"] for head in heads] == edit["base"]
                        and heads[0]["after"] == target[0]["after"])
    if accepted and edit["base"]:
        db.execute("UPDATE public.rating_events SET active=false WHERE id=ANY(%s::uuid[])",
                   (edit["base"],))
    corrected = corrected_time(edit, sent_at)
    retired = []
    # The observed parents above always lose, even across a clock rollback.
    # For the remaining siblings, overlapping times and undated changes stay
    # visible together. Keep the decision separate from the immutable edit.
    if accepted and corrected is not None:
        for other, stamp in db.execute("""
            SELECT id,corrected FROM public.rating_events
            WHERE photo=%s AND field=%s AND active AND corrected IS NOT NULL
        """, key):
            if stamp > corrected + 1000:
                retired = [uuid.UUID(edit["id"])]
                break
            if corrected > stamp + 1000:
                retired.append(other)
    db.execute("""
        INSERT INTO public.rating_events(id,photo,field,actor,edit,active,accepted,corrected,retired,local_original)
        VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)
    """, (edit["id"], *key, actor, Jsonb(edit), accepted, accepted, corrected, retired or None, local))
    if retired:
        db.execute("UPDATE public.rating_events SET active=false WHERE id=ANY(%s)", (retired,))
    db.execute("NOTIFY luma_manual")
    return "accepted" if accepted else "stale"


def watch(db, actor, payload):
    # A notification carries no photo data. The next pull still has to pass
    # all protection checks. Never hold the device row lock while waiting.
    if payload.get("library") != library(db):
        return {"state": "wrong-library"}
    stream = payload.get("scope")
    if stream not in (None, "stars", "marks"):
        return {"state": "invalid"}
    predicate = {"stars": "WHERE field='rating'", "marks": "WHERE field<>'rating'"}.get(stream, "")
    db.execute("LISTEN luma_manual")
    db.commit()
    deadline = time.monotonic() + 7
    while True:
        rating, person = db.execute(f"""
            SELECT (SELECT upper(id::text) FROM public.rating_events {predicate} ORDER BY revision DESC LIMIT 1),
                   (SELECT upper(version::text) FROM public.people_events ORDER BY seq DESC LIMIT 1)
        """).fetchone()
        sets_changed = False
        if "sets" in payload and stream != "stars":
            row = db.execute("SELECT upper(id::text) FROM public.photo_set_events ORDER BY seq DESC LIMIT 1").fetchone()
            sets_changed = payload["sets"] != (row[0] if row else "")
        db.commit()
        if sets_changed or payload.get("cursor") != rating or (payload.get("people", person) or None) != person:
            return {"changed": True}
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return {"changed": False}
        # Recheck the cursor also after a lost signal or a database restore.
        next(db.notifies(timeout=min(remaining, 2), stop_after=1), None)


def sync(db, actor, payload):
    # Commit order must agree with journal order, including concurrent Web writes.
    edits = payload.get("edits", [])
    if not isinstance(edits, list) or len(edits) > 100 or not all(isinstance(e, dict) for e in edits):
        raise ValueError("Expected at most 100 edits")
    stream = payload.get("scope")
    if "scope" in payload:
        if (stream not in ("stars", "marks") or not _stamp(payload.get("protection"))
                or set(payload) - {"scope", "protection", "edits", "cursor", "library", "sentAt", "localOriginals"}
                or ("localOriginals" in payload and stream != "stars")
                or any((edit.get("field") == "rating") != (stream == "stars") for edit in edits)):
            return {"state": "invalid"}
        if not _current(db, actor, payload["protection"]):
            return {"changed": True}
    scope = library(db)
    if payload.get("library", scope) != scope:
        return {"state": "wrong-library"}
    # A protected, paired Mac may share stars for a primary it verified
    # locally. This never creates inventory, analysis inputs or a lease.
    originals = payload.get("localOriginals", [])
    if (not isinstance(originals, list) or len(originals) > len(edits)
            or not all(map(_digest, originals)) or len(set(originals)) != len(originals)
            or originals and (payload.get("library") != scope or not _stamp(payload.get("protection"))
                              or not _current(db, actor, payload["protection"]))):
        return {"state": "invalid"}
    db.execute("SELECT pg_advisory_xact_lock(260044)")
    try:
        cursor = uuid.UUID(str(payload.get("cursor")))
    except ValueError:
        cursor = None
    field = {"stars": " AND field='rating'", "marks": " AND field<>'rating'"}.get(stream, "")
    row = db.execute("SELECT revision FROM public.rating_events WHERE id=%s" + field, (cursor,)).fetchone()
    receipts = [dict(id=e.get("id"), status=submit(
        db, actor, e, payload.get("sentAt"), local=e.get("field") == "rating" and e.get("photo") in originals
    )) for e in edits]
    rows = db.execute("""
        SELECT edit,actor,accepted,retired FROM public.rating_events
        WHERE revision>%s
    """ + field + " ORDER BY revision LIMIT 101", (row[0] if row else 0,)).fetchall()
    events = []
    for edit, author, accepted, retired in rows[:100]:
        event = dict(edit=edit, actor=author, accepted=accepted)
        if retired:
            event["retired"] = [str(i).upper() for i in retired]
        events.append(event)
    page = dict(library=scope, serverTime=now_ms(), reset=row is None, complete=len(rows) <= 100,
                receipts=receipts, events=events,
                cursor=events[-1]["edit"]["id"] if events else str(cursor).upper() if row else None)
    if stream:
        page["scope"] = stream
    return page


def check(db, device, payload):
    """Unrated release by default. A rated archive requires explicit matching stars."""
    cursor, location = payload.get("cursor"), payload.get("location")
    if not isinstance(cursor, str) or not isinstance(location, str):
        return {"current": False}
    db.execute("SELECT pg_advisory_xact_lock(260044)")
    row = db.execute("""
        SELECT g.files FROM public.nas_groups g, public.mac_cursors c, public.nas_volume v
        WHERE c.device=%s AND c.token::text=%s AND c.revision=c.horizon AND v.online
          AND g.location=%s AND g.state='ready' AND g.revision<=c.revision
          AND NOT EXISTS (SELECT FROM public.nas_exclusions e WHERE NOT e.ai
                          AND (e.folder='.' OR starts_with(g.location,e.folder || '/')))
    """, (device, cursor, location)).fetchone()
    if not row or not (photo := identity(row[0])) or payload.get("photo") != photo:
        return {"current": False}
    heads = current(db, [photo])[photo]
    stars = payload.get("expectedStars", 0)
    return {"current": type(stars) is int and 0 <= stars <= 5 and (stars == 0 or bool(heads))
            and payload.get("versions") == sorted(edit["id"] for edit in heads)
            and all(set(edit["after"]["choices"].values() or [0]) == {stars} for edit in heads)}
