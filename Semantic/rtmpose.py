"""Offline YOLOX Tiny + RTMPose-m. No model fetching or photo paths."""
import argparse
import base64
from functools import partial
import hashlib
import io
import json
import math
import os
from pathlib import Path
import sys

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))

PROFILE = "pose/YOLOX-tiny-RTMPose-m-RGB2560-v3"
WEIGHTS = {
    "yolox.onnx": "ceb11c07298f95c50d7c5abeb906d03340c85f23aa79e3e66966e7fb6c307250",
    "rtmpose-m.onnx": "5c0a4bf67953e6d2ac43ce15e77dc9d5d354ae18430a47d2c5963a7bc5683e3c",
}
NAMES = ["nose", None, None, None, None] + [
    side + joint for joint in ("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle")
    for side in ("left", "right")
]


def observations(points, *, retain_peak=False):
    if len(points) != len(NAMES):
        raise ValueError("expected COCO-17")
    joints = {}
    for name, (x, y, score) in zip(NAMES, points):
        if (not name or not 0 <= x <= 1 or not 0 <= y <= 1 or not math.isfinite(score)
                or score < .3 or (score > 1 and not retain_peak)):
            continue
        point = dict(x=x, y=y, confidence=min(1., score), visibility="visible" if score >= .7 else "unknown")
        # SimCC peaks are not probabilities. Preserve the original value on
        # saturation without changing the v1–v3 evidence or visibility rules.
        if score > 1:
            point["rawScore"] = score
        joints[name] = point
    return joints


def session(runtime, weights, cuda, *, metal=False, trace=None):
    options = runtime.SessionOptions()
    options.intra_op_num_threads = 2
    if trace:
        options.enable_profiling = True
        options.profile_file_prefix = str(trace)
    if metal:
        provider = "CoreMLExecutionProvider"
        # A dynamic batch dimension can compile successfully but fail on the GPU.
        options.add_free_dimension_override_by_name("batch", 1)
        options.graph_optimization_level = runtime.GraphOptimizationLevel.ORT_ENABLE_BASIC
        config = dict(MLComputeUnits="CPUAndGPU", ModelFormat="MLProgram", RequireStaticInputShapes="1")
        if trace:
            config["ProfileComputePlan"] = "1"
    elif cuda:
        provider, config = "CUDAExecutionProvider", {"use_tf32": "0"}
    else:
        provider, config = "CPUExecutionProvider", {}
    model = runtime.InferenceSession(weights, sess_options=options, providers=[(provider, config)])
    if model.get_providers()[0] != provider:
        raise RuntimeError("required ONNX execution provider unavailable")
    model.disable_fallback()
    return model


def verified(directory, name, digest):
    path = directory / name
    if path.is_symlink() or not path.is_file():
        raise ValueError("missing regular model file")
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("wrong model digest")
    return data


_dlls = {}


def prepare_windows_cuda(runtime):
    # cuDNN loads its engine DLLs on first Conv, after ORT's preload returns.
    # Keep the directory handles alive. Only this process sees these paths.
    vendor = Path(runtime.__file__).resolve().parent.parent / "nvidia"
    for component in ("cuda_runtime", "cublas", "cudnn", "cuda_nvrtc", "cufft", "curand", "nvjitlink"):
        path = vendor / component / "bin"
        if path not in _dlls and path.is_dir() and path.resolve() == path:
            _dlls[path] = os.add_dll_directory(str(path))
            os.environ["PATH"] = str(path) + os.pathsep + os.environ.get("PATH", "")
    runtime.preload_dlls(directory="")


_NO_GUIDE = object()


