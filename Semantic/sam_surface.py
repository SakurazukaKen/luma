"""Opt-in, ephemeral MHR surface. Never attach these tensors to the v4 pose."""
import base64
from contextlib import contextmanager
import hashlib
import json
import math
import os
import stat

import numpy as np

import sam_body


def valid_guide(value):
    if not isinstance(value, dict) or value.keys() != sam_body.MHR.keys():
        return False
    for ray in value.values():
        if (not isinstance(ray, list) or len(ray) != 3 or any(type(v) not in (float, int) for v in ray)
                or not (-3 <= ray[0] <= 4 and -3 <= ray[1] <= 4 and .1 <= ray[2] <= 6)):
            return False
    return abs(value["leftHip"][2] + value["rightHip"][2] - 2) <= 1e-5


def _request(stream):
    """Reject ambiguous/malformed input without consuming the PNG or falling back to pose."""
    def unique(items):
        result = dict(items)
        if len(result) != len(items):
            raise ValueError("duplicate field")
        return result

    line = stream.readline(8193)
    if len(line) > 8192 or not line.endswith(b"\n"):
        return None
    try:
        record = json.loads(line.decode("utf-8"), object_pairs_hook=unique)
    except (ValueError, RecursionError):
        return None
    return record if isinstance(record, dict) and valid_guide(record.get("guide")) else None


def read_request(stream):
    record = _request(stream)
    return record["guide"] if record and record.keys() == {"guide"} else None


def read_photo_choice(stream):
    """Only the Mac photo session permits a tagged, non-final choice."""
    from uuid import UUID
    record = _request(stream)
    if record:
        if record.keys() == {"guide"}:
            return record["guide"], None
        token = record.get("more")
        if (record.keys() == {"guide", "more"} and type(token) is str
                and str(UUID(token)).upper() == token):
            return record["guide"], token
    return None


def select(target, observations, scales, size, predictions):
    """Match all current rays, then demand mutual uniqueness on both projections.

    Candidate order, the largest box and a single anchor are never identity.
    Retain additional decoder tensors only for the one matching projection.
    """
    if not valid_guide(target):
        return None
    guides = [None] * len(observations)
    found = None
    for index, guide, _, tensors in predictions:
        if not 0 <= index < len(guides) or guides[index] is not None or not valid_guide(guide):
            return None
        guides[index] = guide
        if all(abs(x-y) <= 1e-5 for name in sam_body.MHR for x, y in zip(target[name], guide[name])):
            if found is not None:
                return None
            found = index, tensors
    if found is None:
        return None
    index, tensors = found
    if sam_body.associate(observations, guides, scales, size)[index] is None:
        return None
    guides[index] = target
    return tensors if sam_body.associate(observations, guides, scales, size)[index] else None


