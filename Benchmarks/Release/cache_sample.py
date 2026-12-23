"""Read only the owner's verified local JPEG sample. Never log row data."""
from contextlib import contextmanager
import ctypes
import hashlib
import json
import os
import re
import stat


def require(ok):
    if not ok:
        raise ValueError("Invalid acceptance sample")


def validate(rows, verification, *, synthetic=False):
    count, authorization = (20, "synthetic-v1") if synthetic else (1000, "owner-local-only")
    require(isinstance(rows, list) and len(rows) == count and verification["verifiedSHA256"] == count)
    for row in rows:
        require(row["authorization"] == authorization)
        parts = row["path"].split("/")
        require(parts[0] == "mac" and row["path"].lower().endswith((".jpg", ".jpeg")))
        require(all(re.fullmatch(r"[a-zA-Z0-9_-][a-zA-Z0-9 ._-]*", p) for p in parts))
        require(re.fullmatch("[a-f0-9]{64}", row["sha256"]))
        require(isinstance(row["group"], str) and row["group"])
    for key in ("path", "sha256", "group"):
        require(verification["unique"][key] == len({row[key].casefold() for row in rows}) == count)


@contextmanager
def directory(path, parent=None):
    flags = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open("/", flags) if parent is None else os.dup(parent)
    try:
        for part in path:
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


@contextmanager
def regular(folder, name, limit):
    def identity(info):
        # Reading can advance atime on APFS. Compare every other stat tuple
        # field, keeping nanosecond precision for content and metadata changes.
        return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_uid,
                info.st_gid, info.st_size, info.st_mtime_ns, info.st_ctime_ns)

    info = os.stat(name, dir_fd=folder, follow_symlinks=False)
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid())
    require(0 < info.st_size <= limit)
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    with os.fdopen(fd, "rb") as source:
        expected = identity(info)
        require(identity(os.fstat(fd)) == expected)
        yield source
        require(identity(os.fstat(fd)) == expected)
        require(identity(os.stat(name, dir_fd=folder, follow_symlinks=False)) == expected)


def sample(root, synthetic):
    def unique_keys(pairs):
        obj = dict(pairs)
        require(len(obj) == len(pairs))
        return obj

    def read(name):
        with regular(root, name, 1024 * 1024) as file:
            return json.load(file, object_pairs_hook=unique_keys)

    rows = read("manifest.json")
    verification = read("verification.json")
    validate(rows, verification, synthetic=synthetic)
    return rows, verification


def check_files(root, rows, target=None):
    # fclonefileat pins the verified input descriptor and creates a new inode.
    # Do not fall back to linking, or silently copy a whole library.
    system = ctypes.CDLL(None)
    stamps = []
    for index, row in enumerate(rows):
        *parts, name = row["path"].split("/")
        with directory(parts, root) as parent, regular(parent, name, 128 << 20) as file:
            info = os.fstat(file.fileno())
            require(info.st_dev == os.fstat(root).st_dev)
            digest = hashlib.sha256()
            for block in iter(lambda: file.read(2 << 20), b""):
                digest.update(block)
            require(digest.hexdigest() == row["sha256"])
            stamps.append((info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns))
            if target is not None:
                output = f"{index:04}.jpg"
                require(system.fclonefileat(file.fileno(), target, output.encode(), 0) == 0)
                with regular(target, output, 128 << 20) as copy:
                    require(os.fstat(copy.fileno()).st_ino != info.st_ino)
    return stamps


@contextmanager
def verified_copies(source, target, *, synthetic=False):
    require(source.is_absolute() and ".." not in source.parts)
    with directory(source.parts[1:]) as root, directory(target.parts[1:]) as destination:
        require(os.fstat(root).st_dev == os.fstat(destination).st_dev)
        require(not os.listdir(destination))
        rows, verification = sample(root, synthetic)
        stamps = check_files(root, rows, destination)
    try:
        yield {f"{i:04}.jpg": row["sha256"] for i, row in enumerate(rows)}
    finally:
        with directory(source.parts[1:]) as root:
            require(sample(root, synthetic) == (rows, verification))
            require(check_files(root, rows) == stamps)
