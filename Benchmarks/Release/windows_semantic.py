"""Offline single-image SigLIP 2 benchmark for the verified Windows CUDA kit."""
from contextlib import contextmanager, redirect_stderr, redirect_stdout
import ctypes
import hashlib
import io
import json
import os
from pathlib import Path
import math
import time
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile


SOURCES = ("deploy/device_client.py", "deploy/windows_worker.py", "Semantic/encoder.py",
           "Benchmarks/Search/semantic.py", "Benchmarks/Search/vectors.py")


def bundle(destination):
    root = Path(__file__).resolve().parents[2]
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        for name in ["__main__.py", *SOURCES]:
            source = Path(__file__) if name == "__main__.py" else root / name
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, source.read_bytes())
    with destination.open("xb") as output:
        output.write(data.getbuffer())
    return hashlib.sha256(data.getbuffer()).hexdigest()


class Refused(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Refused(reason)


PUBLIC_MODULES = {
    "pwd", "grp", "getpass", "winreg", "win32api", "ctypes", "numpy", "torch", "triton",
    "transformers", "tokenizers", "safetensors", "PIL", "sentencepiece", "huggingface_hub",
    "requests", "regex", "yaml", "tqdm", "packaging", "accelerate", "torchvision",
    "windows_worker", "device_client", "encoder", "semantic", "vectors",
}
PUBLIC_FILES = {f"{name}.py" for name in PUBLIC_MODULES} | {
    "__main__.py", "__init__.py", "windows_semantic.py", "import_utils.py", "configuration_utils.py",
    "modeling_utils.py", "modeling_siglip.py", "processing_siglip.py", "runtime_utils.py",
    "file_utils.py", "config.py", "utils.py", "tempfile.py", "subprocess.py", "pathlib.py",
}


def diagnostic(error, stage):
    # Vendor exceptions may include local paths or environment values.
    reason = str(error) if isinstance(error, Refused) else type(error).__name__
    report = dict(ok=False, error=reason, stage=stage)
    frames = []
    for _ in range(4):
        if isinstance(error, ModuleNotFoundError):
            name = (error.name or "").split(".")[0]
            report["missing"] = name if name in PUBLIC_MODULES else "other"
        frame = error.__traceback__
        while frame:
            filename = Path(frame.tb_frame.f_code.co_filename).name
            if filename in PUBLIC_FILES:
                frames.append([filename, frame.tb_lineno])
            frame = frame.tb_next
        error = error.__cause__ or error.__context__
        if error is None:
            break
    report["frames"] = frames[-8:]
    return report


def checked_file(path, *, directory=False):
    info = path.lstat()
    require(not getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT,
            "reparse-point")
    if directory:
        require(stat.S_ISDIR(info.st_mode), "expected-directory")
    else:
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "expected-single-file")
    return info.st_size


def verify_layout(archive, model, executable, fixed):
    require(executable.parent.name == "runtime" and executable.name == "python.exe"
            and model == executable.parent.parent / "model-large256", "use-verified-kit")
    for path in (archive, executable, model):
        require(path.is_absolute() and ".." not in path.parts and fixed(path.anchor), "local-disk-only")
        for parent in reversed(path.parents):
            checked_file(parent, directory=True)
        checked_file(path, directory=path == model)


def verify_folder(folder, names):
    checked_file(folder, directory=True)
    require({path.name for path in folder.iterdir()} == set(names), "unexpected-model-files")
    return sum(checked_file(folder / name) for name in names)


def verify_gpu(torch):
    require(torch.__version__ == "2.11.0+cu128" and torch.version.cuda == "12.8"
            and torch.cuda.is_available(), "cuda-runtime")
    require(torch.cuda.get_device_name(0) in ("NVIDIA GeForce RTX 4080 SUPER",
                                              "GeForce RTX 4080 SUPER"), "gpu-mismatch")


