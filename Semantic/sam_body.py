"""Single-box SAM 3D Body ViT-H inference. Ordinary v4 returns only relative guidance.

The 13 guide points have no visibility/confidence. Never insert them into the
detector observations. Extra surface tensors stay local to a selected request.
"""
import math
from statistics import median

import numpy as np

PROFILE = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"
MODEL = "sam-3d-body-vith-body.onnx"
CHECKSUM = "c13492cf96932c6fab67bdab3ce9a983f81743e270ba1adae128d7ff4dff4378"
LICENSE = "b3a5a0e2d973ab80e6610ccf1cffc40756050d0ace3cd4fec879b3ec290b2e9b"
# facebookresearch/sam-3d-body, metadata/mhr70.py. Wrists live in hand groups.
MHR = dict(nose=0, leftShoulder=5, rightShoulder=6, leftElbow=7, rightElbow=8,
           leftWrist=62, rightWrist=41, leftHip=9, rightHip=10, leftKnee=11,
           rightKnee=12, leftAnkle=13, rightAnkle=14)
OUTPUTS = ["keypoints_2d", "keypoints_3d", "cam_t"]


def checked_focal35(value):
    # Reject bool, non-finite numbers and invalid EXIF values, including zero (unknown).
    if type(value) not in (int, float) or not 1 <= value <= 65535:
        raise ValueError("expected a 35 mm equivalent focal length in 1..65535 mm")
    return value


def focal_pixels(w, h, focal35=None):
    # The model consumes upright frame coordinates, not the 512 px crop.
    diagonal = math.hypot(w, h)
    return diagonal if focal35 is None else diagonal * checked_focal35(focal35) / math.hypot(36, 24)


def inputs(rgb, box, *, focal35=None):
    import cv2
    h, w = rgb.shape[:2]
    x, y, right, bottom = box
    cx, cy = (x + right) / 2, (y + bottom) / 2
    size = 1.25 * max((right - x) / .75, bottom - y)
    k = 512 / size
    affine = np.array([[k, 0, 256 - k*cx], [0, k, 256 - k*cy]], np.float32)
    crop = cv2.warpAffine(rgb, affine, (512, 512))
    f = focal_pixels(w, h, focal35)
    return dict(image=np.ascontiguousarray(crop.transpose(2, 0, 1)[None], np.float32) / 255,
                bbox_center=np.array([[cx, cy]], np.float32),
                bbox_scale=np.array([[size, size]], np.float32),
                affine=affine[None], image_size=np.array([[w, h]], np.float32),
                camera=np.array([[f, 0, w/2], [0, f, h/2], [0, 0, 1]], np.float32))


def head_turn(observed, projected, camera):
    """Coarse upright image direction only. No iris or attention estimate."""
    if (not np.isfinite(camera).all() or not np.isfinite(projected).all()
            or not np.isfinite(observed).all() or observed[:,2].min() < .7):
        return None
    nose, left, right = observed[:, :2]
    axis = left-right
    span = math.hypot(*axis)
    if (span < 12 or axis[0] <= 0 or abs(axis[1]) > .25*span
            or np.linalg.norm(observed[:,:2]-projected,axis=1).max() > .4*span):
        return None
    # Project the nose along the measured eye line. Require an independent
    # matching direction from the 3D ear midpoint to the tip of the nose.
    offset = (nose-(left+right)/2) @ axis / (span*span)
    forward = camera[0] - (camera[3]+camera[4])/2
    if forward[2] >= 0:
        return None
    yaw = math.atan2(forward[0], -forward[2])
    if abs(yaw) < .2 and abs(offset) < .08:
        return "center"
    if .35 <= abs(yaw) <= 1.35 and .12 <= abs(offset) <= .65 and offset*yaw > 0:
        return "left" if yaw < 0 else "right"
    return None


def estimate(outputs, size, face, *, focal35=None):
    w, h = size
    p2, p3, translation = outputs[:3]
    ids = list(MHR.values())
    camera = p3[0, ids] + translation[0]
    xy = p2[0, ids]
    if not np.isfinite(camera).all() or not np.isfinite(xy).all() or camera[:, 2].min() <= 0:
        return None
    projected = camera[:, :2] * focal_pixels(w, h, focal35) / camera[:, 2:] + [w/2, h/2]
    if np.max(abs(projected - xy)) > .5:
        return None
    # Z increases away from the lens. A single common denominator retains
    # camera rays & depth ordering but discards metric distance to the person.
    uv = xy / [w, h]
    z = camera[:, 2] / camera[[ids.index(9), ids.index(10)], 2].mean()
    if uv.min() < -3 or uv.max() > 4 or z.min() < .1 or z.max() > 6:
        return None
    turn = head_turn(face, p2[0,:3], p3[0,:5]) if face is not None else None
    return dict(zip(MHR, np.column_stack((uv, z)).tolist())), turn


def associate(observations, guides, scales, size):
    """Require mutual unique agreement, even if a competing crop got no guide."""
    w, h = size

    def agrees(joints, guide, scale):
        if not guide:
            return False
        errors = {k: math.hypot((p["x"]-guide[k][0])*w, (p["y"]-guide[k][1])*h)/scale
                  for k, p in joints.items() if p["confidence"] >= .4}
        if len(errors) < 4 or median(errors.values()) > .065:
            return False
        inliers = [k for k, error in errors.items() if error <= .10]
        return (len(inliers) >= max(4, .7*len(errors))
                and any(k.endswith(("Hip", "Shoulder")) for k in inliers))

    hits = [[j for j, joints in enumerate(observations) if agrees(joints, guide, scales[j])]
            for guide in guides]
    return [guide if hits[i] == [i] and sum(i in row for row in hits) == 1 else None
            for i, guide in enumerate(guides)]


def box_scales(boxes):
    return [max(r-l, b-t) for l, t, r, b in boxes]


def predictions(run, rgb, observations, boxes, faces, scales, *, focal35=None):
    """Keep each candidate attached to its own crop and single SAM forward pass."""
    candidates = [i for i, joints in enumerate(observations)
                  if scales[i] >= 48 and sum(p["confidence"] >= .4 for p in joints.values()) >= 4]
    # Bound single-image work. Remaining subjects keep their independent 2D detections.
    h,w = rgb.shape[:2]
    measured = [np.asarray(face)*[w,h,1] for face in faces]
    for i in sorted(candidates, key=scales.__getitem__, reverse=True)[:6]:
        face = measured[i]
        radius = 2 * np.linalg.norm(face[1,:2]-face[2,:2])
        if (np.any(face[:,:2]<0) or np.any(face[:,:2]>[w,h])
                or any(j != i and other[0,2] >= .3 and np.linalg.norm(other[0,:2]-face[0,:2]) < radius
                       for j,other in enumerate(measured))):
            face = None
        outputs = run(inputs(rgb, boxes[i], focal35=focal35))
        result = estimate(outputs, (w, h), face, focal35=focal35)
        if result:
            yield i, result[0], result[1], outputs


def refine(run, rgb, observations, boxes, faces, *, focal35=None, pending=None):
    scales = box_scales(boxes)
    guides = [None] * len(observations)
    turns = [None] * len(observations)
    for i, guide, turn, tensors in predictions(run, rgb, observations, boxes, faces, scales, focal35=focal35):
        guides[i], turns[i] = guide, turn
        if pending is not None:
            # Detach these small per-person values from any reusable model buffers.
            pending.append((i, guide, turn, [t.copy() for t in tensors]))
    accepted = associate(observations, guides, scales, (rgb.shape[1], rgb.shape[0]))
    return [(guide,turn if guide else None) for guide,turn in zip(accepted,turns)]
