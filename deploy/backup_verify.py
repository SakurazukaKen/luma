"""Verify pending Mac uploads and sample indexed originals on a read-only NAS mount."""

from contextlib import ExitStack
from datetime import date
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import threading
import unicodedata


_slot = threading.BoundedSemaphore(1)
_MAX_BYTES = 256 * 1024 * 1024


def _stamp(info):
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size <= 0:
        raise ValueError("Not a single regular file")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _verify(root, payload, extensions):
    day, marker, challenge, expected = (payload[k] for k in ("day", "marker", "challenge", "files"))
    if (not isinstance(day, str) or date.fromisoformat(day).isoformat() != day
            or not re.fullmatch(r"[.]luma-transfer-[0-9a-f]{32}", marker)
            or not isinstance(expected, dict) or not 1 <= len(expected) <= 16):
        return False

    with ExitStack() as stack:
        directories = []
        parent = None
        for part in (root, day[:4], day):
            fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            stack.callback(os.close, fd)
            directories.append((parent, part, fd))
            parent = fd

        stamps = {}

        def opened(name):
            f = stack.enter_context(os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                                                      dir_fd=fd), "rb"))
            stamps[name] = _stamp(os.fstat(f.fileno()))
            return f

        # Only the writer with the current random attempt can request this check.
        # A caller cannot ask for arbitrary file hashes, paths or contents.
        receipt = opened(marker).read(1024 * 1024)
        if len(receipt) >= 1024 * 1024 or hashlib.sha256(receipt).hexdigest() != challenge:
            return False
        record = json.loads(receipt)
        if (record["complete"] is not False or not record.get("attempt")
                or len(record["files"]) != len(expected) or set(record["files"]) != set(expected)):
            return False
        remaining = _MAX_BYTES
        for name, digest in expected.items():
            stem, _, ext = name.rpartition(".")
            key = unicodedata.normalize("NFC", stem.lower())
            if (not stem or name.startswith(".") or "/" in name or ext.lower() not in extensions
                    or marker != ".luma-transfer-" + hashlib.sha256(key.encode()).hexdigest()[:32]):
                return False
            f = opened(name)
            size = stamps[name][2]
            remaining -= size
            if remaining < 0:
                return False
            sha = hashlib.sha256()
            while size:
                block = f.read(min(size, 2 * 1024 * 1024))
                if not block:
                    return False
                size -= len(block)
                sha.update(block)
            if base64.b64encode(sha.digest()).decode("ascii") != digest:
                return False
        return (all(_stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) == stamp
                    for name, stamp in stamps.items())
                and all(os.path.samestat(os.stat(part, dir_fd=base, follow_symlinks=False), os.fstat(handle))
                        for base, part, handle in directories))


def verify_batch(db, device_id, payload, extensions):
    groups = payload.get("groups")
    if (not isinstance(groups, list) or not 1 <= len(groups) <= 4
            or not all(isinstance(group, dict) for group in groups)):
        return {"state": "fallback", "reason": "invalid"}
    if not _slot.acquire(blocking=False):
        return {"state": "fallback", "reason": "busy"}
    try:
        identity = db.execute("SELECT device, inode FROM public.nas_volume WHERE online").fetchone()
        db.commit()  # Release the device row before disk I/O, including for face management.
        if not identity:
            return {"state": "fallback", "reason": "offline"}
        root = Path("/originals")
        info = root.lstat()
        if identity != (info.st_dev, info.st_ino) or not os.statvfs(root).f_flag & os.ST_RDONLY:
            return {"state": "fallback", "reason": "volume"}
        # One disk reader, in upload order. Each answer is bound independently
        # to the exact pending marker. Don't discard successful neighbours.
        results = []
        for group in groups:
            try:
                if _verify(root, group, extensions):
                    results.append({"state": "verified", "challenge": group["challenge"]})
                else:
                    results.append({"state": "fallback", "reason": "mismatch"})
            except (OSError, KeyError, TypeError, ValueError, AttributeError, RecursionError):
                results.append({"state": "fallback", "reason": "unreadable"})
        current = root.lstat()
        if (os.path.samestat(info, current) and db.execute(
                "SELECT 1 FROM public.devices WHERE id=%s AND revoked IS NULL", (device_id,)).fetchone()
                and db.execute("SELECT device, inode FROM public.nas_volume WHERE online").fetchone() == identity):
            return {"groups": results}
        return {"state": "fallback", "reason": "changed"}
    except OSError:
        return {"state": "fallback", "reason": "volume"}
    finally:
        _slot.release()


