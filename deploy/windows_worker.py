"""Windows CUDA worker. Read each authenticated lease via verified SMB or the device channel."""
import argparse
import base64
from collections import OrderedDict, deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, redirect_stderr, redirect_stdout, suppress
from dataclasses import dataclass
import hashlib
from ipaddress import IPv4Address
import io
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys
import sysconfig
from threading import Event, Lock, Timer
import time
from typing import Callable

# Python -I omits the script directory. Only add trusted local modules.
HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "Semantic"), str(HERE.parent / "Benchmarks/Faces")]
from device_client import (DeviceClient, DeviceError, DeviceOffline, check_local_directory,
                           windows_dpapi, worker_credential)

# Keep the transport-only outage kit usable without the encoder sources.
DEFAULT_MODEL = Path(r"D:\Luma2Node\embeddinggemma-2-560")
GEMMA_FOLDER = "embeddinggemma-2-560"
FACE_FOLDER = "face-v2"
FACE_FILES = ("det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md")
SAM_PROFILE = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"
FACE_PROFILE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
FACE_TARGET = dict(model="SCRFD-10GF + LVFace-B · CUDA", profile=FACE_PROFILE, dimensions=512)
GEMMA_ID = "EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
GEMMA_PROFILE = "semantic/" + GEMMA_ID
GEMMA_VECTOR = struct.Struct("<768f")
GEMMA_TARGET = dict(model="EmbeddingGemma 2 · 560", profile=GEMMA_PROFILE, dimensions=GEMMA_VECTOR.size // 4)
PROFILE, VECTOR, TARGET = GEMMA_PROFILE, GEMMA_VECTOR, GEMMA_TARGET
VECTORS = {GEMMA_PROFILE: GEMMA_VECTOR}
EXTENSIONS = ["jpg", "jpeg", "png"]
AUTO_EXTENSIONS = EXTENSIONS + ["tif", "tiff"]
LIMIT = 512 * 1024 * 1024
BATCH_LIMIT = 4
PREFETCH_LIMIT = 32 * 1024 * 1024
SELECTION_SECONDS = 90
GUIDE_POINTS = {"nose"} | {side + point for side in ("left", "right")
                           for point in ("Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle")}


class EncoderStopped(DeviceError):
    def __init__(self, outcome=None):
        super().__init__("encoder stopped")
        self.outcome = outcome


class SurfaceInputError(ValueError):
    """Safe failure codes for the isolated pose runtime."""

    def __init__(self, reason):
        if reason not in ("decode", "digest"):
            raise ValueError
        self.reason = reason
        super().__init__(reason)


@dataclass
class _Retained:
    lease: str
    frame: str
    remaining: int
    discard: Callable[[], None]
    expires: float


class WorkerSession:
    """Keep a lost lease across local pauses, scoped to the same paired node."""
    def __init__(self, profile=PROFILE):
        self.profile = profile
        self.interrupted = None
        self.deferred = []
        self.retained = None

    def forget(self):
        if self.retained:
            discard = self.retained.discard
            self.retained = None
            discard()

    def release(self, client):
        owner, lease, pressure = self.interrupted
        outcome = None
        if owner == client:
            # A lost submit reply may mean the result already committed.
            payload = dict(profile=self.profile, lease=lease, reason="interrupted")
            if pressure:
                payload["pressure"] = pressure
            reply = client.call("jobs.fail", payload)
            outcome = state_of(reply, "retry", "failed", "stale")
        self.interrupted = None
        return None if pressure else outcome

    def return_unused(self, client, jobs=(), pressure="manual"):
        """Unstarted leases carry no outcome. Keep only undelivered releases for reconnect."""
        for index, job in enumerate(jobs):
            # "unavailable" withdraws the capability needed to return the other jobs.
            reason = "manual" if pressure == "unavailable" and index < len(jobs) - 1 else pressure
            self.deferred.append((client, job["lease"], reason))
        error = None
        for entry in self.deferred.copy():
            owner, lease, pressure = entry
            if owner == client:
                try:
                    reply = client.call("jobs.fail", dict(profile=self.profile, lease=lease,
                                                          reason="interrupted", pressure=pressure))
                    state_of(reply, "retry", "failed", "stale")
                except (OSError, DeviceError) as problem:
                    error = problem
                    continue
            self.deferred.remove(entry)
        if error:
            raise error


def _focal35(value):
    return type(value) in (float, int) and 1 <= value <= 65535


def _equivalent(image):
    # Read only FocalLengthIn35mmFilm from this exact authenticated input.
    # Physical focal length and the metadata of a paired RAW are not substitutes.
    try:
        exif = image.getexif()
        lens = exif.get_ifd(0x8769).get(0xA405, exif.get(0xA405))
        return lens if _focal35(lens) else None
    except Exception:
        return None


def decode(data, *, pose=False, with_focal=False, tiff=False):
    from PIL import Image, ImageCms, ImageOps
    formats = ["JPEG", "PNG", "TIFF"] if pose or tiff else ["JPEG", "PNG"]
    with Image.open(io.BytesIO(data), formats=formats) as image:
        if image.width * image.height > Image.MAX_IMAGE_PIXELS:
            raise ValueError("Image too large")
        is_tiff = getattr(image, "format", None) == "TIFF"
        if (pose or is_tiff) and getattr(image, "is_animated", False):
            from rtmpose import camera_primary
            if not camera_primary(image):
                raise ValueError("unsupported comparison image")
        if (pose or is_tiff) and image.getexif().get(274, 1) not in range(1, 9):
            raise ValueError("unsupported comparison image")
        focal35 = _equivalent(image) if with_focal else None
        if is_tiff:
            # Pillow applies TIFF orientation while loading the page and clears
            # its tag. Let that happen before inspecting any remaining EXIF.
            image.load()
        upright = ImageOps.exif_transpose(image)
        if (pose or is_tiff) and upright.has_transparency_data:
            rgba = upright.convert("RGBA")
            upright = Image.new("RGB", rgba.size)
            upright.paste(rgba, mask=rgba.getchannel("A"))
            upright.info.update(image.info)
        upright.thumbnail((2560, 2560), Image.Resampling.LANCZOS)
        profile = upright.info.get("icc_profile")
        if profile:
            source = ImageCms.ImageCmsProfile(io.BytesIO(profile))
            rgb = ImageCms.profileToProfile(upright, source, ImageCms.createProfile("sRGB"), outputMode="RGB")
        else:
            rgb = upright.convert("RGB")
        return (rgb, focal35) if with_focal else rgb


def gaming():
    # QUNS_RUNNING_D3D_FULL_SCREEN. Never collect a window title or process name.
    if sys.platform != "win32":
        return False
    import ctypes
    state = ctypes.c_int()
    return ctypes.windll.shell32.SHQueryUserNotificationState(ctypes.byref(state)) == 0 and state.value == 3


def validate_vector(data, profile=PROFILE):
    # Match the server contract before publishing an embedding under this profile.
    layout = VECTORS[profile]
    if len(data) != layout.size or not 0.999 <= sum(x * x for x in layout.unpack(data)) <= 1.001:
        raise ValueError("invalid embedding for selected profile")


def _jpeg_workers():
    # Full-resolution RGB plus orientation and resampling buffers can be
    # much larger than the compressed input. Recheck headroom every batch.
    if sys.platform != "win32":
        return 1
    import ctypes
    from ctypes import wintypes

    class MemoryStatus(ctypes.Structure):
        _fields_ = [("length", wintypes.DWORD), ("load", wintypes.DWORD),
                    ("total", ctypes.c_uint64), ("available", ctypes.c_uint64),
                    ("unused", ctypes.c_uint64 * 5)]

    status = MemoryStatus()
    status.length = ctypes.sizeof(status)
    if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
        return 1
    # Reserve 2 GiB for the model and other work, then 2 GiB per decoder.
    return max(1, min(BATCH_LIMIT, os.cpu_count() or 1, (status.available >> 31) - 1))


def _decode_group(originals, *, tiff):
    """Overlap JPEG decoding with the pipe reader. Keep the original row order."""
    def one(data):
        try:
            return decode(data, tiff=tiff)
        except Exception:
            return None

    images, pending = [], []

    def collect():
        images.extend(future.result() for future in pending)
        pending.clear()

    workers = _jpeg_workers()
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for data in originals:
            if len(images) + len(pending) >= BATCH_LIMIT:
                raise ValueError("invalid batch")
            if workers > 1 and len(data) <= PREFETCH_LIMIT and data.startswith(b"\xff\xd8\xff"):
                pending.append(pool.submit(one, data))
            else:
                collect()
                images.append(one(data))
            del data
        collect()
    return images


def prepare(args, runtime, *, profile=PROFILE):
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TRANSFORMERS_OFFLINE="1")
    from encoder import load
    check_local_directory(args.model)
    if profile != GEMMA_PROFILE:
        raise ValueError("unsupported semantic profile")
    from embedding_gemma import FILES
    if (args.device not in ("cpu", "cuda") or sys.version_info[:2] != (3, 11)
            or not local_files(*(args.model.absolute() / name for name in FILES))):
        raise ValueError("check Gemma 2 model files, CUDA and Python 3.11")
    encoder = load(args.model, args.device, profile=GEMMA_ID)
    import torch
    from PIL import Image
    runtime.enter_context(torch.inference_mode())

    def embed(image):
        return encoder.images([image])[0].astype("<f4").tobytes()

    validate_vector(embed(Image.new("RGB", (256, 256))), profile)
    capacity = BATCH_LIMIT

    def batch(originals):
        nonlocal capacity
        # Keep only bounded, upright pixels in the child. A bad decode must
        # leave a hole in its own slot, never shift another photograph's row.
        images, indices, rows = [], [], []
        for image in _decode_group(originals, tiff=profile == GEMMA_PROFILE):
            rows.append(None)
            if image is None:
                continue
            indices.append(len(rows) - 1)
            images.append(image)
        offset = 0
        while offset < len(images):
            group = images[offset:offset + capacity]
            try:
                vectors = encoder.images(group)
            except torch.cuda.OutOfMemoryError:
                if len(group) == 1:
                    raise
                # Retry these same decoded pixels in smaller groups on CUDA.
                # Remember the reduced size until this model is unloaded.
                capacity = (len(group) + 1) // 2
                continue
            if len(vectors) != len(group):
                raise ValueError("wrong vector count")
            for vector in vectors:
                rows[indices[offset]] = vector.astype("<f4").tobytes()
                offset += 1
        return rows

    def encode(data):
        try:
            image = decode(data, tiff=profile == GEMMA_PROFILE)
        except Exception:
            return None
        return embed(image)

    encode.batch = batch
    return encode


