"""Local Windows tray controller for NAS-authorized work."""
import base64
from contextlib import ExitStack, contextmanager, suppress
from dataclasses import dataclass, replace
from ipaddress import IPv4Address, IPv4Network
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event, Lock, Thread
from time import monotonic
from types import SimpleNamespace

if __name__ == "__main__":  # -I omits the kit's script directory.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import windows_worker
from device_client import DeviceClient, check_local_directory, new_credential, windows_dpapi


POSE_TARGET = dict(model="RTMPose-m + SAM 3D Body",
                   profile=windows_worker.SAM_PROFILE, dimensions=None)
AUTO_TARGET = dict(model="", profile="", dimensions=None)
_TARGETS = {windows_worker.GEMMA_PROFILE: ("gemma", windows_worker.GEMMA_TARGET),
            windows_worker.FACE_PROFILE: ("face", windows_worker.FACE_TARGET),
            windows_worker.SAM_PROFILE: ("pose-v4", POSE_TARGET)}
_POSE_FILES = ("yolox.onnx", "rtmpose-m.onnx", "sam-3d-body-vith-body.onnx", "LICENSE-SAM.txt")
_MAX_REPLY = 1024 * 1024
# The original four-byte size (up to 512 MiB) leaves two high bits free.
_SURFACE_BIT = 1 << 31
_VECTOR_BATCH = 1 << 30
_MAX_VIEW = 8192


def _pose_available(python, model):
    # Presence only. The isolated runtime verifies all digests on demand.
    if not python.is_absolute() or not model.is_absolute():
        return False
    return windows_worker.local_files(python, *(model / name for name in _POSE_FILES))


def _batch_originals(source):
    # A zero-length terminator permits early stop without a partial image.
    for count in range(windows_worker.BATCH_LIMIT + 1):
        header = source.read(4)
        size = int.from_bytes(header, "big")
        if len(header) != 4 or size > windows_worker.LIMIT:
            raise ValueError
        if not size:
            return
        if count == windows_worker.BATCH_LIMIT:
            raise ValueError
        data = source.read(size)
        if len(data) != size:
            raise ValueError
        yield data
        del data


def _child_reply(source, header, encode):
    size = int.from_bytes(header, "big")
    if size == _VECTOR_BATCH and callable(getattr(encode, "batch", None)):
        rows = encode.batch(_batch_originals(source))
        return json.dumps([base64.b64encode(row).decode() if row is not None else None
                           for row in rows]).encode() + b"\n"
    surface = bool(size & _SURFACE_BIT)
    size &= ~_SURFACE_BIT
    if len(header) != 4 or size > windows_worker.LIMIT or not (size or surface):
        raise ValueError
    if surface:
        length = int.from_bytes(source.read(2), "big")
        if not 0 < length <= _MAX_VIEW:
            raise ValueError
        view = json.loads(source.read(length))
        if view == {"discard": True} and not size:
            encode.discard()
            return b"null\n"
        if view != {"capture": True} or not size:
            view = windows_worker.surface_view(**view)
    data = source.read(size)
    if len(data) != size:
        raise ValueError
    try:
        if not surface:
            result = encode(data)
        elif not size:
            result = encode.reuse(**view)
        elif view == {"capture": True}:
            result = encode.capture(data)
        else:
            result = encode.surface(data, **view)
    except windows_worker.SurfaceInputError as error:
        result = dict(error=error.reason)
    return json.dumps(result, allow_nan=False).encode() + b"\n"


_CHILD_FLAGS = {windows_worker.GEMMA_PROFILE: "--gemma",
                windows_worker.SAM_PROFILE: "--pose-v4", windows_worker.FACE_PROFILE: "--face"}
_READY = {windows_worker.GEMMA_PROFILE: b'"ready+gemma"\n',
          windows_worker.FACE_PROFILE: b'"ready+face-v2-cuda"\n'}


