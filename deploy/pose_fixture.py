import uuid


def custom_pose():
    points = dict(root=[0, 0, 0], centerShoulder=[0, .52, 0], centerHead=[0, .715, 0])
    for side, sign in (("left", 1), ("right", -1)):
        points.update({side + key: [x * sign, y, 0] for key, x, y in [
            ("Shoulder", .18, .52), ("Elbow", .48, .52), ("Wrist", .74, .52),
            ("Hip", .105, 0), ("Knee", .105, -.425), ("Ankle", .105, -.845)]})
    sources = dict.fromkeys(points, "original")
    sources["leftWrist"] = "inferred"
    return dict(id=str(uuid.uuid4()).upper(), name="抬手", snapshot=dict(
        initial=points, body=dict(points, leftWrist=[.48, .78, 0]), sources=sources,
        manual=["leftWrist"], mirrored=False, evidence={"leftWrist": {"visibility": "missing"}}))
