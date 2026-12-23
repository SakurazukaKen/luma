"""Manual annotations. One revision chain per model or occurrence on a fixed frame."""
import json
import re
import unicodedata
import uuid

import ratings

from psycopg.types.json import Jsonb


def install(db):
    db.execute("""
        SELECT pg_advisory_xact_lock(260069);
        CREATE TABLE IF NOT EXISTS public.people_events(
            seq bigserial PRIMARY KEY, version uuid UNIQUE NOT NULL,
            entity uuid NOT NULL, frame text, model uuid, edit jsonb NOT NULL, active boolean NOT NULL);
        ALTER TABLE public.people_events ADD COLUMN IF NOT EXISTS actor text;
        ALTER TABLE public.people_events ADD COLUMN IF NOT EXISTS corrected bigint;
        CREATE UNIQUE INDEX IF NOT EXISTS people_heads ON public.people_events(entity) WHERE active;
        CREATE INDEX IF NOT EXISTS people_frame ON public.people_events(frame) WHERE active;
        CREATE INDEX IF NOT EXISTS people_model ON public.people_events(model) WHERE active;
        CREATE TABLE IF NOT EXISTS public.cos_library(
            seq bigserial PRIMARY KEY, id text UNIQUE NOT NULL, entry jsonb NOT NULL);
        REVOKE ALL ON public.people_events, public.cos_library FROM PUBLIC
    """)


def paired_jpeg(files):
    if not any(f["path"].rpartition(".")[2].lower() in ratings.RAW for f in files):
        return None
    return next((f for f in sorted(files, key=lambda f: f["path"])
                 if f["path"].rpartition(".")[2].lower() in {"jpg", "jpeg"}), None)


def frame(photo, files):
    jpg = paired_jpeg(files)
    return photo + "." + jpg.get("frame", jpg["sha256"]) if jpg else photo


def identifier(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)).upper() == value
    except ValueError:
        return False


# Mac-authored, append-only catalog. No external paths, provenance, image
# bytes or authorization flags belong in either device or browser responses.
KINDS = {"系列": (), "作品": ("系列",), "角色": ("作品",), "服装": ("角色", "作品")}
FIELDS = {"work": "作品", "character": "角色", "costume": "服装"}


def cos_text(text):
    return (isinstance(text, str) and len(text) <= 256 and text.isprintable()
            and not re.search(r"(?:^|\s|[~:：])\/|(?:^|\s)\.{1,2}\/|\\", text))


def cos_id(key):
    return (cos_text(key) and 0 < len(key) <= 128 and key == key.strip()
            and "," not in key and "，" not in key and unicodedata.is_normalized("NFC", key))


def valid_entry(entry):
    if not isinstance(entry, dict) or set(entry) - {
            "id", "type", "name", "links", "style", "aliases", "traits", "alternatives"}:
        return False
    kind = entry.get("type")
    if not (isinstance(kind, str) and kind in KINDS and cos_id(entry.get("id"))
            and cos_text(entry.get("name")) and entry["name"].strip()):
        return False
    if kind == "服装":
        if entry.get("style") not in ("官方", "活动", "联动", "同人", "私设", "未知"):
            return False
    elif "style" in entry:
        return False
    for key in ("links", "aliases", "traits", "alternatives"):
        values = entry.get(key, [])
        valid_text = cos_id if key == "links" else cos_text
        if not isinstance(values, list) or not all(valid_text(v) for v in values):
            return False
    return len(json.dumps(entry)) <= 32768


def cos_sync(db, device, payload):
    db.execute("SELECT pg_advisory_xact_lock(260069)")
    if "entries" not in payload:
        cursor = payload.get("cursor", 0)
        if type(cursor) is not int or not 0 <= cursor < 2**63:
            return dict(error="invalid")
        rows = db.execute("""
            SELECT seq,entry FROM public.cos_library WHERE seq>%s ORDER BY seq LIMIT 65
        """, (cursor,)).fetchall()
        return dict(entries=[entry for _, entry in rows[:64]], cursor=rows[63][0] if len(rows) > 64 else None)
    entries = payload["entries"]
    if not isinstance(entries, list) or len(entries) > 64 or not all(map(valid_entry, entries)):
        return dict(error="invalid")
    keys = {entry["id"] for entry in entries}
    keys.update(link for entry in entries for link in entry.get("links", []))
    known = dict(db.execute("SELECT id,entry FROM public.cos_library WHERE id=ANY(%s)", (list(keys),)))
    additions = {}
    for entry in entries:
        key = entry["id"]
        if key in known:
            if entry != known[key]:
                return dict(error="conflict")
        else:
            additions[key] = known[key] = entry
    for entry in entries:
        if any(known.get(key, {}).get("type") not in KINDS[entry["type"]] for key in entry.get("links", [])):
            return dict(error="invalid")
    for key, entry in additions.items():
        db.execute("INSERT INTO public.cos_library(id,entry) VALUES (%s,%s)", (key, Jsonb(entry)))
    return dict(accepted=True)


