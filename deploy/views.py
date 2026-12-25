"""Portable search conditions, independent of manual membership and device settings."""
import json
import math
import re
import unicodedata
import uuid
from datetime import date
from itertools import groupby

from psycopg.types.json import Jsonb

import people
import ratings


def install(db):
    db.execute("""
        SELECT pg_advisory_xact_lock(260056);
        CREATE TABLE IF NOT EXISTS public.saved_views(
            seq bigserial PRIMARY KEY, id uuid UNIQUE NOT NULL, data jsonb NOT NULL);
        REVOKE ALL ON public.saved_views FROM PUBLIC
    """)


def require(condition):
    if not condition:
        raise ValueError("Invalid saved view")


def identifier(key):
    require(isinstance(key, str) and str(uuid.UUID(key)).upper() == key)


def save(db, data, native=False):
    require(isinstance(data, dict) and len(json.dumps(data)) <= 16000)
    identifier(data["id"])
    require(set(data) - {"name", "photo", "hidden", "day"} == {"id", "scope", "order", "filter", "search"})
    require(len(set(data) & {"name", "photo", "hidden"}) == 1)
    if not native:
        db.execute("SELECT pg_advisory_xact_lock(260056)")
    if native:
        previous = db.execute("SELECT data FROM public.saved_views WHERE id=%s", (data["id"],)).fetchone()
        if previous:
            # A redelivery may cross a deletion, or a new backup. Keep the
            # original publication and never reveal a formerly local identity.
            omit = {"photo", "hidden"}
            require({k: v for k, v in previous[0].items() if k not in omit} ==
                    {k: v for k, v in data.items() if k not in omit})
            return
    if "name" in data:
        require(isinstance(data["name"], str) and ratings.mark_field("album:" + data["name"]))
    elif "photo" in data:
        require(isinstance(data["photo"], str) and visible(db, data["photo"]))
    else:
        require(native and data["hidden"] is True)
    if "day" in data:
        require(label(data["day"]) and "/" not in data["day"])
    conditions(data)
    db.execute("INSERT INTO public.saved_views(id,data) VALUES(%s,%s) ON CONFLICT DO NOTHING",
               (data["id"], Jsonb(data)))
    require(read(db, data["id"]) == data)


def read(db, key):
    identifier(key)
    row = db.execute("SELECT data FROM public.saved_views WHERE id=%s", (key,)).fetchone()
    require(row)
    return row[0]


def visible(db, photo):
    return db.execute("SELECT FROM public.nas_groups WHERE state='ready' AND photo=%s LIMIT 1",
                      (photo,)).fetchone() is not None


# Older clients cannot decode new rule types. Filter whole saved views before
# limiting the page, so later compatible views are still reachable.
SUPPORTED = """(%s OR NOT EXISTS (
    SELECT FROM jsonb_array_elements((data->'search'->'include') || (data->'search'->'exclude')) rule
    WHERE rule ?| %s::text[]
))"""


def supported(colors, scenes, poses):
    blocked = [] if colors else list(people.COLOR_FIELDS)
    if not scenes:
        blocked.extend(("pitch", "background"))
    if not poses:
        blocked.append("pose")
    return not blocked, blocked


def page(db, colors=False, scenes=False, poses=False):
    # The opaque view ID is enough to locate a bookmark. Do not leak removed identities.
    return dict(views=[data for data, in db.execute(f"""
        SELECT data - 'photo' FROM public.saved_views
        WHERE (data ? 'name' OR seq = (SELECT max(seq) FROM public.saved_views WHERE NOT data ? 'name'))
          AND {SUPPORTED} ORDER BY seq DESC
    """, supported(colors, scenes, poses))])


def label(value):
    return (isinstance(value, str) and value.isprintable() and 1 <= len(value) <= 256
            and not re.search(r"(?:^|\s|[~:：])\/|(?:^|\s)\.{1,2}\/|\\", value))


