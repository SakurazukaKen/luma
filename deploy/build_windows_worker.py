"""Export the Windows worker from the local Git HEAD. Print the ZIP SHA-256."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import zipfile


ROOT = Path(__file__).resolve().parents[1]
SOURCES = {
    "deploy/device_client.py": "deploy/device_client.py",
    "deploy/windows_worker.py": "deploy/windows_worker.py",
    "Semantic/encoder.py": "Semantic/encoder.py",
    "Semantic/embedding_gemma.py": "Semantic/embedding_gemma.py",
    "Semantic/rtmpose.py": "Semantic/rtmpose.py",
    "Semantic/sam_body.py": "Semantic/sam_body.py",
    "Semantic/sam_surface.py": "Semantic/sam_surface.py",
    "Benchmarks/Faces/detector.py": "Benchmarks/Faces/detector.py",
    "Benchmarks/Search/semantic.py": "Benchmarks/Search/semantic.py",
    "Benchmarks/Search/vectors.py": "Benchmarks/Search/vectors.py",
    "deploy/precheck.cmd": "precheck.cmd",
    "deploy/WINDOWS_WORKER.md": "README.md",
    "deploy/requirements-windows.txt": "requirements-windows.txt",
    "deploy/requirements-windows-gemma.txt": "requirements-windows-gemma.txt",
}


def git(*args):
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_NO_REPLACE_OBJECTS="1")
    return subprocess.check_output(["git", *args], cwd=ROOT, env=env)


def snapshot(revision, paths):
    # Take file modes and object IDs from one tree. Never traverse the checkout.
    files = {}
    for entry in git("ls-tree", "-z", revision, "--", *paths).split(b"\0"):
        if entry:
            header, path = entry.decode("ascii").split("\t")
            mode, kind, oid = header.split()
            if mode not in ("100644", "100755") or kind != "blob":
                raise ValueError(f"expected a committed regular file: {path}")
            files[path] = git("cat-file", "blob", oid)
    if files.keys() != set(paths):
        raise ValueError("missing files in Git snapshot")
    return files


def bundle(revision="HEAD"):
    commit = git("rev-parse", "--verify", revision + "^{commit}").decode("ascii").strip()
    files = {}
    for path, data in snapshot(commit, SOURCES).items():
        if path.endswith(".cmd"):
            data = data.replace(b"\r\n", b"\n").replace(b"\n", b"\r\n")
        files[SOURCES[path]] = data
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
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