def state_of(response, *allowed):
    state = response.get("state") if isinstance(response, dict) else None
    if state not in allowed:
        raise DeviceError("incompatible response")
    return state


def _surface_call(client, operation, payload):
    # The CLI can print DeviceError messages. Never echo arbitrary replies
    # that might include the selected guide, lease or mesh.
    try:
        return client.call("surface." + operation, payload)
    except DeviceOffline:
        raise DeviceOffline("surface connection lost") from None
    except (DeviceError, ValueError):
        raise DeviceError("incompatible surface response") from None


def _bytes(value, size):
    if not isinstance(value, str) or len(value) != (size + 2) // 3 * 4:
        raise ValueError
    data = base64.b64decode(value, validate=True)
    if len(data) != size or base64.b64encode(data).decode() != value:
        raise ValueError
    return data


def _validate_faces(faces):
    # Do not forward arbitrary child output (including identities or local paths).
    if (not isinstance(faces, dict) or faces.keys() != {"width", "height", "digest", "detections"}
            or any(type(n) is not int or not 1 <= n <= 2560 for n in (faces["width"], faces["height"]))
            or not isinstance(faces["detections"], list) or len(faces["detections"]) > 64):
        raise ValueError
    _bytes(faces["digest"], 32)

    def coordinates(values, size, minimum=0):
        return (isinstance(values, list) and len(values) == size
                and all(type(v) in (int, float) and minimum <= v <= 1 for v in values))

    for face in faces["detections"]:
        if not isinstance(face, dict) or face.keys() != {"box", "eyes", "confidence", "vector"}:
            raise ValueError
        box, eyes, vector = face["box"], face["eyes"], face["vector"]
        if (not coordinates(box, 4) or box[0] >= box[2] or box[1] >= box[3]
                or not isinstance(eyes, list) or len(eyes) not in (0, 2)
                or not all(coordinates(point, 2) for point in eyes)
                or not coordinates([face["confidence"]], 1) or not coordinates(vector, FACE_TARGET["dimensions"], -1)
                or not .999 < sum(x * x for x in vector) < 1.001):
            raise ValueError


def surface_view(guide, width, height, digest, **options):
    # Mirror the v4 wire contract without importing the server (or any ML
    # package) in the tray. No lease, credential or photo path crosses the pipe.
    if options and (options.keys() != {"focal35"} or not _focal35(options["focal35"])):
        raise ValueError
    if any(type(n) is not int or not 1 <= n <= 2560 for n in (width, height)):
        raise ValueError
    _bytes(digest, 32)
    if not isinstance(guide, dict) or guide.keys() != GUIDE_POINTS:
        raise ValueError
    for point in guide.values():
        if (not isinstance(point, list) or len(point) != 3
                or any(type(n) not in (int, float) for n in point)
                or not (-3 <= point[0] <= 4 and -3 <= point[1] <= 4 and .1 <= point[2] <= 6)):
            raise ValueError
    if abs(guide["leftHip"][2] + guide["rightHip"][2] - 2) > 1e-5:
        raise ValueError
    return dict(guide=guide, width=width, height=height, digest=digest, **options)