# ratings.valid requires one source/value per ordinary edit. Only an undo
# can restore multiple choices or an empty state (zero). Union the bits for
# all active versions. Equal values share one bit, conflicts yield NULL.
ACTIVE_VALUES = """
    bit_or(CASE WHEN edit ? 'undoOf' THEN
        (SELECT coalesce(bit_or(1 << value::int), 1)
         FROM jsonb_each_text(edit->'after'->'choices'))
        ELSE 1 << (edit->'after'->'choices'->>(edit->>'source'))::int END)
"""
STARS = f"""
    LEFT JOIN (
        SELECT photo, true AS rated,
            CASE {ACTIVE_VALUES}
                WHEN 1 THEN 0 WHEN 2 THEN 1 WHEN 4 THEN 2
                WHEN 8 THEN 3 WHEN 16 THEN 4 WHEN 32 THEN 5
            END AS score
        FROM public.rating_events
        WHERE active AND field='rating' GROUP BY photo
    ) r USING(photo)
"""
# Aggregate once per identity, independently of the number of scene rules.
# A field's mask is 1 for removed, 2 for present, 3 for unresolved.
SCENE = f"""
    LEFT JOIN (
        SELECT photo,
            CASE WHEN count(*) FILTER (WHERE is_pitch AND mask<>1)=1
                 THEN max(field) FILTER (WHERE is_pitch AND mask=2) END AS pitch,
            array_agg(field) FILTER (WHERE NOT is_pitch AND mask=2) AS backgrounds,
            array_agg(field) FILTER (WHERE NOT is_pitch AND mask=3) AS disputed
        FROM (
            SELECT photo,field,starts_with(field,'tag:机位：') AS is_pitch,{ACTIVE_VALUES} AS mask
            FROM public.rating_events WHERE active AND (
                field IN ('tag:机位：俯拍','tag:机位：平拍','tag:机位：仰拍')
                OR (starts_with(field,'tag:背景：') AND field<>'tag:背景：'))
            GROUP BY photo,field
        ) marks GROUP BY photo
    ) scene USING(photo)
"""
EXCLUDED = """NOT EXISTS (SELECT FROM public.nas_exclusions
    WHERE NOT ai AND (folder='.' OR starts_with(g.location,folder||'/')))"""
TOP_FOLDER = "CASE WHEN strpos(g.location,'/')>0 THEN split_part(g.location,'/',1) ELSE '根目录' END"
# Mirror folderDay in web/views.js. Keep ordinary first-level folders intact.
DAY = f"""CASE WHEN g.location ~ '^[0-9]{{4}}/([0-9]{{6}}|[0-9]{{8}}|[0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}})[^/]*/'
          THEN split_part(g.location,'/',2) ELSE {TOP_FOLDER} END"""


def day_column(day):
    # Bookmarks saved by an older client may still select a whole year.
    return TOP_FOLDER if re.fullmatch("[0-9]{4}", day) else DAY


# Persisted IDs match Swift Filter and the Web picker. Local-only IDs are reserved.
ALL, PAIRED, RATING_CONFLICT = 0, 6, 16
SCORES = {1: "=0", 2: ">0", 3: ">=3", 4: ">=4", 5: "=5", RATING_CONFLICT: "IS NULL"}


PERSON = {"model", "work", "character", "costume", "together", "pose", *people.COLOR_FIELDS}


def person_rules(rows):
    result, other = [], []
    for row in rows:
        require(isinstance(row, dict) and len(row) == 1)
        kind, bounds = next(iter(row.items()))
        if kind not in PERSON:
            other.append(row)
            continue
        require(isinstance(bounds, dict) and set(bounds) == {"_0"} and label(bounds["_0"]))
        if kind == "pose":
            require(people.valid_pose_tag(bounds["_0"]))
        names = bounds["_0"].split("+") if kind == "together" else [bounds["_0"]]
        require(kind != "together" or 2 <= len(names) <= 12)
        require(all(v.strip() for v in names))
        result.append((kind, names))
    return result, other


def person_match(subjects, rules, any_match, excluding=False):
    """None rejects the frame, [] is confirmed, other results name required candidate evidence."""
    def match(field, ids, values, notes):
        if field == "pose" or field in people.COLOR_FIELDS:
            return [] if not ids[0].isdisjoint(values.get(field, ())) else None
        if field != "together":
            if values.get(field) not in ids[0]:
                return None
            return [notes[field]] if field in notes else []

        # Two aliases for the same model cannot establish co-presence.
        models = {s["model"]: info.get("model") for s, info in subjects}
        selected = [choices.intersection(models) for choices in ids]
        if any(len(s) != 1 for s in selected) or len(set.union(*selected)) != len(ids):
            return None
        return [models[key] for key in set.union(*selected) if models[key]]

    result = None
    if excluding:
        needed = {"model" if field == "together" else field for field, _ in rules}
        # [] is an explicit rejection of all pose tags. Missing or withdrawn
        # decisions cannot prove a negative. Empty color lists are unknown.
        if any(field not in values if field == "pose" else not values.get(field)
               for values, _ in subjects for field in needed):
            return None
        result = [note for _, notes in subjects for field, note in notes.items() if field in needed]
    for values, notes in subjects:
        found = [hit for field, ids in rules if (hit := match(field, ids, values, notes)) is not None]
        if excluding:
            if found:
                return None
        elif any_match and found:
            result = min(found, key=len)
        elif not any_match and len(found) == len(rules):
            result = [note for hit in found for note in hit]
        if not excluding and result == []:
            return []
    return result


