"""Offline Mac basic indexing benchmark. Only the explicit owner mode can read JPEG samples."""
import base64
from contextlib import contextmanager, ExitStack
import ctypes
import hashlib
import json
import math
import os
from pathlib import Path
import pwd
import resource
import shlex
import shutil
import signal
import subprocess
import sys
import stat
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
MODULES = (("semantic", "LumaAcceptance/semantic-28", "model", "encoder.py"),
           ("face", "LumaModels/face-v2/mac", "model", "faces.py"))
MODES = ("--synthetic", "--synthetic-runtime", "--owner-local-only")
CHECKS = {"--check-synthetic": "--synthetic", "--check-runtime": "--synthetic-runtime"}
# Only fixed status codes cross the verification process boundary on failure.
GUARD_CODES = dict(enumerate((
    "python-dependencies", "fixture", "runtime", "semantic-python", "face-python",
    "semantic-files", "face-files", "clones", "jpeg", "inputs",
), start=80))


class Failed(Exception):
    """Only fixed local phase names can reach stderr."""


@contextmanager
def phase(label):
    try:
        yield
    except Failed:
        raise
    except (Exception, KeyboardInterrupt):
        raise Failed(label) from None


def require(ok):
    if not ok:
        raise ValueError("Incomplete basic benchmark")


def temporary_base():
    # _CS_DARWIN_USER_TEMP_DIR, independent of TMPDIR. Foundation rewrites
    # /private/tmp to /tmp, a symlink rejected by the production safe opener.
    base = Path(os.confstr(65537)).resolve(strict=True)
    require(str(base).startswith("/private/var/folders/") and base.stat().st_uid == os.getuid())
    return base


def sandbox(writable, readable, *, traverse=False):
    # Directory descriptor traversal needs permission on the exact ancestors.
    # Never resolve (and thereby authorize) symlinks in a supplied sample tree.
    paths = [writable, *readable] if traverse else [writable]
    parents = sorted({p for path in paths for p in path.parents})
    ancestors = " ".join(f"(literal {json.dumps(str(p))})" for p in parents)
    readers = " ".join(f"(subpath {json.dumps(str(p))})" for p in readable)
    profile = f"""(version 1)
        (allow default)
        (deny network* (with no-log))
        (deny process-exec (subpath "/Applications") (subpath "/System/Applications") (with no-log))
        (deny mach-lookup (global-name "com.apple.securityd") (global-name "com.apple.securityd.xpc") (with no-log))
        (deny file-read-data (subpath "/Users") (subpath "/Volumes") (subpath "/Network")
                             (subpath "/private/tmp") (subpath "/private/var/folders") (with no-log))
        (allow file-read-data {ancestors} {readers} (subpath "{writable}"))
        (deny file-write* (with no-log))
        (allow file-write* (subpath "{writable}") (literal "/dev/null"))
    """
    return ["/usr/bin/sandbox-exec", "-p", profile]


