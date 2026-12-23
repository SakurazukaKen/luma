"""Export the Windows tray and worker from local Git HEAD. Print the ZIP SHA-256."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_windows_worker as worker


DESKTOP = ("deploy/nv_tray.py", "deploy/nv_engine.py", "deploy/nv_web.py",
           "deploy/nv/index.html", "deploy/nv/app.js", "deploy/nv/style.css",
           "deploy/WINDOWS_DESKTOP.md", "Luma.icns")


def windows_icon(data):
    """Repackage the app's original PNG representations, without resampling."""
    if data[:4] != b"icns" or int.from_bytes(data[4:8], "big") != len(data):
        raise ValueError("invalid Luma.icns")
    images = {}
    offset = 8
    sizes = (32, 64, 128, 256)
    while offset < len(data):
        length = int.from_bytes(data[offset+4:offset+8], "big")
        if length < 8 or offset + length > len(data):
            raise ValueError("invalid icon entry")
        entry = data[offset+8:offset+length]
        offset += length
        if entry.startswith(b"\x89PNG\r\n\x1a\n"):
            width, height = struct.unpack_from(">II", entry, 16)
            if width == height and width in sizes:
                images[width] = entry
    if set(images) != set(sizes):
        raise ValueError("missing Luma icon sizes")
    table = bytearray(struct.pack("<HHH", 0, 1, len(sizes)))
    offset = len(table) + 16 * len(sizes)
    for size in sizes:
        length = len(images[size])
        edge = size % 256  # ICO encodes a 256px edge as zero.
        table.extend(struct.pack("<BBBBHHII", edge, edge, 0, 0, 1, 32, length, offset))
        offset += length
    return bytes(table) + b"".join(images[size] for size in sizes)


def bundle(revision="HEAD"):
    commit = worker.git("rev-parse", "--verify", revision + "^{commit}").decode("ascii").strip()
    files = worker.snapshot(commit, DESKTOP)
    files["WINDOWS_DESKTOP.md"] = files.pop("deploy/WINDOWS_DESKTOP.md")
    files["Luma.ico"] = windows_icon(files.pop("Luma.icns"))
    with zipfile.ZipFile(io.BytesIO(worker.bundle(commit))) as cli:
        for name in worker.SOURCES.values():
            files[name] = cli.read(name)
    hashes = {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}
    manifest = dict(commit=commit, sha256=hashes)
    files["manifest.json"] = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode()
    output = io.BytesIO()
    with zipfile.ZipFile(output, "w") as archive:
        for name in sorted(files):
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, files[name])
    return output.getvalue()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        payload = bundle()
        with args.output.open("xb") as stream:
            stream.write(payload)
        print(hashlib.sha256(payload).hexdigest())
    except (ValueError, OSError, struct.error, subprocess.CalledProcessError) as error:
        parser.error(str(error))
