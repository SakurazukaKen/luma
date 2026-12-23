"""Single, offline Luma 2 worker engine. Only bounded, authenticated job data on stdin."""
import base64
import hashlib
import io
import json
from pathlib import Path
import struct
import sys

if __name__ == "__main__":
    here = Path(__file__).resolve().parent
    sys.path[:0] = [str(here), str(here.parent / "Benchmarks/Faces")]

FACE_PROFILE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"


def decode(data, *, pose, camera, tiff=False):
    # A shared frame uses the same Pillow RGB identity as windows_worker.
    # Local Mac analysis uses a different (RGBA) identity and never enters here.
    from PIL import Image, ImageCms, ImageOps
    formats = ["JPEG", "PNG", "TIFF"] if pose or tiff else ["JPEG", "PNG"]
    with Image.open(io.BytesIO(data), formats=formats) as image:
        if image.width * image.height > Image.MAX_IMAGE_PIXELS:
            raise ValueError
        is_tiff = image.format == "TIFF"
        if (pose or is_tiff) and getattr(image, "is_animated", False):
            from rtmpose import camera_primary
            if not camera_primary(image):
                raise ValueError
        if (pose or is_tiff) and image.getexif().get(274, 1) not in range(1, 9):
            raise ValueError
        lens = None
        if camera:
            try:
                tags = image.getexif()
                mm = tags.get_ifd(0x8769).get(0xA405, tags.get(0xA405))
                if type(mm) in (int, float) and 1 <= mm <= 65535:
                    lens = mm
            except Exception:
                pass
        if is_tiff:
            # Pillow rotates the page on load and removes its orientation tag.
            image.load()
        upright = ImageOps.exif_transpose(image)
        if (pose or is_tiff) and upright.has_transparency_data:
            from rtmpose import rgb_pixels
            upright = rgb_pixels(upright)
            upright.info.update(image.info)
        upright.thumbnail((2560, 2560), Image.Resampling.LANCZOS)
        if profile := upright.info.get("icc_profile"):
            source = ImageCms.ImageCmsProfile(io.BytesIO(profile))
            return ImageCms.profileToProfile(upright, source, ImageCms.createProfile("sRGB"), outputMode="RGB"), lens
        return upright.convert("RGB"), lens


class Engine:
    """Only one authorized set of detached MHR tensors may outlive an input."""
    def __init__(self, infer, *, mode, surface=False, batch=None):
        from threading import Lock
        self.infer, self.mode, self.surface = infer, mode, surface
        self.batch = batch
        self.lock = Lock()
        self.pending = None

    def discard(self, timer=None):
        with self.lock:
            if self.pending and (timer is None or timer is self.pending[0]):
                self.pending[0].cancel()
                self.pending = None

    def _capture(self, image, lens):
        import time
        from threading import Timer
        pose, select = self.infer(image, focal35=lens, retain=True)
        fields = dict(pose=pose)
        if lens is not None:
            fields["focal35"] = lens
        count = sum("guide" in body for body in pose["bodies"])
        if count:
            view = pose["width"], pose["height"], pose["digest"], lens
            timer = Timer(90, lambda: self.discard(timer))
            timer.daemon = True
            with self.lock:
                self.pending = timer, time.monotonic() + 90, view, select, count
            timer.start()
            fields["retained"] = True
        return fields

    def _reuse(self, view, guide):
        import time
        with self.lock:
            if not self.pending or time.monotonic() >= self.pending[1]:
                return dict(error="expired")
            timer, deadline, expected, select, count = self.pending
        if view != expected:
            return dict(error="unmatched")
        mesh = select(guide)
        if mesh is None:
            return dict(error="unmatched")
        with self.lock:
            if not self.pending or time.monotonic() >= deadline:
                return dict(error="unmatched")
            if count == 1:
                timer.cancel()
                self.pending = None
            else:
                self.pending = timer, deadline, expected, select, count - 1
        return dict(surface=mesh)

    def encode(self, data, options):
        camera = self.surface and options == {"camera": True} and options["camera"] is True
        selected = bool(options) and not camera
        if selected:
            if not self.surface:
                return dict(error="digest")
            from sam_surface import valid_guide
            required = {"width", "height", "digest", "guide"}
            if (not required <= options.keys() <= required | {"focal35", "reuse"}
                    or not valid_guide(options["guide"])
                    or any(type(options[k]) is not int or not 1 <= options[k] <= 2560 for k in ("width", "height"))
                    or "focal35" in options and (type(options["focal35"]) not in (int, float)
                                                 or not 1 <= options["focal35"] <= 65535)):
                return dict(error="digest")
            view = options["width"], options["height"], options["digest"], options.get("focal35")
            if "reuse" in options:
                if data or options["reuse"] is not True:
                    return dict(error="digest")
                return self._reuse(view, options["guide"])
        self.discard()
        try:
            image, lens = decode(data, pose=self.mode in ("pose", "face"), camera=camera, tiff=self.mode == "gemma")
        except Exception:
            return dict(error="decode")
        if camera:
            return self._capture(image, lens)
        if selected:
            digest = base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode()
            if (*image.size, digest) != view[:3]:
                return dict(error="digest")
            mesh = self.infer(image, guide=options["guide"], focal35=view[3])
            return dict(error="unmatched") if mesh is None else dict(surface=mesh)
        if self.mode == "face":
            digest = base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode()
            return dict(faces=dict(width=image.width, height=image.height, digest=digest, detections=self.infer(image)))
        if self.mode == "pose":
            return dict(pose=self.infer(image))
        return dict(vector=base64.b64encode(self.infer(image)).decode())