# These are outputs of the *last* body refinement in the pinned SAM ONNX.
# The existing graph uses only 468 vertex samples for its 70 landmarks.
OUTPUTS = sam_body.OUTPUTS + ["slice_477", "index_put_228", "relu_26", "index_put_229"]
_SHAPES = [(1, 70, 2), (1, 70, 3), (1, 3), (1, 45), (1, 127, 8), (1, 3000), (1, 468, 3)]
_ASSETS = {
    "LICENSE.txt": (11358, "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
    "rig.npz": (4517218, "58edb549bda280c0f42a991b5d7f623cf5193c95afc524b252bf0c546de276b7"),
    "lod1.npz": (692136722, "c49cbd7cb05938c9c650b8f52a267769b23eb3a901c4eba272a66336eedebef4"),
}
_FACES = "f2ac1f031a34dc4fd475b5d735904a65c2cd1b76a37c77ff2c44cb77597a5c36"


@contextmanager
def _asset(root, name):
    """Hash before parsing, using the same open file throughout. Reject links and junctions."""
    path = root / name
    size, expected = _ASSETS[name]
    folder = root.lstat()
    if (not stat.S_ISDIR(folder.st_mode)
            or getattr(folder, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
        raise ValueError("invalid MHR asset path")
    entry = path.lstat()
    if (not stat.S_ISREG(entry.st_mode) or entry.st_size != size
            or getattr(entry, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
        raise ValueError("invalid MHR asset path")
    with path.open("rb") as f:
        opened = os.fstat(f.fileno())
        if not os.path.samestat(opened, entry):
            raise ValueError("changed MHR asset")
        sha = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024*1024), b""):
            sha.update(chunk)
        if sha.hexdigest() != expected:
            raise ValueError("wrong MHR asset digest")
        f.seek(0)
        yield f
        after = os.fstat(f.fileno())
        if (after.st_size, after.st_mtime_ns) != (size, opened.st_mtime_ns):
            raise ValueError("changed MHR asset")


def encode_vertices(points):
    """One positive scale for the entire camera space, preserving every projection ray."""
    if points.shape != (18439, 3) or not np.isfinite(points).all() or points[:, 2].min() <= 0:
        raise ValueError("invalid MHR vertices")
    scaled = np.ascontiguousarray(points / np.median(points[:, 2]), dtype="<f4")
    if scaled[:, 2].min() <= 0 or not np.isfinite(scaled).all() or np.abs(scaled).max() > 16:
        raise ValueError("invalid relative depth")
    return base64.b64encode(scaled).decode("ascii")


def _basis(state):
    # MHR joint state is [translation, quaternion xyzw, uniform scale].
    q = state[:, 3:7].astype(np.float64)
    x, y, z, w = (q / np.linalg.norm(q, axis=1, keepdims=True)).T
    rows = [1-2*(y*y+z*z), 2*(x*y-w*z), 2*(x*z+w*y),
            2*(x*y+w*z), 1-2*(x*x+z*z), 2*(y*z-w*x),
            2*(x*z-w*y), 2*(y*z+w*x), 1-2*(x*x+y*y)]
    return np.stack(rows, axis=1).reshape(-1, 3, 3) * state[:, 7, None, None]


_REST = "unsqueeze_145_fp16"
_VERTICES = "G____import___main_____lite_map_verts_fp16"
_JOINTS = "G____import___main_____lite_map_joints_fp16"


def _bindings(graph):
    from onnx import numpy_helper
    return {v.name: numpy_helper.to_array(v).copy() for v in graph.initializer if v.name in (_REST, _VERTICES, _JOINTS)}


def photo_decoder(root, graph):
    # Retain just the three small tables from the already verified SAM graph.
    # Load and verify the much larger MHR assets only once a choice is accepted.
    arrays = _bindings(graph)

    def decode(tensors, width, height, *, focal35):
        decoder = _Decoder(root)
        decoder.bind(arrays)
        return decoder(tensors, width, height, focal35=focal35)
    return decode


class _Decoder:
    """Only static, verified model data survives an invocation."""
    def __init__(self, root):
        with _asset(root, "LICENSE.txt"):
            pass
        with _asset(root, "rig.npz") as f, np.load(f, allow_pickle=False) as rig:
            self.inverse = rig["inverse_bind_pose"]
        with _asset(root, "lod1.npz") as f, np.load(f, allow_pickle=False) as lod:
            faces = lod["faces"].astype("<u2").tobytes()
            if hashlib.sha256(faces).hexdigest() != _FACES:
                raise ValueError("wrong MHR topology")
            self.faces = base64.b64encode(faces).decode("ascii")
            self.rest = lod["base_shape"]
            self.shapes = lod["shape_vectors"][:45].copy()
            self.correctives = lod["corrective_blendshapes"]
            self.weights = lod["skin_weights"]
            self.joints = lod["skin_indices"]

    def bind(self, arrays):
        # The lite rest vertices were rounded to FP16 during export. Never choose
        # the nearest vertex of an arbitrary body or silently accept another LOD.
        table = {tuple(p): i for i, p in enumerate(self.rest.astype(np.float16))}
        self.ids = np.array([table[tuple(p)] for p in arrays[_REST][0]])
        if len(np.unique(self.ids)) != 468:
            raise ValueError("incompatible MHR rest shape")
        self.map_vertices = arrays[_VERTICES].astype(np.float32)
        self.map_joints = arrays[_JOINTS].astype(np.float32)

    def deform(self, shape, state, activation):
        rest = self.rest + np.tensordot(shape, self.shapes, axes=1)
        rest += np.tensordot(activation, self.correctives, axes=1)
        # Compose the predicted joints with the inverse bind transforms before
        # blending. Keep the per-joint scale learned for this specific pose.
        basis = _basis(state)
        linear = basis @ _basis(self.inverse)
        move = state[:, :3] + np.einsum("nij,nj->ni", basis, self.inverse[:, :3])
        body = np.zeros_like(rest, dtype=np.float64)
        for indices, weights in zip(self.joints.T, self.weights.T):
            rows = np.flatnonzero(weights > 1e-5)
            j = indices[rows]
            posed = np.einsum("nij,nj->ni", linear[j], rest[rows]) + move[j]
            body[rows] += posed * weights[rows, None]
        return body

    def __call__(self, outputs, width, height, *, focal35=None):
        if (not all(type(n) is int and 1 <= n <= 2560 for n in (width, height))
                or len(outputs) != len(_SHAPES)
                or any(not isinstance(t, np.ndarray) or t.shape != shape or t.dtype.kind != "f"
                       or not np.isfinite(t).all() for t, shape in zip(outputs, _SHAPES))):
            return None
        try:
            with np.errstate(invalid="raise", divide="raise", over="raise"):
                return self._project([t[0] for t in outputs], width, height, focal35)
        except (FloatingPointError, ValueError):
            return None

    def _project(self, tensors, w, h, focal35):
        image, xyz, trans, shape, state, activation, sampled = tensors
        focal = sam_body.focal_pixels(w, h, focal35)
        ids = list(sam_body.MHR.values())

        def project(points):
            camera = points[ids] + trans
            if camera[:, 2].min() <= 0:
                raise ValueError("MHR projection behind camera")
            pixels = camera[:, :2] * focal / camera[:, 2:] + [w/2, h/2]
            return np.linalg.norm(pixels - image[ids], axis=1)

        if state[:, 7].min() <= 0 or project(xyz).max() > .75:
            return None
        body = self.deform(shape, state, activation)
        # Decoder consistency limits in millimetres, not photo pose accuracy.
        residual = np.linalg.norm(body[self.ids] - sampled, axis=1) * 10
        if residual.max() > 6 or residual.mean() > 1:
            return None
        # Centimetres, Y up / Z toward camera -> metres, Y down / Z away.
        flip = np.array([.01, -.01, -.01])
        points = self.map_vertices @ body[self.ids] + self.map_joints @ state[:, :3]
        # Keep the original frame-relative tolerance even for a telephoto lens.
        error = project(points * flip) / math.hypot(w, h)
        if error.max() >= .007 or error.mean() >= .002:
            return None
        return dict(format="mhr-lod1-v1", width=w, height=h,
                    vertices=encode_vertices(body * flip + trans), faces=self.faces)


def prepare(weights, root, *, metal):
    """The pinned Metal extractor accepts intermediate names. ORT needs explicit outputs."""
    if hashlib.sha256(weights).hexdigest() != sam_body.CHECKSUM:
        raise ValueError("unsupported SAM export")
    import onnx
    decoder = _Decoder(root)
    model = onnx.load_model_from_string(weights)
    decoder.bind(_bindings(model.graph))
    if not metal:
        values = {v.name: v for v in model.graph.value_info}
        for name in OUTPUTS[3:]:
            model.graph.output.append(values[name])
        weights = model.SerializeToString()
    return weights, decoder
