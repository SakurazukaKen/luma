"""Version-checked original reads and oriented JPEG generation shared by Mac and Web."""
import base64
from contextlib import contextmanager
from functools import cache
import io
import math
import os
from pathlib import Path
import stat
import subprocess
import sys
from threading import Lock

from PIL import Image, ImageOps

if __name__ != "__main__":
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
            current = ingest.stamp(info)
            if not stat.S_ISREG(info.st_mode) or not ingest.matches_file(
                    folder, name, stamps[name], current, member.get("sha256")):
                raise OSError("Source changed")
            yield source
            if ingest.stamp(os.fstat(fd)) != current:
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


def portrait(source, box):
    """Crop in the upright original. Never enlarge a whole-photo thumbnail."""
    with BITMAP_SETUP:
        formats = bitmap_formats()
    with Image.open(source, formats=formats) as image:
        left, top, right, bottom = box
        # Allow decoder subsampling only if the face itself retains enough
        # pixels in either orientation. Do not use an embedded preview.
        required = math.ceil(384 / (1.52 * max(right - left, bottom - top)))
        image.draft("RGB", (required, required))
        # Calculate the crop upright, then map its edges back to the sensor.
        # Rotation of a 60 MP frame needs another ~230 MiB at peak.
        orientation = image.getexif().get(274, 1)
        w, h = image.size[::-1] if orientation in (5, 6, 7, 8) else image.size
        side = min(w, h, math.ceil(1.52 * max((right-left)*w, (bottom-top)*h)))
        x = min(w-side, max(0, math.floor((left+right)*w/2 - side/2)))
        y = min(h-side, max(0, math.floor((top+bottom)*h/2 - side*.53)))
        if orientation in (2, 3, 6, 7):
            x = w - x - side
        if orientation in (3, 4, 7, 8):
            y = h - y - side
        if orientation in (5, 6, 7, 8):
            x, y = y, x
        square = image.crop((x, y, x+side, y+side))
        square.getexif()[274] = orientation
        ImageOps.exif_transpose(square, in_place=True)
        if square.mode != "RGB":
            square = square.convert("RGB")
        square.info.clear()
    output = io.BytesIO()
    square.resize((384, 384), Image.Resampling.LANCZOS).save(output, "JPEG", quality=94, subsampling=0)
    return base64.b64encode(output.getvalue()).decode("ascii")


# One short-lived decoder across all clients. A long-running device worker
# must not retain full-frame allocations between requests. Only the already
# authorized descriptor is passed through, never a client path or DB handle.
PORTRAIT_SLOT = Lock()


def isolated_portrait(source, box):
    with PORTRAIT_SLOT:
        try:
            # Unraid mounts the approved packages outside site-packages.
            packages = str(Path(Image.__file__).resolve().parents[1])
            result = subprocess.run([sys.executable, "-s", "-B", __file__, *map(str, box)],
                                    stdin=source, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                    check=True, timeout=6,
                                    env={"PYTHONPATH": packages, "PYTHONSAFEPATH": "1"})
        except subprocess.SubprocessError as error:
            raise OSError("Portrait decoder unavailable") from error
        return result.stdout.decode("ascii")