def people_scope(db, positive, negative, any_match, candidates, evidence):
    # Resolve aliases once. A pending alternative title is not a known alias.
    aliases, labels = {}, {}

    def key(value):
        return unicodedata.normalize("NFKC", value.strip()).lower()

    for edit, in db.execute("SELECT edit FROM public.people_events WHERE active AND frame IS NULL"):
        profile = edit["profile"]
        labels["model", edit["id"]] = "模特 " + profile["cn"]
        for name in [profile["cn"], *re.split("[,，、;；]", profile["aliases"])]:
            aliases.setdefault(("model", key(name)), set()).add(edit["id"])
    for entry, in db.execute("SELECT entry FROM public.cos_library"):
        for field, kind in people.FIELDS.items():
            if kind == entry["type"]:
                labels[field, entry["id"]] = kind + " " + entry["name"]
                for name in [entry["name"], *entry.get("aliases", [])]:
                    aliases.setdefault((field, key(name)), set()).add(entry["id"])

    def resolve(rules):
        def identifiers(kind, name):
            if kind == "pose":
                return {unicodedata.normalize("NFC", name)}
            if kind in people.COLOR_FIELDS:
                return {people.color_key(name)}
            return aliases.get(("model" if kind == "together" else kind, key(name)), set())

        return [(kind, [identifiers(kind, name) for name in names]) for kind, names in rules]

    include, exclude = resolve(positive), resolve(negative)
    matches, allowed = [], []
    # We consume the entire cursor, including on a first-page search. Planning
    # for just the first fetch can rescan every person for each NAS group.
    db.execute("SET LOCAL cursor_tuple_fraction=1")
    with db.cursor(name="appearances") as rows:
        rows.execute("""
            SELECT g.revision, g.photo, g.files, e.edit->'person', e.edit->>'source'
            FROM public.people_events e JOIN public.nas_groups g ON g.photo=split_part(e.frame,'.',1)
            WHERE e.active AND e.frame IS NOT NULL AND g.state='ready'
                AND e.edit->'person'->>'role' IN ('primary','secondary')
            ORDER BY g.revision
        """)
        for revision, group in groupby(rows, lambda r: r[0]):
            subjects = []
            for _, photo, files, p, source in group:
                if p["frame"] != people.frame(photo, files):
                    continue
                fields, notes = dict(p.get("cos", {}), model=p["model"]), {}
                if (tags := p.get("pose", {}).get("tags")) is not None:
                    fields["pose"] = {unicodedata.normalize("NFC", tag) for tag in tags}
                if colors := p.get("colors"):
                    for field in people.COLOR_FIELDS:
                        fields[field] = {people.color_key(name) for name in colors.get(field, [])}
                if candidates and (proposal := p.get("proposal")):
                    for field, value in dict(proposal["cos"], model=proposal["model"]).items():
                        if value and not fields.get(field):
                            fields[field] = value
                            notes[field] = f"人工候选 · {source} · {labels[field, value]}"
                subjects.append((fields, notes))
            if not subjects:
                continue
            required = person_match(subjects, exclude, False, excluding=True) if exclude else []
            if required is None:
                continue
            if exclude:
                allowed.append(revision)
            hit = person_match(subjects, include, any_match) if include else None
            if hit is not None:
                matches.append(revision)
                required.extend(hit)
            if required and evidence is not None:
                evidence[revision] = sorted(set(required))
    return matches, allowed


RAW_MEMBER = rf"""EXISTS (SELECT FROM jsonb_array_elements(g.files) f
    WHERE f->>'path' ~* '\.({"|".join(sorted(ratings.RAW))})$')"""