def valid_selection(db, choice):
    if not isinstance(choice, dict) or choice.keys() != FIELDS.keys():
        return False
    if not all(key == "" or cos_id(key) for key in choice.values()):
        return False
    entries = dict(db.execute("""
        SELECT id,entry FROM public.cos_library WHERE id=ANY(%s)
    """, (list(choice.values()),)))
    for field, key in choice.items():
        if key and entries.get(key, {}).get("type") != FIELDS[field]:
            return False

    def links(field, kind):
        ids = entries.get(choice[field], {}).get("links", [])
        return {key for key, in db.execute("""
            SELECT id FROM public.cos_library WHERE id=ANY(%s) AND entry->>'type'=%s
        """, (ids, kind))} if ids else set()

    characters = links("costume", "角色")
    works = links("costume", "作品") or links("character", "作品")
    return ((not choice["character"] or not characters or choice["character"] in characters)
            and (not choice["work"] or not works or choice["work"] in works))


def valid_pose_tag(tag):
    return cos_text(tag) and 1 <= len(tag) <= 40 and tag == tag.strip() and not re.search(r"[,，、]", tag)


def valid_pose(pose, subject):
    # Missing tags withdraws a prior decision. [] explicitly rejects all tags.
    if not isinstance(pose, dict) or pose.get("subject") != subject or set(pose) - {"subject", "tags"}:
        return False
    tags = pose.get("tags", [])
    return (isinstance(tags, list) and len(tags) <= 16
            and all(map(valid_pose_tag, tags))
            and len({unicodedata.normalize("NFC", tag) for tag in tags}) == len(tags))


COLOR_FIELDS = ("hair", "clothing", "iris")


def color_key(name):
    name = unicodedata.normalize("NFKC", name.strip()).lower()
    return name.removesuffix("色")


def valid_colors(colors, subject):
    if not isinstance(colors, dict) or colors.get("subject") != subject:
        return False
    # A subject-only record withdraws all observations. An empty list means
    # this part was not visible or its color is unknown.
    if set(colors) == {"subject"}:
        return True
    if set(colors) != {"subject", *COLOR_FIELDS}:
        return False
    for field in COLOR_FIELDS:
        names = colors[field]
        if not isinstance(names, list) or len(names) > 8:
            return False
        keys = set()
        for name in names:
            if (not isinstance(name, str) or not 1 <= len(name) <= 16 or name != name.strip()
                    or not unicodedata.is_normalized("NFKC", name)
                    or not all(c.isalpha() or c == " " for c in name)):
                return False
            key = color_key(name)
            if key in keys or key in ("", "未知", "不明", "不详", "无", "unknown"):
                return False
            keys.add(key)
    return True


def valid(edit):
    def label(s, limit):
        return isinstance(s, str) and len(s) <= limit and "\0" not in s and s.isprintable()

    if (not isinstance(edit, dict) or not identifier(edit.get("id")) or not identifier(edit.get("version"))
            or ("base" in edit and not identifier(edit["base"]))):
        return False
    if not ratings.valid_clock(edit):
        return False
    keys = set(edit) - {"id", "version", "base", "at", "device", "offset"}
    if keys == {"profile"}:
        p = edit["profile"]
        return (isinstance(p, dict) and set(p) == {"cn", "aliases", "homepage", "notes"}
                and label(p["cn"], 80) and p["cn"].strip()
                and all(label(p[k], 400) for k in ("aliases", "homepage", "notes")))
    if keys != {"person"}:
        return False
    p = edit["person"]
    if not isinstance(p, dict) or set(p) - {"cos", "proposal", "pose", "colors"} != {"frame", "box", "model", "role", "session", "look", "representative"}:
        return False
    if "pose" in p and not valid_pose(p["pose"], edit["id"]):
        return False
    if "colors" in p and not valid_colors(p["colors"], edit["id"]):
        return False
    box = p["box"]
    return (label(p["frame"], 89) and p["role"] in ("primary", "secondary", "background", "ignored")
            and type(p["representative"]) is bool
            and (identifier(p["model"]) or (p["model"] == "" and not p["representative"]))
            and label(p["look"], 160) and label(p["session"], 160)
            and isinstance(box, list) and len(box) == 4
            and all(type(v) in (int, float) and 0 <= v <= 1 for v in box)
            and box[0] < box[2] and box[1] < box[3])