def load(directory, cuda=False, *, metal=False, sam=False, surface=False, trace=None, photo=False):
    if photo and (not metal or not sam or surface or trace is not None):
        raise ValueError("a photo session requires untraced Metal SAM inference")
    if surface and (not sam or trace is not None):
        raise ValueError("surface requires untraced SAM inference")
    import cv2
    import numpy as np
    import onnxruntime as ort
    if cuda and metal:
        raise ValueError("select one execution device")
    if cuda and sys.platform == "win32":
        prepare_windows_cuda(ort)
    sessions = []

    def start(name, weights):
        model = session(ort, weights, cuda, metal=metal,
                        trace=trace / name if trace else None)
        if trace:
            sessions.append(model)
        return model

    detector, estimator = (start(name, verified(directory, name, digest)) for name, digest in WEIGHTS.items())
    if sam:
        import sam_body
        verified(directory, "LICENSE-SAM.txt", sam_body.LICENSE)
        weights = verified(directory, sam_body.MODEL, sam_body.CHECKSUM)
        outputs = sam_body.OUTPUTS
        if surface:
            import sam_surface
            weights, decode = sam_surface.prepare(weights, directory / "mhr", metal=metal)
            outputs = sam_surface.OUTPUTS
        if photo:
            import onnx
            import sam_surface
            from pose_metal import prepare_model
            model = onnx.load_model_from_string(weights)
            del weights
            decode = sam_surface.photo_decoder(directory / "mhr", model.graph)
            predict = prepare_model(model, sam_surface.OUTPUTS)
        elif metal:
            from pose_metal import prepare
            predict = predict_surface = prepare(weights, outputs)
        else:
            model = start(sam_body.MODEL, weights)
            # One resident session, without copying mesh-only outputs to
            # the host for ordinary v4 jobs on the same worker.
            predict = partial(model.run, sam_body.OUTPUTS)
            predict_surface = partial(model.run, outputs)

    def run(model, image):
        return model.run(None, {"input": np.ascontiguousarray(image.transpose(2, 0, 1)[None], np.float32)})

    def encode(image, *, guide=_NO_GUIDE, focal35=None, retain=False):
        # Per-frame only. Validate before detection, even when no person is found.
        if focal35 is not None:
            if not sam:
                raise ValueError("focal35 requires SAM inference")
            sam_body.checked_focal35(focal35)
        # Omission uses ordinary v4 even on a surface-capable node. Explicit
        # null or a bad selector must never turn into a request for all bodies.
        requested = guide is not _NO_GUIDE
        if retain and (not surface or requested):
            raise ValueError("retention requires an unselected v4 surface session")
        if requested and (not surface or not sam_surface.valid_guide(guide)):
            return None
        rgb = np.asarray(image)
        h, w, channels = rgb.shape
        if channels != 3 or not 1 <= max(h, w) <= 2560:
            raise ValueError("expected bounded RGB image")
        scale = 416 / max(h, w)
        rw, rh = max(1, round(w * scale)), max(1, round(h * scale))
        padded = np.full((416, 416, 3), 114, np.uint8)
        padded[:rh, :rw] = cv2.resize(rgb[:, :, ::-1], (rw, rh))
        boxes, labels = run(detector, padded)
        bodies, crops, faces = [], [], []
        # The exported detector already includes non-maximum suppression.
        for box, label in zip(boxes[0], labels[0]):
            if label != 0 or box[4] < .5 or len(bodies) >= 64:
                continue
            x1, y1, x2, y2 = box[:4] / [rw/w, rh/h, rw/w, rh/h]
            if min(x2-x1, y2-y1) < 8:
                continue
            # Keep out-of-frame padding in the inverse transform.
            step = 1.25 * max((x2-x1)/192, (y2-y1)/256)
            x0, y0 = (x1+x2)/2 - 96*step, (y1+y2)/2 - 128*step
            crop = cv2.warpAffine(rgb, np.array([[step,0,x0],[0,step,y0]]), (192,256),
                                  flags=cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP)
            sx, sy = run(estimator, (crop - [123.675,116.28,103.53]) / [58.395,57.12,57.375])
            # SimCC split ratio 2. The weaker axis determines the score.
            points = [(float((x0 + x.argmax()*step/2)/w), float((y0 + y.argmax()*step/2)/h),
                       float(min(x.max(), y.max()))) for x, y in zip(sx[0], sy[0])]
            joints = observations(points, retain_peak=sam)
            if len(joints) >= 3 and any(k.endswith(("Shoulder", "Hip")) for k in joints):
                bodies.append(dict(joints=joints))
                crops.append((x1, y1, x2, y2))
                if sam:
                    faces.append(points[:3])
        if sam:
            observations2d = [b["joints"] for b in bodies]
            if requested:
                scales = sam_body.box_scales(crops)
                predictions = sam_body.predictions(predict_surface, rgb, observations2d, crops, faces, scales,
                                                   focal35=focal35)
                selected = sam_surface.select(guide, observations2d, scales, (w, h), predictions)
                return None if selected is None else decode(selected, w, h, focal35=focal35)
            pending = [] if photo or retain else None
            guides = sam_body.refine(predict_surface if retain else predict, rgb, observations2d, crops, faces,
                                     focal35=focal35, pending=pending)
            for body, (estimate,turn) in zip(bodies, guides):
                if estimate:
                    body["guide"] = estimate
                    if turn:
                        body["turn"] = turn
        result = dict(width=w, height=h, digest=base64.b64encode(hashlib.sha256(rgb.tobytes()).digest()).decode(),
                      bodies=bodies)
        if not (photo or retain):
            return result
        if retain:
            # Rejected crops still take part in mutual guide matching, but
            # their unselectable MHR tensors must not outlive this inference.
            for index, _, _, tensors in pending:
                if "guide" not in bodies[index]:
                    tensors.clear()
        scales = sam_body.box_scales(crops)

        def choose(target):
            selected = sam_surface.select(target, observations2d, scales, (w, h), pending)
            if not selected:
                return None
            try:
                return decode(selected, w, h, focal35=focal35)
            finally:
                # Keep all original guides for mutual association, but consume
                # each person's detached tensor list at most once.
                selected.clear()
        return result, choose
    if trace:
        encode.end_profiling = lambda: [m.end_profiling() for m in sessions]
    return encode


