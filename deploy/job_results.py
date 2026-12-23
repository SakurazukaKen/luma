"""Wire formats for server-owned task profiles. No paths or executable code."""
import base64
import json

from query_cpu import PROFILE, REVISION, VECTOR, GEMMA_PROFILE, VECTORS


# Earlier Base installations use unversioned inputs and delta tables.
# A new checkpoint never inherits their reviewed copies or tombstones.
# A release that replaces Gemma pins the previous (wire profile, SQL suffix)
# here, independently of the one accepted for work. Never infer this from a
# backup or a request. The first release has no Gemma predecessor.
GEMMA_PREDECESSOR: tuple[str, str] | None = None


def previous_gemma():
    if GEMMA_PREDECESSOR:
        profile, revision = GEMMA_PREDECESSOR
        if (profile == GEMMA_PROFILE or not profile.startswith("semantic/EmbeddingGemma")
                or revision == REVISION or not revision.isidentifier() or not revision.isascii()):
            raise RuntimeError("Gemma releases require distinct profiles and index namespaces")
    return GEMMA_PREDECESSOR


SEMANTIC_REVISIONS = {GEMMA_PROFILE: REVISION}
SEMANTIC_TABLES = {p: f"luma_ai.inputs_{r}" for p, r in SEMANTIC_REVISIONS.items()}
SEMANTIC_DELTAS = {p: f"luma_ai.delta_{r}" for p, r in SEMANTIC_REVISIONS.items()}
SEMANTIC_INPUTS = SEMANTIC_TABLES[PROFILE]
SEMANTIC_DELTA = SEMANTIC_DELTAS[PROFILE]
POSE_PROFILE = "pose/Vision-body1-sRGB2560-v1"
POSE_V2 = "pose/Vision-body1-padded-sRGB2560-v2"
POSE_V3 = "pose/YOLOX-tiny-RTMPose-m-RGB2560-v3"
POSE_V4 = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"
CUDA_POSES = (POSE_V3, POSE_V4)
POSE_PROFILES = (POSE_PROFILE, POSE_V2, *CUDA_POSES)
# Missing capability lists and all pre-SAM pose versions retain their old contract.
POSE_FORMATS = ("jpg", "jpeg", "png")
WORKER_FORMATS = (*POSE_FORMATS, "tif", "tiff")
FACE_PROFILE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
PROFILES = {"gemma": GEMMA_PROFILE, "pose": POSE_PROFILE, "face": FACE_PROFILE}
# Trusted identifiers only. Never use a client-supplied string as a column.
RESULT = {**dict.fromkeys(SEMANTIC_TABLES, "vector"), **dict.fromkeys(POSE_PROFILES, "pose"),
          FACE_PROFILE: "faces"}


JOINTS = {"root", "nose"} | {
    side + joint for side in ("left", "right")
    for joint in ("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle")
}


def validate_guide(guide):
    # Relative camera rays can lie outside a crop. They have no confidence,
    # visibility, root, face record, physical scale or additional payload.
    if not isinstance(guide, dict) or guide.keys() != JOINTS - {"root"}:
        raise ValueError
    for value in guide.values():
        if (not isinstance(value, list) or len(value) != 3
                or any(type(n) not in (int, float) for n in value)
                or not (-3 <= value[0] <= 4 and -3 <= value[1] <= 4 and .1 <= value[2] <= 6)):
            raise ValueError
    if abs(guide["leftHip"][2] + guide["rightHip"][2] - 2) > 1e-5:
        raise ValueError


def validate_frame(data, field):
    """Pose and face observations both use the upright sRGB2560 pixels."""
    if not isinstance(data, dict) or data.keys() != {"width", "height", "digest", field}:
        raise ValueError
    for size in (data["width"], data["height"]):
        if type(size) != int or not 1 <= size <= 2560:
            raise ValueError
    digest = data["digest"]
    if not isinstance(digest, str) or len(digest) != 44:
        raise ValueError
    raw = base64.b64decode(digest, validate=True)
    if len(raw) != 32 or base64.b64encode(raw).decode() != digest:
        raise ValueError
    rows = data[field]
    if not isinstance(rows, list) or len(rows) > 64:
        raise ValueError
    return rows