def _child(profile):
    # Reserve the pipe for replies. Native providers can also print to stdout.
    with os.fdopen(os.dup(1), "wb") as out, ExitStack() as runtime:
        os.dup2(2, 1)
        if profile in windows_worker.VECTORS:
            args = SimpleNamespace(model=Path.cwd(), device="cuda")
            embed = windows_worker.prepare(args, runtime, profile=profile)

            def encode(data):
                vector = embed(data)
                return base64.b64encode(vector).decode() if vector is not None else None

            encode.batch = embed.batch
            out.write(_READY[profile])
        elif profile == windows_worker.FACE_PROFILE:
            encode = windows_worker.prepare_faces(Path.cwd())
            out.write(_READY[profile])
        else:
            from sam_body import PROFILE
            if PROFILE != POSE_TARGET["profile"]:
                raise ValueError
            encode = windows_worker.prepare_pose(Path.cwd(), sam=True)
            out.write(b'"ready+surface"\n' if hasattr(encode, "surface") else b'"ready"\n')
        out.flush()
        source = sys.stdin.buffer
        while header := source.read(4):
            reply = _child_reply(source, header, encode)
            if len(reply) > _MAX_REPLY:
                raise ValueError
            out.write(reply)
            out.flush()
            del reply


@contextmanager
def _child_options():
    inherit = {"SYSTEMROOT", "WINDIR", "PATH", "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA",
               "PROGRAMDATA", "CUDA_VISIBLE_DEVICES", "CUDA_DEVICE_ORDER"}
    env = {k: v for k, v in os.environ.items() if k.upper() in inherit}
    # Without a login name Torch's default cache path falls through to the
    # Unix-only pwd module on Windows. Never inherit a shared cache or login.
    with TemporaryDirectory(prefix="luma-torch-") as cache:
        env["TORCHINDUCTOR_CACHE_DIR"] = cache
        yield dict(env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                   creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))


@contextmanager
def isolated_encoder(python: Path, model_dir: Path, *, profile=windows_worker.SAM_PROFILE,
                     stopped=lambda: False, cancelled=lambda: False):
    """Send only the image and, on explicit request, its selected view. Never pass a device or lease."""
    if profile == windows_worker.SAM_PROFILE and not _pose_available(python, model_dir):
        raise ValueError("pose runtime unavailable")
    command = [python, "-I", "-B", Path(__file__).resolve(), _CHILD_FLAGS[profile]]
    with _child_options() as options, subprocess.Popen(
            command, cwd=model_dir, stdin=subprocess.PIPE, **options) as child:
        # Windows pipes block. A local pause aborts warmup and temporary meshes
        # immediately. Ordinary pose tasks still drain before releasing the GPU.
        done = Event()
        interruptible = True
        deadline = monotonic() + 300

        def watch():
            while not done.wait(0.2):
                if (cancelled() or (interruptible and (stopped() or windows_worker.gaming()))
                        or monotonic() >= deadline):
                    child.kill()
                    return

        watcher = Thread(target=watch, daemon=True)
        watcher.start()
        try:
            hello = child.stdout.readline(64)
            expected = (_READY[profile],) if profile in _READY else (b'"ready"\n', b'"ready+surface"\n')
            if hello not in expected:
                raise ValueError("selected runtime unavailable")
            interruptible = False
            deadline = float("inf")

            def request(data, view=None, originals=None):
                nonlocal deadline, interruptible
                if len(data) > windows_worker.LIMIT or (not data and view is None and originals is None):
                    raise ValueError
                deadline = monotonic() + 300
                interruptible = view is not None and view != {"capture": True}
                if originals is not None:
                    count = 0
                    child.stdin.write(_VECTOR_BATCH.to_bytes(4, "big"))
                    for original in originals:
                        count += 1
                        if count > windows_worker.BATCH_LIMIT or not 0 < len(original) <= windows_worker.LIMIT:
                            raise ValueError
                        child.stdin.write(len(original).to_bytes(4, "big"))
                        child.stdin.write(original)
                        child.stdin.flush()
                        del original
                    child.stdin.write(bytes(4))
                elif view is None:
                    child.stdin.write(len(data).to_bytes(4, "big"))
                else:
                    meta = json.dumps(view, allow_nan=False).encode()
                    if len(meta) > _MAX_VIEW:
                        raise ValueError
                    child.stdin.write((_SURFACE_BIT | len(data)).to_bytes(4, "big"))
                    child.stdin.write(len(meta).to_bytes(2, "big") + meta)
                child.stdin.write(data)
                child.stdin.flush()
                line = child.stdout.readline(_MAX_REPLY)
                interruptible = False
                deadline = float("inf")
                if not line.endswith(b"\n"):
                    raise ValueError
                result = json.loads(line)
                if originals is not None and (not isinstance(result, list) or len(result) != count):
                    raise ValueError
                if view is not None and isinstance(result, dict) and result.keys() == {"error"}:
                    raise windows_worker.SurfaceInputError(result["error"])
                return result  # The worker checks the result against the selected wire format.

            def encode(data):
                result = request(data)
                if profile in windows_worker.VECTORS and result is not None:
                    return base64.b64decode(result, validate=True)
                return result

            if profile in windows_worker.VECTORS:
                def batch(originals):
                    rows = request(b"", originals=originals)
                    return [base64.b64decode(row, validate=True) if row is not None else None for row in rows]

                encode.batch = batch

            if hello == b'"ready+surface"\n':
                encode.surface = lambda data, **view: request(data, view)
                encode.capture = lambda data: request(data, {"capture": True})
                encode.reuse = lambda **view: request(b"", view)

                def discard():
                    # On local pause/exit the enclosing context reaps the entire
                    # child. It may already have exited during mesh decoding.
                    if not stopped() and not cancelled() and child.poll() is None:
                        request(b"", {"discard": True})

                encode.discard = discard

            yield encode
        finally:
            done.set()
            watcher.join()
            child.kill()