def extract_sources(archive, scratch):
    # Use the same local layout as the Windows kit, even for modules that need __file__.
    root = scratch.resolve(strict=True) / "kit"
    root.mkdir()
    with zipfile.ZipFile(archive) as package:
        require(sorted(package.namelist()) == sorted(("__main__.py", *SOURCES)), "unexpected-code")
        for name in SOURCES:
            entry = package.getinfo(name)
            require(stat.S_ISREG(entry.external_attr >> 16) and entry.file_size <= 100_000, "source-file")
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as stream:
                stream.write(package.read(entry))
    return root


def production(root):
    sys.path.insert(0, str(root / "deploy"))
    import windows_worker
    import encoder
    for name in SOURCES[:-1]:
        require(Path(sys.modules[Path(name).stem].__file__) == root / name, "module-origin")
    require(windows_worker.PROFILE == "semantic/Siglip2-787800c8-sRGB2560-v1"
            and windows_worker.MODEL_ID == encoder.LARGE_256,
            "unexpected-profile")
    return windows_worker, encoder


def synthetic_jpegs():
    from PIL import Image, ImageDraw
    images = []
    for i in range(1000):
        width, height = (3072, 1536) if i % 10 == 0 else (1280, 832)
        background = (i * 13 % 256, i * 67 % 256, i * 97 % 256)
        with Image.new("RGB", (width, height), background) as image:
            draw = ImageDraw.Draw(image)
            x = (i % 40) * width // 52
            y = (i // 40) * height // 36
            draw.rectangle((x, y, x + width // 5, y + height // 4), fill=(245, 240, 226))
            draw.ellipse((width - x - width // 5, y, width - x, y + height // 4), fill=(19, 37, 49))
            exif = Image.Exif()
            exif[274] = (1, 6, 3, 8)[i % 4]
            out = io.BytesIO()
            image.save(out, format="JPEG", exif=exif, quality=85, subsampling=2)
            images.append(out.getvalue())
    require(len(set(images)) == 1000, "duplicate-jpeg")
    return images


def distribution(samples):
    ordered = sorted(samples)
    result = dict(seconds=round(sum(samples) / 1e9, 6), maxMs=round(ordered[-1] / 1e6, 3))
    for p in (50, 95, 99):
        result[f"p{p}Ms"] = round(ordered[math.ceil(p * len(samples) / 100) - 1] / 1e6, 3)
    return result


def measure(images, decode, encode, check, clock=time.perf_counter_ns):
    decode_times, encode_times = [], []
    vectors, output_bytes = set(), 0
    start = clock()
    for data in images:
        check()
        try:
            stage = "decode"
            before = clock()
            image = decode(data)
            middle = clock()
            stage = "encode"
            vector = encode(image)
            end = clock()
            stage = "vector"
            require(isinstance(vector, bytes) and len(vector) == 4096, "shape")
            squared = sum(v * v for v in struct.unpack("<1024f", vector))
            require(.999 <= squared <= 1.001, "norm")
            digest = hashlib.sha256(vector).digest()
            require(digest not in vectors, "duplicate")
        except Exception as error:
            return dict(**diagnostic(error, stage), failed=1, images=len(vectors),
                        unattempted=len(images) - len(vectors) - 1)
        decode_times.append(middle - before)
        encode_times.append(end - middle)
        vectors.add(digest)
        output_bytes += len(vector)
    seconds = (clock() - start) / 1e9
    return dict(ok=True, failed=0, images=len(images), jpegBytes=sum(map(len, images)),
                vectorBytes=output_bytes, distinctVectors=len(vectors),
                wallSeconds=round(seconds, 6), imagesPerSecond=round(len(images) / seconds, 3),
                decode=distribution(decode_times), encode=distribution(encode_times),
                serial=distribution([d + e for d, e in zip(decode_times, encode_times)]))


def exercise(source, model, check, working_set):
    stage = "worker-import"
    try:
        started = time.perf_counter()
        worker, encoder = production(source)
        require(not encoder.missing_packages("cuda"), "pinned-runtime-required")
        model_bytes = verify_folder(model, encoder.MODELS[worker.MODEL_ID])
        check()
        stage = "torch-import"
        import torch
        from PIL import Image
        stage = "cuda-check"
        verify_gpu(torch)
        torch.cuda.reset_peak_memory_stats()
        check()
        stage = "model-load"
        engine = encoder.load(model, "cuda", profile=worker.MODEL_ID)
        require(engine.device == "cuda" and Path(sys.modules["vectors"].__file__) == source / "Benchmarks/Search/vectors.py",
                "unexpected-encoder")
        stage = "warmup"
        with torch.inference_mode():
            check()
            vector = engine.images([Image.new("RGB", (256, 256))])[0]
            worker.validate_vector(vector.astype("<f4").tobytes())
            torch.cuda.synchronize()
            warm = time.perf_counter()
            stage = "jpeg-generation"
            fixtures = synthetic_jpegs()
            digest = hashlib.sha256(b"".join(hashlib.sha256(data).digest() for data in fixtures))
            prepared = time.perf_counter()

            def encode(image):
                return engine.images([image])[0].astype("<f4").tobytes()

            stage = "measurement"
            result = measure(fixtures, worker.decode, encode, check)
        stage = "metrics"
        return dict(**result, profile=worker.PROFILE, torch=str(torch.__version__), cuda=torch.version.cuda,
                    gpu="RTX 4080 SUPER", synthetic=True, jpegSHA256=digest.hexdigest(), modelBytes=model_bytes,
                    coldSeconds=round(warm - started, 6), fixtureSeconds=round(prepared - warm, 6),
                    peakAllocatedBytes=torch.cuda.max_memory_allocated(),
                    peakReservedBytes=torch.cuda.max_memory_reserved(),
                    totalVRAMBytes=torch.cuda.get_device_properties(0).total_memory,
                    peakWorkingSetBytes=working_set())
    except Exception as error:
        return diagnostic(error, stage)


def isolated_environment(scratch):
    env = {key: os.environ[key] for key in ("SystemRoot", "WINDIR", "SystemDrive") if key in os.environ}
    if "SystemRoot" in env:
        root = env["SystemRoot"]
        env["PATH"] = os.pathsep.join((str(Path(root) / "System32"), root))
    for key in ("HOME", "USERPROFILE", "LOCALAPPDATA", "APPDATA", "TEMP", "TMP", "TMPDIR",
                "HF_HOME", "XDG_CACHE_HOME", "TORCH_HOME", "CUDA_CACHE_PATH"):
        env[key] = str(scratch)
    # getpass.getuser() falls back to the unavailable POSIX pwd module without USERNAME.
    env.update(USERNAME="LumaOfflineQA", HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
               HF_HUB_DISABLE_IMPLICIT_TOKEN="1", HF_HUB_DISABLE_PROGRESS_BARS="1",
               TRANSFORMERS_VERBOSITY="error", TOKENIZERS_PARALLELISM="false", CUDA_CACHE_DISABLE="1")
    return env


def offline(scratch):
    private = scratch.resolve(strict=True)

    def local_write(path):
        if not isinstance(path, int) and not Path(os.fsdecode(path)).resolve().is_relative_to(private):
            raise PermissionError("outside-scratch")

    def audit(event, args):
        if event in ("socket.connect", "socket.sendto", "socket.sendmsg", "socket.bind",
                     "socket.getaddrinfo", "socket.gethostbyaddr", "socket.gethostbyname",
                     "socket.getnameinfo", "subprocess.Popen", "os.system", "os.spawn"):
            raise PermissionError("offline")
        if event == "open" and args[2] & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC):
            local_write(args[0])
        if event in ("os.remove", "os.mkdir", "os.rmdir", "os.rename"):
            local_write(args[0])
            if event == "os.rename":
                local_write(args[1])

    sys.addaudithook(audit)


def peak_working_set():
    # PROCESS_MEMORY_COUNTERS. All eight counters after the two DWORDs are SIZE_T.
    class MemoryCounters(ctypes.Structure):
        _fields_ = [("cb", ctypes.c_uint32), ("faults", ctypes.c_uint32),
                    ("peakWorkingSet", ctypes.c_size_t), ("other", ctypes.c_size_t * 7)]
    counters = MemoryCounters()
    counters.cb = ctypes.sizeof(counters)
    require(ctypes.windll.kernel32.K32GetProcessMemoryInfo(
        ctypes.c_void_p(-1), ctypes.byref(counters), counters.cb), "process-memory")
    return counters.peakWorkingSet


def require_idle(existing, status, state):
    require(not existing, "already-running")
    require(status == 0, "game-query")
    require(state != 3, "game-active")


def check_game(existing=False):
    state = ctypes.c_int()
    status = ctypes.windll.shell32.SHQueryUserNotificationState(ctypes.byref(state))
    require_idle(existing, status, state.value)


@contextmanager
def single_instance():
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateMutexW.restype = ctypes.c_void_p
    kernel.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_wchar_p]
    kernel.CloseHandle.argtypes = [ctypes.c_void_p]
    handle = kernel.CreateMutexW(None, False, r"Global\LumaOfflineSemanticBenchmark90")
    require(handle, "mutex-unavailable")
    try:
        check_game(ctypes.get_last_error() == 183)  # ERROR_ALREADY_EXISTS
        yield
    finally:
        kernel.CloseHandle(handle)


def supervise(command, environment, check, timeout):
    limit = time.monotonic() + timeout
    flags = getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0)
    with subprocess.Popen(command, env=environment, creationflags=flags, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        try:
            while True:
                check()
                remaining = limit - time.monotonic()
                require(remaining > 0, "timeout")
                try:
                    output, _ = process.communicate(timeout=min(remaining, .25))
                    break
                except subprocess.TimeoutExpired:
                    continue
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    require(output, "worker-stopped")
    report = json.loads(output)
    require(report["ok"] is True and process.returncode == 0
            or report["ok"] is False and process.returncode == 1, "worker-status")
    return report


def launch(archive, model, check):
    check()
    started = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix=".luma90-", dir=archive.parent) as scratch:
        command = [sys.executable, "-I", "-B", str(archive), "--measure", str(model)]
        env = isolated_environment(scratch)
        env["LUMA90_PARENT"] = str(os.getpid())
        report = supervise(command, env, check, timeout=180)
    report["elapsedSeconds"] = round(time.perf_counter() - started, 6)
    return report


def main():
    require(sys.flags.isolated and sys.dont_write_bytecode and len(sys.argv) == 3, "arguments")
    command, argument = sys.argv[1:]
    archive = getattr(__loader__, "archive", None)
    if command == "--bundle" and not archive:
        return dict(ok=True, sha256=bundle(Path(argument)))
    require(command in ("--model", "--measure") and archive, "use-pyz-with-model")
    require(sys.platform == "win32" and sys.version_info[:3] == (3, 11, 9)
            and struct.calcsize("P") == 8, "windows-python-3.11.9")
    if command == "--measure":
        require(os.environ.get("LUMA90_PARENT") == str(os.getppid()), "missing-supervisor")

    def fixed(anchor):
        return len(anchor) == 3 and ctypes.windll.kernel32.GetDriveTypeW(ctypes.c_wchar_p(anchor)) == 3

    source, model = Path(archive), Path(argument)
    verify_layout(source, model, Path(sys.executable), fixed)
    if command == "--model":
        return launch(source, model, check_game)

    scratch = Path(os.environ["TEMP"])
    require(scratch.parent == source.parent and scratch.name.startswith(".luma90-"), "scratch")
    checked_file(scratch, directory=True)
    os.chdir(scratch)
    offline(scratch)
    with single_instance(), redirect_stderr(io.StringIO()), redirect_stdout(io.StringIO()):
        return dict(**exercise(extract_sources(source, scratch), model, check_game, peak_working_set),
                    windowsBuild=sys.getwindowsversion().build, python="3.11.9")


if __name__ == "__main__":
    try:
        report = main()
    except Exception as error:
        report = diagnostic(error, "startup")
    print(json.dumps(report, separators=(",", ":"), allow_nan=False))
    sys.exit(0 if report["ok"] else 1)