def validate_faces(faces):
    """A descriptor is an observation, never an identity or an annotation."""
    def normalized(point, size):
        return (isinstance(point, list) and len(point) == size
                and all(type(x) in (int, float) and 0 <= x <= 1 for x in point))

    for row in validate_frame(faces, "detections"):
        if not isinstance(row, dict) or row.keys() != {"box", "eyes", "confidence", "vector"}:
            raise ValueError
        box, eyes, score, vector = row["box"], row["eyes"], row["confidence"], row["vector"]
        if (not normalized(box, 4) or box[0] >= box[2] or box[1] >= box[3]
                or not isinstance(eyes, list) or len(eyes) not in (0, 2)
                or not all(normalized(eye, 2) for eye in eyes)
                or type(score) not in (int, float) or not 0 <= score <= 1
                or not isinstance(vector, list) or len(vector) != 512
                or any(type(x) not in (int, float) or not -1 <= x <= 1 for x in vector)
                or not .999 < sum(x*x for x in vector) < 1.001):
            raise ValueError
    return faces


def validate_pose(pose, profile=POSE_PROFILE):
    """Only upright pixel identity and normalized body observations, including no detections."""
    bodies = validate_frame(pose, "bodies")
    for body in bodies:
        if not isinstance(body, dict) or "joints" not in body:
            raise ValueError
        if profile == POSE_V4 and body.keys() in ({"joints", "guide"}, {"joints", "guide", "turn"}):
            validate_guide(body["guide"])
        elif body.keys() != {"joints"}:
            raise ValueError
        joints = body["joints"]
        if not isinstance(joints, dict) or not joints or not joints.keys() <= JOINTS:
            raise ValueError
        if profile in CUDA_POSES and "root" in joints:
            raise ValueError
        for point in joints.values():
            fields = {"x", "y", "confidence", "visibility"}
            if not isinstance(point, dict):
                raise ValueError
            if profile == POSE_V4 and point.keys() == fields | {"rawScore"}:
                if (type(point["rawScore"]) not in (int, float) or not 1 < point["rawScore"] < float("inf")
                        or point["confidence"] != 1):
                    raise ValueError
            elif point.keys() != fields:
                raise ValueError
            for n in (point["x"], point["y"], point["confidence"]):
                if type(n) not in (int, float) or not 0 <= n <= 1:
                    raise ValueError
            confidence = point["confidence"]
            if confidence == 0 or point["visibility"] != ("visible" if confidence >= .7 else "unknown"):
                raise ValueError
        if "turn" in body and (body["turn"] not in ("left", "right", "center") or
                               joints.get("nose", {}).get("visibility") != "visible"):
            raise ValueError
        if profile == POSE_V4:
            if any(p["confidence"] < .3 for p in joints.values()):
                raise ValueError
            # No guide-only people or synthetic torso anchors. A guide
            # requires stronger independent support than a plain 2D result.
            guided = "guide" in body
            anchors = [k for k,p in joints.items() if not guided or p["confidence"] >= .4]
            if len(anchors) < (4 if guided else 3) or not any(k.endswith(("Hip","Shoulder")) for k in anchors):
                raise ValueError
    return pose


def encode(payload):
    if payload.get("profile") == FACE_PROFILE:
        if payload.keys() != {"profile", "lease", "faces"}:
            raise ValueError
        faces = validate_faces(payload["faces"])
        return json.dumps(faces, allow_nan=False, separators=(",", ":"), sort_keys=True).encode()
    if payload.get("profile") in POSE_PROFILES:
        if payload.keys() != {"profile", "lease", "pose"}:
            raise ValueError
        pose = validate_pose(payload["pose"], payload["profile"])
        return json.dumps(pose, allow_nan=False, separators=(",", ":"), sort_keys=True).encode()
    if payload.keys() != {"profile", "lease", "vector"}:
        raise ValueError
    return decode_vector(payload.get("profile"), payload["vector"])


def decode_vector(profile, value):
    if not isinstance(profile, str) or profile not in VECTORS:
        raise ValueError
    layout = VECTORS[profile]
    if not isinstance(value, (str, bytes)) or len(value) != (layout.size + 2) // 3 * 4:
        raise ValueError
    vector = base64.b64decode(value, validate=True)
    if len(vector) != layout.size:
        raise ValueError
    norm = sum(x*x for x in layout.unpack(vector))
    if not 0.999 <= norm <= 1.001:
        raise ValueError
    return vector


def policy_profile(profile):
    # Each optional model has no bulk enrollment or independent schedule.
    return POSE_PROFILE if profile in POSE_PROFILES else profile