def valid_references(db, person):
    model = person.get("model")
    if "cos" in person and not valid_selection(db, person["cos"]):
        return False
    if "proposal" in person:
        proposal = person["proposal"]
        if not isinstance(proposal, dict) or set(proposal) != {"model", "cos"}:
            return False
        suggested = proposal["model"]
        if suggested != "" and (model or not identifier(suggested) or not db.execute("""
            SELECT 1 FROM public.people_events WHERE active AND frame IS NULL AND entity=%s
        """, (suggested,)).fetchone()):
            return False
        cos = person.get("cos", {})
        if not valid_selection(db, proposal["cos"]) or any(
                cos.get(k) and proposal["cos"][k] for k in FIELDS):
            return False
        if not valid_selection(db, {k: cos.get(k) or proposal["cos"][k] for k in FIELDS}):
            return False
    if model and not db.execute("""
        SELECT 1 FROM public.people_events WHERE active AND frame IS NULL AND entity=%s
    """, (model,)).fetchone():
        return False
    return True


def combine(base, older, newer):
    # Only fields actually edited on the later branch supersede the earlier
    # one. A proposed identification never displaces a confirmed choice.
    key = "person" if "person" in newer else "profile"
    before, first, last = base[key], older[key], newer[key]
    merged = dict(first)
    for field, value in last.items():
        if value != before.get(field) or field not in merged:
            merged[field] = value
    if key == "person":
        suggestions = last.get("proposal", {})
        if suggestions.get("model") and first["model"]:
            merged["model"] = first["model"]
        if "cos" in first and "cos" in last:
            # Web sends an empty selector even if its base had no cos field.
            # Distinguish that placeholder from explicitly clearing a choice.
            merged["cos"] = {
                k: first["cos"][k] if v == before.get("cos", {}).get(k, "") or suggestions.get("cos", {}).get(k)
                else v for k, v in last["cos"].items()
            }
        if "proposal" in merged:
            proposal = dict(merged["proposal"])
            if merged["model"]:
                proposal["model"] = ""
            proposal["cos"] = {k: "" if merged.get("cos", {}).get(k) else v
                               for k, v in proposal["cos"].items()}
            merged["proposal"] = proposal
        for field in ("pose", "colors"):
            # Never attach an observation to another region.
            if field in merged and set(merged[field]) != {"subject"}:
                origin = last if merged[field] == last.get(field) else first
                if merged["box"] != origin["box"]:
                    return None
    return dict(newer, **{key: merged})


def submit(db, source, edit, current=None, actor=None, sent_at=None):
    if not valid(edit):
        return "invalid"
    target = edit.get("person", {}).get("frame")
    if target is not None:
        if current is None:
            rows = db.execute("""
                SELECT photo,files FROM public.nas_groups, public.nas_volume
                WHERE online AND state='ready' AND photo=%s FOR SHARE
            """, (target.partition(".")[0],))
            if not any(frame(*row) == target for row in rows):
                return "unavailable"
        elif target != current:
            return "stale"
    person = edit.get("person", {})
    if not valid_references(db, person):
        return "invalid"
    edit = dict(edit, source=source)
    prior = db.execute("SELECT edit FROM public.people_events WHERE version=%s", (edit["version"],)).fetchone()
    if prior:
        return "accepted" if prior[0] == edit else "invalid"
    corrected = ratings.corrected_time(edit, sent_at)
    head = db.execute("SELECT version,frame,edit,corrected FROM public.people_events WHERE active AND entity=%s",
                      (edit["id"],)).fetchone()
    result, stamp = edit, corrected
    if head:
        if target != head[1] or "base" not in edit:
            return "stale"
        base = head[2]
        if edit["base"] != base["version"]:
            row = db.execute("SELECT edit FROM public.people_events WHERE entity=%s AND version=%s",
                             (edit["id"], edit["base"])).fetchone()
            if not row or "at" not in edit:
                return "stale"
            base = row[0]
            if corrected is None or head[3] is None or abs(corrected - head[3]) <= 1000:
                if any(edit.get(k) != head[2].get(k) for k in ("person", "profile")):
                    return "stale"
                result, stamp = head[2], head[3]
            elif corrected > head[3]:
                result = combine(base, head[2], edit)
            else:
                result, stamp = combine(base, edit, head[2]), head[3]
            if (result is None or not valid({k: v for k, v in result.items() if k != "source"})
                    or not valid_references(db, result.get("person", {}))):
                return "stale"
        previous = base.get("person", {})
        if any(key in previous and key not in person for key in ("cos", "proposal", "pose", "colors")):
            return "stale"  # old clients must not silently erase a manual selection
        for field in ("pose", "colors"):
            if field not in person:
                continue
            # A moved box invalidates the old decision. An unchanged one may be
            # parked while the person is ignored, but cannot be edited there.
            if previous["box"] != person["box"]:
                if set(person[field]) != {"subject"}:
                    return "stale"
            elif previous.get(field) != person[field] and any(
                    p["role"] not in ("primary", "secondary") for p in (previous, person)):
                return "stale"
        db.execute("UPDATE public.people_events SET active=false WHERE version=%s", (head[0],))
    elif "base" in edit or "pose" in person or "colors" in person:
        return "stale"

    def append(value, at, active):
        db.execute("""
            INSERT INTO public.people_events(version,entity,frame,model,edit,active,actor,corrected)
            VALUES (%s,%s,%s,%s,%s,%s,%s,%s)
        """, (value["version"], value["id"], target, value.get("person", {}).get("model") or None,
              Jsonb(value), active, actor if value is edit and actor else value.get("device"), at))

    # Echo every original verbatim, even a late delivery. When it did not
    # win intact, advance clients to a distinct reconciliation revision.
    append(edit, corrected, result == edit)
    if result != edit:
        resolved = dict(result, version=str(uuid.uuid4()).upper(), base=edit["version"])
        append(resolved, stamp, True)
    db.execute("NOTIFY luma_manual")
    return "accepted"


