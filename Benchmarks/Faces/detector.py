"""Offline SCRFD-10GF and LVFace-B extraction shared by the benchmark, Mac and Windows."""
import hashlib
from pathlib import Path
import sys


FACE_PROFILE = 'face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2'
WEIGHTS = {
    'det_10g.onnx': '5838f7fe053675b1c7a08b633df49e7af5495cee0493c7dcf6697200b85b5b91',
    'LVFace-B_Glint360K.onnx': '9d834ed8e927fd35b9123b2bf97c40aad05785b1f9ecfb1c4c1f6242d38d1382',
    'SCRFD-README.md': 'b6f00e8bfc6e2354c12a4df48e13d026a816b5c70b85aacc85928b710f2c66d0',
    'LVFace-README.md': 'c684786de8d6ba0e0ac2f0754c5659f511559f686e0ce02899c0252929563795',
}
PROTOCOL = dict(version=2, profile=FACE_PROFILE, dimensions=512, weights=WEIGHTS,
                longSide=960, detector=0.5, nms=0.4, calibrated=False,
                minCosine=0.55, minGap=0.08, gallery='first clear makeup per subject')


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        while chunk := stream.read(1 << 20):
            checksum.update(chunk)
    return checksum.hexdigest()


def _verified(models, *, retain):
    # Hand ORT the exact bytes checked here. A model path can change after preflight.
    models = Path(models)
    files = {}
    for name, expected in WEIGHTS.items():
        path = models / name
        if models.is_symlink() or path.is_symlink() or not path.is_file():
            raise ValueError('Missing regular model or license: ' + name)
        if retain and name.endswith('.onnx'):
            files[name] = path.read_bytes()
            actual = hashlib.sha256(files[name]).hexdigest()
        else:
            actual = digest(path)
        if actual != expected:
            raise ValueError('Incompatible model or license: ' + name)
    return files


def verify(models):
    _verified(models, retain=False)


def load(models, backend='cpu'):
    """Verify both licenses and checkpoints and probe both networks before accepting work."""
    if backend not in ('cpu', 'mac', 'cuda'):
        raise ValueError('Unknown face backend')
    files = _verified(models, retain=True)
    import cv2
    import numpy as np
    import onnxruntime as ort

    cv2.setNumThreads(1)
    cv2.ocl.setUseOpenCL(False)
    if backend == 'cuda':
        if sys.platform == 'win32':
            from rtmpose import prepare_windows_cuda
            prepare_windows_cuda(ort)
        provider, config = 'CUDAExecutionProvider', {'use_tf32': '0'}
    else:
        provider, config = 'CPUExecutionProvider', {}

    def session(name):
        options = ort.SessionOptions()
        options.intra_op_num_threads = 2
        # det_10g declares 640-pixel outputs. Check the real 960-pixel shapes below.
        options.log_severity_level = 3
        model = ort.InferenceSession(files[name], sess_options=options, providers=[(provider, config)])
        if model.get_providers()[:1] != [provider]:
            raise RuntimeError('Required face execution provider unavailable')
        model.disable_fallback()
        return model

    detector = session('det_10g.onnx')
    side = PROTOCOL['longSide']
    _forward(detector, np.zeros((side, side, 3), np.uint8))
    encoder = session('LVFace-B_Glint360K.onnx')
    _feature(encoder, np.zeros((112, 112, 3), np.uint8))
    return detector, encoder


STRIDES = (8, 16, 32)
TEMPLATE = ((38.2946, 51.6963), (73.5318, 51.5014), (56.0252, 71.7366),
            (41.5493, 92.3655), (70.7299, 92.2041))