def verify(db, device_id, payload, extensions):
    reply = verify_batch(db, device_id, {"groups": [payload]}, extensions)
    if "groups" in reply:
        return reply["groups"][0]
    return {"state": "fallback"}


def _sample(fd, size):
    """v1, identical to fileSample in Swift. Never a backup receipt."""
    block = 65536
    offsets = (0,) if size <= 3 * block else (0, size // 2, size - block)
    length = size if len(offsets) == 1 else block
    digest = hashlib.sha256()
    for offset in offsets:
        data = os.pread(fd, length, offset)
        if len(data) != length:
            raise OSError("Short sample")
        digest.update(data)
    return base64.b64encode(digest.digest()).decode("ascii")


def _samples_for_group(root, location, files, stamps, cached):
    # Resolve only database paths, never request paths. Do not follow links
    # or join a cached sample to a replacement with the same name and size.
    folder, _, key = location.rpartition("/")
    parts = folder.split("/") if folder else []
    if (any(not p or p.startswith(".") for p in parts) or not 1 <= len(files) <= 16
            or len(stamps) != len(files)):
        raise ValueError("Invalid group")
    with ExitStack() as stack:
        parent, directories = None, []
        for part in [root, *parts]:
            fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            stack.callback(os.close, fd)
            directories.append((parent, part, fd))
            parent = fd
        results, updates = {}, []
        for item in files:
            path, digest = item["path"], item["sha256"]
            prefix, _, name = path.rpartition("/")
            if (prefix != folder or name.startswith(".") or path.startswith("/") or name not in stamps
                    or unicodedata.normalize("NFC", name.rpartition(".")[0].lower()) != key):
                raise ValueError("Invalid member")
            stamp = stamps[name]
            if (_stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) != tuple(stamp)
                    or item["size"] != stamp[2]):
                raise ValueError("New file version")
            hit = cached.get(path)
            if hit and hit[:2] == (digest, stamp):
                value = hit[2]
            else:
                leaf = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
                try:
                    if _stamp(os.fstat(leaf)) != tuple(stamp):
                        raise ValueError("Replaced member")
                    value = _sample(leaf, stamp[2])
                    if _stamp(os.fstat(leaf)) != tuple(stamp):
                        raise ValueError("Changed during read")
                finally:
                    os.close(leaf)
                updates.append((path, digest, json.dumps(stamp), value))
            results[path] = dict(sha256=digest, size=stamp[2], sample=value)
        if (len(results) != len(files)
                or any(_stamp(os.stat(name, dir_fd=fd, follow_symlinks=False)) != tuple(stamp)
                       for name, stamp in stamps.items())
                or any(not os.path.samestat(os.stat(part, dir_fd=base, follow_symlinks=False), os.fstat(handle))
                       for base, part, handle in directories)):
            raise ValueError("Group changed")
        return results, updates


