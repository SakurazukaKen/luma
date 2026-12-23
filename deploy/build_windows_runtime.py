"""Build a portable Windows x64 runtime from pinned archives. Prints the ZIP SHA-256."""
import argparse
from contextlib import ExitStack
import hashlib
import io
import json
import os
from pathlib import Path, PureWindowsPath
import re
import subprocess
import tempfile
from urllib.parse import unquote, urlsplit
import zipfile


LOCK = Path(__file__).with_name("windows-runtime.lock.json")
PYTHON = "python-3.11.9-embed-amd64.zip"
# Do not run .pth hooks or consult Python installations on the target machine.
SEARCH = b"python311.zip\r\n.\r\nLib\\site-packages\r\nLib\\site-packages\\win32\r\nLib\\site-packages\\win32\\lib\r\n"


def digest(stream, target=None):
    result = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        result.update(chunk)
        if target is not None:
            target.write(chunk)
    return result.hexdigest()


def archive_name(pin):
    url = urlsplit(pin["url"])
    name = unquote(url.path.split("/")[-1])
    hosts = {"www.python.org", "files.pythonhosted.org", "download-r2.pytorch.org"}
    if (url.scheme != "https" or url.netloc not in hosts or url.query or url.fragment
            or not (re.fullmatch(r"[a-zA-Z0-9_+.-]+\.whl", name)
                    or pin["url"] == "https://www.python.org/ftp/python/3.11.9/" + PYTHON)
            or not re.fullmatch(r"[0-9a-f]{64}", pin["sha256"]) or pin["bytes"] <= 0):
        raise ValueError("invalid source in runtime lock")
    return name


def verify(source, pin):
    if digest(source) != pin["sha256"] or source.tell() != pin["bytes"]:
        raise ValueError(f"SHA-256 or size mismatch: {archive_name(pin)}")


def download(path, pin):
    # macOS curl -q ignores personal config. No redirects, auth, package manager or install steps.
    with tempfile.NamedTemporaryFile(dir=path.parent) as staged:
        subprocess.run(["curl", "-q", "--proto", "=https", "--fail", "--silent", "--show-error",
                        "--connect-timeout", "20", "--max-time", "1800", "--retry", "2",
                        "--retry-all-errors", "--max-filesize", str(pin["bytes"]), pin["url"]],
                       stdout=staged, check=True)
        staged.seek(0)
        verify(staged, pin)
        os.link(staged.name, path)  # Publish only verified bytes, without replacing existing files.


def contents(sources):
    """Validate the Windows layout before creating any output file."""
    occupied = {"runtime-manifest.json"}
    for name, source in sources.items():
        for member in source.infolist():
            if member.is_dir():
                continue
            path = member.filename
            win = PureWindowsPath(path)
            if (win.anchor or win.as_posix() != path or ":" in path or ".." in win.parts
                    or any(part.endswith((" ", ".")) or PureWindowsPath(part).is_reserved() for part in win.parts)):
                raise ValueError(f"unsafe Windows path: {path}")
            if win.name.casefold() == "python.exe" or path.casefold().endswith("._pth"):
                if name != PYTHON or path not in ("python.exe", "python311._pth"):
                    raise ValueError(f"unexpected Python launcher or search path: {path}")
            if path.casefold().endswith(".pth") or ".data/scripts/" in path:
                continue
            if path.lower().endswith(".exe") and path != "python.exe":
                continue
            # Windows finds the dependencies of win32crypt.pyd beside python.exe.
            if path.startswith("pywin32_system32/"):
                if not name.startswith("pywin32-") or path not in (
                        "pywin32_system32/pythoncom311.dll", "pywin32_system32/pywintypes311.dll"):
                    raise ValueError(f"unexpected DLL next to Python: {path}")
                path = win.name
            elif name.endswith(".whl"):
                path = "Lib/site-packages/" + path
            if path.casefold() in occupied:
                raise ValueError(f"duplicate Windows path: {path}")
            occupied.add(path.casefold())
            yield path, source, member


def build(args):
    if args.output.exists() or args.output.is_symlink():
        raise ValueError("choose a new output file")
    if args.cache.is_symlink():
        raise ValueError("expected a local cache directory")
    if args.download:
        args.cache.mkdir(exist_ok=True)
    with ExitStack() as stack:
        sources = {}
        for pin in json.loads(LOCK.read_bytes()):
            name = archive_name(pin)
            if args.dpapi_only and name != PYTHON and not name.startswith("pywin32-"):
                continue
            path = args.cache / name
            if args.download and not path.is_symlink() and not path.exists():
                download(path, pin)
            if path.is_symlink() or not path.is_file():
                raise ValueError(f"expected a regular cached archive: {name}")
            source = stack.enter_context(path.open("rb"))
            verify(source, pin)
            sources[name] = stack.enter_context(zipfile.ZipFile(source))
        layout = list(contents(sources))
        required = {"python.exe", "python311._pth", "python311.zip", "pywintypes311.dll",
                    "Lib/site-packages/win32/win32crypt.pyd"}
        if not args.dpapi_only:
            required.add("Lib/site-packages/torch/lib/torch_cuda.dll")
        if required.difference(path for path, _, _ in layout):
            raise ValueError("incomplete Windows runtime")
        with zipfile.ZipFile(args.output, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as output:
            files = []
            for path, source, member in layout:
                data = io.BytesIO(SEARCH) if path == "python311._pth" else source.open(member)
                with data, output.open(path, "w") as target:
                    sha256 = digest(data, target)
                    files.append(dict(name=path, bytes=data.tell(), sha256=sha256))
            with output.open("runtime-manifest.json", "w") as manifest:
                manifest.write(json.dumps(dict(files=files), separators=(",", ":")).encode())
    with args.output.open("rb") as stream:
        print(digest(stream))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cache", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--dpapi-only", action="store_true", help="bundle just Python and pywin32")
    parser.add_argument("--download", action="store_true", help="fetch absent pinned archives with macOS curl")
    try:
        build(parser.parse_args())
    except (ValueError, OSError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        parser.error(str(error))