def _forward(detector, canvas):
    import cv2
    import numpy as np
    blob = cv2.dnn.blobFromImage(canvas, 1 / 128., mean=(127.5,) * 3, swapRB=True)
    outputs = detector.run(None, {'input.1': blob})
    shapes = [(2 * (PROTOCOL['longSide'] // stride) ** 2, channels)
              for channels in (1, 4, 10) for stride in STRIDES]
    if (len(outputs) != 9 or any(a.shape != shape or a.dtype != np.float32 or not np.isfinite(a).all()
                                 for a, shape in zip(outputs, shapes))
            or any(a.min() < 0 or a.max() > 1 for a in outputs[:3])):
        raise ValueError('Invalid SCRFD output')
    return outputs


def _feature(encoder, crop):
    import numpy as np
    rgb = np.ascontiguousarray(crop[:, :, ::-1].transpose(2, 0, 1)[None], dtype=np.float32)
    outputs = encoder.run(None, {'data': (rgb / 255. - .5) / .5})
    if len(outputs) != 1 or outputs[0].shape != (1, 512) or outputs[0].dtype != np.float32:
        raise ValueError('Invalid LVFace output')
    # Accumulate in double precision so a finite float32 descriptor cannot
    # overflow or lose its unit length when its components are squared.
    vector = outputs[0][0].astype(np.float64)
    norm = np.linalg.norm(vector)
    if not np.isfinite(norm) or norm <= 0:
        raise ValueError('Invalid LVFace descriptor')
    return (vector / norm).astype(np.float32).tolist()


def _candidates(image, detector):
    import cv2
    import numpy as np
    h, w = image.shape[:2]
    side = PROTOCOL['longSide']
    height, width = (max(1, side * n // max(h, w)) for n in (h, w))
    canvas = np.zeros((side, side, 3), np.uint8)
    canvas[:height, :width] = cv2.resize(image, (width, height))
    outputs = _forward(detector, canvas)
    # The levels are grouped by output kind. Each location has two anchors
    # at the same grid origin. Decode only the rows that reach the threshold.
    levels = []
    for level, stride in enumerate(STRIDES):
        scores = outputs[level][:, 0]
        indices = np.flatnonzero(scores >= PROTOCOL['detector'])
        y, x = np.divmod(indices // 2, side // stride)
        centers = np.column_stack((x, y)) * stride
        distances = outputs[3 + level][indices] * stride
        boxes = np.column_stack((centers - distances[:, :2], centers + distances[:, 2:]))
        offsets = outputs[6 + level][indices].reshape(-1, 5, 2) * stride
        points = centers[:, None, :] + offsets
        levels.append((boxes, points, scores[indices]))
    boxes, points, scores = (np.concatenate(parts) for parts in zip(*levels))
    scale = height / h
    return boxes / scale, points / scale, scores


def _aligned(image, points):
    """Least-squares rotation, uniform scale and translation over all five landmarks."""
    import cv2
    import numpy as np
    target = np.asarray(TEMPLATE)
    origin = points.mean(axis=0)
    x, y = (points - origin).T
    u, v = (target - target.mean(axis=0)).T
    spread = x @ x + y @ y
    if spread <= 0:
        raise ValueError('Degenerate face landmarks')
    a = (x @ u + y @ v) / spread
    b = (x @ v - y @ u) / spread
    rotation = np.array([[a, -b], [b, a]])
    shift = target.mean(axis=0) - rotation @ origin
    return cv2.warpAffine(image, np.column_stack((rotation, shift)), (112, 112))


def _select(boxes, scores, width, height, limit):
    """SCRFD uses inclusive pixel extents for NMS on the original frame."""
    import numpy as np
    left, top, right, bottom = boxes.T
    visible = ((np.maximum(0, left) < np.minimum(width, right)) &
               (np.maximum(0, top) < np.minimum(height, bottom)))
    areas = (right - left + 1) * (bottom - top + 1)
    order = np.argsort(-scores, kind='stable')
    order = order[visible[order]]
    for _ in range(limit):
        if not order.size:
            break
        i, rest = order[0], order[1:]
        yield i
        w = np.minimum(right[i], right[rest]) - np.maximum(left[i], left[rest]) + 1
        h = np.minimum(bottom[i], bottom[rest]) - np.maximum(top[i], top[rest]) + 1
        intersection = np.maximum(w, 0) * np.maximum(h, 0)
        overlap = intersection / (areas[i] + areas[rest] - intersection)
        order = rest[overlap <= PROTOCOL['nms']]


def detect(image, detector, encoder, *, limit=None):
    """Benchmark boxes are normalized (left, top, width, height)."""
    import numpy as np
    if (image.dtype != np.uint8 or image.ndim != 3 or image.shape[2] != 3
            or not all(1 <= n <= 2560 for n in image.shape[:2])):
        raise ValueError('Expected upright BGR24 frame, long side at most 2560')
    h, w = image.shape[:2]
    boxes, points, scores = _candidates(image, detector)
    detections = []
    for i in _select(boxes, scores, w, h, 64 if limit is None else min(limit, 64)):
        x0, y0, x1, y1 = (boxes[i] / [w, h, w, h]).tolist()
        detections.append(dict(box=[x0, y0, x1 - x0, y1 - y0],
                               eyes=(points[i, :2] / [w, h]).tolist(),
                               confidence=float(scores[i]),
                               vector=_feature(encoder, _aligned(image, points[i]))))
    return detections


def detect_normalized(image, detector, encoder):
    """Return at most 64 observations for one upright BGR frame, in corner coordinates."""
    faces = detect(image, detector, encoder, limit=64)
    for face in faces:
        x, y, w, h = face["box"]
        face["box"] = [max(0, x), max(0, y), min(1, x + w), min(1, y + h)]
        if any(not 0 <= coord <= 1 for eye in face["eyes"] for coord in eye):
            face["eyes"] = []
    return faces