def samples(db, device_id, payload):
    locations = payload.get("locations")
    if (not isinstance(locations, list) or not 1 <= len(locations) <= 16
            or not all(isinstance(k, str) and 0 < len(k) <= 4096 and "\0" not in k for k in locations)):
        return {"state": "invalid"}
    if not _slot.acquire(blocking=False):
        return {"state": "busy"}
    try:
        volume = "SELECT device, inode FROM public.nas_volume WHERE online"
        identity = db.execute(volume).fetchone()
        if not identity:
            return {"state": "offline"}
        groups = db.execute("""
            SELECT location, files, stamps FROM public.nas_groups g
            WHERE state='ready' AND location=ANY(%s)
              AND NOT EXISTS (SELECT FROM public.nas_exclusions e WHERE NOT e.ai
                              AND (e.folder='.' OR starts_with(g.location,e.folder || '/')))
        """, (locations,)).fetchall()
        paths = [item["path"] for _, files, _ in groups if len(files) <= 16 for item in files]
        cached = {path: (digest, stamp, value) for path, digest, stamp, value in db.execute("""
            SELECT path, sha256, stamp, sample FROM public.file_samples_v1 WHERE path=ANY(%s)
        """, (paths,))}
        db.commit()
        root = Path("/originals")
        info = root.lstat()
        if identity != (info.st_dev, info.st_ino) or not os.statvfs(root).f_flag & os.ST_RDONLY:
            return {"state": "offline"}
        result, updates = {}, []
        for location, files, stamps in groups:
            try:
                members, pending = _samples_for_group(root, location, files, stamps, cached)
                result[location] = members
                updates.extend(pending)
            except (OSError, KeyError, TypeError, ValueError, IndexError):
                continue  # A missing answer never attests a file or a group.
        if (not os.path.samestat(info, root.lstat()) or db.execute(volume).fetchone() != identity
                or not db.execute("SELECT 1 FROM public.devices WHERE id=%s AND revoked IS NULL",
                                  (device_id,)).fetchone()):
            return {"state": "changed"}
        if updates:
            with db.cursor() as cursor:
                cursor.executemany("""
                    INSERT INTO public.file_samples_v1(path, sha256, stamp, sample)
                    VALUES (%s, %s, %s::jsonb, %s) ON CONFLICT(path) DO UPDATE SET
                    sha256=excluded.sha256, stamp=excluded.stamp, sample=excluded.sample
                """, updates)
        return {"state": "ok", "groups": result}
    except OSError:
        return {"state": "offline"}
    finally:
        _slot.release()


def cached_samples(db, device_id, payload):
    """One PostgreSQL snapshot. Never touch /originals or take the disk reader slot.
    Only a ready group with a cache miss can be requested for separate sampling.
    """
    locations = payload.get("locations")
    if (not isinstance(locations, list) or not 1 <= len(locations) <= 128
            or not all(isinstance(k, str) and 0 < len(k) <= 4096 and "\0" not in k for k in locations)):
        return {"state": "invalid"}
    rows = db.execute("""
        SELECT g.location, g.stamps, jsonb_array_length(g.files), f->>'path', f->>'sha256',
               f->'size', s.stamp, s.sample
        FROM public.nas_groups g CROSS JOIN LATERAL jsonb_array_elements(g.files) f
        LEFT JOIN public.file_samples_v1 s ON s.path=f->>'path' AND s.sha256=f->>'sha256'
        WHERE g.location=ANY(%s) AND g.state='ready' AND jsonb_array_length(g.files) BETWEEN 1 AND 16
          AND EXISTS (SELECT FROM public.nas_volume WHERE online)
          AND NOT EXISTS (SELECT FROM public.nas_exclusions e WHERE NOT e.ai
                          AND (e.folder='.' OR starts_with(g.location,e.folder || '/')))
    """, (locations,))
    groups, counts, missing, invalid = {}, {}, set(), set()
    for location, stamps, count, path, digest, size, saved, sample in rows:
        folder, _, stem = location.rpartition("/")
        name = path.rpartition("/")[2] if isinstance(path, str) else ""
        stamp = stamps.get(name) if isinstance(stamps, dict) else None
        members = groups.setdefault(location, {})
        counts[location] = count
        if (not name or name.startswith(".") or path.rpartition("/")[0] != folder
                or unicodedata.normalize("NFC", name.rpartition(".")[0].lower()) != stem
                or not isinstance(stamp, list) or len(stamp) != 5 or stamp[2] != size
                or len(stamps) != count or not digest or path in members):
            invalid.add(location)
            continue
        if saved != stamp or sample is None:
            missing.add(location)
        members[path] = dict(size=size, sha256=digest, sample=sample, version=[str(n) for n in stamp])
    invalid.update(k for k, v in groups.items() if len(v) != counts[k])
    for key in missing | invalid:
        groups.pop(key, None)
    return {"state": "ok", "groups": groups, "missing": sorted(missing - invalid)}