class PortraitQueue:
    """One offline producer. Reconcile both wall tabs when their snapshot changes."""

    def __init__(self):
        self.version = None
        self.pending = []
        self.refresh_at = 0

    def reconcile(self, db, horizon):
        import face_groups

        if not db.execute("SELECT to_regclass('luma_ai.face_portraits')").fetchone()[0]:
            db.execute("""
                CREATE TABLE IF NOT EXISTS luma_ai.face_portraits(
                    member uuid PRIMARY KEY REFERENCES luma_ai.face_members(id) ON DELETE CASCADE,
                    profile text NOT NULL, frame text NOT NULL, box double precision[] NOT NULL,
                    jpeg bytea NOT NULL, FOREIGN KEY(profile,frame)
                    REFERENCES luma_ai.jobs(profile,frame) ON DELETE CASCADE);
                REVOKE ALL ON luma_ai.face_portraits FROM PUBLIC
            """)
        # Match face_groups.page, including a hidden or unavailable chosen
        # member falling back to the first visible member of the group.
        wanted = []
        for ignored in (False, True):
            rows, params = face_groups.visible(db, horizon, ignored=ignored)
            wanted.extend(db.execute(f"""
                WITH records AS MATERIALIZED ({rows}), selected AS (
                    SELECT coalesce(min(r.seq) FILTER(WHERE r.id=c.cover),min(r.seq)) AS chosen,
                           count(*) AS size
                    FROM luma_ai.face_clusters c JOIN records r ON r.cluster=c.id GROUP BY c.id
                )
                SELECT r.id,r.frame,r.box,r.location,r.revision FROM selected s
                JOIN records r ON r.seq=s.chosen ORDER BY s.size DESC,s.chosen
            """, params).fetchall())
        db.execute("""
            DELETE FROM luma_ai.face_portraits p WHERE NOT (member=ANY(%s::uuid[]))
              OR NOT EXISTS (SELECT FROM luma_ai.face_members m WHERE m.id=p.member
                             AND m.frame=p.frame AND m.box=p.box AND m.slot IS NOT NULL)
        """, ([r[0] for r in wanted],))
        done = {key for key, in db.execute("SELECT member FROM luma_ai.face_portraits")}
        return [r for r in reversed(wanted) if r[0] not in done]

    def advance(self):
        import face_groups
        import jobs
        import time
        from server import database

        with database() as db:
            try:
                version, horizon = face_groups.snapshot(db)
            except face_groups.Refused:
                self.version = None
                return False
            if version != self.version or (not self.pending and time.monotonic() >= self.refresh_at):
                self.pending = self.reconcile(db, horizon)
                self.version = version
                self.refresh_at = time.monotonic() + 120
            if not self.pending or jobs.scheduler.read(db, jobs.FACE_PROFILE)["paused"]:
                return False
            key, frame, box, location, revision = self.pending.pop()
            if db.execute("""SELECT 1 FROM luma_ai.task_pauses WHERE queue IN ('all','cluster')
                             AND frame IN ('',%s)""", (frame,)).fetchone():
                return bool(self.pending)
            try:
                with jobs.source(db, location, revision, frame, protection.epoch(db)) as (member, fd):
                    if Path(member["path"]).suffix.lower()[1:] not in BITMAP:
                        return bool(self.pending)
                    with os.fdopen(os.dup(fd), "rb") as stream:
                        data = isolated_portrait(stream, box)
            except (OSError, ValueError, RuntimeError, StopIteration):
                return bool(self.pending)
            # snapshot holds a shared lock on the directory through commit.
            db.execute("""
                INSERT INTO luma_ai.face_portraits(member,profile,frame,box,jpeg)
                SELECT id,%s,frame,box,%s FROM luma_ai.face_members
                WHERE id=%s AND frame=%s AND box=%s AND slot IS NOT NULL
                ON CONFLICT(member) DO NOTHING
            """, (jobs.FACE_PROFILE, base64.b64decode(data), key, frame, box))
            return bool(self.pending)


def portraits(db, device, payload):
    import dispatch_jobs
    import face_groups

    ids = payload.get("members")
    if (payload.keys() != {"token", "inventory", "members"}
            or not isinstance(ids, list) or not 1 <= len(ids) <= 4
            or not all(isinstance(i, str) and face_groups.HANDLE.fullmatch(i) for i in ids)
            or len(set(ids)) != len(ids)
            or not all(isinstance(payload[k], str) and 0 < len(payload[k]) <= 256
                       and payload[k].isascii() and payload[k].isprintable() for k in ("token", "inventory"))):
        return {"state": "invalid"}
    if error := dispatch_jobs.mac_authorization(db, device, payload):
        return error
    try:
        face_groups.snapshot(db)
    except face_groups.Refused as error:
        return {"state": error.state}
    tiles = {}
    if db.execute("SELECT to_regclass('luma_ai.face_portraits')").fetchone()[0]:
        allowed, params = face_groups.copies(db)
        for key, box, frame, jpeg in db.execute(f"""
            SELECT m.id::text,m.box,m.frame,p.jpeg FROM luma_ai.face_members m
            JOIN luma_ai.face_portraits p ON p.member=m.id AND p.frame=m.frame AND p.box=m.box
            WHERE m.id=ANY(%s::uuid[]) AND m.slot IS NOT NULL
              AND EXISTS (SELECT FROM ({allowed}) a WHERE a.frame=m.frame)
        """, (ids, *params)):
            tiles[key] = dict(frame=frame, box=box, jpeg=base64.b64encode(jpeg).decode("ascii"))
    return {"state": "ok", "tiles": tiles, "cacheOnly": True}


if __name__ == "__main__":
    if sys.platform == "linux":
        import resource
        budget = 640 * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_AS, (budget, budget))
    sys.stdout.write(portrait(sys.stdin.buffer, list(map(float, sys.argv[1:]))))