def camera_primary(image):
    # Pillow marks camera JPEGs with an MPF grid thumbnail as animated.
    # Stay on frame zero. Never select a stereo view, gain map or preview.
    if image.format != "MPO" or image.n_frames != 2 or image.tell() != 0:
        return False
    primary, preview = image.mpinfo[0xB002]
    main, thumb = primary["Attribute"], preview["Attribute"]
    return (main["MPType"] == "Baseline MP Primary Image" and main["RepresentativeImageFlag"]
            and thumb["MPType"] in ("Large Thumbnail (Full HD Equivalent)", "Large Thumbnail (VGA Equivalent)")
            and not thumb["RepresentativeImageFlag"])


def rgb_pixels(image):
    # Match the node and Web compositor. Converting RGBA straight to RGB
    # would expose hidden colors behind transparent pixels.
    if not image.has_transparency_data:
        return image.convert("RGB")
    from PIL import Image
    rgba = image.convert("RGBA")
    visible = Image.new("RGB", rgba.size)
    visible.paste(rgba, mask=rgba.getchannel("A"))
    return visible


def surface_request(directory, stream, *, metal=False, focal35=None):
    from PIL import Image
    import sam_surface
    selected = sam_surface.read_request(stream)
    if selected is None:
        return None
    limit = 32 * 1024 * 1024
    png = stream.read(limit + 1)
    if len(png) > limit:
        return None
    try:
        with Image.open(io.BytesIO(png), formats=["PNG"]) as image:
            if max(image.size) > 2560 or image.n_frames != 1:
                return None
            pixels = rgb_pixels(image)
        return load(directory, metal=metal, sam=True, surface=True)(pixels, guide=selected, focal35=focal35)
    except Exception:
        # The single-shot subprocess has one failure result. Never print
        # file paths, guide data or a partially reconstructed surface.
        return None


