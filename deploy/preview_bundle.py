"""Package a reviewed Git revision and a flat directory of synthetic JPEGs."""
import argparse
import gzip
import hashlib
import io
import os
from pathlib import Path
import re
import stat
import subprocess
import tarfile


def read_demo(folder):
    if not stat.S_ISDIR(folder.lstat().st_mode):
        raise ValueError("Expected a demo directory")
    photos = {}
    size = 0
    for file in sorted(folder.iterdir()):
        info = file.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or not re.fullmatch(r"[a-zA-Z0-9_-]{1,80}\.jpg", file.name)):
            raise ValueError("Only flat, regular JPEG examples are allowed")
        size += info.st_size
        if size > 64 * 1024**2 or len(photos) >= 100:
            raise ValueError("Too many demo bytes or files")
        with os.fdopen(os.open(file, os.O_RDONLY | os.O_NOFOLLOW), "rb") as source:
            if not os.path.samestat(os.fstat(source.fileno()), info):
                raise ValueError("Changed input")
            data = source.read()
        if not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
            raise ValueError("Expected JPEG")
        photos["demo/" + file.name] = data
    if not photos:
        raise ValueError("Missing demo")
    return photos


ROOT = Path(__file__).resolve().parent
MODULES = ("path_disk path_plan path_tasks ai_paths analysis_admin comparison device_client devices gallery renditions ingest job_input job_results "
           "jobs mirror people poses preview_init protection query_cpu ratings retrieval scheduler server views webapp")


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def build(commit, folder):
    photos = read_demo(folder)
    if (not re.fullmatch("[0-9a-f]{40}", commit) or git("rev-parse", "HEAD").decode().strip() != commit
            or git("status", "--porcelain")):
        raise ValueError("Use a clean worktree at the pinned revision")
    names = ["preview.sh", "Caddyfile"] + [name + ".py" for name in MODULES.split()]
    for name in git("ls-tree", "-r", "--name-only", commit, "--", "web").decode().splitlines():
        if name != "web/luma.png" and not re.fullmatch(r"web/[a-z0-9-]+\.(js|css|html)", name):
            raise ValueError("Unexpected Web asset")
        names.append(name)
    files = {"commit": (commit + "\n").encode()}
    for name in names:
        path = ROOT / name
        blob = git("show", commit + ":deploy/" + name)
        if path.resolve() != path or path.read_bytes() != blob:
            raise ValueError("Local files differ from Git")
        files[name if name == "preview.sh" else "code/" + name] = blob
    files.update(photos)
    files["SHA256SUMS"] = "".join(f"{digest(data)}  {name}\n" for name, data in files.items()).encode()
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for path, data in files.items():
            item = tarfile.TarInfo(path)
            item.mode = 0o600
            item.size = len(data)
            archive.addfile(item, io.BytesIO(data))
    payload = gzip.compress(buffer.getvalue(), mtime=0)
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as archive:
        if archive.getnames() != list(files):
            raise ValueError("Unrecognized file")
        for item in archive:
            if not item.isfile() or item.mode != 0o600 or archive.extractfile(item).read() != files[item.name]:
                raise ValueError("Unexpected archive contents")
    return payload


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("commit")
    parser.add_argument("demo", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    if os.path.lexists(args.output):
        parser.error("Destination exists")
    try:
        payload = build(args.commit, args.demo)
    except ValueError as error:
        parser.error(str(error))
    with args.output.open("xb") as out:
        out.write(payload)
    print(digest(payload), args.output)


if __name__ == "__main__":
    main()