JPEG = r"""f->>'path' ~* '\.jpe?g$'"""
# Mirror people.frame for each ready copy. Metadata-only JPEG edits share
# a frame, while a new orientation, crop or paired rendering must not.
FRAME = f"""(CASE WHEN jsonb_array_length(g.files)=1 THEN g.photo
    WHEN {RAW_MEMBER} THEN coalesce((
        SELECT g.photo || '.' || coalesce(f->>'frame',f->>'sha256')
        FROM jsonb_array_elements(g.files) f WHERE {JPEG}
        ORDER BY (f->>'path') COLLATE "C" LIMIT 1),g.photo)
    ELSE g.photo END)"""


def color_match(rules):
    # Persisted observations are NFKC, trimmed and validated by people.valid_colors.
    # For uncased names, only the optional suffix varies. Keep Unicode casing,
    # exclusions and rules requiring candidate evidence on the full matcher.
    predicates, params = [], []
    for field, names in rules:
        if field not in people.COLOR_FIELDS:
            return None
        key = people.color_key(names[0])
        if key != key.upper():
            return None
        variants = [key + "色"] if key.endswith("色") else [key, key + "色"]
        predicates.append(f"(edit #> '{{person,colors,{field}}}') ?| %s::text[]")
        params.append(variants)
    # All predicates bind the same active event, never two people in one frame.
    return f"""{FRAME} IN (
        SELECT frame FROM public.people_events WHERE active AND frame IS NOT NULL
        AND edit->'person'->>'role' IN ('primary','secondary')
        AND {" AND ".join(predicates)})""", params