def _photo_frame(directory, stream, focal35):
    from PIL import Image
    header = stream.read(4)
    count = int.from_bytes(header, "big")
    if len(header) != 4 or not 1 <= count <= 32 * 1024 * 1024:
        raise ValueError("invalid frame length")
    png = stream.read(count)
    if len(png) != count:
        raise ValueError("incomplete frame")
    with Image.open(io.BytesIO(png), formats=["PNG"]) as image:
        if max(image.size) > 2560 or image.n_frames != 1:
            raise ValueError("expected one bounded frame")
        pixels = rgb_pixels(image)
    del png
    return load(directory, metal=True, sam=True, photo=True)(pixels, focal35=focal35)


def _photo_choice(stream, seconds):
    # This is a dedicated Mac subprocess. Bound even a partial line or a
    # missing EOF, independently of the caller's own cancellation timer.
    import signal
    import sam_surface

    def expired(*_):
        raise TimeoutError("choice expired")

    previous = signal.signal(signal.SIGALRM, expired)
    try:
        signal.setitimer(signal.ITIMER_REAL, seconds)
        choice = sam_surface.read_photo_choice(stream)
        if choice is None or (choice[1] is None and stream.read(1)):
            return None
        return choice
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def photo_session(directory, stream, output, *, focal35=None, choice_timeout=90):
    """One PNG and v4 response. Decode only subjects explicitly chosen before expiry."""
    import gc
    import time

    def send(value):
        output.write(json.dumps(value, allow_nan=False, separators=(",", ":")).encode() + b"\n")
        output.flush()

    try:
        result, choose = _photo_frame(directory, stream, focal35)
        # The closure keeps only observations, scales, small tensors and MHR
        # bindings. Release cached Metal allocations before waiting for a choice.
        gc.collect()
        if "mlx.core" in sys.modules:
            sys.modules["mlx.core"].clear_cache()
        send(result)
        count = sum("guide" in body for body in result["bodies"])
        if not count:
            return
        deadline = time.monotonic() + choice_timeout
        used = set()
        for remaining in range(count, 0, -1):
            wait = deadline - time.monotonic()
            choice = _photo_choice(stream, wait) if wait > 0 else None
            if not choice:
                break
            selected, token = choice
            if token is not None and (remaining == 1 or token in used):
                break
            surface = choose(selected)
            if surface is None or token is None:
                return send(surface)
            used.add(token)
            send({"more": token, "surface": surface})
            del surface
    except Exception:
        # Do not disclose partial output, paths, or local metadata on failure.
        pass
    send(None)


def _focal_argument(text):
    import sam_body
    try:
        return sam_body.checked_focal35(float(text))
    except ValueError:
        raise argparse.ArgumentTypeError("expected 1..65535 mm") from None


if __name__ == "__main__":
    from PIL import Image
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--metal", action="store_true")
    parser.add_argument("--sam3d", action="store_true")
    parser.add_argument("--surface", action="store_true", help="one selected --sam3d guide followed by PNG")
    parser.add_argument("--photo-session", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--focal35", type=_focal_argument, metavar="MM",
                        help="35 mm equivalent focal length for this --sam3d frame")
    args = parser.parse_args()
    if args.focal35 is not None and not args.sam3d:
        parser.error("--focal35 requires --sam3d")
    if args.photo_session:
        if not (args.metal and args.sam3d) or args.surface:
            parser.error("--photo-session requires --metal --sam3d without --surface")
        try:
            photo_session(args.model, sys.stdin.buffer, sys.stdout.buffer, focal35=args.focal35)
        except BrokenPipeError:
            # The window has gone away. Do not retry a buffered response at shutdown.
            os._exit(0)
    elif args.surface:
        result = surface_request(args.model, sys.stdin.buffer, metal=args.metal,
                                 focal35=args.focal35) if args.sam3d else None
        print(json.dumps(result, allow_nan=False, separators=(",", ":")))
    else:
        with Image.open(io.BytesIO(sys.stdin.buffer.read()), formats=["PNG"]) as image:
            if max(image.size) > 2560:
                parser.error("image too large")
            infer = load(args.model, metal=args.metal, sam=args.sam3d)
            print(json.dumps(infer(rgb_pixels(image), focal35=args.focal35), allow_nan=False))
