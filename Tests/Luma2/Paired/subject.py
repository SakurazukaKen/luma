"""Project the reviewed, neutral MHR LOD 1 in front of a synthetic 480x640 camera."""
from base64 import b64encode
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "deploy"))
from pack_pose import verified, RIG

rig = verified(Path(sys.argv[1]), RIG)
bind = list(struct.iter_unpack("<3i", rig[4:88]))
vertices = list(struct.iter_unpack("<3f", rig[88:88+18439*12]))
faces = rig[88+18439*12:88+18439*12+36874*6]
joints, guide = {}, {}


def camera(x, y, z):
    return x/3, (bind[0][1]/1e6-y)/3, 1+(bind[0][2]/1e6-z)/3


def joint(name, position):
    x, y, z = position
    u, v = .5 + x*800/480/z, .5 + y*800/640/z
    guide[name] = [u, v, z]
    joints[name] = dict(x=u, y=v, confidence=.9, visibility="visible")


for (x, y, z), label in zip(bind, ("Hip", "Knee", "Ankle", "Shoulder", "Elbow", "Wrist")):
    for sign, side in ((1, "left"), (-1, "right")):
        joint(side + label, camera(sign*x/1e6, y/1e6, z/1e6))
points = [camera(x/100, y/100, z/100) for x, y, z in vertices]
joint("nose", points[2768])
median = sorted(z for x, y, z in points)[len(points)//2]
points = [(x/median, y/median, z/median) for x, y, z in points]
xyz = b"".join(struct.pack("<3f", *p) for p in points)
print(json.dumps(dict(projection=dict(joints=joints, guide=guide), data=dict(
    format="mhr-lod1-v1", width=480, height=640, faces=b64encode(faces).decode(), vertices=b64encode(xyz).decode()))))