def serve(engine, stream, output):
    def send(payload):
        reply = json.dumps(payload, allow_nan=False, separators=(",", ":")).encode()
        if len(reply) > (1 << 20 if engine.mode == "face" else 600 << 10):
            raise ValueError
        output.write(struct.pack(">I", len(reply)) + reply)
        output.flush()

    def read(size):
        value = stream.read(size)
        if len(value) != size:
            raise ValueError
        return value

    try:
        send({"ready": True})
        while prefix := stream.read(8):
            if len(prefix) != 8:
                raise ValueError
            h, n = struct.unpack(">II", prefix)
            if not 2 <= h <= 8192 or n > 512 << 20:
                raise ValueError
            options = json.loads(read(h))
            if not isinstance(options, dict):
                raise ValueError
            if "sizes" in options:
                sizes = options["sizes"]
                if (engine.mode != "gemma" or engine.batch is None or len(options) != 1
                        or not isinstance(sizes, list) or not 2 <= len(sizes) <= 4 or n > 128 << 20
                        or any(type(size) is not int or not 0 < size <= 32 << 20 for size in sizes)
                        or sum(sizes) != n):
                    raise ValueError
                send(engine.batch(read(size) for size in sizes))
                del options, sizes
                continue
            if "discard" in options:
                if n or not engine.surface or len(options) != 1 or options["discard"] is not True:
                    raise ValueError
                engine.discard()
                send({"discarded": True})
                del options
                continue
            if (not n) != (options.get("reuse") is True):
                raise ValueError
            # Do not leave the last input or result bound while waiting.
            send(engine.encode(read(n), options))
            del options
    finally:
        engine.discard()


def prepare_faces(folder):
    import detector
    import numpy as np
    from PIL import Image, ImageCms, ImageOps  # Fail before requesting any input on incomplete runtimes.
    if getattr(detector, "FACE_PROFILE", None) != FACE_PROFILE:
        raise ValueError("incompatible face detector")
    detector.verify(folder)
    models = detector.load(folder)

    def detect(image):
        bgr = np.ascontiguousarray(np.asarray(image)[:, :, ::-1])
        return detector.detect_normalized(bgr, *models)

    return Engine(detect, mode="face")


def prepare_embeddings(model, mode):
    import torch
    from PIL import Image

    def embed(image):
        with torch.inference_mode():
            return model.images([image])[0].astype("<f4").tobytes()

    capacity = 4

    def batch(frames):
        nonlocal capacity
        # Consume one original at a time. A decode failure leaves its own slot.
        images, indices, results = [], [], []
        for data in frames:
            results.append(dict(error="decode"))
            try:
                image, _ = decode(data, pose=False, camera=False, tiff=True)
            except Exception:
                continue
            finally:
                del data
            indices.append(len(results) - 1)
            images.append(image)
        offset = 0
        while offset < len(images):
            group = images[offset:offset + capacity]
            try:
                with torch.inference_mode():
                    vectors = model.images(group)
            except RuntimeError as error:
                if len(group) == 1 or not ("out of memory" in str(error).lower()
                                           or isinstance(error, torch.OutOfMemoryError)):
                    raise
                capacity = (len(group) + 1) // 2
            else:
                if len(vectors) != len(group):
                    raise ValueError
                for vector in vectors:
                    raw = vector.astype("<f4").tobytes()
                    results[indices[offset]] = dict(vector=base64.b64encode(raw).decode())
                    offset += 1
                continue
            # Let the failed call's traceback release its tensors before retry.
            torch.mps.empty_cache()
        return dict(results=results)

    embed(Image.new("RGB", (256, 256)))
    return Engine(embed, mode=mode, batch=batch if mode == "gemma" else None)


def prepare(profile, folder, mesh):
    if mesh not in ("0", "1") or sys.version_info[:2] != (3, 11):
        raise ValueError
    if profile == "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4":
        import rtmpose
        infer = rtmpose.load(folder, metal=True, sam=True, surface=mesh == "1")
        return Engine(infer, mode="pose", surface=mesh == "1")
    if profile == FACE_PROFILE and mesh == "0":
        return prepare_faces(folder)
    import encoder
    if mesh != "0" or profile not in ("semantic/" + encoder.LARGE_256, "semantic/" + encoder.GEMMA_560):
        raise ValueError
    model = encoder.load(folder, device="mps", profile=profile.split("/")[1])
    return prepare_embeddings(model, "gemma" if profile == "semantic/" + encoder.GEMMA_560 else "large")


if __name__ == "__main__":
    try:
        profile, model, mesh = sys.argv[1:]
        serve(prepare(profile, Path(model), mesh), sys.stdin.buffer, sys.stdout.buffer)
    except Exception:
        # No paths, images, traces, device identifiers or user-facing details.
        sys.exit(1)