_MESSAGES = {
    "starting": "正在加载模型并预热 CUDA。",
    "working": "正在处理{kind}分析任务。",
    "waiting": "自动待命，收到已授权任务后再加载模型。",
    "paused": "服务端暂停调度，将自动重试。",
    "game": "检测到全屏游戏，已暂停计算，稍后自动检查。",
    "offline": "设备连接中断，将自动重试。",
    "disabled": "NAS 尚未启用可用的分析任务，将自动重试。",
}

_PAUSED = "本机已暂停。只有在这台电脑上才能恢复自动接收任务。"
_ERRORS = {
    "check": "本机检查失败，请核对运行库和模型。",
    "pair": "配对失败，请检查设备地址和配对码，并在服务端核对授权记录。",
    "start": "自动接收已停止，请核对设备授权和本机环境，更新 NAS 服务后重新检查。",
}


def _address(host, port, name):
    try:
        address = IPv4Address(host)
    except ValueError:
        address = None
    if (not isinstance(host, str) or not address or
            not any(address in IPv4Network(lan) for lan in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
            or type(port) is not int or not 1 <= port <= 65535):
        raise ValueError("请输入服务器的内网 IPv4 地址和设备端口。")
    if (not isinstance(name, str) or not name.strip() or len(name) > 64 or
            not name.isprintable() or "/" in name or "\\" in name):
        raise ValueError("请填写 1 至 64 个字符的节点名。")


def _invitation(fields):
    if set(fields) != {"host", "port", "name", "code"}:
        raise ValueError("请填写完整的配对信息。")
    name, code = fields["name"], fields["code"]
    _address(fields["host"], fields["port"], name)
    if (not isinstance(code, str) or not re.fullmatch(r"luma1\.worker\.[0-9a-f]{64}\.[\w-]{43}", code, re.ASCII)
            or any(part in name for part in code.split(".")[2:])):
        raise ValueError("请核对节点名和计算节点配对码。")
    return dict(fields, name=name.strip())


@dataclass(frozen=True)
class _Node(DeviceClient):
    # Keep the display name in the same protected record, available offline.
    name: str = ""

    def display(self):
        _address(self.host, self.port, self.name)
        return dict(paired=True, host=self.host, port=self.port, name=self.name)


class NodeManager:
    def __init__(self, model_dir: Path, state_dir: Path):
        self._model = model_dir
        self._credential = state_dir / "node.dpapi"
        self._paused = state_dir / "paused"
        self._lock = Lock()
        self._stop = Event()
        self._thread = None
        self._closed = Event()
        self._pause_error = False
        # A lost lease and its eventual outcome belong to the original queue.
        self._sessions = {}
        self._status = dict(
            state="idle", paired=False, ready=False, running=False, task="auto", completed=0, failed=0, warning="",
            poseAvailable=False, gemmaAvailable=False, faceAvailable=False,
            surfaceInstalled=False, surfaceAvailable=False, surfaceFailed=False,
            cuda="", capability="", vramMiB=0, dpapi="unknown", **AUTO_TARGET,
            message="请先检查本机环境。",
            host="", name="", port=7443,
        )

    def snapshot(self) -> dict:
        with self._lock:
            return self._status.copy()

    def action(self, name: str, fields: dict) -> None:
        with self._lock:
            if not isinstance(fields, dict):
                raise ValueError("请检查操作参数。")
            if (name == "pause" and not fields and self._status["running"]
                    and not self._stop.is_set() and not self._closed.is_set()):
                # Persist a local pause independently of the protected pairing.
                # Neither a restart nor an ordinary quit changes this preference.
                try:
                    check_local_directory(self._paused.parent)
                    check_local_directory(self._paused)
                    self._paused.mkdir(mode=0o700, exist_ok=True)
                except (OSError, ValueError):
                    self._pause_error = True
                self._pause()
                return
            if self._closed.is_set() or self._thread is not None:
                raise ValueError("节点正忙或正在退出。")
            if name == "check" and fields == {}:
                self._status.update(state="checking", message="正在检查本机环境和模型。", ready=False,
                                    task="auto", warning="", **AUTO_TARGET)
            elif name == "pair" and self._status["ready"] and not self._status["paired"]:
                fields = _invitation(fields)
                self._status.update(state="pairing", message="正在配对计算节点。")
            elif (name == "start" and not fields and self._status["state"] == "paused"
                  and self._status["ready"] and self._status["paired"]):
                try:
                    check_local_directory(self._paused.parent)
                    check_local_directory(self._paused)
                    with suppress(FileNotFoundError):
                        self._paused.rmdir()
                    self._pause_error = False
                except (OSError, ValueError):
                    raise ValueError("请检查本机暂停状态目录。") from None
                self._stop.clear()
                self._status.update(state="starting", message="正在检查设备连接和任务调度。", running=True)
            else:
                raise ValueError("请核对节点状态和操作参数。")
            self._thread = Thread(target=self._execute, args=(name, fields.copy()), daemon=True)
            self._thread.start()

    def _execute(self, name, fields):
        try:
            if name != "start":
                result = self._check() if name == "check" else self._pair(**fields)
                if result.get("paired") and result["state"] == "idle":
                    with suppress(FileNotFoundError):
                        self._paused.lstat()
                        result.update(state="paused", message=_PAUSED)
                    if self._pause_error:
                        result.update(state="paused", message="本机已暂停，但暂停状态未保存，请检查状态目录。")
                    with self._lock:
                        if result["state"] == "idle" and not self._closed.is_set():
                            self._stop.clear()
                            self._status.update(result)
                            self._status.update(state="starting", running=True)
                            name = "start"
            if name == "start":
                result = self._standby()
        except Exception:
            result = dict(state="error", message=_ERRORS[name])
        with self._lock:
            self._status.update(result, running=False)
            self._thread = None

    def _pose_runtimes(self):
        for folder in ("pose-mhr25", "pose-v4"):
            root = self._model.parent / folder
            python = root / ".venv/Scripts/python.exe"
            model = root / "model"
            if _pose_available(python, model):
                surface = windows_worker.surface_assets(model)
                if surface or folder == "pose-v4":
                    yield python, model, surface

    def _gemma_runtime(self):
        root = self._model.parent / windows_worker.GEMMA_FOLDER
        model = root / "model"
        if not root.is_absolute():
            return None
        for python in (root / ".venv/Scripts/python.exe", root / ".venv/python.exe"):
            if windows_worker.local_files(python):
                from embedding_gemma import FILES
                if windows_worker.local_files(*(model / name for name in FILES)):
                    return python, model

    def _face_runtime(self):
        parent = self._model.parent
        model = parent / windows_worker.FACE_FOLDER / "model"
        python = parent / "pose-mhr25" / ".venv/Scripts/python.exe"
        kit = windows_worker.HERE.parent
        # Presence only. Keep ONNX Runtime and all CUDA work in the child.
        if model.is_absolute() and windows_worker.local_files(
                python, kit / "Benchmarks/Faces/detector.py", kit / "Semantic/rtmpose.py",
                *(model / name for name in windows_worker.FACE_FILES)):
            return python, model

    def _check(self):
        # Even querying the default adapter can create a CUDA context.
        # Run the existing offline probe in a short-lived process.
        command = [sys.executable, "-I", "-B", Path(windows_worker.__file__).resolve(), "--check-node"]
        with _child_options() as options:
            check = subprocess.run(command, stdin=subprocess.DEVNULL, timeout=90, **options)
        report = json.loads(check.stdout)
        if check.returncode != 0 or report.get("ready") is not True:
            report["ready"] = False
        pose = next(self._pose_runtimes(), None)
        gemma = self._gemma_runtime()
        face = self._face_runtime()
        gpu = report["cuda"]
        dpapi = report["dpapi"]
        result = dict(state="error", ready=False, cuda=gpu.get("runtime", ""),
                      capability=gpu.get("capability", ""), vramMiB=gpu.get("vramMiB", 0),
                      gemmaAvailable=gemma is not None, poseAvailable=pose is not None,
                      faceAvailable=face is not None,
                      surfaceInstalled=bool(pose and pose[2]), surfaceAvailable=False, surfaceFailed=False,
                      dpapi=dpapi if dpapi in ("ok", "missing", "failed") else "unknown")
        if not report["ready"]:
            if dpapi in ("missing", "failed"):
                result.update(message="请检查当前 Windows 用户的 DPAPI 和 pywin32。")
            elif gpu["state"] in ("cpu-only", "unavailable", "failed"):
                result.update(message="请检查 NVIDIA 驱动和 CUDA 版 torch。")
            else:
                result.update(message="请核对 Windows x64、Python 3.11 和离线运行库。")
            return result
        if not (gemma or pose or face):
            return dict(result, message="未找到完整的模型文件。请检查 Gemma 2、三维姿态或人脸模型的安装目录。")
        try:
            node = _Node.load(self._protected_path())
        except FileNotFoundError:
            return dict(result, state="idle", ready=True, paired=False, host="", name="", port=7443,
                        message="本机检查通过，请配对计算节点。")
        except Exception:
            return dict(result, paired=False, host="", name="", port=7443,
                        message="无法读取本机配对凭据，请核对 Windows 用户和状态目录。")
        return dict(result, state="idle", ready=True, message="本机检查通过，正在连接 NAS。", **node.display())

    def _protected_path(self):
        check_local_directory(self._credential.parent)
        if not windows_dpapi():
            raise ValueError
        return self._credential

    def _pair(self, host, port, code, name):
        path = self._protected_path()
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if os.path.lexists(path):
            raise FileExistsError
        # The daemon may exit during pairing. Only publish a closed, verified
        # DPAPI record, and never replace a credential created in the meantime.
        with TemporaryDirectory(dir=path.parent) as directory:
            node = replace(_Node.pair(host, port, code, name), name=name)
            staged = Path(directory) / "credential.tmp"
            with new_credential(staged) as output:
                node.write(output)
            if _Node.load(staged) != node:
                raise ValueError
            with self._lock:
                if self._closed.is_set():
                    raise RuntimeError
                if os.name == "nt":
                    staged.rename(path)  # Windows rename refuses an existing destination.
                else:
                    os.link(staged, path)
        return dict(state="idle", message="配对成功，正在连接 NAS。", **node.display())

    def _surface_ready(self, value):
        with self._lock:
            self._status["surfaceAvailable"] = value

    def _start_pose(self, runtime):
        choices = list(self._pose_runtimes())
        while choices:
            if self._stop.is_set() or self._closed.is_set() or windows_worker.gaming():
                return None
            python, model, _ = choices.pop(0)
            try:
                encoder = runtime.enter_context(isolated_encoder(python, model, stopped=self._stop.is_set,
                                                                 cancelled=self._closed.is_set))
            except (OSError, ValueError, subprocess.SubprocessError):
                # An incomplete CUDA installation must not disable the working v4 runtime.
                continue
            capable = hasattr(encoder, "surface")
            if not capable and any(surface for _, _, surface in choices):
                # A working v4 is the fallback if the other mesh install
                # fails. Release this GPU session before trying the next.
                choices.append((python, model, False))
                runtime.close()
                continue
            self._surface_ready(capable)
            runtime.callback(self._surface_ready, False)
            return encoder
        raise ValueError("pose runtime unavailable")

    def _standby(self):
        client = _Node.load(self._protected_path())
        _address(client.host, client.port, client.name)
        common = dict(backend="cuda", extensions=windows_worker.AUTO_EXTENSIONS)
        capabilities = []
        if self._status["gemmaAvailable"]:
            capabilities.append(dict(common, profile=windows_worker.GEMMA_PROFILE))
        if self._status["poseAvailable"]:
            capability = dict(common, profile=windows_worker.SAM_PROFILE)
            if self._status["surfaceInstalled"] and not self._status["surfaceFailed"]:
                capability["surface"] = True
            capabilities.append(capability)
        if self._status["faceAvailable"]:
            capabilities.append(dict(common, profile=windows_worker.FACE_PROFILE))
        with ExitStack() as runtime:
            self._poll(client, capabilities, runtime)
        with suppress(Exception):
            client.call("jobs.demand", dict(capabilities=[] if self._closed.is_set() else capabilities,
                                            pressure="manual" if capabilities else "unavailable"))
        if not capabilities:
            return dict(state="error", ready=False, message="没有可用模型，请核对离线运行库、模型和 CUDA 后重新检查。")
        if self._pause_error:
            return dict(state="error", ready=False, message="已暂停，但无法保存。请修复状态目录后再重新打开节点。")
        return dict(state="paused", message=_PAUSED)

    def _warmup(self, profile, runtime):
        if profile == windows_worker.SAM_PROFILE:
            return self._start_pose(runtime)
        if profile == windows_worker.FACE_PROFILE:
            face = self._face_runtime()
            if not face:
                raise ValueError("face runtime unavailable")
            python, model = face
        elif profile == windows_worker.GEMMA_PROFILE:
            gemma = self._gemma_runtime()
            if not gemma:
                raise ValueError("Gemma runtime unavailable")
            python, model = gemma
        else:
            raise ValueError("unsupported task profile")
        return runtime.enter_context(isolated_encoder(python, model, profile=profile, stopped=self._stop.is_set,
                                                      cancelled=self._closed.is_set))

    def _poll(self, client, capabilities, runtime):
        encoder = session = None
        idle_deadline = 0
        originals = windows_worker.OriginalCache()

        def unload():
            nonlocal encoder, session
            if session:
                session.forget()
            session = encoder = None
            runtime.close()
            with self._lock:
                self._status.update(task="auto", **AUTO_TARGET)

        def step():
            nonlocal encoder, session, idle_deadline
            for previous in self._sessions.values():
                if previous.deferred:
                    previous.return_unused(client)
                if previous.interrupted:
                    self._report(previous.release(client))
                    if self._stop.is_set():
                        return "stopping"
            playing = windows_worker.gaming()
            if playing:
                unload()
            reply = windows_worker.demand(client, capabilities, "game" if playing else "")
            if self._stop.is_set():
                return "stopping"
            if reply["state"] == "incompatible":
                # Downgrade only on an explicit, lease-free incompatibility.
                # Keep the negotiated list for subsequent reports and claims.
                if any(item["extensions"] == windows_worker.AUTO_EXTENSIONS for item in capabilities):
                    capabilities[:] = [dict(item, extensions=windows_worker.EXTENSIONS) for item in capabilities]
                    warning = "当前 NAS 不支持 TIFF，仅接收 JPEG 和 PNG。"
                elif len(capabilities) > 1 and any(c["profile"] == windows_worker.FACE_PROFILE for c in capabilities):
                    capabilities[:] = [c for c in capabilities if c["profile"] != windows_worker.FACE_PROFILE]
                    warning = "当前 NAS 不支持人脸任务。"
                else:
                    raise windows_worker.DeviceError("incompatible demand")
                with self._lock:
                    if warning not in self._status["warning"]:
                        self._status["warning"] += warning
                return "rescan"
            if playing:
                return "game"
            if windows_worker.gaming():
                return "yield"
            if reply["state"] != "ready":
                return reply["state"]
            profile = reply["profile"]
            item = next(entry for entry in capabilities if entry["profile"] == profile)
            job = windows_worker.claim_next(client, profile, device="cuda", playing=False,
                                           surface=item.get("surface", False), stopped=self._stop.is_set,
                                           extensions=item["extensions"], automatic=True)
            if job["state"] not in ("leased", "job"):
                return job["state"]
            if not session or session.profile != profile:
                unload()
                session = self._sessions.setdefault(profile, windows_worker.WorkerSession(profile))
            if not encoder and not self._stop.is_set() and not windows_worker.gaming():
                task, target = _TARGETS[profile]
                with self._lock:
                    self._status.update(task=task, **target)
                self._report("starting")
                try:
                    encoder = self._warmup(profile, runtime)
                except Exception:
                    encoder = None
                idle_deadline = monotonic() + 30
            if self._stop.is_set() or windows_worker.gaming():
                stopping = self._stop.is_set()
                windows_worker.defer_claim(client, session, job, "manual" if stopping else "game")
                return "stopping" if stopping else "yield"
            if encoder is None:
                with suppress(OSError, windows_worker.DeviceOffline):
                    windows_worker.defer_claim(client, session, job, "unavailable")
                return "unavailable"
            if item.get("surface") and not hasattr(encoder, "surface"):
                item.pop("surface")
                with self._lock:
                    self._status["surfaceFailed"] = True
                    self._status["warning"] += "SAM 原生网格不可用，仍可分析姿态。"
                if job["state"] == "job":
                    windows_worker.defer_claim(client, session, job, "unavailable")
                    return "rescan"
            if session.retained and monotonic() >= session.retained.expires:
                session.forget()
            def refill():
                if self._stop.is_set() or windows_worker.gaming():
                    return
                hint = windows_worker.demand(client, capabilities)
                if (hint.get("profile") != profile or hint.get("surface")
                        or self._stop.is_set() or windows_worker.gaming()):
                    return
                more = windows_worker.claim_next(client, profile, device="cuda", playing=False,
                                                 surface=item.get("surface", False), stopped=self._stop.is_set,
                                                 extensions=item["extensions"], automatic=True, refill=True)
                if more["state"] == "leased":
                    return more

            state = windows_worker.perform_claim(client, session, encoder, job, busy=windows_worker.gaming,
                                                 notify=self._report, sleep=self._stop.wait,
                                                 stopped=self._stop.is_set, cancelled=self._closed.is_set,
                                                 extensions=item["extensions"], automatic=True,
                                                 cache=originals, refill=refill)
            return "yield" if state == "game" else state

        while not self._stop.is_set():
            try:
                state = step()
            except windows_worker.EncoderStopped as error:
                if error.outcome:
                    session.interrupted = None
                    self._report(error.outcome)
                state = "unavailable"
            except (OSError, windows_worker.DeviceOffline):
                state = "offline"
            except Exception:
                unload()
                raise
            if state not in ("accepted", "retry", "failed", "stale"):
                originals.clear()
            if state == "yield":
                # A game started after the probe. Withdraw all profiles immediately.
                unload()
                continue
            if state == "rescan":
                continue
            if state == "unavailable":
                profile = session.profile
                capabilities[:] = [c for c in capabilities if c["profile"] != profile]
                task, target = _TARGETS[profile]
                key = {"gemma": "gemmaAvailable",
                       "pose-v4": "poseAvailable", "face": "faceAvailable"}[task]
                with self._lock:
                    self._status[key] = False
                    self._status["warning"] += ("人脸候选不可用。请检查两份模型和许可文件，以及姿态环境的 CUDA 推理库。"
                                                if task == "face" else target["model"] + " 不可用。")
                unload()
                if not capabilities:
                    break
                continue
            if state in ("accepted", "retry", "failed", "stale"):
                self._report(state)
                idle_deadline = monotonic() + 30
                continue
            if state == "stopping":
                break
            # v4 may have a negotiated short-lived selection. Keep it until
            # the normal 90-second expiry unless another profile is needed.
            retained = session and session.retained
            deadline = max(idle_deadline, retained.expires) if retained else idle_deadline
            if state != "waiting" or monotonic() >= deadline:
                unload()
            self._report(state)
            self._stop.wait(2 if state == "waiting" else 15)
        unload()

    def _report(self, state):
        with self._lock:
            if state == "accepted":
                self._status["completed"] += 1
            elif state in ("retry", "failed"):
                self._status["failed"] += 1
            elif state in _MESSAGES and not self._stop.is_set():
                kind = {"pose-v4": "姿态", "face": "人脸候选"}.get(self._status["task"], "语义")
                message = _MESSAGES[state].format(kind=kind)
                if state == "starting" and self._status["task"] == "face":
                    message = "正在核验 SCRFD-10GF 和 LVFace-B 并预热 CUDA。"
                if state == "waiting" and self._status["task"] != "auto":
                    message = "当前模型暂时保留，空闲后自动释放。"
                self._status.update(state=state, message=message)

    def _pause(self):
        self._stop.set()
        self._status.update(state="stopping", message="正在结束当前任务，暂不领取新任务。")

    def close(self) -> None:
        with self._lock:
            self._closed.set()
            if self._status["running"]:
                self._pause()
            thread = self._thread
        if thread:
            thread.join(timeout=3)


if __name__ == "__main__":
    profiles = {flag: profile for profile, flag in _CHILD_FLAGS.items()}
    if len(sys.argv) != 2 or sys.argv[1] not in profiles:
        raise SystemExit(2)
    try:
        _child(profiles[sys.argv[1]])
    except Exception:
        raise SystemExit(1) from None
