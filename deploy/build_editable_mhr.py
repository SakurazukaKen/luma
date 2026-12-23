"""Build the static LMR1 edit rig from the three public MHR v1.2.2 files.

The original LOD 1 rest shape, faces and all four nonzero weight channels
are kept verbatim. Only the bone indices change to match the editor's
degrees of freedom. No shape vectors, corrective weights or photo inputs.
"""
import argparse
from contextlib import contextmanager
import hashlib
import os
import stat
from pathlib import Path

import numpy as np


RIG_SHA256 = "ef906c95dd2de66a4f7996d512471d1a7d01d4fe1535ae2d000bcaf87294724f"

# The same three MHR 1.2.2 inputs pinned in Semantic/sam_surface.py. The
# offline builder has no dependency on the inference runtime or its weights.
ASSETS = {
    "LICENSE.txt": (11358, "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
    "rig.npz": (4517218, "58edb549bda280c0f42a991b5d7f623cf5193c95afc524b252bf0c546de276b7"),
    "lod1.npz": (692136722, "c49cbd7cb05938c9c650b8f52a267769b23eb3a901c4eba272a66336eedebef4"),
}


@contextmanager
def asset(directory, name):
    def linked(entry):
        return getattr(entry, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT

    path = directory / name
    size, expected = ASSETS[name]
    root = directory.lstat()
    entry = path.lstat()
    if (not stat.S_ISDIR(root.st_mode) or linked(root) or not stat.S_ISREG(entry.st_mode)
            or linked(entry) or entry.st_size != size):
        raise ValueError(f"invalid MHR asset: {name}")
    with path.open("rb") as f:
        opened = os.fstat(f.fileno())
        if not os.path.samestat(opened, entry):
            raise ValueError(f"changed MHR asset: {name}")
        digest = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
        if digest.hexdigest() != expected:
            raise ValueError(f"wrong MHR asset digest: {name}")
        f.seek(0)
        yield f
        after = os.fstat(f.fileno())
        if (after.st_size, after.st_mtime_ns) != (size, opened.st_mtime_ns):
            raise ValueError(f"changed MHR asset: {name}")


def markers(names, inverse):
    """Recover world-space pivots from inverse bind [t, quaternion xyzw, s]."""
    keys = ("upleg", "lowleg", "foot", "uparm", "lowarm", "wrist", "index1")
    bind = inverse[[names.index("l_" + key) for key in keys]].astype(np.float64)
    q = bind[:, 3:7]
    q /= np.linalg.norm(q, axis=1, keepdims=True)
    # Apply the conjugate orientation to the inverse translation. The
    # opposite side is its reflection in the neutral body's sagittal plane.
    v = -bind[:, :3] / bind[:, 7:]
    axis = -q[:, :3]
    world = v + 2*np.cross(axis, np.cross(axis, v) + q[:, 3:]*v)
    return np.rint(world * 10000).astype("<i4")  # cm to micrometres


def channel(name):
    """Group MHR bones that share one rotation in an editable 15-point pose."""
    if name in ("body_world", "root", "c_spine0"):
        return 0
    if name == "c_spine3":
        return 1
    if name in ("c_spine1", "c_spine2"):
        return 15 if name == "c_spine1" else 16
    if name.startswith("c_"):
        return 2
    side, bone = name.split("_", 1)
    right = int(side == "r")
    arm = 3 + 6*right
    if bone == "clavicle":
        return 1
    if bone.startswith("uparm_twist"):
        k = int(bone[len("uparm_twist")])
        return 25 + 4*right + k if k < 4 else arm
    if bone.startswith("lowarm_twist"):
        return 17 + 4*right + int(bone[len("lowarm_twist")]) - 1
    if bone.startswith("upleg"):
        return arm + 3
    if bone.startswith("lowleg"):
        return arm + 4
    if bone in ("foot", "talocrural", "subtalar", "transversetarsal", "ball"):
        return arm + 5
    if bone.startswith(("wrist", "thumb", "index", "middle", "ring", "pinky")):
        return arm + 2
    return {"uparm": arm, "lowarm": arm+1, "eye": 2, "eye_null": 2}[bone]


def build(directory):
    with asset(directory, "LICENSE.txt"):
        pass
    with asset(directory, "rig.npz") as f, np.load(f, allow_pickle=False) as rig:
        names = rig["joint_names"].tolist()
        pivots = markers(names, rig["inverse_bind_pose"])
        channels = np.array([channel(name) for name in names], dtype="u1")
    with asset(directory, "lod1.npz") as f, np.load(f, allow_pickle=False) as lod:
        xyz = lod["base_shape"].astype("<f4")
        faces = lod["faces"].astype("<u2")
        weights = lod["skin_weights"]
        if weights[:, 4:].any():
            raise ValueError("unsupported MHR weight count")
        bones = channels[lod["skin_indices"][:, :4]]
        weights = weights[:, :4].astype("<f4")
    data = b"LMR1" + b"".join(a.tobytes() for a in (pivots, xyz, faces, bones, weights))
    if hashlib.sha256(data).hexdigest() != RIG_SHA256:
        raise ValueError("unexpected LMR1 rig")
    return data


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path, help="MHR v1.2.2 asset directory")
    cli.add_argument("output", type=Path, help="new LMR1 file")
    args = cli.parse_args()
    data = build(args.directory)
    with open(args.output, "xb", opener=lambda path, flags: os.open(path, flags, 0o600)) as f:
        f.write(data)


if __name__ == "__main__":
    main()