def public_edit(edit):
    return {key: value for key, value in edit.items() if key not in ("device", "offset", "at")}


def page(db, revision, model, edit, sent_at=None):
    db.execute("SELECT pg_advisory_xact_lock(260069)")
    row = db.execute("""
        SELECT photo,files FROM public.nas_groups, public.nas_volume
        WHERE online AND state='ready' AND revision=%s FOR SHARE
    """, (revision,)).fetchone()
    if not row:
        return None
    current = frame(*row)
    if edit is not None:
        edit = edit.copy()
        scope = edit.pop("library", None)
        if scope is not None or "at" in edit or "device" in edit:
            if scope != ratings.library(db):
                return dict(status="stale")
        status = submit(db, "Web", edit, current, sent_at=sent_at)
        if status == "accepted":
            latest, = db.execute("SELECT edit FROM public.people_events WHERE active AND entity=%s",
                                 (edit["id"],)).fetchone()
            if latest["version"] != edit["version"]:
                return dict(status=status, current=public_edit(latest))
        return dict(status=status)
    profiles, people, records = [], [], []
    for data, in db.execute("""
        SELECT edit FROM public.people_events WHERE active AND (frame IS NULL OR frame=%s) ORDER BY entity
    """, (current,)):
        (profiles if "profile" in data else people).append(public_edit(data))
    if model:
        if not identifier(model):
            return dict(status="invalid")
        seen = set()
        for target, data, photo, files, rev in db.execute("""
            SELECT e.frame,e.edit,g.photo,g.files,g.revision FROM public.people_events e
            JOIN public.nas_groups g ON g.photo=split_part(e.frame,'.',1) AND g.state='ready'
            WHERE e.active AND e.model=%s ORDER BY e.seq DESC
        """, (model,)):
            if frame(photo, files) == target and data["id"] not in seen:
                seen.add(data["id"])
                records.append(dict(revision=str(rev), edit=public_edit(data)))
    catalog = [row[0] for row in db.execute("SELECT entry FROM public.cos_library ORDER BY id")]
    return dict(frame=current, profiles=profiles, people=people, records=records, cos=catalog)


def sync(db, device, payload):
    # Serialize publication and cursor reads so no lower sequence can commit later.
    db.execute("SELECT pg_advisory_xact_lock(260069)")
    cursor = payload.get("cursor")
    edits = payload.get("edits", [])
    if not isinstance(edits, list) or len(edits) > 64 or (cursor is not None and not identifier(cursor)):
        return dict(error="invalid")
    if "library" in payload and payload["library"] != ratings.library(db):
        return dict(error="wrong-library")
    after = db.execute("SELECT seq FROM public.people_events WHERE version=%s", (cursor,)).fetchone()
    reset = cursor is not None and not after
    receipts = [] if reset else [submit(db, "Mac", edit, actor=device, sent_at=payload.get("sentAt")) for edit in edits]
    events = [edit for edit, in db.execute("""
        SELECT edit FROM public.people_events WHERE seq>%s ORDER BY seq LIMIT 129
    """, (after[0] if after else 0,))]
    return dict(events=events[:128], complete=len(events) <= 128, reset=reset, receipts=receipts)
