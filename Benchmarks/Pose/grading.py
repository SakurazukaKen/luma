"""Frozen evaluation protocol. All 2D distances in upright thumbnail pixels."""
import math

TARGETS = dict(subject=.95, visibleJoint=.90, framing=.90, pose=.85, pitch=.80, direction=.90)
PROTOCOL = dict(version=1, targets=TARGETS, minIoU=.5, maxJointError=.05,
                visionRevision=1, minConfidence=.3, longEdge=960)
JOINTS = {s + j for s in ("left", "right") for j in ("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle")}
SLICES = ("solo", "group", "back", "cropped", "occluded", "clearFull")
CHECKS = ("projection", "leftRight", "depth", "completion", "groupPosition")
LIMBS = ("leftArm", "rightArm", "leftLeg", "rightLeg")


def iou(a, b):
    x, y, w, h = a
    u, v, s, t = b
    area = max(0, min(x + w, u + s) - max(x, u)) * max(0, min(y + h, v + t) - max(y, v))
    return area / (w * h + s * t - area)


def matched(subjects, people):
    pairs = sorted((iou(a["box"], b["box"]), i, j) for i, a in enumerate(subjects)
                   for j, b in enumerate(people))
    results = {}
    for overlap, i, j in reversed(pairs):
        if overlap >= PROTOCOL["minIoU"] and i not in results and j not in results.values():
            results[i] = j
    return results


def predict(person):
    points = person.get("points", {})
    sides = ("left", "right")
    framing = posture = None
    if any(s + "Ankle" in points for s in sides):
        framing = "full"
    elif any(s + j in points for s in sides for j in ("Hip", "Knee")):
        framing = "half"
    elif "nose" in points and any(s + "Shoulder" in points for s in sides):
        framing = "close"
    for s in sides:
        shoulder, wrist, hip, knee, ankle = (points.get(s + j) for j in
            ("Shoulder", "Wrist", "Hip", "Knee", "Ankle"))
        if wrist and shoulder and wrist[1] < shoulder[1]:
            return framing, "raised"
        if hip and knee and ankle:
            if abs(knee[0] - hip[0]) > abs(knee[1] - hip[1]) and ankle[1] > knee[1]:
                posture = "seated"
            elif posture is None and ankle[1] > knee[1] > hip[1]:
                posture = "upright"
    return framing, posture


def summary(events):
    scores = {}
    for name in (*TARGETS, *CHECKS):
        values = events.get(name, [])
        n = len(values)
        hits = sum(v is True for v, _ in values)
        unknown = sum(v is None for v, _ in values)
        rate = hits / n if n else None
        gap = round(100 * (rate - TARGETS[name]), 3) if n and name in TARGETS else None
        scores[name] = dict(correct=[hits, n], coverage=[n - unknown, n], unknown=[unknown, n],
                            failure=[n - hits, n], sessions=len({s for _, s in values}),
                            rate=rate, gapPoints=gap)
    return scores


def grade(rows, photos, frames, checks):
    buckets = {tag:{} for tag in ("all", *SLICES)}
    failures = []
    for row in rows:
        path = row["path"]
        photo, frame = photos[path], frames[path]
        subjects = photo["subjects"]
        people = frame["people"]
        pairs = matched(subjects, people)
        group = len(subjects) > 1
        tags = ["group" if group else "solo"] if subjects else []
        index = None

        def add(name, value, detail=None):
            for key in ["all", *tags]:
                buckets[key].setdefault(name, []).append((value, row["session"]))
            if value is not True:
                failures.append(dict(path=path, subject=index, metric=name, detail=detail,
                                     reason="unknown" if value is None else "wrong"))

        if photo["pitch"] is not None:
            tags.extend(key for key in ("back", "cropped", "occluded") if any(s[key] for s in subjects))
            if any(s["clear"] and s["framing"] == "full" for s in subjects):
                tags.append("clearFull")
            estimate = frame.get("pitch")
            add("pitch", estimate and estimate == photo["pitch"])
        for index, subject in enumerate(subjects):
            tags = ["group" if group else "solo"]
            tags.extend(k for k in ("back", "cropped", "occluded") if subject[k])
            full = subject["clear"] and subject["framing"] == "full"
            if full:
                tags.append("clearFull")
            person = people[pairs[index]] if index in pairs else {}
            if subject["clear"]:
                add("subject", True if person else None)
            for joint, truth in subject["visible"].items():
                point = person.get("points", {}).get(joint)
                limit = PROTOCOL["maxJointError"] * subject["box"][3]
                add("visibleJoint", None if point is None else math.dist(point, truth) <= limit, joint)
            prediction = predict(person)
            for label, value in zip(("framing", "pose"), prediction):
                if subject[label] is not None:
                    add(label, None if value is None else value == subject[label])
            check = checks.get(person.get("render"), {})
            if full:
                limbs = [check.get(side) for side in LIMBS]
                add("direction", False if False in limbs else None if None in limbs else True)
            for key in CHECKS:
                if key == "groupPosition" and not group:
                    continue
                if key == "completion" and not (subject["occluded"] or subject["cropped"]):
                    continue
                add(key, check.get(key))
        for j in set(range(len(people))) - set(pairs.values()):
            failures.append(dict(path=path, detection=j, reason="unmatched"))
    return dict(metrics=summary(buckets.pop("all")), failures=failures,
                slices={key:summary(values) for key, values in buckets.items()})


def validate(photo, size):
    if (photo["size"] != size or photo["pitch"] not in (None, "up", "down", "level")
            or not isinstance(photo["subjects"], list)):
        raise ValueError("Invalid photo labels")
    for person in photo["subjects"]:
        if (any(type(person[k]) is not bool for k in ("clear", "cropped", "back", "occluded"))
                or person["framing"] not in (None, "full", "half", "close")
                or person["pose"] not in (None, "raised", "seated", "upright")
                or not person["visible"].keys() <= JOINTS):
            raise ValueError("Invalid subject labels")
        width, height = size
        x, y, w, h = person["box"]
        for coords in [person["box"], *person["visible"].values()]:
            if any(type(c) not in (int, float) or not math.isfinite(c) for c in coords):
                raise ValueError("Non-numeric coordinate")
        if not (0 <= x < x + w <= width and 0 <= y < y + h <= height):
            raise ValueError("Invalid box")
        if any(not (0 <= u <= width and 0 <= v <= height) for u, v in person["visible"].values()):
            raise ValueError("Invalid visible joint")
