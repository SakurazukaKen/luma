"""Immutable, human-authored white model versions. No photo or rating references."""
import math
import uuid

from psycopg.types.json import Jsonb


JOINTS = {"root", "centerShoulder", "centerHead"} | {
    side + joint for side in ("left", "right")
    for joint in ("Hip", "Shoulder", "Elbow", "Wrist", "Knee", "Ankle")
}


def install(db):
    # These are manual works, included in the daily public-schema archive.
    db.execute("""
        SELECT pg_advisory_xact_lock(260084);
        CREATE TABLE IF NOT EXISTS public.custom_poses(
            seq bigserial PRIMARY KEY, id uuid UNIQUE NOT NULL, data jsonb NOT NULL);
        REVOKE ALL ON public.custom_poses FROM PUBLIC
    """)


def require(ok):
    if not ok:
        raise ValueError("Invalid custom pose")


def check_geometry(points):
    def bone(a, b, length):
        require(abs(math.dist(points[a], points[b]) - length) < 1e-6)

    bone("root", "centerShoulder", .52)
    bone("centerShoulder", "centerHead", .195)
    bone("leftShoulder", "rightShoulder", .36)
    bone("leftHip", "rightHip", .21)
    for side in ("left", "right"):
        bone("centerShoulder", side+"Shoulder", .18)
        bone("root", side+"Hip", .105)
        bone(side+"Shoulder", side+"Elbow", .30)
        bone(side+"Elbow", side+"Wrist", .26)
        bone(side+"Hip", side+"Knee", .425)
        bone(side+"Knee", side+"Ankle", .42)
    # The renderer constructs the forward axis from the shoulder line and
    # torso, then the head's horizontal axis from that and the head direction.
    def cross(a, b):
        return [a[i-2]*b[i-1] - b[i-2]*a[i-1] for i in range(3)]
    def delta(a, b):
        return [x-y for x, y in zip(points[a], points[b])]
    forward = cross(delta("leftShoulder", "rightShoulder"), points["centerShoulder"])
    require(math.hypot(*forward) > 1e-6)
    require(math.hypot(*cross(forward, delta("centerHead", "centerShoulder"))) > 1e-6)


def validate(item):
    require(isinstance(item, dict) and set(item) == {"name", "id", "snapshot"})
    require(isinstance(item["id"], str) and str(uuid.UUID(item["id"])).upper() == item["id"])
    name = item["name"]
    require(isinstance(name, str) and name == name.strip() and 0 < len(name) <= 60 and name.isprintable())
    data = item["snapshot"]
    require(isinstance(data, dict) and set(data) == {"initial", "body", "sources", "manual", "mirrored", "evidence"})
    require(type(data["mirrored"]) is bool and isinstance(data["manual"], list)
            and len(data["manual"]) <= len(JOINTS) and set(data["manual"]) <= JOINTS)
    for key in ("initial", "body"):
        points = data[key]
        require(isinstance(points, dict) and set(points) == JOINTS and points["root"] == [0, 0, 0])
        for v in points.values():
            require(isinstance(v, list) and len(v) == 3 and all(type(n) in (float, int) and abs(n) <= 2 for n in v))
        check_geometry(points)
    sources = data["sources"]
    require(isinstance(sources, dict) and set(sources) == JOINTS
            and set(sources.values()) <= {"original", "demo", "inferred"})
    evidence = data["evidence"]
    require(isinstance(evidence, dict) and set(evidence) <= JOINTS)
    for row in evidence.values():
        require(isinstance(row, dict) and set(row) <= {"visibility", "confidence", "depth"})
        require(row.get("visibility", "unknown") in ("visible", "occluded", "missing", "unknown"))
        require(row.get("depth", "unknown") in ("unknown", "uncertain", "reliable"))
        if "confidence" in row:
            require(type(row["confidence"]) in (float, int) and 0 <= row["confidence"] <= 1)


def save(db, item):
    validate(item)
    db.execute("SELECT pg_advisory_xact_lock(260084)")
    db.execute("INSERT INTO public.custom_poses(id,data) VALUES (%s,%s) ON CONFLICT DO NOTHING",
               (item["id"], Jsonb(item)))
    require(db.execute("SELECT data=%s FROM public.custom_poses WHERE id=%s",
                       (Jsonb(item), item["id"])).fetchone()[0])


def page(db):
    return {"poses": [data for data, in db.execute("SELECT data FROM public.custom_poses ORDER BY seq DESC")]}


def sync(db, device, payload):
    db.execute("SELECT pg_advisory_xact_lock(260084)")
    after = 0
    if "cursor" in payload:
        require(isinstance(payload["cursor"], str))
        key = uuid.UUID(payload["cursor"])
        row = db.execute("SELECT seq FROM public.custom_poses WHERE id=%s", (key,)).fetchone()
        if not row:
            return dict(reset=True, rows=[], complete=False)
        after = row[0]
    edits = payload.get("edits", [])
    require(isinstance(edits, list) and len(edits) <= 32)
    try:
        for item in edits:
            save(db, item)
    except (TypeError, OverflowError) as error:
        raise ValueError("Invalid pose") from error
    rows = db.execute("""
        SELECT seq,data FROM public.custom_poses WHERE seq>%s ORDER BY seq LIMIT 33
    """, (after,)).fetchall()
    return dict(reset=False, rows=[dict(seq=seq, item=item) for seq, item in rows[:32]], complete=len(rows) <= 32)