def environment(folder):
    return dict(HOME=str(folder), CFFIXED_USER_HOME=str(folder), TMPDIR=str(folder),
                PATH="/usr/bin:/bin:/usr/sbin:/sbin", VECLIB_MAXIMUM_THREADS="1",
                OMP_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1")


def build(root, synthetic):
    # macOS rejects nested sandbox-exec with a different profile. Keep the encoder
    # sandbox, applying the identical *stricter* profile to each subprocess.
    encoder = (REPO / "Sources/SemanticEncoder.swift").read_text()
    network_only = '"(version 1)(allow default)(deny network*)"'
    require(encoder.count(network_only) == 1)
    staged = root / "SemanticEncoder.swift"
    staged.write_text(encoder.replace(network_only, 'ProcessInfo.processInfo.environment["BASIC_SANDBOX"]!'))
    sources = [str(p) for p in sorted((REPO / "Sources").glob("*.swift"))
               if p.name not in ("main.swift", staged.name)] + [str(staged)]
    command = [*sandbox(root, [REPO / "Sources", HERE]), "/usr/bin/swiftc", "-j1",
               "-module-cache-path", str(root / "modules"), "-swift-version", "5", "-target", "arm64-apple-macosx14.0",
               "-whole-module-optimization", "-num-threads", "1", "-Onone" if synthetic else "-O",
               *sources, str(HERE / "Basic.swift"), "-o", str(root / "worker")]
    subprocess.run(command, cwd=root, env=dict(environment(root), xcrun_nocache="1"), stdin=subprocess.DEVNULL, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)


def interpreter(runtime, python):
    # Production OfflineEncoder intentionally replaces the child's environment.
    # Restore confinement and thread limits *before* Python starts.
    launcher = runtime / ".venv/bin/python"
    launcher.parent.mkdir(parents=True)
    launcher.write_text(f'''#!/bin/sh
export TMPDIR="$HOME" CFFIXED_USER_HOME="$HOME"
export VECLIB_MAXIMUM_THREADS=1 OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1
exec {shlex.quote(str(python))} "$@"
''')
    launcher.chmod(0o700)


@contextmanager
def verified_models(source, target, pinned):
    """Clone only pinned weights/config/license files. Refuse even byte-identical replacements."""
    from cache_sample import directory, regular

    def snapshot(path, destination=None):
        stamps = {}
        with directory(path.parts[1:]) as folder:
            for name, expected in pinned.items():
                with regular(folder, name, 2 << 30) as file:
                    info = os.fstat(file.fileno())
                    require(info.st_dev == os.fstat(folder).st_dev)
                    digest = hashlib.sha256()
                    for block in iter(lambda: file.read(2 << 20), b""):
                        digest.update(block)
                    require(digest.hexdigest() == expected)
                    stamps[name] = (info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
                    if destination is not None:
                        require(ctypes.CDLL(None).fclonefileat(file.fileno(), destination, name.encode(), 0) == 0)
        return stamps

    with directory(target.parts[1:]) as dest:
        require(not os.listdir(dest))
        before = snapshot(source, dest)
    copies = snapshot(target)
    require(all(copies[name][0] != before[name][0] for name in pinned))
    try:
        yield sum(stamp[1] for stamp in copies.values())
    finally:
        require(snapshot(source) == before and snapshot(target) == copies)


@contextmanager
def checked_inputs(source, target, *, synthetic):
    from cache_sample import check_files, directory, verified_copies

    with verified_copies(source, target, synthetic=synthetic) as hashes:
        rows = [dict(path=name, sha256=digest) for name, digest in hashes.items()]

        def snapshot():
            with directory(target.parts[1:]) as fd:
                require(set(os.listdir(fd)) == set(hashes))
                return check_files(fd, rows)

        before = snapshot()
        try:
            yield {name: base64.b64encode(bytes.fromhex(digest)).decode() for name, digest in hashes.items()}
        finally:
            require(snapshot() == before)


def runtime_python(venv, base):
    """The one allowed link chain is the pre-existing uv CPython 3.11 installation."""
    from cache_sample import directory

    python = venv / "bin/python"
    alias = base.parent / "cpython-3.11-macos-aarch64-none"
    suffix = "bin/python3.11"
    with directory(python.parent.parts[1:]), directory((base / "bin").parts[1:]):
        link = Path(os.readlink(python))
        if link == alias / suffix:
            require(alias.parent / os.readlink(alias) == base)
        else:
            require(link == base / suffix)
        info = (base / suffix).lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o022)
        require(os.access(base / suffix, os.X_OK))
    return python


def installation():
    user = Path(pwd.getpwuid(os.getuid()).pw_dir)
    require(user.parent == Path("/Users"))
    return (user / "Library/Application Support",
            user / ".local/share/uv/python/cpython-3.11.13-macos-aarch64-none")


def runtime_readers(mode):
    if mode == "--synthetic":
        return [Path(sys.prefix).resolve(), Path(sys.base_prefix).resolve()]
    source, base = installation()
    return [base, *(source / name / ".venv" for _, name, _, _ in MODULES)]


def stage_models(runtime, mode, stack):
    (runtime / "Semantic").mkdir(parents=True)
    sizes = {}
    if mode != "--synthetic":
        source, base = installation()
        sys.path[:0] = [str(HERE.parent / d) for d in ("Search", "Faces")]
        import detector
        import semantic

        for name in ("Search/semantic.py", "Search/vectors.py", "Faces/detector.py"):
            staged = runtime / "Benchmarks" / name
            staged.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(HERE.parent / name, staged)
    for module, name, folder, script in MODULES:
        staged = runtime / module / folder
        staged.mkdir(parents=True)
        if mode == "--synthetic":
            program, python = HERE / "basic_fixture.py", sys.executable
            if module == "face":
                # The Swift entry checks file presence before starting the fixture pipe.
                for item in ("det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"):
                    (staged / item).write_bytes(b"synthetic fixture")
        else:
            program = REPO / "Semantic" / script
            with phase(module + "-python"):
                python = runtime_python(source / name / ".venv", base)
            with phase(module + "-files"):
                pinned = semantic.FILES if module == "semantic" else detector.WEIGHTS
                sizes[module] = stack.enter_context(verified_models(source / name / folder, staged, pinned))
        interpreter(runtime / module, python)
        shutil.copyfile(program, runtime / "Semantic" / script)
    return sizes


def worker(root, mode):
    with phase("python-dependencies"):
        from cache import synthetic_inputs
        from cache_sample import directory, regular
        from PIL import Image

    require(mode in MODES and root.name.startswith("luma90-basic-"))
    source, copies, runtime, state = (root / name for name in ("sample", "copies", "runtime", "state"))
    state.mkdir()
    copies.mkdir()
    synthetic = mode != "--owner-local-only"
    if synthetic:
        with phase("fixture"):
            synthetic_inputs(source)
    else:
        support, _ = installation()
        source = support / "LumaAcceptance"
    with ExitStack() as stack:
        with phase("runtime"):
            models = stage_models(runtime, mode, stack)
        with phase("clones"):
            expected = stack.enter_context(checked_inputs(source, copies, synthetic=synthetic))
        with phase("jpeg"), directory(copies.parts[1:]) as folder:
            for name in expected:
                with regular(folder, name, 128 << 20) as data, Image.open(data, formats=("JPEG",)) as image:
                    require(image.width * image.height <= 80_000_000)
        print(json.dumps(expected), flush=True)
        require(sys.stdin.readline() == "done\n")
    print(json.dumps([len(expected), models]))


def guard_main(mode):
    try:
        with phase("inputs"):
            worker(Path.cwd(), mode)
    except Failed as error:
        sys.exit(next(code for code, name in GUARD_CODES.items() if name == str(error)))


def aggregate(report, mode, verified, models):
    """Allow only the known numeric aggregates to leave the private directory."""
    def number(value):
        return type(value) in (int, float) and math.isfinite(value) and value >= 0

    owner = mode == "--owner-local-only"
    external = mode != "--synthetic"
    count = 1000 if owner else 20
    require(verified == count and set(models) == ({"semantic", "face"} if external else set()))
    require(all(type(n) is int and n > 0 for n in models.values()))
    totals = {"groups", "withCapture", "faces", "bodies", "joints", "withFaces", "withBodies",
              "withJoints", "inputBytes", "databaseBytes", "indexBytes"}
    require(set(report) == totals | {"elapsedSeconds", "coverage", "stages"})
    require(all(type(report[k]) is int and report[k] >= 0 for k in totals))
    require(report["groups"] == count and report["withCapture"] <= count)
    require(report["withFaces"] <= min(report["faces"], count))
    require(report["withJoints"] <= min(report["joints"], report["withBodies"]) <= count)
    require(report["withBodies"] <= min(report["bodies"], count))
    require(min(report[k] for k in ("inputBytes", "databaseBytes", "indexBytes")) > 0)
    coverage = {"metadata", "semantic", "face", "pose"}
    require(report["coverage"] == dict.fromkeys(coverage, count))
    phases = report["stages"]
    require(set(phases) == coverage | {"query"})
    for stage in phases.values():
        require(set(stage) == {"cpuSeconds", "seconds", "peakRSSBytes", "childCPUSeconds",
                               "childPeakRSSBytes", "indexBytes"})
        require(all(map(number, stage.values())) and stage["seconds"] > 0)
    elapsed = report["elapsedSeconds"]
    require(number(elapsed) and elapsed >= sum(stage["seconds"] for stage in phases.values()))
    require(report["indexBytes"] == phases["query"]["indexBytes"])
    return dict(report, verifiedBeforeAndAfter=count, modelBytes=models, synthetic=not owner,
                externalModels=external, target=False, basicSeconds=elapsed if owner else None)


def measure(root, expected, mode):
    state = root / "state"
    rules = sandbox(state, [root / "runtime", root / "copies", root / "worker", *runtime_readers(mode)])
    command = [*rules, str(root / "worker")]
    with subprocess.Popen(command, cwd=state, env=dict(environment(state), BASIC_SANDBOX=rules[-1]),
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          start_new_session=True) as task:
        try:
            data, _ = task.communicate(json.dumps(expected).encode(), timeout=2400)
        except BaseException:
            if task.poll() is None:
                os.killpg(task.pid, signal.SIGKILL)
            raise
    if task.returncode:
        names = {10: "environment", 11: "metadata", 12: "semantic", 13: "face", 14: "pose", 15: "query"}
        raise Failed(names.get(task.returncode, "worker"))
    return json.loads(data)


def run(root, option):
    mode = CHECKS.get(option, option)
    require(mode in MODES and shutil.disk_usage(root).free >= 16 << 30)
    if option not in CHECKS:
        with phase("compile"):
            build(root, mode == "--synthetic")
    start = ('import sys; sys.path.insert(0, sys.argv[1]); import basic; '
             'basic.guard_main(sys.argv[2])')
    readers = [HERE, *runtime_readers("--synthetic")]
    if mode != "--synthetic":
        source, _ = installation()
        readers.extend([HERE.parent / "Search", HERE.parent / "Faces", REPO / "Semantic", *runtime_readers(mode)])
        readers.extend(source / name / folder for _, name, folder, _ in MODULES)
        if mode == "--owner-local-only":
            readers.extend(source / "LumaAcceptance" / name for name in ("manifest.json", "verification.json", "mac"))
    command = [*sandbox(root, readers, traverse=True), sys.executable, "-IB", "-c", start, str(HERE), mode]
    with subprocess.Popen(command, cwd=root, env=environment(root), stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as guard:
        try:
            with phase("inputs"):
                header = guard.stdout.readline()
                if not header:
                    code = guard.wait(timeout=5)
                    raise Failed(GUARD_CODES.get(code, "sandbox" if code == 71 else "guard-start"))
                expected = json.loads(header)
            if option not in CHECKS:
                with phase("worker"):
                    report = measure(root, expected, mode)
        finally:
            with phase("recheck"):
                try:
                    end, _ = guard.communicate("done\n", timeout=300)
                except BaseException:
                    guard.kill()
                    raise
    with phase("recheck"):
        require(guard.returncode == 0)
        count, models = json.loads(end)
        if option in CHECKS:
            external = option == "--check-runtime"
            require(count == len(expected) == 20 and set(models) == ({"semantic", "face"} if external else set()))
            return dict(verifiedBeforeAndAfter=count, synthetic=True, externalModels=external, preflight=True)
    with phase("report"):
        return aggregate(report, mode, count, models)


def interrupt(signum, frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    options = (*MODES, *CHECKS)
    if len(sys.argv) != 2 or sys.argv[1] not in options:
        print("usage: basic.py " + " | ".join(options), file=sys.stderr)
        sys.exit(2)
    try:
        require(sys.platform == "darwin" and sys.flags.isolated and sys.dont_write_bytecode)
        signal.signal(signal.SIGTERM, interrupt)
        signal.signal(signal.SIGHUP, interrupt)
        os.umask(0o077)
        os.nice(18)
        require(ctypes.CDLL(None).setiopolicy_np(0, 0, 3) == 0)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        with tempfile.TemporaryDirectory(prefix="luma90-basic-", dir=temporary_base()) as directory:
            report = run(Path(directory), sys.argv[1])
    except Failed as error:
        sys.exit(f"Basic benchmark failed ({error}).")
    except (Exception, KeyboardInterrupt):
        sys.exit("Basic benchmark failed (isolation).")
    print(json.dumps(report, allow_nan=False))