def conditions(data, db=None, evidence=None, *, has_exclusions=True, unrated=False):
    require(data["scope"] in ("all", "nas", "mac"))
    mode = data["filter"]
    require(type(mode) is int and mode in (ALL, PAIRED, *SCORES))
    require(data["order"] in ("ascending", "descending"))
    search = data["search"]
    require(isinstance(search, dict) and set(search) - {"collection", "candidates"} == {"include", "exclude", "any"})
    require(type(search.get("candidates", False)) is bool)
    if "collection" in search:
        require(ratings.mark_field(search["collection"]))
    require(type(search["any"]) is bool and isinstance(search["include"], list)
            and isinstance(search["exclude"], list) and len(search["include"] + search["exclude"]) <= 32)
    params = []
    clauses = ["g.state='ready'"]
    joins = ""
    scene = False
    if data["scope"] == "mac":
        clauses.append("false")
    if "day" in data:
        clauses.append(f"({day_column(data['day'])})=%s")
        params.append(data["day"])
    if mode == PAIRED:
        clauses.append(f"""{RAW_MEMBER} AND EXISTS (SELECT FROM jsonb_array_elements(g.files) f WHERE {JPEG})""")
    elif mode:
        joins = STARS
        op = SCORES[mode]
        clauses.append("(CASE WHEN rated THEN score ELSE 0 END) " + op)

    positive, include = person_rules(search["include"])
    negative, exclude = person_rules(search["exclude"])
    # An AND of positive backgrounds needs only the requested fields.
    # Exclusions still distinguish an absent tag from an unknown scene.
    backgrounds = set()
    only_positive = (not search["any"] and not any("pitch" in r for r in include + exclude)
                     and not any("background" in r for r in exclude))

    def rule(row):
        nonlocal joins, scene
        require(isinstance(row, dict) and len(row) == 1)
        kind, bounds = next(iter(row.items()))
        require(isinstance(bounds, dict) and bounds and set(bounds) <= {"_0", "_1"})
        if kind in ("pitch", "background"):
            require(set(bounds) == {"_0"} and label(bounds["_0"]))
            name = bounds["_0"]
            if kind == "pitch":
                scene = True
                require(name in ("仰拍", "俯拍", "平拍"))
                params.append("tag:机位：" + name)
                return "(scene.pitch=%s)"
            field = "tag:背景：" + name
            require(name == name.strip() and ratings.mark_field(field))
            if only_positive:
                backgrounds.add(field)
                return None
            scene = True
            params.extend((field, field))
            return "(CASE WHEN %s=ANY(scene.disputed) THEN NULL ELSE %s=ANY(scene.backgrounds) END)"
        if kind in ("text", "filename", "path", "camera", "lens"):
            text = bounds["_0"]
            require(len(bounds) == 1 and label(text))
            params.append(text)
            if kind in ("text", "filename"):
                column = "f->>'path'" if kind == "text" else "regexp_replace(f->>'path','^.*/','')"
                return f"""EXISTS (SELECT FROM jsonb_array_elements(g.files) f
                    WHERE strpos(lower({column}),lower(%s))>0)"""
            column = "regexp_replace(g.location,'[^/]+$','')" if kind == "path" else f"g.capture->>'{kind}'"
            return f"(strpos(lower({column}),lower(%s))>0)"
        require(kind in ("stars", "day", "focalLength", "equivalent"))
        if kind == "stars":
            joins = STARS
            require(all(type(v) is int and 0 <= v <= 5 for v in bounds.values()))
            column = "(CASE WHEN rated THEN score ELSE 0 END)"
        elif kind == "day":
            require(all(date.fromisoformat(v).isoformat() == v for v in bounds.values()))
            column = "(g.capture->>'day')"
        else:
            require(all(type(v) in (float, int) and math.isfinite(v) and v > 0 for v in bounds.values()))
            column = f"(g.capture->>'{kind}')::float8"
        require(len(bounds) == 1 or bounds["_0"] <= bounds["_1"])
        comparisons = []
        for key, op in (("_0", ">="), ("_1", "<=")):
            if key in bounds:
                comparisons.append(column + op + "%s")
                params.append(bounds[key])
        return "(" + " AND ".join(comparisons) + ")"

    colors = color_match(positive) if positive and not negative and not search["any"] else None
    if db is not None and not colors and (positive or negative):
        matches, allowed = people_scope(db, positive, negative, search["any"], search.get("candidates"), evidence)
    else:
        matches, allowed = [], []
    if search["include"]:
        join = " OR " if search["any"] else " AND "
        items = [clause for row in include if (clause := rule(row))]
        if backgrounds:
            params.append(sorted(backgrounds))
            # All active versions of every requested mark must agree on
            # presence. Multiple equal heads cannot prove two different tags.
            distinct = "AND count(DISTINCT field)=%s" if len(backgrounds) > 1 else ""
            if distinct:
                params.append(len(backgrounds))
            items.append(f"""g.photo IN (
                SELECT photo FROM public.rating_events WHERE active AND field=ANY(%s::text[])
                GROUP BY photo HAVING {ACTIVE_VALUES}=2 {distinct})""")
        if colors:
            clause, values = colors
            items.append(clause)
            params.extend(values)
        elif positive:
            items.append("g.revision=ANY(%s::bigint[])")
            params.append(matches)
        clauses.append("(" + join.join(items) + ")")
    if negative:
        clauses.append("g.revision=ANY(%s::bigint[])")
        params.append(allowed)
    clauses.extend("NOT " + rule(row) for row in exclude)
    if has_exclusions and joins and (mode != RATING_CONFLICT or any(
            "stars" in r for r in search["include"] + search["exclude"])):
        clauses.append(EXCLUDED)
    if unrated:
        joins = STARS
    if scene:
        joins += SCENE
    return joins, " AND ".join(clauses), params


def sync(db, device, payload):
    """Bound the wire size and replay by immutable ID after a lost reply."""
    db.execute("SELECT pg_advisory_xact_lock(260056)")
    edits = payload.get("edits", [])
    require(isinstance(edits, list) and len(edits) <= 64)
    after = 0
    if "cursor" in payload:
        identifier(payload["cursor"])
        row = db.execute("SELECT seq FROM public.saved_views WHERE id=%s", (payload["cursor"],)).fetchone()
        if not row:
            return dict(reset=True, rows=[], complete=False)
        after = row[0]
    try:
        for edit in edits:
            save(db, edit, native=True)
    except (KeyError, TypeError, OverflowError) as error:
        raise ValueError("Invalid saved view") from error
    capabilities = supported(payload.get("personColors") is True, payload.get("sceneMarks") is True,
                             payload.get("personPoses") is True)
    rows = db.execute(f"""
        SELECT seq,data FROM public.saved_views WHERE seq>%s AND {SUPPORTED} ORDER BY seq LIMIT 65
    """, (after, *capabilities)).fetchall()
    result = []
    for seq, data in rows[:64]:
        if "photo" in data and not visible(db, data["photo"]):
            data.pop("photo")
            data["hidden"] = True
        result.append(dict(seq=seq, view=data))
    return dict(reset=False, rows=result, complete=len(rows) <= 64)
