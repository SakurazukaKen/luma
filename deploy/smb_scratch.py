"""Opt-in macOS SMB test directories. Never mount or search a share."""
import base64
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess

VOLUMES = Path("/Volumes")
OWNER = ".luma-owner"


def check_mount(fd, volume, share):
    result = subprocess.run(["/usr/bin/swift", "-j1", Path(__file__).with_name("smb_mount.swift"),
                             volume, share], stdin=fd, timeout=60)
    if result.returncode:
        raise OSError("Expected the specified writable SMB share mounted by this user")


@contextmanager
def parent(path, share):
    folder = Path(path)
    if (str(folder) != path or ".." in folder.parts or not folder.is_relative_to(VOLUMES)
            or len(folder.relative_to(VOLUMES).parts) < 2
            or not re.fullmatch(r"[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+", share)):
        raise ValueError("Expected /Volumes/<volume>/<folder> and host/share")
    volume = VOLUMES / folder.relative_to(VOLUMES).parts[0]
    fd = os.open(path, os.O_DIRECTORY | os.O_NOFOLLOW_ANY)
    try:
        check_mount(fd, volume, share)
        yield fd
    finally:
        os.close(fd)


@contextmanager
def owned_directory(fd, name):
    child = os.open(name, os.O_DIRECTORY | os.O_NOFOLLOW_ANY, dir_fd=fd)
    try:
        info = os.fstat(child)
        if info.st_uid != os.geteuid() or info.st_dev != os.fstat(fd).st_dev:
            raise OSError("Unexpected scratch owner or volume")
        yield child
    finally:
        os.close(child)


def prepare(path, share):
    with parent(path, share) as fd:
        name = ".luma-smb-" + secrets.token_hex(16)
        os.mkdir(name, mode=0o700, dir_fd=fd)
        nonce = secrets.token_hex(16)
        with owned_directory(fd, name) as scratch:
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            with os.fdopen(os.open(OWNER, flags, 0o600, dir_fd=scratch), "wb") as marker:
                marker.write(nonce.encode() + b"\n")
            check_marker(scratch, nonce)
        return Path(path) / name, nonce


def read_owned(fd, name, limit=4096):
    flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW_ANY
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as file:
        info = os.fstat(file.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1
                or info.st_dev != os.fstat(fd).st_dev or not 0 < info.st_size <= limit):
            raise OSError("Expected a small test file with one link and the current owner")
        data = file.read(limit + 1)
        if len(data) != info.st_size:
            raise OSError("SMB scratch file changed while reading")
        return data


def check_marker(scratch, nonce):
    if read_owned(scratch, OWNER) != nonce.encode() + b"\n":
        raise OSError("Wrong SMB scratch marker")


@contextmanager
def verified(path, share, nonce, *, remove_empty=False):
    folder = Path(path)
    if (str(folder) != path or not re.fullmatch(r"\.luma-smb-[a-f0-9]{32}", folder.name)
            or not re.fullmatch(r"[a-f0-9]{32}", nonce)):
        raise ValueError("Expected a fresh SMB test directory and nonce")
    with parent(str(folder.parent), share) as fd:
        with owned_directory(fd, folder.name) as scratch:
            original = os.fstat(scratch)
            check_marker(scratch, nonce)
            yield scratch
        # Close the SMB directory handle before removing its empty directory.
        if remove_empty:
            if not os.path.samestat(original, os.stat(folder.name, dir_fd=fd, follow_symlinks=False)):
                raise OSError("Scratch directory changed")
            os.rmdir(folder.name, dir_fd=fd)


@dataclass(frozen=True)
class Reservation:
    path: Path
    fd: int
    scratch: int
    nonce: str

    def check(self):
        with owned_directory(self.scratch, self.path) as current:
            if not os.path.samestat(os.fstat(current), os.fstat(self.fd)):
                raise OSError("SMB test directory changed")
        check_marker(self.scratch, self.nonce)


@contextmanager
def reserve(path, share, nonce, name):
    """Hold a fresh child for one drill. Pass fd to native code and check() before each scan."""
    if not re.fullmatch(r"[a-z][a-z0-9-]*", name):
        raise ValueError("Expected one test directory name")
    with verified(path, share, nonce) as scratch:
        if os.listdir(scratch) != [OWNER]:
            raise OSError("Expected a fresh SMB scratch directory")
        os.mkdir(name, mode=0o700, dir_fd=scratch)
        with owned_directory(scratch, name) as fd:
            run = Reservation(Path(path) / name, fd, scratch, nonce)
            run.check()
            yield run


OUTAGE = "outage-core"
ROUNDTRIP = "roundtrip"
YEAR = "2026"
DAY = "2026-01-05"
RECEIPT = ".luma-transfer-" + hashlib.sha256(b"blue").hexdigest()[:32]
GROUPS = {".luma-transfer-" + hashlib.sha256(stem).hexdigest()[:32]: names
          for stem, names in [(b"a", ("A.JPG", "A.xmp")), (b"b", ("B.JPG",))]}