def _validate_surface(result, width, height):
    if (not isinstance(result, dict) or result.keys() != {"format", "width", "height", "vertices", "faces"}
            or result["format"] != "mhr-lod1-v1" or type(result["width"]) is not int
            or type(result["height"]) is not int or (result["width"], result["height"]) != (width, height)):
        raise ValueError
    count = 18439
    vertices = _bytes(result["vertices"], count * 3 * 4)
    faces = _bytes(result["faces"], 36874 * 3 * 2)
    depths = []
    for x, y, z in struct.iter_unpack("<fff", vertices):
        if not (abs(x) <= 16 and abs(y) <= 16 and 0 < z <= 16):
            raise ValueError
        depths.append(z)
    # The decoder and receiving relay also pin the exact LOD1 topology.
    if sorted(depths)[count // 2] != 1 or any(i >= count for i, in struct.iter_unpack("<H", faces)):
        raise ValueError


def _input_block(part, offset, surface):
    if not surface and part.get("encoding") == "binary-v1":
        return part["data"]  # DeviceClient has verified the binary header.
    # Surface inputs and older servers use JSON with Base64. The optional
    # position and length, when sent, must describe the exact next block.
    if surface and (part.get("encoding", "base64") != "base64" or not isinstance(part.get("data"), str)):
        raise ValueError
    block = base64.b64decode(part.get("data"), validate=True)
    for key, expected in (("offset", offset), ("length", len(block))):
        if key in part and (type(part[key]) is not int or part[key] != expected):
            raise ValueError
    return block


def _smb_root(client):
    # The paired tray only accepts private IPv4 addresses. Never take a share
    # name, host, credentials or an absolute path from the device reply.
    host = str(IPv4Address(client.host))
    override = os.environ.get("LUMA_SMB_ROOT")
    if override is None:
        if os.name != "nt":
            return None
        return Path(rf"\\{host}\media\photos")
    root = Path(override)
    if not root.is_absolute() or ".." in root.parts or (os.name != "nt" and override.startswith("//")):
        return None
    if root.drive.startswith("\\\\") and not root.drive.startswith(f"\\\\{host}\\"):
        return None
    return root


def _read_direct(client, job, extensions, interrupted):
    """Try one read-only, size-bounded original. Failure never logs a path or grants a receipt."""
    direct = job.get("direct")
    if (not isinstance(direct, dict) or direct.keys() != {"path", "size"}
            or not isinstance(direct["path"], str) or type(direct["size"]) is not int
            or not 0 < direct["size"] <= LIMIT or not isinstance(job.get("frame"), str)):
        return None
    parts = direct["path"].split("/")
    if (not parts[-1].rpartition(".")[0] or parts[-1].rpartition(".")[2].lower() not in extensions
            or any(not name or name.endswith((" ", ".")) or re.search(r'[\\:*?"<>|\x00-\x1f]', name)
                   or re.fullmatch(r"CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³]",
                                   name.split(".")[0].rstrip(), re.I) for name in parts)):
        return None
    try:
        expected = _bytes(job["frame"].rsplit(".", 1)[-1], 32)
        root = _smb_root(client)
        if root is None or interrupted():
            return None
        path = root
        for name in (None, *parts):
            if name is not None:
                path /= name
            info = path.lstat()
            if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                return None
        if not stat.S_ISREG(info.st_mode) or info.st_size != direct["size"]:
            return None
        with path.open("rb", buffering=0) as source:
            opened = os.fstat(source.fileno())
            if (not stat.S_ISREG(opened.st_mode) or opened.st_size != info.st_size
                    or (opened.st_ino and info.st_ino and not os.path.samestat(info, opened))):
                return None
            data = bytearray(info.st_size)
            view = memoryview(data)
            digest = hashlib.sha256()
            offset = 0
            while offset < len(data):
                if interrupted():
                    return None
                count = source.readinto(view[offset:offset + 2 * 1024 * 1024])
                if not count:
                    return None
                digest.update(view[offset:offset + count])
                offset += count
            if source.read(1) or digest.digest() != expected:
                return None
        return data, dict(size=len(data), digest=base64.b64encode(digest.digest()).decode())
    except (OSError, ValueError, OverflowError):
        return None


def _original(job, read, extensions, surface, interruption, read_direct, expected_size=None):
    """Return verified bytes and an optional receipt, or a terminal state / input error."""
    if not isinstance(job.get("frame"), str):
        return "digest"
    digest = job["frame"].rsplit(".", 1)[-1]
    if not surface and read_direct is not None:
        if reason := interruption():
            return reason
        if original := read_direct(job):
            if reason := interruption():
                return reason
            return original
    data = bytearray()
    size = None
    extension = None
    transfer = {} if surface else {"encoding": "binary-v1"}
    while size is None or len(data) < size:
        if reason := interruption():
            return reason
        part = read(offset=len(data), **transfer)
        if state_of(part, "ok", "stale") == "stale":
            return part["state"]
        if type(part.get("size")) is not int or not 0 < part["size"] <= LIMIT:
            return "size"
        if expected_size is not None and part["size"] != expected_size:
            return "digest"
        if size is None:
            size = part["size"]
            extension = part.get("extension")
        if (part.get("digest") != digest or part["size"] != size or extension not in extensions
                or part.get("extension") != extension):
            return "digest"
        try:
            block = _input_block(part, len(data), surface)
        except (ValueError, TypeError):
            return "digest"
        if not block or len(data) + len(block) > size:
            return "digest"
        data.extend(block)
    if base64.b64encode(hashlib.sha256(data).digest()).decode() != digest:
        return "digest"
    if reason := interruption():
        return reason
    return data, None


def _vector_fields(vector, profile):
    if vector is None:
        return None
    validate_vector(vector, profile)
    return dict(vector=base64.b64encode(vector).decode())


def _batch_vectors(client, jobs, encoder, extensions, read_direct, halt):
    """Stream inputs through the child in order. Keep only the small results by lease."""
    prepared = {}
    slots = []

    def originals():
        for job in jobs:
            if halt():
                break

            def read(**fields):
                try:
                    return client.call("jobs.input", dict(profile=job["profile"], lease=job["lease"], **fields))
                except OSError:
                    raise DeviceOffline("input connection lost") from None

            result = _original(job, read, extensions, False, lambda: "stopping" if halt() else None, read_direct)
            if isinstance(result, str):
                if result == "stopping":
                    break
                prepared[job["lease"]] = result
            else:
                slots.append((job, result[1]))
                yield result[0]
                del result

    try:
        rows = encoder.batch(originals())
        if len(rows) != len(slots) or (len(prepared) + len(slots) != len(jobs) and not halt()):
            raise ValueError
        for (item, receipt), vector in zip(slots, rows):
            prepared[item["lease"]] = (_vector_fields(vector, item["profile"]), receipt)
    except DeviceError:
        raise
    except Exception:
        # No output is trustworthy if the pipe lost its framing or row count.
        raise EncoderStopped() from None
    return prepared


def _submission(encode, data, profile, view, *, capture=False, reuse=None):
    if view is not None:
        if reuse:
            reply = encode.reuse(**view)
            if reply is None:  # No retained frame. Only then request authorized input.
                return {}
            result = reply["surface"]
        else:
            result = encode.surface(data, **view)
        if result is None:
            return None
        _validate_surface(result, view["width"], view["height"])
        return dict(surface=result, reuse=reuse) if reuse else dict(surface=result)
    if profile == FACE_PROFILE:
        faces = encode(data)
        if faces is None:
            return None
        _validate_faces(faces)
        return dict(faces=faces)
    if profile in VECTORS:
        return _vector_fields(encode(data), profile)
    fields = encode.capture(data) if capture else dict(pose=encode(data))
    if fields is None:
        return None
    result = fields["pose"]
    if result is None:
        return None
    if profile == SAM_PROFILE:
        if (fields.keys() - {"pose", "focal35", "retained"}
                or "focal35" in fields and not _focal35(fields["focal35"])
                or fields.get("retained", True) is not True):
            raise ValueError
        if (not isinstance(result, dict) or result.keys() != {"width", "height", "digest", "bodies"}
                or not isinstance(result["bodies"], list)):
            raise ValueError
        for body in result["bodies"]:
            if not isinstance(body, dict) or body.keys() not in ({"joints"}, {"joints", "guide"},
                                                                 {"joints", "guide", "turn"}):
                raise ValueError
    return fields


def _cache_meshes(client, session, encode, fields, requested, interrupted):
    """Finish the accepted pose using only its detached tensors. Never request another input."""
    retained = session.retained
    pose = fields["pose"]
    lens = {"focal35": fields["focal35"]} if "focal35" in fields else {}
    try:
        if not isinstance(requested, list) or len(requested) > 64:
            return
        guides = [body["guide"] for body in pose["bodies"] if "guide" in body]
        used = []
        for guide in requested:
            if interrupted() or time.monotonic() >= retained.expires:
                break
            try:
                view = surface_view(guide, pose["width"], pose["height"], pose["digest"], **lens)
            except ValueError:
                continue
            if guide in used or guide not in guides:
                continue
            # Match the server and SAM selection ambiguity threshold on all 39 values.
            if sum(all(abs(a - b) <= 1e-5 for name, ray in guide.items() for a, b in zip(ray, other[name]))
                   for other in guides) != 1:
                continue
            used.append(guide)
            result = _submission(encode, None, SAM_PROFILE, view, reuse=retained.lease)
            if not result:
                continue
            if interrupted() or time.monotonic() >= retained.expires:
                break
            reply = client.call("jobs.mesh", dict(profile=SAM_PROFILE, lease=retained.lease,
                                                  guide=guide, mesh=result["surface"]))
            if state_of(reply, "accepted", "stale", "invalid") == "stale":
                break
    except (OSError, DeviceError, ValueError, TypeError, KeyError, RuntimeError):
        # Best effort only. Losing a mesh acknowledgement cannot undo jobs.submit.
        return
    finally:
        try:
            session.forget()
        except (OSError, ValueError, RuntimeError):
            raise EncoderStopped("accepted") from None


def process(client, encode, job, busy, *, cancelled=lambda: False, stopped=lambda: False,
            profile=PROFILE, surface=False, session=None, extensions=EXTENSIONS, read_direct=None,
            pause_batch=None, prepared=None, loaded=None):
    if (job.get("profile") != profile or (surface and profile != SAM_PROFILE)
            or not isinstance(profile, str) or (profile.startswith("semantic/") and profile != GEMMA_PROFILE)
            or (profile.startswith("face/") and profile != FACE_PROFILE)
            or not isinstance(job.get("lease"), str) or not job["lease"]):
        raise DeviceError("incompatible")

    def call(operation, **fields):
        payload = dict(profile=profile, lease=job["lease"], **fields)
        if surface:
            return _surface_call(client, operation, payload)
        return client.call("jobs." + operation, payload)

    def fail(reason, **fields):
        reply = call("fail", reason=reason, **fields)
        if surface:
            return state_of(reply, "failed", "stale")
        result = state_of(reply, "retry", "failed", "stale")
        if session:
            session.interrupted = None
        return result

    def interruption():
        if cancelled():
            fail("interrupted")
            return "stopping"
        if busy():
            fail("interrupted", pressure="game")
            return "paused"

    capture = (profile == SAM_PROFILE and not surface and job.get("surfaceSession") is True
               and session is not None and callable(getattr(encode, "capture", None)))

    def submit(data, reuse=None, direct=None):
        try:
            fields = _submission(encode, data, profile, view, capture=capture, reuse=reuse)
        except SurfaceInputError as error:
            return interruption() or fail(error.reason)
        except Exception:
            if surface and (reason := interruption()):
                return reason
            # Losing the failure report cannot make a broken encoder safe to retry.
            outcome = None
            with suppress(OSError, DeviceOffline):
                outcome = fail("encode")
            raise EncoderStopped(outcome) from None
        return publish(fields, reuse, direct)

    def publish(fields, reuse=None, direct=None):
        if surface and (reason := interruption()):
            return reason
        if fields is None:
            return fail("unmatched" if surface else "decode")
        if not fields:
            return None
        if capture and fields.get("retained"):
            count = sum("guide" in body for body in fields["pose"]["bodies"])
            session.retained = _Retained(job["lease"], job["frame"], count, encode.discard,
                                         time.monotonic() + SELECTION_SECONDS)
        if reuse:
            session.retained.remaining -= 1
            if not session.retained.remaining:
                session.forget()
        if direct is not None:
            fields["direct"] = direct
        if pause_batch is not None:
            fields["batch"] = True
        reply = call("submit", **fields)
        state = state_of(reply, "accepted", "stale")
        if session and not surface:
            # The lease has reached a terminal state, even if mesh decoding is interrupted.
            session.interrupted = None
        if pause_batch is not None and reply.get("paused") is True:
            pause_batch()
        if state == "stale" and session:
            session.forget()
        elif capture and fields.get("retained") and "cache" in reply and reply["cache"] != []:
            _cache_meshes(client, session, encode, fields, reply["cache"],
                          lambda: stopped() or cancelled() or busy())
        return state

    if not isinstance(job.get("frame"), str):
        return fail("digest")
    digest = job["frame"].rsplit(".", 1)[-1]
    view = None
    if surface:
        try:
            _bytes(digest, 32)
            lens = {"focal35": job["focal35"]} if "focal35" in job else {}
            view = surface_view(job["guide"], job["width"], job["height"], job["digest"], **lens)
        except (KeyError, ValueError):
            return fail("digest")
        if (session and session.retained and session.retained.lease == job.get("reuse")
                and session.retained.frame == job["frame"]):
            if result := interruption() or submit(None, job["reuse"]):
                return result
    original = loaded if loaded is not None else prepared
    if original is None:
        original = _original(job, lambda **fields: call("input", **fields), extensions, surface,
                             interruption, read_direct)
    if isinstance(original, str):
        return fail(original) if original in ("size", "digest") else original
    if prepared is not None:
        return publish(original[0], direct=original[1])
    return submit(original[0], direct=original[1])


def _surface_task(client, job, encoder, busy, cancelled, notify, sleep, session, extensions):
    # Keep the one-off guide and lease out of the resumable jobs session.
    try:
        if notify:
            notify("working")
        result = process(client, encoder, job, busy, cancelled=cancelled, profile=SAM_PROFILE, surface=True,
                         session=session, extensions=extensions)
    except KeyboardInterrupt:
        if job.get("profile") == SAM_PROFILE and isinstance(job.get("lease"), str) and job["lease"]:
            with suppress(OSError, DeviceError):
                _surface_call(client, "fail", dict(profile=SAM_PROFILE, lease=job["lease"], reason="interrupted"))
        raise
    if result == "paused":
        return "game"
    delay = job.get("delay", 0)
    if delay and result != "stopping" and not cancelled() and not busy():
        sleep(delay)
    return result


def demand(client, capabilities, pressure=""):
    """Return a scheduling hint only. A demand reply never carries a lease."""
    reply = client.call("jobs.demand", dict(capabilities=capabilities, pressure=pressure))
    state = state_of(reply, "ready", "waiting", "paused", "disabled", "incompatible")
    if state == "ready":
        if (reply.keys() != {"state", "profile", "surface"} or type(reply["surface"]) is not bool
                or not any(c["profile"] == reply["profile"] and (not reply["surface"] or c.get("surface"))
                           for c in capabilities)):
            raise DeviceError("incompatible demand")
    elif reply.keys() != {"state"}:
        raise DeviceError("incompatible demand")
    return reply


def claim_next(client, profile, *, device, playing, surface, stopped, extensions=EXTENSIONS, automatic=False, refill=False):
    """A hint does not reserve work. The relay can also lose its offer before surface.claim."""
    claim = dict(profile=profile, extensions=extensions, backend=device, pressure="game" if playing else "")
    request = dict(claim, surface=True) if surface else dict(claim)
    if automatic:
        request.update(direct="smb-v1", batch=BATCH_LIMIT, pipeline=16)
    job = client.call("jobs.claim", request)
    state = state_of(job, "leased", "waiting", "paused", "disabled", "stale", "failed", "retry")
    if not refill and state == "waiting" and surface and job.get("surface") is True and not playing and not stopped():
        job = _surface_call(client, "claim", claim)
        state = state_of(job, "job", "waiting", "paused", "disabled", "stale", "failed", "retry")
    if state in ("leased", "job"):
        if job.get("profile") != profile or not isinstance(job.get("lease"), str) or not job["lease"]:
            raise DeviceError("incompatible job")
        if "batch" in job:
            more = job["batch"]
            window = job.get("pipeline", BATCH_LIMIT)
            valid_window = type(window) is int and window in (4, 16)
            owned = {job["lease"]: job}
            if isinstance(more, list):
                for item in more[:15]:
                    if (isinstance(item, dict) and item.get("state") == "leased" and item.get("profile") == profile
                            and isinstance(item.get("lease"), str) and item["lease"]):
                        owned.setdefault(item["lease"], item)
            if (not automatic or state != "leased" or not isinstance(more, list)
                    or not valid_window or len(more) >= window or len(owned) != len(more) + 1
                    or any("batch" in item or "pipeline" in item for item in more)):
                with suppress(OSError, DeviceError):
                    defer_claim(client, WorkerSession(profile), dict(job, batch=list(owned.values())[1:]), "manual")
                raise DeviceError("incompatible batch")
    return job


def defer_claim(client, session, job, pressure):
    """Release a preflight lease before receiving bytes. Never replay a temporary lease."""
    if job["state"] == "job":
        payload = dict(profile=session.profile, lease=job["lease"], reason="interrupted", pressure=pressure)
        state_of(_surface_call(client, "fail", payload), "failed", "stale")
    elif "batch" in job:
        session.return_unused(client, [job, *job["batch"]], pressure)
    else:
        session.interrupted = (client, job["lease"], pressure)
        session.release(client)


class OriginalCache:
    """One pairing, no disk. Keys include the current independently authorized copy."""
    def __init__(self):
        self.lock = Lock()
        self.items = OrderedDict()
        self.size = 0

    def clear(self):
        with self.lock:
            self.items.clear()
            self.size = 0

    def access(self, key, data=None):
        now = time.monotonic()
        with self.lock:
            while self.items and (next(iter(self.items.values()))[0] <= now or
                                  (data is not None and (self.size + len(data) > 256 << 20 or len(self.items) >= 64))):
                self.size -= len(self.items.popitem(last=False)[1][1])
            if key in self.items:
                return self.items[key][1]
            if data is not None:
                self.items[key] = (now + 90, bytes(data))
                self.size += len(data)


def _stream(client, session, encoder, head, busy, notify, sleep, stopped, cancelled, extensions, refill, cache):
    """Only the owner runs inference and manages leases. I/O workers return immutable outcomes."""
    pending = deque([head, *head["batch"]])
    full = head["pipeline"] == 16
    depth = 8 if full else BATCH_LIMIT if session.profile in VECTORS else 2
    prepared = {}
    writes = deque()
    paused, game = Event(), Event()
    pressure = "manual"
    profile = session.profile
    more = None
    can_refill = full and len(pending) == 16 and refill is not None
    last = None
    delay = head.get("delay", 0)

    def halt():
        if paused.is_set() or stopped() or cancelled() or game.is_set():
            return True
        if busy():
            game.set()
            return True
        return False

    def load(job):
        direct = job.get("direct") or {}
        if not isinstance(direct, dict):
            return "digest"
        size = direct.get("size")
        key = None
        if (cache is not None and isinstance(job.get("copyKey"), str) and isinstance(job.get("frame"), str)
                and isinstance(direct.get("path"), str) and type(size) is int and 0 < size <= PREFETCH_LIMIT
                and direct["path"].rpartition(".")[2].lower() in extensions):
            key = (job["copyKey"], job["frame"], direct["path"], size)
            data = cache.access(key)
            if data is not None:
                return data, dict(size=size, digest=job["frame"].rsplit(".", 1)[-1])

        def read(**fields):
            return client.call("jobs.input", dict(profile=profile, lease=job["lease"], **fields))

        result = _original(job, read, extensions, False, lambda: "stopping" if halt() else None,
                           lambda item: _read_direct(client, item, extensions, halt), expected_size=size)
        if key and not isinstance(result, str) and not halt():
            cache.access(key, result[0])
        return result

    def report(state):
        nonlocal last
        if last and notify:
            notify(last)
        last = state

    def publish(item, result):
        if halt():
            return None
        try:
            return process(client, encoder, item, busy, profile=profile, prepared=result, pause_batch=paused.set)
        except (OSError, DeviceError):
            paused.set()
            raise

    def drain():
        item, future = writes[0]
        result = future.result()
        writes.popleft()
        if result is None:
            pending.appendleft(item)
        else:
            report(result)

    def collect():
        nonlocal more, can_refill, delay
        future, more = more, None
        group = future.result()
        if group:
            pending.extend([group, *group.get("batch", [])])
            delay = group.get("delay", 0)
            can_refill = group.get("pipeline") == 16 and len(group["batch"]) == 15

    def prefetch():
        for i, job in enumerate(pending):
            if i >= depth or halt():
                break
            direct = job.get("direct")
            size = direct.get("size") if isinstance(direct, dict) else None
            if type(size) is not int or not 0 < size <= PREFETCH_LIMIT:
                break
            if job["lease"] not in prepared:
                prepared[job["lease"]] = reads.submit(load, job)

    with (ThreadPoolExecutor(max_workers=3 if full else 1) as reads,
          ThreadPoolExecutor(max_workers=1) as writer, ThreadPoolExecutor(max_workers=1) as claims):
        try:
            while pending or more:
                while writes and (writes[0][1].done() or len(writes) > 4):
                    drain()
                if halt():
                    break
                if more and (not pending or more.done()):
                    collect()
                if not pending:
                    break
                if can_refill and len(pending) <= 8:
                    more = claims.submit(refill)
                    can_refill = False
                prefetch()
                if notify:
                    notify("working")
                session.forget()
                batch = profile in VECTORS and callable(getattr(encoder, "batch", None))
                count = min(BATCH_LIMIT, len(pending)) if batch else 1
                group, inputs = [], []
                for i in range(count):
                    item = pending[i]
                    future = prepared.pop(item["lease"], None)
                    if i and future is None:
                        break
                    original = future.result() if future else load(item)
                    if halt() or original == "stopping":
                        break
                    group.append(item)
                    inputs.append(original)
                if not group or halt():
                    break
                if profile == SAM_PROFILE:
                    item = pending.popleft()
                    prefetch()
                    session.interrupted = (client, item["lease"], "")
                    result = process(client, encoder, item, busy, cancelled=cancelled, stopped=stopped,
                                     profile=profile, session=session, loaded=inputs[0], pause_batch=paused.set)
                    session.interrupted = None
                    report(result)
                    continue
                try:
                    valid = [row[0] for row in inputs if not isinstance(row, str)]
                    if batch and len(valid) > 1:
                        rows = encoder.batch(iter(valid))
                        if len(rows) != len(valid):
                            raise ValueError("wrong vector count")
                        fields = [_vector_fields(row, profile) for row in rows]
                    else:
                        fields = [_submission(encoder, data, profile, None) for data in valid]
                except Exception:
                    if cancelled():
                        break
                    raise EncoderStopped() from None
                outputs = iter(fields)
                for item, row in zip(group, inputs):
                    if halt():
                        break
                    result = row if isinstance(row, str) else (next(outputs), row[1])
                    pending.popleft()
                    writes.append((item, writer.submit(publish, item, result)))
                del inputs, valid, original
            while writes:
                drain()
            if game.is_set():
                pressure = "game"
            if halt():
                if last and notify:
                    notify(last)
                return "game" if game.is_set() else "paused" if paused.is_set() else "stopping"
            if delay:
                sleep(delay)
            return last or "waiting"
        finally:
            paused.set()
            if more:
                with suppress(OSError, DeviceError):
                    collect()
            for item, future in writes:
                try:
                    result = future.result()
                except (OSError, DeviceError):
                    result = None
                if result is None:
                    pending.append(item)
                elif notify:
                    notify(result)
            for future in prepared.values():
                future.cancel()
            reads.shutdown(wait=True)
            if pending:
                with suppress(OSError, DeviceError):
                    session.return_unused(client, list(pending), pressure)


def perform_claim(client, session, encoder, job, *, busy, notify, sleep, stopped, cancelled, extensions=EXTENSIONS,
                  automatic=False, refill=None, cache=None):
    if automatic and job.get("pipeline") in (4, 16) and job["state"] == "leased":
        return _stream(client, session, encoder, job, busy, notify, sleep, stopped, cancelled,
                       extensions, refill, cache)
    if job["state"] == "job":
        return _surface_task(client, job, encoder, busy, lambda: stopped() or cancelled(), notify, sleep,
                             session, extensions)
    batched = automatic and "batch" in job
    pending = [job, *job["batch"]] if batched else [job]
    next_job = {a["lease"]: b for a, b in zip(pending, pending[1:])}
    paused = Event()
    game = Event()
    future = None

    def halt():
        if paused.is_set() or stopped() or cancelled() or game.is_set():
            return True
        if busy():
            game.set()
            return True
        return False

    def read_direct(item):
        nonlocal future
        original = (future[1].result() if future is not None and future[0] is item else
                    _read_direct(client, item, extensions, lambda: cancelled() or busy()))
        future = None
        # Only overlap a single small, verified file. Larger originals and
        # all authenticated fallback requests run serially on the main loop.
        following = next_job.get(item["lease"])
        if following and not halt():
            direct = following.get("direct")
            if (isinstance(direct, dict) and type(direct.get("size")) is int
                    and 0 < direct["size"] <= PREFETCH_LIMIT):
                future = (following, pool.submit(_read_direct, client, following, extensions, halt))
        return original

    with ThreadPoolExecutor(max_workers=1) as pool:
        pressure = "manual"
        try:
            vectors = None
            if (len(pending) > 1 and session.profile in VECTORS
                    and callable(getattr(encoder, "batch", None)) and not halt()):
                if notify:
                    notify("working")
                try:
                    vectors = _batch_vectors(client, pending, encoder, extensions, read_direct, halt)
                except EncoderStopped:
                    if not cancelled():
                        raise
                    return "stopping"
            while pending:
                if batched and halt():
                    if game.is_set():
                        pressure = "game"
                        return "game"
                    return "paused" if paused.is_set() else "stopping"
                session.forget()
                item = pending.pop(0)
                session.interrupted = (client, item["lease"], "")
                if notify and vectors is None:
                    notify("working")
                state = process(client, encoder, item, busy, cancelled=cancelled, stopped=stopped,
                                profile=session.profile, session=session, extensions=extensions,
                                read_direct=read_direct if automatic else None,
                                pause_batch=paused.set if batched else None,
                                prepared=vectors[item["lease"]] if vectors is not None else None)
                session.interrupted = None
                if state == "paused":
                    pressure = "game"
                    return "game"
                if state == "stopping":
                    return state
                if pending and notify:
                    notify(state)
                if not paused.is_set():
                    sleep(item.get("delay", 0))
            return state
        finally:
            paused.set()
            if pending:
                # A failed return is retried before the next demand. Preserve
                # any original encoder failure and its already confirmed outcome.
                with suppress(OSError, DeviceError):
                    session.return_unused(client, pending, pressure)


def run(client, args, warmup, *, busy=gaming, sleep=time.sleep, notify=None,
        stopped=lambda: False, cancelled=lambda: False, cooldown=None, session=None, profile=PROFILE,
        waiting_poll=None):
    """Stop between tasks on pause, or yield at a chunk boundary on exit."""
    session = session or WorkerSession(profile)
    if session.profile != profile:
        raise DeviceError("incompatible worker session")
    try:
        return _run(client, args, warmup, busy, sleep, notify, stopped, cancelled, cooldown, session, waiting_poll)
    finally:
        session.forget()


def _run(client, args, warmup, busy, sleep, notify, stopped, cancelled, cooldown, session, waiting_poll):
    report = notify or (lambda state: print(state, flush=True))
    profile = session.profile
    encoder = None
    previous = None
    while not stopped():
        try:
            if session.interrupted:
                outcome = session.release(client)
                if notify and outcome:
                    notify(outcome)
                if stopped():
                    return
            if encoder is None:
                state = state_of(client.call("jobs.check", dict(profile=profile)), "ready", "paused", "disabled")
                if state == "ready" and not args.check and busy():
                    state = "game"
            else:
                playing = busy()
                if session.retained and (playing or time.monotonic() >= session.retained.expires):
                    session.forget()
                capable = (profile == SAM_PROFILE and args.device == "cuda"
                           and callable(getattr(encoder, "surface", None)))
                job = claim_next(client, profile, device=args.device, playing=playing, surface=capable,
                                 stopped=lambda: stopped() or cancelled())
                state = job["state"]
                if state in ("leased", "job"):
                    state = perform_claim(client, session, encoder, job, busy=busy, notify=notify,
                                          sleep=sleep, stopped=stopped, cancelled=cancelled)
                    if state == "stopping":
                        return
                elif state == "paused" and playing:
                    state = "game"
        except EncoderStopped as error:
            if error.outcome:
                session.interrupted = None
            raise
        except (OSError, DeviceOffline):
            if not args.serve:
                raise
            state = "offline"
        except KeyboardInterrupt:
            if session.interrupted:
                # Best effort only. A second Ctrl+C or a lost connection falls
                # back to normal expiry, and a committed submit is immutable.
                with suppress(OSError, DeviceError, ValueError):
                    session.release(client)
            raise
        if state not in ("accepted", "waiting"):
            session.forget()
        if state == "ready" and not args.check:
            if stopped():
                return
            if notify:
                previous = None
                notify("starting")
            encoder = warmup()
            continue
        if state in ("accepted", "retry", "failed", "stale"):
            report(state)
            previous = None
            continue
        if state == "game" and not notify:
            state = "paused"
        if state not in ("waiting", "ready", "paused", "game") and not (args.serve and state in ("offline", "disabled")):
            raise DeviceError(state)
        if cooldown and encoder is not None and state in ("game", "paused", "offline", "disabled"):
            encoder = None
            cooldown()
        if state != previous:
            report(state)
            previous = state
        if not args.serve and (args.check or state not in ("paused", "game")):
            return
        delay = waiting_poll if state == "waiting" and waiting_poll is not None else args.poll
        sleep(min(delay, 2) if session.retained else delay)


def dpapi_state():
    try:
        api = windows_dpapi()
        sample = os.urandom(32)
        sealed = api.CryptProtectData(sample, "Luma", None, None, None, 1)
        if sealed and sealed != sample and api.CryptUnprotectData(sealed, None, None, None, 1)[1] == sample:
            return "ok"
    except DeviceError:
        return "missing"
    except Exception:
        pass
    return "failed"


def cuda_report():
    try:
        import torch
        runtime = torch.version.cuda
        if not runtime:
            return {"state": "cpu-only"}
        if not torch.cuda.is_available():
            return {"state": "unavailable"}
        # The encoder selects the default visible CUDA device. Don't enumerate
        # other adapters or include the GPU name, UUID or driver error text.
        gpu = torch.cuda.get_device_properties(0)
        if (not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", runtime)
                or any(type(n) is not int for n in (gpu.major, gpu.minor, gpu.total_memory))
                or gpu.major <= 0 or gpu.minor < 0 or gpu.total_memory < 1024 * 1024):
            return {"state": "failed"}
        return dict(state="ok", runtime=runtime, capability=f"{gpu.major}.{gpu.minor}",
                    vramMiB=gpu.total_memory // (1024 * 1024))
    except Exception:
        return {"state": "failed"}


def _missing_runtime(device):
    from embedding_gemma import PACKAGES
    from encoder import GEMMA_560, missing_packages
    if GEMMA_560 != GEMMA_ID:
        raise ValueError("incompatible Gemma profile")
    return missing_packages(device, PACKAGES)


def node_report():
    """Local Windows/CUDA prerequisites only. No pairing, model or scheduler."""
    windows = sys.platform == "win32"
    actions = []
    missing = []
    if not windows:
        actions.append("Use the Windows worker account.")
    if sys.version_info[:2] != (3, 11) or sysconfig.get_platform() != "win-amd64":
        actions.append("Create a Windows x64 Python 3.11 environment.")
    try:
        for name in ("Semantic/encoder.py", "Semantic/embedding_gemma.py"):
            path = HERE.parent / name
            if path.is_symlink() or not path.is_file():
                raise ImportError
        missing = _missing_runtime("cuda")
    except (ImportError, OSError, SyntaxError, ValueError):
        actions.append("Verify the ZIP and extract the full worker kit again.")
        return dict(ready=False, windows=windows, missing=[], dpapi="skipped", cuda={"state": "skipped"},
                    actions=actions)
    dpapi = "unsupported"
    cuda = {"state": "unsupported"}
    if windows:
        dpapi = dpapi_state()
        if dpapi == "missing":
            missing.append("pywin32")
        elif dpapi != "ok":
            actions.append("Repair DPAPI for this Windows user before pairing.")
        if any(pin.startswith("torch==") for pin in missing):
            cuda = {"state": "missing"}
        else:
            cuda = cuda_report()
            if cuda["state"] == "cpu-only":
                actions.append("Install the CUDA build of torch from trusted offline wheels.")
            elif cuda["state"] != "ok":
                actions.append("Check the NVIDIA driver, visible GPU and CUDA build of torch.")
    if missing:
        actions.append("Install the missing versions from trusted offline wheels and run pip check.")
    return dict(ready=not actions, windows=windows, missing=missing, dpapi=dpapi, cuda=cuda, actions=actions)


def model_report(args):
    """Verify and warm up the actual offline model without touching credentials."""
    if getattr(args, "face", False):
        report = dict(**FACE_TARGET, device="cuda")
        try:
            prepare_faces(args.model)
        except Exception:
            return dict(report, ready=False, actions=["Check SCRFD-10GF, LVFace-B, both license files and ONNX Runtime GPU with CUDA."])
        return dict(report, ready=True, actions=[])
    target = GEMMA_TARGET
    profile = target["profile"]
    report = dict(**target, device=args.device, ready=False, vectorBytes=0)
    try:
        if gaming():
            return dict(report, actions=["Close the full-screen game before testing the model."])
        if sys.version_info[:2] != (3, 11):
            return dict(report, actions=["Use Python 3.11."])
        with ExitStack() as runtime:
            prepare(args, runtime, profile=profile)
    except Exception:
        return dict(report, actions=["Check Gemma 2 checkpoint files and the isolated CUDA runtime."])
    return dict(report, ready=True, vectorBytes=VECTORS[profile].size, actions=[])


def local_files(*paths):
    """Offline presence check only. Inference verifies the pinned assets on start."""
    try:
        for parent in dict.fromkeys(parent for path in paths for parent in reversed(path.parents)):
            check_local_directory(parent)
        for path in paths:
            info = path.lstat()
            if (not stat.S_ISREG(info.st_mode) or not info.st_size
                    or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT):
                return False
    except (OSError, ValueError):
        return False
    return True


def surface_assets(directory):
    root = directory.absolute() / "mhr"
    return local_files(root / "rig.npz", root / "lod1.npz", root / "LICENSE.txt")


def prepare_faces(directory):
    """Require the shared, verified CUDA sessions before requesting any input."""
    import detector
    import numpy as np
    if (getattr(detector, "FACE_PROFILE", None) != FACE_PROFILE or set(detector.WEIGHTS) != set(FACE_FILES)
            or not local_files(*(directory.absolute() / name for name in FACE_FILES))):
        raise ValueError("check face-v2 models, license files and detector version")
    # load verifies the exact bytes it passes to ORT, checks both providers,
    # disables fallback and runs both networks on synthetic input.
    try:
        engine = detector.load(directory, backend="cuda")
    except Exception:
        raise ValueError("SCRFD-10GF + LVFace-B CUDA preflight failed. Check models, licenses and ONNX Runtime GPU.") from None

    def encode(data):
        try:
            image = decode(data, pose=True)
        except Exception:
            return None
        digest = base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode()
        bgr = np.ascontiguousarray(np.asarray(image)[:, :, ::-1])
        return dict(width=image.width, height=image.height, digest=digest,
                    detections=detector.detect_normalized(bgr, *engine))

    return encode


class _Selection:
    """One detached v4 result. Expire it even when the worker is blocked in a socket or pipe."""

    def __init__(self):
        self.lock = Lock()
        self.pending = self.timer = None

    def discard(self, deadline=None):
        with self.lock:
            if self.pending and (deadline is None or deadline == self.pending[0]):
                self.pending = None
                self.timer.cancel()
                self.timer = None

    def keep(self, pose, focal35, choose):
        with self.lock:
            deadline = time.monotonic() + SELECTION_SECONDS
            self.pending = (deadline, (pose["width"], pose["height"], pose["digest"], focal35), choose)
            self.timer = Timer(SELECTION_SECONDS, self.discard, args=(deadline,))
            self.timer.daemon = True
            self.timer.start()

    def reuse(self, *, guide, width, height, digest, focal35=None):
        with self.lock:
            if not self.pending:
                return None
            deadline, view, choose = self.pending
        if time.monotonic() >= deadline:
            self.discard(deadline)
            return None
        if view != (width, height, digest, focal35):
            return None
        # An unmatched selection is final. Never also download this image.
        return dict(surface=choose(guide))


def prepare_pose(directory, *, sam=False, trace=None):
    import rtmpose
    check_local_directory(directory)
    surface = False
    if sam and trace is None and surface_assets(directory):
        try:
            import onnx
            if onnx.__version__ == "1.18.0":
                infer = rtmpose.load(directory, cuda=True, sam=True, trace=trace, surface=True)
                surface = True
        except Exception:
            # Optional dependencies, assets or graph outputs may be unavailable.
            # Release the failed load before retrying the unmodified v4 session.
            pass
    if not surface:
        infer = rtmpose.load(directory, cuda=True, sam=sam, trace=trace)

    def encode(data):
        try:
            image = decode(data, pose=True)
        except Exception:
            return None
        return infer(image)

    if surface:
        selection = _Selection()

        def capture(data):
            selection.discard()
            try:
                image, lens = decode(data, pose=True, with_focal=True)
            except Exception:
                return None
            pose, choose = infer(image, focal35=lens, retain=True)
            fields = dict(pose=pose)
            if lens is not None:
                fields["focal35"] = lens
            if any("guide" in body for body in pose["bodies"]):
                selection.keep(pose, lens, choose)
                fields["retained"] = True
            return fields

        def infer_surface(data, *, guide, width, height, digest, focal35=None):
            try:
                image = decode(data, pose=True)
            except Exception:
                raise SurfaceInputError("decode") from None
            if (image.size != (width, height)
                    or base64.b64encode(hashlib.sha256(image.tobytes()).digest()).decode() != digest):
                raise SurfaceInputError("digest")
            return infer(image, guide=guide, **({"focal35": focal35} if focal35 is not None else {}))

        encode.surface = infer_surface
        encode.capture = capture
        encode.reuse = selection.reuse
        encode.discard = selection.discard
    if trace:
        encode.end_profiling = infer.end_profiling
    return encode


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--config", type=Path)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--device", choices=["cuda", "cpu"], default="cuda")
    pose = parser.add_mutually_exclusive_group()
    pose.add_argument("--rtmpose", action="store_true", help="opt in to the CUDA v3 pose queue")
    pose.add_argument("--sam3d", action="store_true", help="opt in to RTMPose + SAM 3D Body v4")
    pose.add_argument("--gemma", action="store_true", help="use the isolated EmbeddingGemma 2 560 CUDA runtime")
    pose.add_argument("--face", action="store_true", help="extract SCRFD-10GF + LVFace-B candidates on CUDA")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--experimental", action="store_true")
    mode.add_argument("--check", action="store_true", help="check device TLS and scheduler without claiming work")
    mode.add_argument("--check-runtime", action="store_true", help="check offline package versions before pairing")
    mode.add_argument("--check-node", action="store_true", help="diagnose local Windows, DPAPI and CUDA offline")
    mode.add_argument("--check-model", action="store_true", help="verify and encode a synthetic image offline")
    parser.add_argument("--serve", action="store_true", help="keep polling while idle or disconnected")
    parser.add_argument("--poll", type=int, choices=range(1, 16), default=15, metavar="SECONDS")
    args = parser.parse_args()
    use_pose = args.rtmpose or args.sam3d
    if args.face and (args.check_node or args.check_runtime or args.device != "cuda"):
        parser.error("use --face with --check-model, --check or --experimental on a Windows CUDA node")
    if args.gemma and args.device != "cuda":
        parser.error("Gemma worker requires CUDA")
    if use_pose and (args.device != "cuda" or args.check_runtime or args.check_node or args.check_model
                     or (args.experimental and not args.model)):
        parser.error("pose requires CUDA and --check or --experimental --model DIRECTORY")
    if args.check_node:
        if len(sys.argv) != 2 + int(args.gemma):
            parser.error("use --check-node alone or with --gemma")
        # Vendor warnings may contain local paths. The CLI emits only our report.
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            report = node_report()
        print(json.dumps(dict(report, **GEMMA_TARGET)))
        raise SystemExit(0 if report["ready"] else 1)
    if args.check_runtime:
        missing = _missing_runtime(args.device)
        if sys.version_info[:2] != (3, 11):
            missing.insert(0, "Python 3.11")
        try:
            windows_dpapi()
        except DeviceError:
            missing.append("pywin32")
        if missing:
            parser.error("required: " + " ".join(missing))
        print("dependencies ready")
        return
    if (args.experimental or args.check_model) and not args.model:
        if os.name != "nt":
            parser.error("provide --model for local encoding")
        folder = FACE_FOLDER if args.face else GEMMA_FOLDER
        args.model = DEFAULT_MODEL.parent / folder / "model"
    if args.check_model:
        if args.config or args.serve:
            parser.error("use --check-model without --config or --serve")
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            report = model_report(args)
        print(json.dumps(report))
        raise SystemExit(0 if report["ready"] else 1)
    try:
        with ExitStack() as runtime:
            client = DeviceClient.load(args.config or worker_credential())
            if args.face:
                run(client, args, lambda: prepare_faces(args.model), profile=FACE_PROFILE)
            elif use_pose:
                if args.sam3d:
                    from sam_body import PROFILE as pose_profile
                else:
                    from rtmpose import PROFILE as pose_profile
                run(client, args, lambda: prepare_pose(args.model, sam=args.sam3d), profile=pose_profile)
            else:
                profile = GEMMA_PROFILE
                run(client, args, lambda: prepare(args, runtime, profile=profile), profile=profile)
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except (DeviceError, ValueError) as error:
        parser.error(str(error))
    except Exception:
        parser.error("check worker credentials, connection, local model and runtime")


if __name__ == "__main__":
    main()
