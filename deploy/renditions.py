"""Version-checked original reads and oriented JPEG generation shared by Mac and Web."""
import base64
from contextlib import contextmanager
from functools import cache
import io
import os
from pathlib import Path
import stat
from threading import Lock

from PIL import Image, ImageOps

import ingest
import protection
import ratings

SIZES = {"thumb": 480, "preview": 2560}
JPEG = {"jpg", "jpeg"}
BITMAP = JPEG | {"png", "heic", "heif", "tiff", "tif", "avif"}
BITMAP_SETUP = Lock()


@contextmanager
def source_folder(base, volume, path):
    parts = path.split("/")
    if any(not p or p.startswith(".") for p in parts):
        raise OSError("Invalid folder")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    folder = os.open(base, flags)
    try:
        root = os.fstat(folder)
        if (root.st_dev, root.st_ino) != volume:
            raise OSError("Originals volume changed")
        for part in parts[:-1]:
            child = os.open(part, flags, dir_fd=folder)
            os.close(folder)
            folder = child
        yield folder, parts[-1]
    finally:
        os.close(folder)


def check_observation(folder, key, stamps):
    if ingest.receipt(folder, key) == {}:
        raise ingest.Changed("Transfer in progress")
    ingest.verify_members(folder, [stamps])


@contextmanager
def original(base, volume, member, stamps):
    with source_folder(base, volume, member["path"]) as (folder, name):
        candidate = "sha256" not in member
        if candidate:
            check_observation(folder, ingest.group_key(name), stamps)
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or ingest.stamp(info) != stamps[name]:
                raise OSError("Source changed")
            yield source
            if ingest.stamp(os.fstat(fd)) != stamps[name]:
                raise OSError("Source changed")
        if candidate:
            check_observation(folder, ingest.group_key(name), stamps)
            ingest.require_volume(base, volume)


@cache
def bitmap_formats():
    try:
        from pillow_heif import register_heif_opener
    except ModuleNotFoundError as error:
        if error.name != "pillow_heif":
            raise
        # The JPEG-only NAS preview uses Alpine's native Pillow package.
        return ("JPEG", "PNG", "TIFF")

    register_heif_opener()
    return ("JPEG", "PNG", "HEIF", "TIFF", "AVIF")


def camera_thumbnail(image):
    """Read a declared grid preview, never a stereo view or an HDR gain map."""
    try:
        width, height = image.size
        exif = image.getexif()
        orientation = exif.get(274, 1)
        if image.format == "MPO":
            frames = image.mpinfo[0xB002]
            if (len(frames) != 2 or frames[0]["Attribute"]["MPType"] != "Baseline MP Primary Image"
                    or frames[1]["Attribute"]["MPType"] not in (
                        "Large Thumbnail (Full HD Equivalent)", "Large Thumbnail (VGA Equivalent)")):
                return image
            image.seek(1)
            small = image
        else:
            thumbnail = exif.get_ifd(-1)  # EXIF IFD1
            offset, length = thumbnail[513], thumbnail[514]
            # TIFF offsets start after the six-byte Exif prefix.
            data = image.info["exif"][6 + offset:6 + offset + length]
            if len(data) != length or thumbnail.get(274, orientation) != orientation:
                return None
            small = Image.open(io.BytesIO(data), formats=("JPEG",))
        # A 3:2 camera can pad the preview to 1616x1080. Preserve the
        # primary aspect and orientation, and never enlarge a tiny IFD1.
        size = SIZES["thumb"]
        if (not size <= max(small.size) <= max(width, height)
                or abs(small.width * height - small.height * width) > small.height * width * 0.01):
            return None
        scale = size / max(width, height)
        small.draft("RGB", (size, size))
        result = small.resize((round(width * scale), round(height * scale)), Image.Resampling.LANCZOS)
        result.getexif()[274] = orientation
        return result
    except (LookupError, EOFError, OSError, ValueError, TypeError, SyntaxError, Image.DecompressionBombError):
        return None


def jpeg(source, ext, kind):
    if ext in BITMAP:
        # Register the plugin once even on concurrent first requests.
        with BITMAP_SETUP:
            formats = bitmap_formats()
        image = Image.open(source, formats=formats)
        if kind == "thumb" and ext in JPEG and (image.format == "MPO" or "exif" in image.info):
            small = camera_thumbnail(image)
            if small:
                image = small
            elif image.format == "MPO":
                # A failed seek or decode may have left the MPO on another view.
                image = Image.open(source, formats=formats)
        if kind in SIZES:
            image.draft("RGB", (SIZES[kind], SIZES[kind]))
        ImageOps.exif_transpose(image, in_place=True)
        if image.mode != "RGB":
            image = image.convert("RGB")
    else:
        import rawpy

        try:
            with rawpy.imread(source) as raw:
                image = Image.fromarray(raw.postprocess(half_size=kind == "thumb"))
        except rawpy.LibRawError as error:
            raise OSError("Cannot decode RAW") from error
    if kind in SIZES:
        image.thumbnail((SIZES[kind], SIZES[kind]), Image.Resampling.LANCZOS)
    output = io.BytesIO()
    image.save(output, "JPEG", comment=b"", quality={"thumb": 83, "preview": 89, "full": 95}[kind])
    return output.getvalue()


def thumbnails(db, device, payload):
    """Only verified revisions from the calling Mac's current inventory."""
    revisions = payload.get("revisions")
    if (not isinstance(revisions, list) or not 1 <= len(revisions) <= 8 or
            any(type(r) is not int or not 0 < r < 2**63 for r in revisions)):
        raise ValueError("Invalid thumbnail batch")
    if (not protection.check(db, device, {"token": payload.get("token")})["current"] or
            not protection.current_inventory(db, device, payload.get("inventory"))):
        return {"state": "stale"}
    rows = db.execute("""
        SELECT revision, device, inode, stamps, files
        FROM public.nas_volume, public.nas_groups g
        WHERE online AND g.state='ready' AND revision=ANY(%s::bigint[])
          AND NOT EXISTS (SELECT FROM public.ai_deletions d
                          WHERE d.location=g.location AND d.revision=g.revision AND d.action<>'restore')
    """, (revisions,)).fetchall()
    tiles = {}
    root = Path(os.getenv("WEB_ORIGINALS", "/originals"))
    for revision, device, inode, stamps, files in rows:
        primary = ratings.primary(files)
        for member in sorted(files, key=lambda f: Path(f["path"]).suffix.lower()[1:] not in JPEG):
            ext = Path(member["path"]).suffix.lower()[1:]
            if ext not in JPEG and member is not primary:
                continue
            try:
                with original(root, (device, inode), member, stamps) as source:
                    data = jpeg(source, ext, "thumb")
                tiles[str(revision)] = base64.b64encode(data).decode("ascii")
                break
            except (OSError, ValueError, RuntimeError, Image.DecompressionBombError):
                continue
    return {"state": "ok", "tiles": tiles}