DAY_FILES = {OUTAGE: ("blue.jpg", "blue.xmp", RECEIPT),
             ROUNDTRIP: ("A.JPG", "A.xmp", "B.JPG", *GROUPS)}
ROOT_FILES = {OUTAGE: ("red.jpg",), ROUNDTRIP: ()}


def identity(fd, name):
    info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    limit = 2 * 1024 * 1024 if name in ("A.JPG", "B.JPG") else 4096
    digest = None if stat.S_ISDIR(info.st_mode) else hashlib.sha256(read_owned(fd, name, limit)).hexdigest()
    return (name, info.st_dev, info.st_ino, digest)


def inventory(run, year, day):
    run.check()
    drill = run.path.name
    expected = [(day, DAY_FILES[drill]), (year, (DAY,)),
                (run.fd, (*ROOT_FILES[drill], YEAR)), (run.scratch, (OWNER, drill))]
    result = {}
    for fd, names in expected:
        if set(os.listdir(fd)) != set(names):
            raise OSError("Unexpected SMB scratch contents")
        for name in names:
            item = identity(fd, name)
            if (item[-1] is None) != (name in (DAY, YEAR, drill)):
                raise OSError("SMB scratch entry changed type")
            result[name] = item
    return result


def proof(entries):
    return hashlib.sha256(repr(entries).encode()).hexdigest()


def outage_proof(run):
    if run.path.name != OUTAGE:
        raise OSError("Expected the outage drill")
    with owned_directory(run.fd, YEAR) as year, owned_directory(year, DAY) as day:
        return proof(inventory(run, year, day))


def roundtrip_proof(run, originals):
    if run.path.name != ROUNDTRIP or set(originals) != {"A.JPG", "A.xmp", "B.JPG"}:
        raise OSError("Expected both roundtrip groups")
    with owned_directory(run.fd, YEAR) as year, owned_directory(year, DAY) as day:
        entries = inventory(run, year, day)
        measured = {name: entries[name][-1] for name in DAY_FILES[ROUNDTRIP]}
        for name, data in originals.items():
            if measured[name] != hashlib.sha256(data).hexdigest():
                raise OSError("SMB original differs from the card")
        for marker, files in GROUPS.items():
            data = read_owned(day, marker)
            record = json.loads(data)
            expected = {name: base64.b64encode(hashlib.sha256(originals[name]).digest()).decode()
                        for name in files}
            if (measured[marker] != hashlib.sha256(data).hexdigest() or record["complete"] is not True
                    or sorted(record["files"]) != sorted(files) or record["sha256"] != expected):
                raise OSError("Incomplete or mismatched SMB receipt")
        return measured, proof(entries)


def cleanup(path, share, nonce, digest, drill):
    # Never use a recursive remover, even inside the reserved directory.
    if drill not in DAY_FILES:
        raise ValueError("Unknown SMB drill")

    def remove(fd, name):
        if identity(fd, name) != entries[name]:
            raise OSError("SMB scratch entry changed")
        if name in (DAY, YEAR, drill):
            os.rmdir(name, dir_fd=fd)
        else:
            os.unlink(name, dir_fd=fd)

    with verified(path, share, nonce, remove_empty=True) as scratch:
        with owned_directory(scratch, drill) as fd:
            run = Reservation(Path(path) / drill, fd, scratch, nonce)
            with owned_directory(fd, YEAR) as year:
                with owned_directory(year, DAY) as day:
                    entries = inventory(run, year, day)
                    if proof(entries) != digest:
                        raise OSError("SMB test results changed since verification")
                    for name in DAY_FILES[drill]:
                        remove(day, name)
                remove(year, DAY)
            remove(fd, YEAR)
            for name in ROOT_FILES[drill]:
                remove(fd, name)
        remove(scratch, drill)
        remove(scratch, OWNER)


def cleanup_outage(path, share, nonce, digest):
    cleanup(path, share, nonce, digest, OUTAGE)


def cleanup_roundtrip(path, share, nonce, digest):
    cleanup(path, share, nonce, digest, ROUNDTRIP)


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("prepare", "cleanup-outage", "cleanup-roundtrip"):
        action = commands.add_parser(command)
        action.add_argument("path")
        action.add_argument("share")
        if command != "prepare":
            action.add_argument("nonce")
            action.add_argument("digest")
    args = parser.parse_args()
    if args.command == "prepare":
        print(*prepare(args.path, args.share), sep="\n")
    elif args.command == "cleanup-roundtrip":
        cleanup_roundtrip(args.path, args.share, args.nonce, args.digest)
    else:
        cleanup_outage(args.path, args.share, args.nonce, args.digest)
