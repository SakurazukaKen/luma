"""In-memory Windows, model and device protocol fixtures. Never contact a device."""
import base64
from contextlib import nullcontext, redirect_stdout
import ctypes
import hashlib
import io
import json
import os
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
from threading import Event, Thread
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from nv_engine import NodeManager, isolated_encoder
import windows_worker
import device_client
import encoder
import embedding_gemma
from test_windows_surface import GUIDE


SPAWN = subprocess.Popen
CERT = b"test leaf certificate"
PIN = hashlib.sha256(CERT).hexdigest()
SECRET = "I" * 43
TOKEN = "T" * 43
PAIR = dict(host="192.168.10.33", port=7443, name="训练节点", code=f"luma1.worker.{PIN}.{SECRET}")
PIXELS = b"synthetic test pixels"
DIGEST = base64.b64encode(hashlib.sha256(PIXELS).digest()).decode()
VECTOR = struct.pack("<f", 1) + bytes(3068)
POSE = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"
FACE = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
FACE_FILES = ("det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md")
AUTO_FORMATS = ["jpg", "jpeg", "png", "tif", "tiff"]
POSE_FILES = (".venv/Scripts/python.exe", "model/yolox.onnx", "model/rtmpose-m.onnx",
              "model/sam-3d-body-vith-body.onnx", "model/LICENSE-SAM.txt")


class NodeService(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.model = self.root / "model"
        self.state = self.root / "service"
        self.network = self.stub(patch.object(socket, "create_connection", side_effect=AssertionError))
        self.manager = self.node()

    def stub(self, replacement):
        result = replacement.start()
        self.addCleanup(replacement.stop)
        return result

    def windows(self):
        self.stub(patch.object(sys, "platform", "win32"))
        self.stub(patch.object(sys, "version_info", (3, 11, 9, "final", 0)))
        self.stub(patch("sysconfig.get_platform", return_value="win-amd64"))
        self.stub(patch.object(device_client, "os", SimpleNamespace(**{**vars(os), "name": "nt"})))
        packages = Path(__file__).with_name("requirements-windows.txt").read_text().splitlines()
        versions = dict(line.split("==") for line in packages if "==" in line)
        self.stub(patch.object(encoder, "version", versions.__getitem__))
        sealed = {}

        def protect(data, *_):
            key = os.urandom(24)
            sealed[key] = data
            return key

        self.dpapi = SimpleNamespace(CryptProtectData=protect, CryptUnprotectData=lambda key, *_: ("Luma", sealed[key]))
        self.gpu = SimpleNamespace(is_available=lambda: True, get_device_properties=lambda _: SimpleNamespace(
            name="private device name", major=8, minor=9, total_memory=16375 * 1024**2))
        self.stub(patch.dict(sys.modules, win32crypt=self.dpapi, torch=SimpleNamespace(
            version=SimpleNamespace(cuda="12.8"), cuda=self.gpu)))
        def probe(command, **kwargs):
            self.assertEqual(command[-1], "--check-node")
            report = windows_worker.node_report()
            return SimpleNamespace(returncode=int(not report["ready"]), stdout=json.dumps(report).encode())

        self.stub(patch("subprocess.run", side_effect=probe))
        self.model = self.root / "embeddinggemma-2-560" / "model"
        if not self.model.exists():
            self.install_gemma()
        self.weights = self.model / "model.safetensors"

    def wait_for(self, state, manager=None):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            status = (manager or self.manager).snapshot()
            if status["state"] == state:
                return status
            time.sleep(0.005)
        self.fail(f"Expected {state}, got {status}")

    def checked(self):
        self.windows()
        self.manager.action("check", {})
        self.assertTrue(self.wait_for("idle")["ready"])

    def device(self, dispatch):
        """Stand in for the pinned TLS socket, using real DeviceClient framing."""
        class Channel:
            def getpeercert(self, binary_form):
                return CERT

            def sendall(self, data):
                assert data.startswith(b"LUMA1 ")
                req = json.loads(data[6:])
                assert req["token"] == (SECRET if req["op"] == "pair" else TOKEN)
                self.response = dispatch(req["op"], req["payload"])

            def makefile(self, mode):
                reply = self.response
                block = b""
                if reply.get("encoding") == "binary-v1":
                    block = reply.pop("data")
                body = reply if "error" in reply else {"result": reply}
                return io.BytesIO(json.dumps(body).encode() + b"\n" + block)

        self.network.side_effect = lambda *a, **kw: nullcontext()
        self.stub(patch.object(ssl.SSLContext, "wrap_socket", side_effect=lambda *a, **kw: nullcontext(Channel())))

    def paired(self, dispatch, *, configure=None):
        self.checked()
        self.runtime()
        if configure:
            configure()

        def reply(op, body):
            if op == "pair":
                return {"token": TOKEN}
            if op == "jobs.demand" and body["pressure"] in ("manual", "unavailable"):
                return dict(state="paused")
            return dispatch(op, body)

        self.device(reply)
        self.manager.action("pair", PAIR)

    def runtime(self):
        self.stub(patch.dict(os.environ))
        self.game = False

        def shell_query(state):
            ctypes.cast(state, ctypes.POINTER(ctypes.c_int))[0] = 3 if self.game else 1
            return 0

        shell = SimpleNamespace(SHQueryUserNotificationState=shell_query)
        self.stub(patch.object(ctypes, "windll", SimpleNamespace(shell32=shell), create=True))
        # Replace only the unavailable PIL, Torch and Transformers runtime.
        torch = sys.modules["torch"]
        torch.inference_mode = nullcontext
        torch.set_num_threads = lambda count: None
        torch.cuda.empty_cache = lambda: None
        pixels = SimpleNamespace(width=1, height=1, info={}, thumbnail=lambda *args: None, convert=lambda fmt: PIXELS)
        image = SimpleNamespace(open=lambda *a, **kw: nullcontext(pixels), MAX_IMAGE_PIXELS=1024,
                                new=lambda mode, size: b"warmup" if size == (256, 256) else self.fail("wrong warmup"), Resampling=SimpleNamespace(LANCZOS=1))
        pil = SimpleNamespace(Image=image, ImageCms=None, ImageOps=SimpleNamespace(exif_transpose=lambda x: x))
        self.vector = SimpleNamespace(astype=lambda fmt: SimpleNamespace(tobytes=lambda: VECTOR))
        self.inference = lambda batch: [self.vector]
        runtime = SimpleNamespace(Encoder=lambda *args: SimpleNamespace(images=self.inference), torch=torch)
        self.stub(patch.dict(sys.modules, PIL=pil))
        self.stub(patch.object(embedding_gemma, "Encoder", runtime.Encoder))

        self.gemma_children = []
        self.gemma_fault = ""
        self.gemma_started = Event()
        delegate = subprocess.Popen

        def launch(command, **options):
            if command[-1] != "--gemma" or getattr(self, "custom_child", False):
                return delegate(command, **options)
            self.assertEqual(list(map(str, command[:3])), [str(self.model.parent / ".venv/Scripts/python.exe"), "-I", "-B"])
            self.assertEqual(options["cwd"], self.model)
            self.assertNotIn("LUMA_DEVICE_TOKEN", options["env"])
            self.assertTrue(all(child.poll() is not None for child in self.gemma_children))
            fixture = f"""
import importlib.metadata, runpy, struct, sys, time
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace as NS
sys.argv.pop(0)
sys.path.insert(0, str(Path(sys.argv[0]).parents[1] / "Semantic"))
import encoder
import embedding_gemma
embedding_gemma.FILES = {embedding_gemma.FILES!r}
sys.version_info = (3, 11, 9, "final", 0)
pins = Path(sys.argv[0]).with_name("requirements-windows.txt")
versions = dict(line.split("==") for line in pins.read_text().splitlines() if "==" in line)
encoder.version = versions.__getitem__
fault = {self.gemma_fault!r}
pixels = NS(width=1, height=1, info={{}}, thumbnail=lambda *a: None, convert=lambda mode: b"actual")
image = NS(open=lambda stream, **kw: nullcontext(pixels if stream.read() == {PIXELS!r} else None),
           MAX_IMAGE_PIXELS=1024, Resampling=NS(LANCZOS=1), new=lambda *args: b"warmup")
sys.modules["PIL"] = NS(Image=image, ImageCms=None, ImageOps=NS(exif_transpose=lambda x: x))
torch = NS(cuda=NS(is_available=lambda: True), set_num_threads=lambda n: None, inference_mode=nullcontext)
sys.modules["torch"] = torch
def images(batch):
    if fault == "batch" and batch != [b"warmup"]:
        assert batch == [b"actual"] * 4
        def row(index):
            raw = bytes(4 * index) + struct.pack("<f", 1) + bytes(3068 - 4 * index)
            return NS(astype=lambda fmt: NS(tobytes=lambda: raw))
        return [row(n) for n in range(4)]
    assert batch in ([b"warmup"], [b"actual"])
    if fault == "slow": time.sleep(15)
    if fault == "warmup" or (fault == "encode" and batch == [b"actual"]):
        raise RuntimeError(str(Path.cwd()))
    data = struct.pack("<f", 1) + bytes(4092 if fault == "dimension" else 3068)
    return [NS(astype=lambda fmt: NS(tobytes=lambda: data))]
embedding_gemma.Encoder = lambda *a: NS(images=images)
runpy.run_path(sys.argv[0], run_name="__main__")
"""
            child = SPAWN([sys.executable, "-I", "-B", "-c", fixture, *command[3:]], **options)
            self.gemma_children.append(child)
            self.gemma_started.set()
            return child

        self.stub(patch("subprocess.Popen", side_effect=launch))

    def lease(self, key="private-lease"):
        return dict(state="leased", frame="frame." + DIGEST, lease=key, profile=windows_worker.PROFILE, delay=0)

    def test_paired_tray_reads_only_the_leased_member_and_sends_the_verified_receipt(self):
        source = self.root / "授权目录/原图.JPG"
        source.parent.mkdir()
        source.write_bytes(PIXELS)
        self.stub(patch.dict(os.environ, LUMA_SMB_ROOT=str(self.root)))
        claims, submitted = [], []

        def reply(op, body):
            if op == "jobs.demand":
                if submitted:
                    return dict(state="waiting")
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                claims.append(body)
                return dict(self.lease(), direct=dict(path="授权目录/原图.JPG", size=len(PIXELS)))
            if op == "jobs.input":
                return self.block()
            self.assertEqual(op, "jobs.submit")
            submitted.append(body)
            return dict(state="accepted")

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual(claims[0].get("direct"), "smb-v1")
        self.assertEqual(submitted, [dict(profile=windows_worker.PROFILE, lease="private-lease",
                                          vector=base64.b64encode(VECTOR).decode(),
                                          direct=dict(digest=DIGEST, size=len(PIXELS)))])
        self.assertNotIn("原图", str(status))
        self.assertEqual(source.read_bytes(), PIXELS)

    def test_one_automatic_claim_handles_four_leases_and_counts_each_verified_outcome(self):
        self.pose_runtime()
        self.stub(patch.dict(os.environ, LUMA_SMB_ROOT=str(self.root)))
        (self.root / "ok.jpg").write_bytes(PIXELS)
        (self.root / "changed.jpg").write_bytes(b"!" * len(PIXELS))
        leases = [dict(self.lease(str(n)), profile=POSE, direct=dict(path=name, size=len(PIXELS)))
                  for n, name in enumerate(("ok.jpg", "changed.jpg", "missing.jpg", "ok.jpg"))]
        claims, inputs, submitted = [], [], []

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="waiting") if claims else dict(state="ready", profile=POSE, surface=False)
            if op == "jobs.claim":
                claims.append(body)
                return dict(leases[0], batch=leases[1:])
            if op == "jobs.input":
                inputs.append(body["lease"])
                return self.block()
            self.assertEqual(op, "jobs.submit")
            submitted.append(body)
            return dict(state="stale" if body["lease"] == "2" else "accepted")

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual([entry.get("batch") for entry in claims], [4])
        self.assertEqual(inputs, ["1", "2"])
        self.assertEqual([(row["lease"], row["batch"], "direct" in row) for row in submitted],
                         [("0", True, True), ("1", True, False), ("2", True, False), ("3", True, True)])
        self.assertEqual((status["completed"], status["failed"]), (3, 0))

    def test_tray_streams_one_semantic_group_to_one_child_and_returns_the_unsubmitted_tail(self):
        submitted, releases = [], []
        jobs = [self.lease(str(i)) for i in range(4)]

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return dict(jobs[0], batch=jobs[1:])
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                vector = windows_worker.VECTOR.unpack(base64.b64decode(body["vector"]))
                submitted.append((body["lease"], vector.index(1.), body["batch"]))
                if len(submitted) == 2:
                    self.manager.action("pause", {})
                return dict(state="accepted")
            self.assertEqual(op, "jobs.fail")
            releases.append((body["lease"], body["reason"], body["pressure"]))
            return dict(state="retry")

        self.paired(reply, configure=lambda: setattr(self, "gemma_fault", "batch"))
        status = self.wait_for("paused")
        self.assertEqual((status["completed"], status["failed"]), (2, 0))
        self.assertEqual(submitted, [("0", 0, True), ("1", 1, True)])
        self.assertEqual(releases, [("2", "interrupted", "manual"), ("3", "interrupted", "manual")])
        self.assertEqual(len(self.gemma_children), 1)
        self.assertIsNotNone(self.gemma_children[0].poll())

    def block(self, data=PIXELS, offset=0):
        return dict(state="ok", encoding="binary-v1", offset=offset, length=len(data), size=len(PIXELS),
                    data=data, digest=DIGEST, extension="jpg")

    def node(self):
        manager = NodeManager(self.root / "embeddinggemma-2-560", self.state)
        self.addCleanup(manager.close)
        return manager

    def install_pose(self, folder="pose-v4", *, surface=False):
        root = self.root / folder
        assets = ("model/mhr/rig.npz", "model/mhr/lod1.npz", "model/mhr/LICENSE.txt") if surface else ()
        for name in POSE_FILES + assets:
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture")
        return root

    def install_gemma(self):
        import embedding_gemma
        root = self.root / "embeddinggemma-2-560"
        for sub in (".venv/Scripts", "model/1_Pooling", "model/2_Normalize"):
            (root / sub).mkdir(parents=True)
        (root / ".venv/Scripts/python.exe").write_bytes(b"fixture")
        (root / "model/model.safetensors").write_bytes(b"abc")
        self.stub(patch.dict(embedding_gemma.FILES, clear=True, **{
            "model.safetensors": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}))
        return root

    def install_face(self):
        root = self.root / "face-v2" / "model"
        root.mkdir(parents=True)
        for name in FACE_FILES:
            (root / name).write_bytes(b"abc")
        return root

    def test_fourth_capability_requires_both_licenses_and_a_local_interpreter(self):
        model = self.install_face()
        self.install_pose("pose-v4")  # Must not use another interpreter for face tasks.
        self.checked()
        self.assertFalse(self.manager.snapshot()["faceAvailable"])
        pose = self.install_pose("pose-mhr25", surface=True)
        self.manager.action("check", {})
        self.assertTrue(self.wait_for("idle")["faceAvailable"])
        license = model / "LVFace-README.md"
        license.write_bytes(b"")
        self.manager.action("check", {})
        self.assertFalse(self.wait_for("idle")["faceAvailable"])
        self.assertTrue(self.manager.snapshot()["poseAvailable"])
        license.write_bytes(b"abc")
        (pose / ".venv/Scripts/python.exe").rename(pose / "missing")
        self.manager.action("check", {})
        self.assertFalse(self.wait_for("idle")["faceAvailable"])
        self.network.assert_not_called()

    def test_old_face_process_loses_lease_before_any_input_and_only_other_capabilities_remain(self):
        self.install_face()
        self.install_pose("pose-mhr25", surface=True)
        self.install_gemma()
        releases, reports = [], []

        def launch(command, **options):
            self.assertEqual(command[-1], "--face")
            retired = """import sys
print('"ready+face"', flush=True)
sys.stdin.buffer.read()
"""
            return SPAWN([sys.executable, "-IB", "-c", retired], **options)

        def reply(op, body):
            if op == "jobs.demand":
                reports.append([item["profile"] for item in body["capabilities"]])
                if len(reports) == 1:
                    return dict(state="ready", profile=FACE, surface=False)
                return dict(state="waiting")
            if op == "jobs.claim":
                return dict(self.lease(), profile=FACE)
            self.assertEqual(op, "jobs.fail")
            releases.append(body)
            return dict(state="retry")

        self.stub(patch("subprocess.Popen", side_effect=launch))
        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertFalse(status["faceAvailable"])
        self.assertIn("CUDA", status["warning"])
        self.assertIn("人脸", status["warning"])
        self.assertEqual(releases, [dict(profile=FACE, lease="private-lease", reason="interrupted",
                                         pressure="unavailable")])
        self.assertEqual(reports[1], [windows_worker.GEMMA_PROFILE, POSE])

    def test_automatic_face_jobs_reuse_one_cuda_child_then_release_it_before_switching_to_gemma(self):
        try:
            import numpy
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow and NumPy required for the isolated CUDA child")
        data = io.BytesIO()
        Image.new("RGB", (20, 10), "red").save(data, "TIFF")
        tiff = data.getvalue()
        digest = base64.b64encode(hashlib.sha256(tiff).digest()).decode()
        model = self.install_face()
        pose = self.install_pose("pose-mhr25", surface=True)
        self.install_gemma()
        children, submitted, reports = [], [], []

        def launch(command, **options):
            self.assertEqual(command[0], pose / ".venv/Scripts/python.exe")
            self.assertEqual(command[-1], "--face")
            self.assertEqual(options["cwd"], model)
            self.assertNotIn("LUMA_DEVICE_TOKEN", options["env"])
            fixture = f"""
import runpy, sys
from pathlib import Path
from types import SimpleNamespace as NS
sys.argv.pop(0)
def load(directory, backend="cpu"):
    assert directory == Path.cwd() and backend == "cuda"
    return "detector", "encoder"
def detect(image, detector, encoder):
    assert (detector, encoder) == ("detector", "encoder")
    assert image[0,0].tolist() == [0,0,255]
    row = dict(box=[0,0,.5,1], eyes=[[.15,.2],[.35,.2]], confidence=.875,
               vector=[1.] + [-1.2345678912345678e-200] * 511)
    return [row] * 64
sys.modules["detector"] = NS(FACE_PROFILE={FACE!r}, WEIGHTS=dict.fromkeys({FACE_FILES!r}),
                             load=load, detect_normalized=detect)
runpy.run_path(sys.argv[0], run_name="__main__")
"""
            child = SPAWN([sys.executable, "-IB", "-c", fixture, *command[3:]], **options)
            children.append(child)
            return child

        def reply(op, body):
            profile = FACE if len(submitted) < 2 else windows_worker.PROFILE
            if op == "jobs.demand":
                reports.append(body["capabilities"])
                if len(submitted) == 3:
                    return dict(state="waiting")
                return dict(state="ready", profile=profile, surface=False)
            if op == "jobs.claim":
                self.assertEqual(body, dict(next(item for item in reports[-1] if item["profile"] == profile),
                                            pressure="", batch=4, pipeline=16, direct="smb-v1"))
                if profile == FACE:
                    return dict(self.lease(str(len(submitted))), profile=FACE, frame=digest)
                return self.lease()
            if op == "jobs.input":
                if profile == FACE:
                    return dict(state="ok", encoding="binary-v1", offset=0, length=len(tiff), size=len(tiff),
                                data=tiff, digest=digest, extension="tif" if not submitted else "tiff")
                self.assertIsNotNone(children[0].poll())
                return self.block()
            self.assertEqual(op, "jobs.submit")
            submitted.append(body)
            if profile == FACE:
                snapshot = self.manager.snapshot()
                self.assertEqual((snapshot["task"], snapshot["dimensions"]), ("face", 512))
                self.assertIn("人脸", snapshot["message"])
                self.assertNotIn(digest, str(snapshot))
            return dict(state="accepted")

        self.stub(patch("subprocess.Popen", side_effect=launch))
        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual((status["task"], status["completed"], status["failed"]), ("gemma", 3, 0))
        self.assertEqual(len(children), 1)
        self.assertEqual(len(reports[0]), 3)
        self.assertEqual(reports[0][-1]["backend"], "cuda")
        self.assertEqual([c["extensions"] for c in reports[0]], [AUTO_FORMATS] * 3)
        for index, body in enumerate(submitted[:2]):
            self.assertEqual(set(body), {"profile", "lease", "faces"})
            self.assertEqual((body["profile"], body["lease"]), (FACE, str(index)))
            self.assertEqual(len(body["faces"]["detections"]), 64)
            self.assertEqual(body["faces"]["detections"][0]["box"], [0, 0, .5, 1])
            self.assertEqual(len(body["faces"]["detections"][0]["vector"]), 512)

    def test_portable_gemma_runtime_is_discoverable_without_a_scripts_directory(self):
        root = self.install_gemma()
        (root / ".venv/Scripts/python.exe").rename(root / ".venv/python.exe")
        self.checked()
        self.assertTrue(self.manager.snapshot()["gemmaAvailable"])
        self.assertTrue(self.manager.snapshot()["ready"])
        self.network.assert_not_called()

    def test_semantic_children_have_private_disposable_torch_caches_without_login_or_parent_overrides(self):
        paths = []
        self.model.mkdir()

        def launch(command, **options):
            env = options["env"]
            self.assertFalse({"USERNAME", "USER", "LOGNAME", "LUMA_DEVICE_TOKEN"} & env.keys())
            path = Path(env["TORCHINDUCTOR_CACHE_DIR"])
            self.assertTrue(path.is_absolute() and path.is_dir())
            self.assertNotEqual(path, self.root)
            paths.append(path)
            script = """
import os, sys
from pathlib import Path
Path(os.environ['TORCHINDUCTOR_CACHE_DIR'], 'fixture').write_bytes(b'cache')
print('"ready+' + sys.argv[1][2:] + '"', flush=True)
sys.stdin.buffer.read()
"""
            return SPAWN([sys.executable, "-IB", "-c", script, command[-1]], **options)

        with patch.dict(os.environ, USERNAME="ignored", TORCHINDUCTOR_CACHE_DIR=str(self.root),
                        LUMA_DEVICE_TOKEN=TOKEN), patch("subprocess.Popen", side_effect=launch):
            for profile in (windows_worker.PROFILE, windows_worker.GEMMA_PROFILE):
                with isolated_encoder(Path(sys.executable), self.model, profile=profile):
                    self.assertTrue((paths[-1] / "fixture").is_file())
                self.assertFalse(paths[-1].exists())
        self.assertNotEqual(*paths)

    def test_gemma_is_detected_offline_and_never_started_by_model_selection(self):
        self.install_pose()
        self.checked()
        gemma = self.model.parent
        self.manager.action("check", {})
        status = self.wait_for("idle")
        self.assertEqual(status["task"], "auto")
        self.assertTrue(status["gemmaAvailable"])
        self.assertNotIn(str(gemma), str(status))
        with self.assertRaises(ValueError):
            self.manager.action("select", {"task": "gemma"})
        (gemma / "model/model.safetensors").write_bytes(b"")
        self.manager.action("check", {})
        self.assertFalse(self.wait_for("idle")["gemmaAvailable"])
        self.network.assert_not_called()

    def test_gemma_claims_first_then_warms_before_receiving_any_input(self):
        self.custom_child = True
        import embedding_gemma
        root = self.install_gemma()
        spawn = subprocess.Popen
        children = []
        submitted = []
        profile = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
        self.stub(patch.dict(os.environ, LUMA_DEVICE_TOKEN=TOKEN))

        def launch(command, **options):
            self.assertEqual(command[0], root / ".venv/Scripts/python.exe")
            self.assertEqual(command[1:3], ["-I", "-B"])
            self.assertEqual(options["cwd"], root / "model")
            self.assertNotIn("LUMA_DEVICE_TOKEN", options["env"])
            fixture = f"""
import importlib.metadata, runpy, struct, sys
from pathlib import Path
from types import SimpleNamespace as NS
from contextlib import nullcontext
sys.argv.pop(0)
sys.path.insert(0, str(Path(sys.argv[0]).parents[1] / "Semantic"))
import embedding_gemma
embedding_gemma.FILES = {embedding_gemma.FILES!r}
importlib.metadata.version = embedding_gemma.PACKAGES.__getitem__
sys.version_info = (3, 11, 9, "final", 0)
pixels = NS(width=1, height=1, info={{}}, thumbnail=lambda *a: None, convert=lambda mode: b"actual")
image = NS(open=lambda stream, **kw: nullcontext(pixels if stream.read() == {PIXELS!r} else None),
           MAX_IMAGE_PIXELS=1024, Resampling=NS(LANCZOS=1), new=lambda *args: b"warmup")
sys.modules["PIL"] = NS(Image=image, ImageCms=None, ImageOps=NS(exif_transpose=lambda x: x))
class Tensor:
    shape = (1, 768)
    def __getitem__(self, key): return self
    def __mul__(self, value): return self
    def __truediv__(self, value): return self
    def to(self, device):
        assert device == "cuda"
        return {{"attention_mask":self}}
    def tobytes(self): return struct.pack("<f", 1) + bytes(3068)
    def passthrough(self, *a, **kw): return self
    astype = float = unsqueeze = sum = clamp_min = cpu = numpy = passthrough
sys.modules["numpy"] = NS(isfinite=lambda v: NS(all=lambda: True), allclose=lambda *a, **kw: True,
                          linalg=NS(norm=lambda *a, **kw: 1.))
sys.modules["torch"] = NS(cuda=NS(is_available=lambda: True), set_num_threads=lambda n: None, float32="fp32",
                           inference_mode=nullcontext, nn=NS(functional=NS(normalize=lambda v, dim: v)))
config = NS(model_type="embedding_gemma2", text_config=NS(embedding_dim=768))
def model(path, **kw):
    assert kw["dtype"] == "fp32" and kw["local_files_only"]
    def to(device):
        assert device == "cuda"
        return lambda **kw: NS(last_hidden_state=Tensor())
    return NS(vision_tower=True, audio_tower=None, eval=lambda: NS(to=to)), {{}}
images = iter([b"warmup", b"actual"])
def process(**kw):
    assert kw["images"] == [[next(images)]] and kw["images_kwargs"] == {{"max_soft_tokens":560}}
    return Tensor()
sys.modules["transformers"] = NS(AutoModel=NS(from_pretrained=model),
    AutoConfig=NS(from_pretrained=lambda *a,**kw: config), AutoProcessor=NS(from_pretrained=lambda *a,**kw: process))
runpy.run_path(sys.argv[0], run_name="__main__")
"""
            child = spawn([sys.executable, "-I", "-B", "-c", fixture, *command[3:]], **options)
            children.append(child)
            return child

        def reply(op, body):
            if op == "jobs.demand":
                if submitted:
                    return dict(state="waiting")
                self.assertFalse(children)
                return dict(state="ready", profile=profile, surface=False)
            self.assertEqual(body["profile"], profile)
            if op == "jobs.claim":
                self.assertFalse(children)
                self.assertNotIn("surface", body)
                return dict(state="waiting") if submitted else dict(self.lease(), profile=profile)
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                submitted.append(body)
                return dict(state="accepted")
            self.fail(op)

        self.stub(patch("subprocess.Popen", side_effect=launch))
        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual((status["task"], status["profile"], status["dimensions"], status["completed"]),
                         ("gemma", profile, 768, 1))
        self.assertEqual(submitted, [dict(profile=profile, lease="private-lease",
                                          vector=base64.b64encode(struct.pack("<f", 1) + bytes(3068)).decode())])
        self.manager.action("pause", {})
        self.wait_for("paused")
        self.assertIsNotNone(children[0].poll())
        self.assertEqual(self.manager.snapshot()["completed"], 1)

    def test_missing_gemma_after_discovery_returns_its_lease_and_withdraws_only_gemma(self):
        self.install_pose()
        root = self.install_gemma()
        reports = []

        def reply(op, body):
            if op == "jobs.demand":
                reports.append([entry["profile"] for entry in body["capabilities"]])
                if len(reports) == 1:
                    (root / ".venv/Scripts/python.exe").rename(root / "missing")
                    return dict(state="ready", profile=windows_worker.GEMMA_PROFILE, surface=False)
                return dict(state="waiting")
            if op == "jobs.claim":
                return dict(self.lease(), profile=windows_worker.GEMMA_PROFILE)
            self.assertEqual(op, "jobs.fail")
            self.assertEqual(body, dict(profile=windows_worker.GEMMA_PROFILE, lease="private-lease",
                                        reason="interrupted", pressure="unavailable"))
            return dict(state="retry")

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual(reports, [[windows_worker.GEMMA_PROFILE, POSE], [POSE]])
        self.assertTrue(status["running"] and status["poseAvailable"])
        self.assertFalse(status["gemmaAvailable"])
        self.assertIn("Gemma", status["warning"])
        self.assertNotIn(str(self.root), str(status))

    def pose_runtime(self, fault="", *, mhr=False):
        """Run the packaged child with synthetic image and GPU providers."""
        legacy = self.install_pose()
        preferred = self.install_pose("pose-mhr25", surface=True) if mhr else None
        self.launched = Event()
        children = []
        spawn = subprocess.Popen

        def launch(command, **options):
            root = Path(options["cwd"]).parent
            self.assertIn(root, (preferred, legacy))
            self.assertTrue(all(child.poll() is not None for child in children))
            self.assertEqual(list(map(str, command)), [str(root / POSE_FILES[0]), "-I", "-B",
                             str(Path(__file__).resolve().with_name("nv_engine.py")), "--pose-v4"])
            self.assertEqual(Path(options["cwd"]), root / "model")
            fixture = f"""
import base64, os, runpy, struct, sys, time
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace as NS
sys.argv.pop(0)
pixels = NS(width=1, height=1, info={{}}, getexif=dict, has_transparency_data=False,
            thumbnail=lambda *a: None, convert=lambda mode: NS(size=(1, 1), tobytes=lambda: {PIXELS!r}))
image = NS(open=lambda stream, **kw: nullcontext(pixels if stream.read() == {PIXELS!r} else None),
           MAX_IMAGE_PIXELS=1024, Resampling=NS(LANCZOS=1))
sys.modules["PIL"] = NS(Image=image, ImageCms=None, ImageOps=NS(exif_transpose=lambda x: x))
sys.modules["sam_body"] = NS(PROFILE={POSE!r})
sys.modules["onnx"] = NS(__version__="1.18.0")
if {fault == "no-onnx" and root == preferred!r}:
    sys.modules["onnx"] = None
def load(directory, *, cuda, sam, trace, surface=False):
    assert directory == Path.cwd() and cuda and sam and not trace
    if {fault == "no-onnx" and root == legacy!r}:
        raise ValueError("bad legacy weights")
    assert surface == {root == preferred and fault != "no-onnx"!r}
    assert "LUMA_DEVICE_TOKEN" not in os.environ
    print("ignored vendor output", flush=True)
    if {fault!r} == "slow":
        time.sleep(15)
    if {fault!r} == "warmup" or ({fault!r} == "bad-mhr" and {root == preferred!r}):
        raise RuntimeError(str(directory))
    def infer(image, *, guide=None, focal35=None, retain=False):
        assert image.tobytes() == {PIXELS!r}
        if retain:
            assert surface and guide is None and focal35 is None
            return dict(width=1, height=1, digest={DIGEST!r}, bodies=[dict(joints={{}}, guide={GUIDE!r})]), (
                lambda target: infer(image, guide=target))
        if guide is not None:
            assert surface and guide == {GUIDE!r}
            if {fault!r} == "blocked-mhr":
                Path("inference-started").touch()
                time.sleep(15)
            return dict(format="mhr-lod1-v1", width=1, height=1,
                        vertices=base64.b64encode(struct.pack("<fff", .1, .2, 1.) * 18439).decode(),
                        faces=base64.b64encode(struct.pack("<HHH", 0, 1, 2) * 36874).decode())
        if {fault!r} == "oversized":
            return dict(width=1, height=1, digest={DIGEST!r}, bodies=["x" * (1024 * 1024)])
        return dict(width=1, height=1, digest={DIGEST!r}, bodies=[])
    return infer
sys.modules["rtmpose"] = NS(load=load)
runpy.run_path(sys.argv[0], run_name="__main__")
"""
            child = spawn([sys.executable, "-I", "-B", "-c", fixture, *command[3:]], **options)
            children.append(child)
            self.launched.set()
            return child

        self.stub(patch("subprocess.Popen", side_effect=launch))
        return children

    def test_idle_probe_and_backoffs_do_not_claim_or_load_a_model(self):
        waits, finished = [], Event()

        class Clock(Event):
            def wait(clock, seconds):
                status = self.manager.snapshot()
                waits.append((status["state"], seconds))
                self.game = len(waits) == 3
                if status["state"] == "waiting" or len(waits) > 5:
                    self.manager.action("pause", {})
                    finished.set()
                return clock.is_set()

        with patch("nv_engine.Event", Clock):
            self.manager = self.node()
        children = self.pose_runtime()

        def reply(op, body):
            self.assertEqual(op, "jobs.demand")
            if not waits:
                raise OSError("offline")
            self.assertEqual(body["pressure"], "game" if len(waits) == 3 else "")
            return dict(state={1: "disabled", 2: "paused", 3: "paused"}.get(len(waits), "waiting"))

        self.paired(reply)
        self.assertTrue(finished.wait(3))
        self.wait_for("paused")
        self.assertEqual(waits, [("offline", 15), ("disabled", 15), ("paused", 15), ("game", 15), ("waiting", 2)])
        self.assertFalse(children)

    def test_pose_uses_one_isolated_encoder_and_submits_only_pose_until_paused(self):
        children = self.pose_runtime()
        self.stub(patch.dict(os.environ, LUMA_DEVICE_TOKEN=TOKEN))
        submitted = []

        def reply(op, body):
            if op == "jobs.demand":
                if len(submitted) == 2:
                    return dict(state="waiting")
                return dict(state="ready", profile=POSE, surface=False)
            self.assertEqual(body["profile"], POSE)
            if op == "jobs.claim":
                self.assertEqual(len(children), int(bool(submitted)))
                if len(submitted) == 2:
                    return dict(state="waiting")
                return dict(self.lease(str(len(submitted))), profile=POSE)
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                submitted.append(body)
                return dict(state="accepted")
            raise AssertionError(op)

        self.paired(reply)
        self.assertEqual(self.wait_for("waiting")["completed"], 2)
        self.assertEqual(submitted, [dict(profile=POSE, lease=k, pose=dict(
            width=1, height=1, digest=DIGEST, bodies=[])) for k in ("0", "1")])
        self.manager.action("pause", {})
        self.wait_for("paused")
        self.assertIsNotNone(children[0].poll())

    def test_local_pause_interrupts_a_blocked_mesh_and_releases_only_its_temporary_lease(self):
        children = self.pose_runtime("blocked-mhr", mhr=True)
        lease = dict(profile=POSE, lease="ephemeral")
        releases = []

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=POSE, surface=False)
            if op == "jobs.claim":
                return dict(state="waiting", surface=True)
            if op == "surface.claim":
                return dict(lease, state="job", frame="frame." + DIGEST, width=1, height=1,
                            digest=DIGEST, guide=GUIDE)
            if op == "surface.input":
                return dict(state="ok", digest=DIGEST, size=len(PIXELS), extension="jpg",
                            data=base64.b64encode(PIXELS).decode())
            releases.append((op, body))
            return dict(state="stale")

        self.paired(reply)
        deadline = time.monotonic() + 2
        marker = self.root / "pose-mhr25/model/inference-started"
        while not marker.exists() and time.monotonic() < deadline:
            time.sleep(.01)
        self.assertTrue(marker.exists())
        self.manager.action("pause", {})
        status = self.wait_for("paused")
        self.assertFalse(status["surfaceAvailable"])
        self.assertEqual(releases, [("surface.fail", dict(lease, reason="interrupted"))])
        self.assertIsNotNone(children[0].poll())

    def first_pose(self):
        claims = []

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=POSE, surface=False)
            if op == "jobs.claim":
                claims.append(body)
                return dict(self.lease(), profile=POSE) if len(claims) == 1 else dict(state="waiting")
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                return dict(state="accepted")
            self.fail(op)

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual(status["completed"], 1)
        return status, claims

    def test_ready_v4_is_kept_when_onnx_is_missing_and_legacy_has_no_mesh(self):
        children = self.pose_runtime("no-onnx", mhr=True)
        status, _ = self.first_pose()
        self.assertFalse(status["surfaceAvailable"])
        self.assertEqual(len(children), 1)
        self.assertIsNone(children[0].poll())

    def test_retained_selection_can_still_reuse_the_pose_after_the_usual_idle_timeout(self):
        children = self.pose_runtime(mhr=True)
        submitted = []
        elapsed = 0
        done = Event()

        class Clock(Event):
            def wait(clock, seconds):
                nonlocal elapsed
                elapsed += seconds
                if len(submitted) == 2 or elapsed > 60:
                    self.manager.action("pause", {})
                    done.set()
                return clock.is_set()

        def reply(op, body):
            if op == "jobs.demand":
                if submitted and elapsed < 45:
                    return dict(state="waiting")
                return dict(state="ready", profile=POSE, surface=bool(submitted))
            if op == "jobs.claim":
                if not submitted:
                    return dict(self.lease(), profile=POSE, surfaceSession=True)
                return dict(state="waiting", surface=len(submitted) == 1)
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                self.assertEqual(set(body), {"profile", "lease", "pose", "retained"})
                self.assertIs(body["retained"], True)
                submitted.append("pose")
                return dict(state="accepted")
            if op == "surface.claim":
                return dict(state="job", profile=POSE, lease="mesh", frame="frame." + DIGEST,
                            width=1, height=1, digest=DIGEST, guide=GUIDE, reuse="private-lease")
            if op == "surface.submit":
                self.assertEqual(body["reuse"], "private-lease")
                self.assertEqual(body["surface"]["format"], "mhr-lod1-v1")
                submitted.append("mesh")
                return dict(state="accepted")
            self.fail(op)

        with patch("nv_engine.Event", Clock):
            self.manager = self.node()
        with patch("nv_engine.monotonic", lambda: time.monotonic() + elapsed):
            self.paired(reply)
            self.assertTrue(done.wait(2))
            status = self.wait_for("paused")
        self.assertEqual(status["completed"], 2)
        self.assertEqual(submitted, ["pose", "mesh"])
        self.assertFalse(status["surfaceAvailable"])
        self.assertEqual(len(children), 1)
        self.assertIsNotNone(children[0].poll())

    def test_ready_v4_is_reopened_if_another_mesh_installation_cannot_start(self):
        children = self.pose_runtime("no-onnx", mhr=True)
        self.install_pose(surface=True)
        status, _ = self.first_pose()
        self.assertFalse(status["surfaceAvailable"])
        self.assertEqual(len(children), 3)
        self.assertIsNone(children[-1].poll())

    def test_rated_pose_reuses_the_isolated_child_and_counts_one_accepted_task_even_if_mesh_is_stale(self):
        children = self.pose_runtime(mhr=True)
        events = []

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="waiting") if events else dict(state="ready", profile=POSE, surface=False)
            events.append(op)
            if op == "jobs.claim":
                self.assertTrue(body["surface"])
                return dict(self.lease(), profile=POSE, surfaceSession=True)
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                self.assertTrue(body["retained"])
                return dict(state="accepted", cache=[body["pose"]["bodies"][0]["guide"]])
            self.assertEqual(op, "jobs.mesh")
            self.assertEqual(set(body), {"lease", "profile", "guide", "mesh"})
            self.assertEqual((body["guide"], body["mesh"]["format"]), (GUIDE, "mhr-lod1-v1"))
            return dict(state="stale")

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual(events, ["jobs.claim", "jobs.input", "jobs.submit", "jobs.mesh"])
        self.assertEqual((status["completed"], status["failed"]), (1, 0))
        self.assertEqual(len(children), 1)
        self.assertTrue(status["surfaceAvailable"])

    def test_mhr25_failed_warmup_withdraws_mesh_and_can_finish_regular_pose_on_legacy_v4(self):
        children = self.pose_runtime("bad-mhr", mhr=True)
        status, claims = self.first_pose()
        plain = dict(profile=POSE, extensions=AUTO_FORMATS, backend="cuda", pressure="", batch=4, pipeline=16, direct="smb-v1")
        self.assertEqual(claims, [dict(plain, surface=True), plain])
        self.assertTrue(status["surfaceInstalled"])
        self.assertFalse(status["surfaceAvailable"])
        self.assertEqual(len(children), 2)
        self.assertIsNotNone(children[0].poll())
        self.assertIsNone(children[1].poll())

    def test_mhr25_shares_one_isolated_session_for_v4_and_explicit_single_person_requests(self):
        children = self.pose_runtime(mhr=True)
        submitted = []
        claim = dict(profile=POSE, extensions=AUTO_FORMATS, backend="cuda", pressure="")
        lease = dict(profile=POSE, lease="one-off")

        def reply(op, body):
            if op == "jobs.demand":
                self.assertIn(dict(profile=POSE, backend="cuda", extensions=AUTO_FORMATS,
                                   surface=True), body["capabilities"])
                return dict(state="ready", profile=POSE, surface=len(submitted) == 1)
            if op == "jobs.claim":
                self.assertEqual(body, dict(claim, surface=True, batch=4, pipeline=16, direct="smb-v1"))
                if len(submitted) == 1:
                    return dict(state="waiting", surface=True)
                if len(submitted) == 3:
                    return dict(state="waiting")
                return dict(self.lease(), profile=POSE)
            if op == "jobs.input":
                self.assertEqual(body, dict(profile=POSE, lease="private-lease", offset=0, encoding="binary-v1"))
                return self.block()
            if op == "jobs.submit":
                self.assertEqual(body, dict(profile=POSE, lease="private-lease", pose=dict(
                    width=1, height=1, digest=DIGEST, bodies=[])))
                submitted.append("pose")
                return dict(state="accepted")
            if op == "surface.claim":
                self.assertEqual(body, claim)
                return dict(lease, state="job", frame="frame." + DIGEST, width=1, height=1,
                            digest=DIGEST, guide=GUIDE)
            if op == "surface.input":
                self.assertEqual(body, dict(lease, offset=0))
                return dict(state="ok", digest=DIGEST, size=len(PIXELS), extension="jpg",
                            data=base64.b64encode(PIXELS).decode())
            if op == "surface.submit":
                surface = body.pop("surface")
                self.assertEqual(body, lease)
                self.assertEqual(surface["format"], "mhr-lod1-v1")
                self.assertEqual(len(base64.b64decode(surface["vertices"])), 18439 * 3 * 4)
                self.assertEqual(len(base64.b64decode(surface["faces"])), 36874 * 3 * 2)
                submitted.append("surface")
                return dict(state="accepted")
            raise AssertionError(op)

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual(submitted, ["pose", "surface", "pose"])
        self.assertEqual(len(children), 1)
        self.assertTrue(status["surfaceAvailable"])
        for private in ("one-off", "mhr-lod1-v1", "vertices", "nose", DIGEST, TOKEN, str(self.root)):
            self.assertNotIn(private, str(status))
        self.manager.action("pause", {})
        self.assertFalse(self.wait_for("paused")["surfaceAvailable"])
        self.assertIsNotNone(children[0].poll())

    def test_automatic_switch_returns_a_lost_lease_before_promptly_serving_a_different_queue(self):
        self.pose_runtime()
        claims, failures = [], []

        def reply(op, body):
            if op == "jobs.demand":
                if len(claims) == 2:
                    return dict(state="waiting")
                if claims:
                    self.assertTrue(failures)
                return dict(state="ready", profile=POSE if claims else windows_worker.PROFILE, surface=False)
            profile = body["profile"]
            if op == "jobs.claim":
                claims.append(profile)
                return dict(self.lease(), profile=profile)
            if op == "jobs.input":
                if profile == windows_worker.PROFILE:
                    raise OSError("lost input")
                return self.block()
            if op == "jobs.submit":
                return dict(state="accepted")
            if op == "jobs.fail":
                failures.append(body)
                return dict(state="retry")
            raise AssertionError(op)

        self.paired(reply)
        self.wait_for("offline")
        with self.assertRaises(ValueError):
            self.manager.action("select", {"task": "semantic"})
        self.manager.action("pause", {})
        self.wait_for("paused")
        self.manager.action("start", {})
        status = self.wait_for("waiting")
        self.assertEqual((status["task"], status["completed"], status["failed"]), ("pose-v4", 1, 1))
        self.assertEqual(claims, [windows_worker.PROFILE, POSE])
        self.assertEqual(failures, [dict(profile=windows_worker.PROFILE, lease="private-lease",
                                         reason="interrupted")])

    def warmup_lease(self, profile, *, fault="", configure=None):
        reports = []

        def reply(op, body):
            if op == "jobs.demand":
                if reports:
                    return dict(state="waiting")
                return dict(state="ready", profile=profile, surface=False)
            if op == "jobs.claim":
                return dict(self.lease(), profile=profile)
            self.assertEqual(op, "jobs.fail")
            reports.append(body)
            return dict(state="retry")

        self.paired(reply, configure=configure or (lambda: setattr(self, "gemma_fault", fault)))
        return reports

    def test_pause_during_pose_startup_reaps_the_child_and_defers_without_input(self):
        children = self.pose_runtime("slow")
        reports = self.warmup_lease(POSE)
        self.assertTrue(self.launched.wait(2))
        try:
            self.manager.action("pause", {})
            self.assertTrue(self.wait_for("paused")["ready"])
            self.assertIsNotNone(children[0].poll())
            self.assertEqual(reports, [dict(profile=POSE, lease="private-lease",
                                            reason="interrupted", pressure="manual")])
        finally:
            children[0].kill()

    def test_pose_warmup_error_defers_without_reading_input_or_publishing_private_details(self):
        children = self.pose_runtime("warmup")
        reports = self.warmup_lease(POSE)
        status = self.wait_for("waiting")
        self.assertFalse(status["poseAvailable"])
        self.assertTrue(status["ready"] and status["running"])
        self.assertEqual(reports, [dict(profile=POSE, lease="private-lease",
                                        reason="interrupted", pressure="unavailable")])
        self.assertIsNotNone(children[0].poll())
        self.assertNotIn(str(self.root), str(status))

    def pose_job(self, fault):
        children = self.pose_runtime(fault)
        failures = []

        def reply(op, body):
            if op == "jobs.demand":
                if failures:
                    return dict(state="waiting")
                return dict(state="ready", profile=POSE, surface=False)
            if op == "jobs.claim":
                return dict(self.lease(), profile=POSE)
            if op == "jobs.input":
                self.game = fault == "game"
                return self.block()
            if op == "jobs.fail":
                failures.append(body)
                return dict(state="retry")
            raise AssertionError(op)

        self.paired(reply)
        return children, failures

    def test_pose_yields_gpu_and_returns_current_lease_for_a_game(self):
        children, failures = self.pose_job("game")
        self.assertEqual(self.wait_for("game")["failed"], 0)
        self.assertEqual(failures, [dict(profile=POSE, lease="private-lease", reason="interrupted",
                                         pressure="game")])
        self.assertIsNotNone(children[0].poll())
        self.manager.close()

    def test_oversized_pose_output_is_not_submitted_and_releases_the_gpu(self):
        children, failures = self.pose_job("oversized")
        status = self.wait_for("waiting")
        self.assertEqual((status["failed"], status["poseAvailable"]), (1, False))
        self.assertEqual(failures, [dict(profile=POSE, lease="private-lease", reason="encode")])
        self.assertIsNotNone(children[0].poll())
        for private in (TOKEN, "private-lease", DIGEST, str(self.root)):
            self.assertNotIn(private, str(status))

    def test_mhr25_is_detected_offline_only_with_a_complete_local_installation(self):
        root = self.install_pose("pose-mhr25", surface=True)
        launch = self.stub(patch("subprocess.Popen", side_effect=AssertionError))
        self.checked()
        status = self.manager.snapshot()
        self.assertEqual(status["task"], "auto")
        self.assertTrue(status["poseAvailable"])
        self.assertTrue(status["surfaceInstalled"])
        self.assertFalse(status["surfaceAvailable"])
        for name in (*POSE_FILES, "model/mhr/rig.npz", "model/mhr/lod1.npz", "model/mhr/LICENSE.txt"):
            path = root / name
            path.write_bytes(b"")
            self.manager.action("check", {})
            status = self.wait_for("idle")
            self.assertFalse(status["poseAvailable"] or status["surfaceInstalled"])
            path.write_bytes(b"fixture")
        self.install_pose()
        (root / "model/mhr/LICENSE.txt").rename(root / "license")
        self.manager.action("check", {})
        status = self.wait_for("idle")
        self.assertTrue(status["poseAvailable"])
        self.assertFalse(status["surfaceInstalled"])
        self.assertNotIn(str(root), str(status))
        launch.assert_not_called()
        self.network.assert_not_called()

    def test_pose_remains_available_with_no_gemma_model_and_explicit_selection_is_rejected(self):
        self.install_pose()
        launch = self.stub(patch("subprocess.Popen", side_effect=AssertionError))
        self.checked()
        self.weights.unlink()
        self.manager.action("check", {})
        status = self.wait_for("idle")
        self.assertTrue(status["poseAvailable"] and status["ready"])
        self.assertFalse(status["gemmaAvailable"] or status["paired"] or status["running"])
        self.assertEqual((status["task"], status["profile"], status["dimensions"]), ("auto", "", None))
        with self.assertRaises(ValueError):
            self.manager.action("select", {"task": "pose-v4"})
        launch.assert_not_called()
        self.network.assert_not_called()

    def test_pose_needs_regular_local_files_and_cannot_accept_browser_paths(self):
        root = self.install_pose()
        self.checked()
        for fields in ({}, {"task": "pose"}, {"task": "pose-v4", "model": str(root)}, {"task": []}):
            with self.assertRaises(ValueError):
                self.manager.action("select", fields)
        for name in POSE_FILES:
            path = root / name
            path.unlink()
            self.manager.action("check", {})
            self.assertFalse(self.wait_for("idle")["poseAvailable"])
            with self.assertRaises(ValueError):
                self.manager.action("select", {"task": "pose-v4"})
            path.write_bytes(b"fixture")
        destination = self.root / "elsewhere"
        root.rename(destination)
        try:
            root.symlink_to(destination, target_is_directory=True)
        except OSError:
            self.skipTest("directory symlinks are unavailable")
        self.manager.action("check", {})
        self.assertFalse(self.wait_for("idle")["poseAvailable"])
        self.assertTrue(self.manager.snapshot()["ready"])

    def test_new_node_is_idle_until_checked_and_paired(self):
        status = self.manager.snapshot()
        self.assertEqual(status["state"], "idle")
        for key in ("paired", "ready", "running", "completed", "failed", "host", "name"):
            self.assertFalse(status[key])
        self.assertEqual(status["port"], 7443)
        status["paired"] = status["ready"] = True
        for action in ("start", "pair", "other"):
            with self.assertRaises(ValueError):
                self.manager.action(action, {})
        self.assertFalse(self.manager.snapshot()["paired"])
        self.assertEqual(list(self.root.iterdir()), [])

    def test_check_is_offline_nonblocking_and_checks_file_presence_only(self):
        self.windows()
        release = Event()
        self.addCleanup(release.set)
        properties = self.gpu.get_device_properties
        self.gpu.get_device_properties = lambda index: release.wait(2) and properties(index)
        self.manager.action("check", {})
        self.assertEqual(self.manager.snapshot()["state"], "checking")
        with self.assertRaises(ValueError):
            self.manager.action("check", {})
        with self.assertRaises(ValueError):
            self.manager.action("select", {"task": "semantic"})
        release.set()
        status = self.wait_for("idle")
        self.assertTrue(status["ready"])
        self.assertEqual((status["cuda"], status["capability"], status["vramMiB"], status["dpapi"]),
                         ("12.8", "8.9", 16375, "ok"))
        self.assertFalse(status["paired"])
        self.assertTrue(status["gemmaAvailable"])
        self.assertEqual((status["model"], status["profile"], status["dimensions"]), ("", "", None))
        self.assertNotIn("private", str(status))
        self.weights.write_bytes(b"")
        self.manager.action("check", {})
        status = self.wait_for("error")
        self.assertFalse(status["ready"])
        self.assertIn("模型", status["message"])
        self.assertNotIn(str(self.model), str(status))
        self.assertFalse(self.state.exists())
        self.network.assert_not_called()

    def test_windows_cli_and_tray_keep_separate_credentials_outside_the_base_node(self):
        self.windows()
        self.stub(patch.dict(os.environ, LOCALAPPDATA=str(self.root)))
        state = self.root / "Luma2Large" / "state"
        self.assertEqual(device_client.worker_credential(), state / "worker.dpapi")
        self.assertEqual(device_client.windows_state(), state)
        self.assertFalse(state.exists())

    def test_cli_model_check_runs_offline_without_pairing_or_leasing(self):
        self.windows()
        self.runtime()
        self.stub(patch.object(sys, "argv", ["windows_worker.py", "--check-model", "--model", str(self.model)]))
        with redirect_stdout(io.StringIO()) as output, self.assertRaises(SystemExit) as exit_code:
            windows_worker.main()
        self.assertEqual(exit_code.exception.code, 0)
        report = json.loads(output.getvalue())
        self.assertTrue(report["ready"])
        self.assertEqual((report["profile"], report["device"], report["dimensions"], report["vectorBytes"]),
                         ("semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", "cuda", 768, 3072))
        self.assertFalse(self.state.exists())
        self.network.assert_not_called()

    def test_cli_model_check_rejects_redirected_model_directories_without_echoing_paths(self):
        self.windows()
        self.runtime()
        alias = self.root / "old-model"
        try:
            alias.symlink_to(self.model, target_is_directory=True)
        except OSError:
            self.skipTest("directory symlinks are unavailable")
        self.stub(patch.object(sys, "argv", ["windows_worker.py", "--check-model", "--model", str(alias)]))
        with redirect_stdout(io.StringIO()) as output, self.assertRaises(SystemExit) as exit_code:
            windows_worker.main()
        self.assertEqual(exit_code.exception.code, 1)
        report = json.loads(output.getvalue())
        self.assertFalse(report["ready"])
        self.assertEqual(report["vectorBytes"], 0)
        self.assertNotIn(str(alias), output.getvalue())
        self.network.assert_not_called()

    def test_demand_processes_gemma_frames_and_counts_confirmed_outcomes_across_pause(self):
        submissions, claims = [], []
        outcomes = iter(("accepted", "stale"))

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                claims.append(body)
                return self.lease(str(len(claims))) if len(claims) <= 4 else dict(state="waiting")
            if op == "jobs.input":
                if body["lease"] in ("3", "4"):
                    return self.block(data=b"x" * len(PIXELS))
                return self.block()
            if op == "jobs.fail":
                assert body["reason"] == "digest"
                return dict(state="retry" if body["lease"] == "3" else "failed")
            if op == "jobs.submit":
                submissions.append(body)
                return dict(state=next(outcomes))
            raise AssertionError(op)

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertTrue(status["running"])
        self.assertEqual((status["completed"], status["failed"]), (1, 2))
        self.assertNotIn(DIGEST, str(status))
        self.assertEqual(len(submissions), 2)
        self.assertEqual(submissions[0], dict(profile="semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", lease="1",
                                             vector=base64.b64encode(VECTOR).decode()))
        self.assertEqual(claims[0], dict(profile="semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", extensions=AUTO_FORMATS,
                                        backend="cuda", pressure="", batch=4, pipeline=16, direct="smb-v1"))
        for action in ("check", "start", "pair"):
            with self.assertRaises(ValueError):
                self.manager.action(action, {})
        self.manager.action("pause", {})
        self.assertFalse(self.wait_for("paused")["running"])
        self.manager.action("start", {})
        self.assertEqual(self.wait_for("waiting")["completed"], 1)
        self.manager.close()
        self.assertFalse(self.manager.snapshot()["running"])
        self.assertEqual(len(claims), 6)

    def test_old_dimension_warmup_defers_before_reading_input(self):
        reports = self.warmup_lease(windows_worker.PROFILE, fault="dimension")
        status = self.wait_for("error")
        self.assertFalse(status["ready"])
        self.assertEqual(reports, [dict(profile=windows_worker.PROFILE, lease="private-lease",
                                        reason="interrupted", pressure="unavailable")])

    def test_windows_outage_fixture_matches_the_gemma_wire_format(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("requires Pillow to generate the synthetic JPEG")
        from outage_windows import encode_blue
        with io.BytesIO() as stream:
            Image.new("RGB", (48, 32), "blue").save(stream, format="JPEG")
            self.assertEqual(encode_blue(stream.getvalue()), struct.pack("<2f", 0, 1) + bytes(3064))

    def test_cli_refuses_old_nonfinite_and_non_unit_vectors_before_submit(self):
        calls = []

        def reply(op, body):
            calls.append((op, body.get("reason")))
            if op == "jobs.input":
                return self.block()
            return dict(state="retry" if op == "jobs.fail" else "accepted")

        self.device(reply)
        client = device_client.DeviceClient(PAIR["host"], PAIR["port"], PIN, TOKEN)
        for invalid in [VECTOR + bytes(1024), bytes(3072), struct.pack("<f", float("nan")) + bytes(3068),
                        struct.pack(">f", 1) + bytes(3068), VECTOR + bytes(4)]:
            with self.subTest(length=len(invalid)):
                calls.clear()
                with self.assertRaises(windows_worker.EncoderStopped):
                    windows_worker.process(client, lambda data: invalid, self.lease(), lambda: False)
                self.assertEqual(calls, [("jobs.input", None), ("jobs.fail", "encode")])

    def test_local_pause_survives_recheck_and_restart_until_explicit_resume(self):
        self.checked()
        self.runtime()
        reports = []

        def reply(op, body):
            if op == "pair":
                return {"token": TOKEN}
            self.assertEqual(op, "jobs.demand")
            reports.append(body["pressure"])
            return dict(state="paused" if body["pressure"] else "waiting")

        self.device(reply)
        self.manager.action("pair", PAIR)
        self.wait_for("waiting")
        self.manager.action("pause", {})
        self.assertFalse(self.wait_for("paused")["running"])
        self.assertEqual(reports, ["", "manual"])
        self.manager.action("check", {})
        self.assertFalse(self.wait_for("paused")["running"])
        self.manager.close()
        other = self.node()
        other.action("check", {})
        self.assertFalse(self.wait_for("paused", other)["running"])
        self.assertEqual(reports, ["", "manual"])
        other.action("start", {})
        self.assertTrue(self.wait_for("waiting", other)["running"])
        self.assertEqual(reports, ["", "manual", ""])

    def test_legacy_nas_negotiates_formats_then_profiles_once_and_claims_only_matching_work(self):
        self.install_face()
        self.install_gemma()
        children = self.pose_runtime(mhr=True)
        reports, claims, accepted = [], [], []

        def reply(op, body):
            if op == "jobs.demand":
                items = body["capabilities"]
                reports.append(items)
                if any("tiff" in item["extensions"] or item["profile"] == FACE for item in items):
                    return dict(state="incompatible")
                return dict(state="waiting") if accepted else dict(state="ready", profile=POSE, surface=False)
            if op == "jobs.claim":
                claims.append(body)
                return dict(self.lease(), profile=POSE)
            if op == "jobs.input":
                return self.block()
            self.assertEqual(op, "jobs.submit")
            accepted.append(body)
            return dict(state="accepted")

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertEqual([len(items) for items in reports], [3, 3, 2, 2])
        self.assertEqual(reports[1][-1]["profile"], FACE)
        self.assertTrue(all(item["extensions"] == ["jpg", "jpeg", "png"] for item in reports[1]))
        self.assertEqual(claims, [dict(profile=POSE, extensions=["jpg", "jpeg", "png"],
                                       backend="cuda", surface=True, pressure="", batch=4, pipeline=16, direct="smb-v1")])
        self.assertEqual(status["completed"], 1)
        self.assertIn("TIFF", status["warning"])
        self.assertIn("人脸", status["warning"])
        self.assertEqual(len(children), 1)

    def test_unsupported_service_or_unknown_work_never_warms_or_falls_back_to_claim(self):
        self.checked()
        self.runtime()
        calls = []

        def reply(op, body):
            if op == "pair":
                return {"token": TOKEN}
            calls.append(op)
            return answer

        self.device(reply)
        ready = dict(state="ready", profile=windows_worker.PROFILE, surface=False)
        for n, answer in enumerate([dict(error="forbidden"), dict(state="incompatible"), dict(state="ready"),
                                    dict(ready, profile="semantic/Siglip2-787800c8-sRGB2560-v1"),
                                    dict(ready, profile=POSE), dict(ready, surface=True), dict(ready, surface=0),
                                    dict(ready, lease="private"), dict(state="waiting", profile=POSE)]):
            with self.subTest(answer=answer):
                calls.clear()
                self.manager.action("check" if n else "pair", {} if n else PAIR)
                result = self.wait_for("error")
                self.assertFalse(result["running"])
                self.assertIn("更新", result["message"])
                self.assertNotIn("private", str(result))
                self.assertEqual(calls, ["jobs.demand"] * (2 if answer.get("state") == "incompatible" else 1))

    def test_idle_releases_gemma_then_processes_new_demand_and_yields_to_game(self):
        elapsed = 0
        demands, submissions, released = [], [], []
        done = Event()

        class Clock(Event):
            def wait(clock, seconds):
                nonlocal elapsed
                elapsed += seconds
                if (self.gemma_children and self.gemma_children[-1].poll() is not None
                        and len(released) < len(self.gemma_children)):
                    released.append(elapsed)
                if len(submissions) >= 2 and seconds:
                    self.game = True
                if elapsed > 120 or self.manager.snapshot()["state"] == "game":
                    self.manager.action("pause", {})
                    done.set()
                return clock.is_set()

        def reply(op, body):
            if op == "jobs.demand":
                demands.append(body)
                if body["pressure"] == "game":
                    return dict(state="paused")
                if len(submissions) == 1 and elapsed < 45:
                    return dict(state="waiting")
                if len(submissions) >= 2:
                    return dict(state="waiting")
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return self.lease()
            if op == "jobs.input":
                return self.block()
            if op == "jobs.submit":
                submissions.append(body)
                return dict(state="accepted")
            self.fail(op)

        with patch("nv_engine.Event", Clock):
            self.manager = self.node()
        with patch("nv_engine.monotonic", lambda: elapsed):
            self.paired(reply)
            self.assertTrue(done.wait(2))
            self.assertFalse(self.wait_for("paused")["running"])
        self.assertEqual(len(submissions), 2)
        self.assertEqual(len(self.gemma_children), 2)
        self.assertEqual(len(released), 2)
        self.assertTrue(0 < released[0] < 45 <= released[1])
        self.assertEqual(demands[-1]["pressure"], "game")

    def test_mesh_lease_precedes_warmup_and_only_plain_pose_remains_when_mesh_fails(self):
        children = self.pose_runtime("bad-mhr", mhr=True)
        demands, claims, failures = [], [], []

        def reply(op, body):
            if op == "jobs.demand":
                pose, = [c for c in body["capabilities"] if c["profile"] == POSE]
                demands.append(pose)
                return dict(state="ready", profile=POSE, surface=len(demands) == 1)
            if op == "jobs.claim":
                claims.append(body)
                return dict(state="waiting", surface=len(claims) == 1)
            if op == "surface.claim":
                self.assertFalse(children)
                return dict(state="job", profile=POSE, lease="mesh", frame="frame." + DIGEST,
                            width=1, height=1, digest=DIGEST, guide=GUIDE)
            if op == "surface.fail":
                failures.append(body)
                return dict(state="failed")
            self.fail(op)

        self.paired(reply)
        status = self.wait_for("waiting")
        plain = dict(profile=POSE, backend="cuda", extensions=AUTO_FORMATS)
        self.assertEqual(demands, [dict(plain, surface=True), plain])
        self.assertEqual(claims, [dict(entry, pressure="", batch=4, pipeline=16, direct="smb-v1") for entry in demands])
        self.assertEqual(failures, [dict(profile=POSE, lease="mesh", reason="interrupted", pressure="unavailable")])
        self.assertEqual(len(children), 2)
        self.assertTrue(status["poseAvailable"] and status["surfaceInstalled"])
        self.assertFalse(status["surfaceAvailable"])
        self.assertIn("网格", status["warning"])

    def test_pause_during_claim_returns_new_lease_without_reading_the_image(self):
        actions = []

        def reply(op, body):
            actions.append((op, body))
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                self.manager.action("pause", {})
                return self.lease()
            if op == "jobs.fail":
                return dict(state="retry")
            self.fail(op)

        self.paired(reply)
        status = self.wait_for("paused")
        self.assertFalse(status["running"])
        self.assertEqual(status["failed"], 0)
        self.assertEqual([op for op, _ in actions], ["jobs.demand", "jobs.claim", "jobs.fail"])
        self.assertEqual(actions[-1][1], dict(profile=windows_worker.PROFILE, lease="private-lease",
                                             reason="interrupted", pressure="manual"))

    def test_cuda_probe_runs_outside_the_tray_without_node_details(self):
        self.windows()
        starts = []

        def probe(command, **options):
            self.assertEqual(command[:3], [sys.executable, "-I", "-B"])
            self.assertEqual(Path(command[3]).name, "windows_worker.py")
            self.assertEqual(command[4:], ["--check-node"])
            self.assertNotIn("LUMA_DEVICE_TOKEN", options["env"])
            starts.append("probe")
            return SimpleNamespace(returncode=0, stdout=json.dumps(windows_worker.node_report()).encode())

        self.stub(patch.dict(os.environ, LUMA_DEVICE_TOKEN=TOKEN))
        self.stub(patch("subprocess.run", side_effect=probe))
        self.manager.action("check", {})
        self.assertTrue(self.wait_for("idle")["ready"])
        self.assertEqual(starts, ["probe"])
        self.network.assert_not_called()

    def test_local_pause_interrupts_isolated_gemma_warmup_before_receiving_input(self):
        self.stub(patch.dict(os.environ, LUMA_DEVICE_TOKEN=TOKEN))
        reports = self.warmup_lease(windows_worker.PROFILE, fault="slow")
        self.assertTrue(self.gemma_started.wait(1))
        self.manager.action("pause", {})
        self.assertFalse(self.wait_for("paused")["running"])
        self.assertEqual(reports, [dict(profile=windows_worker.PROFILE, lease="private-lease",
                                        reason="interrupted", pressure="manual")])
        self.assertIsNotNone(self.gemma_children[0].poll())

    def test_game_during_gemma_warmup_reports_all_profiles_paused_and_reaps_child(self):
        self.install_pose()
        demands = []

        def reply(op, fields):
            if op == "jobs.claim":
                return self.lease()
            if op == "jobs.fail":
                self.assertEqual(fields["pressure"], "game")
                return dict(state="retry")
            self.assertEqual(op, "jobs.demand")
            demands.append(fields)
            if fields["pressure"]:
                return dict(state="paused")
            return dict(state="ready", profile=windows_worker.PROFILE, surface=False)

        self.paired(reply, configure=lambda: setattr(self, "gemma_fault", "slow"))
        self.assertTrue(self.gemma_started.wait(1))
        self.game = True
        status = self.wait_for("game")
        self.assertTrue(status["running"] and status["gemmaAvailable"])
        self.assertEqual([item["pressure"] for item in demands], ["", "game"])
        self.assertEqual(len(demands[-1]["capabilities"]), 2)
        self.assertIsNotNone(self.gemma_children[0].poll())

    def test_second_pause_during_drain_cannot_break_saved_pause(self):
        entered, release = Event(), Event()

        def reply(op, body):
            if op == "jobs.demand":
                entered.set()
                release.wait(2)
                return dict(state="waiting")
            self.fail(op)

        self.paired(reply)
        self.addCleanup(release.set)
        self.assertTrue(entered.wait(1))
        self.manager.action("pause", {})
        with self.assertRaises(ValueError):
            self.manager.action("pause", {})
        release.set()
        self.assertFalse(self.wait_for("paused")["running"])

    def test_losing_claim_to_another_node_never_starts_cuda(self):
        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return dict(state="waiting")
            self.fail(op)

        self.paired(reply)
        status = self.wait_for("waiting")
        self.assertFalse(self.gemma_children)
        self.assertEqual(status["task"], "auto")

    def test_pair_and_reopen_report_all_installed_profiles_without_warming_or_claiming(self):
        self.install_gemma()
        self.install_pose("pose-mhr25", surface=True)
        self.checked()
        self.runtime()
        calls = []
        children = self.stub(patch.object(subprocess, "Popen", side_effect=AssertionError))

        def reply(op, body):
            calls.append((op, body))
            if op == "pair":
                return {"token": TOKEN}
            self.assertEqual(op, "jobs.demand")
            return dict(state="waiting")

        self.device(reply)
        self.manager.action("pair", PAIR)
        paired = self.wait_for("waiting")
        self.assertTrue(paired["paired"] and paired["running"])
        self.assertEqual((paired["name"], paired["host"]), (PAIR["name"], PAIR["host"]))
        self.assertNotIn(SECRET, str(paired))
        self.assertNotIn(TOKEN, str(paired))
        self.assertNotIn(PIN, str(paired))
        protected, = self.state.iterdir()
        for sensitive in (SECRET, TOKEN, PIN, PAIR["name"], PAIR["host"]):
            self.assertNotIn(sensitive.encode(), protected.read_bytes())
        self.manager.close()
        other = self.node()
        other.action("check", {})
        self.assertEqual(self.wait_for("waiting", other)["name"], PAIR["name"])
        with self.assertRaises(ValueError):
            other.action("pair", PAIR)
        self.assertEqual(calls[0], ("pair", {"role": "worker", "name": PAIR["name"]}))
        common = dict(backend="cuda", extensions=["jpg", "jpeg", "png"])
        expected = dict(pressure="", capabilities=[
            dict(common, profile="semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", extensions=AUTO_FORMATS),
            dict(common, profile=POSE, surface=True, extensions=AUTO_FORMATS)])
        self.assertEqual([data for op, data in calls if op == "jobs.demand" and data["pressure"] == ""],
                         [expected, expected])
        children.assert_not_called()

    def test_game_returns_active_lease_and_yields_gpu_before_waiting(self):
        calls, returned = [], []

        def reply(op, body):
            calls.append(op)
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return self.lease()
            if op == "jobs.input":
                self.game = True
                return self.block(data=PIXELS[:4])
            if op == "jobs.fail":
                returned.append(body)
                return dict(state="retry")
            raise AssertionError(op)

        self.paired(reply)
        status = self.wait_for("game")
        self.assertTrue(status["running"])
        self.assertEqual((status["failed"], status["completed"]), (0, 0))
        self.assertEqual(returned, [dict(profile=windows_worker.PROFILE, lease="private-lease",
                                        reason="interrupted", pressure="game")])
        self.assertIsNotNone(self.gemma_children[0].poll())
        self.manager.action("pause", {})
        self.wait_for("paused")
        self.manager.action("start", {})
        self.wait_for("game")
        self.manager.close()
        self.assertEqual(calls, ["jobs.demand", "jobs.claim", "jobs.input", "jobs.fail", "jobs.demand", "jobs.demand"])

    def test_exit_during_download_returns_unfinished_job_without_encoding(self):
        started, release = Event(), Event()
        calls = []

        def reply(op, body):
            calls.append((op, body))
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return self.lease()
            if op == "jobs.input":
                started.set()
                release.wait(2)
                return self.block(data=PIXELS[:4])
            if op == "jobs.fail":
                return dict(state="retry")
            raise AssertionError(op)

        self.paired(reply)
        self.addCleanup(release.set)
        self.assertTrue(started.wait(2))
        self.assertEqual(self.manager.snapshot()["state"], "working")
        closing = Thread(target=self.manager.close)
        closing.start()
        self.wait_for("stopping")
        release.set()
        closing.join(timeout=1)
        self.assertFalse(closing.is_alive())
        self.assertEqual(calls[-1], ("jobs.fail", dict(profile=windows_worker.PROFILE, lease="private-lease",
                                                      reason="interrupted")))
        self.assertEqual(self.manager.snapshot()["failed"], 0)
        with self.assertRaises(ValueError):
            self.manager.action("start", {})

    def test_manual_pause_drains_one_active_job_and_serializes_concurrent_actions(self):
        started, release = Event(), Event()
        calls = []

        def reply(op, body):
            calls.append(op)
            if op == "jobs.input":
                started.set()
                release.wait(2)
                return self.block()
            if op == "jobs.claim":
                return self.lease()
            if op == "jobs.submit":
                return dict(state="accepted")
            return dict(state="ready", profile=windows_worker.PROFILE, surface=False)

        self.paired(reply)
        self.addCleanup(release.set)
        self.assertTrue(started.wait(2))
        self.manager.action("pause", {})
        self.assertEqual(self.manager.snapshot()["state"], "stopping")
        with self.assertRaises(ValueError):
            self.manager.action("start", {})
        release.set()
        status = self.wait_for("paused")
        self.assertFalse(status["running"])
        self.assertEqual(status["completed"], 1)
        self.assertEqual(calls, ["jobs.demand", "jobs.claim", "jobs.input", "jobs.submit"])

    def test_offline_and_scheduler_waits_are_interruptible_without_claim_or_warmup(self):
        checks = []

        def reply(op, body):
            checks.append(op)
            if len(checks) == 1:
                raise OSError("offline")
            return dict(state="disabled" if len(checks) == 2 else "paused")

        self.paired(reply)
        for state in ("offline", "disabled", "paused"):
            if state != "offline":
                self.manager.action("start", {})
            self.assertTrue(self.wait_for(state)["running"])
            self.manager.action("pause", {})
            self.assertFalse(self.wait_for("paused")["running"])
        self.assertEqual(checks, ["jobs.demand"] * 3)
        self.assertFalse(self.gemma_children)

    def test_resume_returns_lost_leases_before_new_work_and_counts_only_confirmed_failures(self):
        calls, releases = [], []
        outcomes = iter(("retry", "failed", "stale"))

        def reply(op, body):
            calls.append(op)
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                count = calls.count(op)
                return self.lease(str(count)) if count <= 3 else dict(state="waiting")
            if op == "jobs.input":
                raise OSError("lost input")
            if op == "jobs.fail":
                releases.append(body)
                return dict(state=next(outcomes))
            raise AssertionError(op)

        self.paired(reply)
        expected = (("offline", 0), ("offline", 1), ("offline", 2), ("waiting", 2), ("waiting", 2))
        for index, (state, failed) in enumerate(expected):
            if index:
                self.manager.action("start", {})
            status = self.wait_for(state)
            self.assertEqual((status["completed"], status["failed"]), (0, failed))
            self.assertEqual(len(self.gemma_children), min(index + 1, 3))
            self.assertIsNotNone(self.gemma_children[-1].poll())
            self.manager.action("pause", {})
            self.wait_for("paused")
            self.assertIsNotNone(self.gemma_children[-1].poll())
        self.assertEqual(calls, ["jobs.demand", "jobs.claim", "jobs.input", "jobs.fail"] * 3
                         + ["jobs.demand", "jobs.claim"] * 2)
        self.assertEqual(releases, [dict(profile=windows_worker.PROFILE, lease=lease, reason="interrupted")
                                    for lease in ("1", "2", "3")])

    def test_encoder_failure_records_the_server_outcome_and_stops_without_leaking_details(self):
        failed = []

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return self.lease()
            if op == "jobs.input":
                return self.block()
            if op == "jobs.fail":
                failed.append(body["reason"])
                return dict(state="retry")
            raise AssertionError(op)

        self.paired(reply, configure=lambda: setattr(self, "gemma_fault", "encode"))
        status = self.wait_for("error")
        self.assertEqual(failed, ["encode"])
        self.assertEqual(status["failed"], 1)
        self.assertFalse(status["running"])
        self.assertFalse(status["ready"])
        for value in (TOKEN, "private-lease", str(self.model)):
            self.assertNotIn(value, str(status))

    def test_encoder_failure_still_requires_recheck_when_its_report_disconnects(self):
        calls, reasons = [], []

        def reply(op, body):
            calls.append(op)
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                return self.lease() if calls.count(op) == 1 else dict(state="waiting")
            if op == "jobs.input":
                return self.block()
            if op == "jobs.fail":
                reasons.append(body["reason"])
                if len(reasons) == 1:
                    raise OSError("lost report")
                return dict(state="stale")
            raise AssertionError(op)

        self.paired(reply, configure=lambda: setattr(self, "gemma_fault", "encode"))
        status = self.wait_for("error")
        self.assertFalse(status["ready"])
        self.assertFalse(status["running"])
        self.assertEqual(status["failed"], 0)
        self.assertEqual(reasons, ["encode"])
        with self.assertRaises(ValueError):
            self.manager.action("start", {})
        self.manager.action("check", {})
        self.assertEqual(self.wait_for("waiting")["failed"], 0)
        self.assertEqual(reasons, ["encode", "interrupted"])
        self.assertEqual(calls[-3:], ["jobs.fail", "jobs.demand", "jobs.claim"])

    def test_all_failures_reap_the_gemma_process_and_its_cuda_context(self):
        returned = []

        def reply(op, body):
            if op == "jobs.demand":
                return dict(state="ready", profile=windows_worker.PROFILE, surface=False)
            if op == "jobs.claim":
                if fault == "claim":
                    return dict(error="unauthorized")
                return self.lease()
            if op == "jobs.input":
                return self.block()
            if op == "jobs.fail":
                returned.append(body["reason"])
                return dict(state="failed")
            raise AssertionError(op)

        for index, fault in enumerate(("encode", "warmup", "claim")):
            with self.subTest(fault=fault):
                if index == 0:
                    self.paired(reply, configure=lambda: setattr(self, "gemma_fault", fault))
                else:
                    self.gemma_fault = fault
                    self.manager.action("check", {})
                self.wait_for("error")
                self.assertEqual(len(self.gemma_children), min(index + 1, 2))
                self.assertIsNotNone(self.gemma_children[-1].poll())
        self.assertEqual(returned, ["encode", "interrupted"])

    def test_cli_preserves_pause_output_and_releases_a_lost_lease_before_reclaiming(self):
        calls, delays = [], []

        def reply(op, body):
            calls.append(op)
            if op == "jobs.check":
                return dict(state="paused" if len(calls) == 1 else "ready")
            if op == "jobs.claim":
                if calls.count(op) == 1:
                    return self.lease()
                if calls.count(op) == 2:
                    return dict(state="waiting")
                return dict(error="unauthorized")
            if op == "jobs.input":
                raise OSError("lost connection")
            if op == "jobs.fail":
                assert body["lease"] == "private-lease" and body["reason"] == "interrupted"
                return dict(state="retry")
            raise AssertionError(op)

        self.device(reply)
        client = device_client.DeviceClient(PAIR["host"], PAIR["port"], PIN, TOKEN)
        args = SimpleNamespace(check=False, device="cuda", poll=15, serve=True)
        with redirect_stdout(io.StringIO()) as out, self.assertRaisesRegex(device_client.DeviceError, "unauthorized"):
            windows_worker.run(client, args, lambda: bytes, busy=lambda: len(delays) == 1, sleep=delays.append)
        self.assertEqual(out.getvalue().splitlines(), ["paused", "offline", "waiting"])
        self.assertEqual(delays, [15] * 4)
        self.assertEqual(calls[-4:], ["jobs.input", "jobs.fail", "jobs.claim", "jobs.claim"])

    def test_incorrect_invitations_and_addresses_never_reach_a_device(self):
        self.checked()
        for bad in ({"host": "8.8.8.8"}, {"host": "192.168.1.1/some/path"}, {"host": "127.0.0.1"},
                    {"port": False}, {"port": 65536}, {"code": PAIR["code"].replace(".worker.", ".mac.")},
                    {"code": SECRET}, {"name": "   "}, {"name": "a" * 65}, {"name": SECRET},
                    {"name": "path\\with\\secret"}, {"extra": SECRET}):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError) as error:
                    self.manager.action("pair", dict(PAIR, **bad))
                self.assertNotIn(SECRET, str(error.exception))
        self.assertEqual(self.manager.snapshot()["state"], "idle")
        self.network.assert_not_called()
        self.assertFalse(self.state.exists())

    def test_pair_cannot_escape_service_state_or_consume_code_for_an_existing_file(self):
        self.checked()
        existing = self.root / "legacy"
        existing.mkdir()
        try:
            self.state.symlink_to(existing, target_is_directory=True)
        except OSError:
            self.skipTest("directory symlinks are unavailable")
        self.manager.action("pair", PAIR)
        self.wait_for("error")
        self.assertFalse(list(existing.iterdir()))
        self.network.assert_not_called()
        self.state.unlink()
        self.state.mkdir()
        protected = self.state / "node.dpapi"
        protected.write_bytes(b"unrecognized")
        self.manager.action("pair", PAIR)
        self.wait_for("error")
        self.assertEqual(protected.read_bytes(), b"unrecognized")
        self.network.assert_not_called()

    def test_pair_does_not_publish_a_credential_that_dpapi_cannot_restore(self):
        self.checked()
        self.device(lambda op, payload: {"token": TOKEN})
        self.dpapi.CryptProtectData = lambda data, *_: b"unreadable"
        self.manager.action("pair", PAIR)
        status = self.wait_for("error")
        self.assertFalse(status["paired"])
        self.assertFalse(status["host"])
        self.assertFalse(list(self.state.iterdir()))
        self.assertNotIn(TOKEN, str(status))

    def test_pair_does_not_replace_a_record_created_while_awaiting_the_server(self):
        self.checked()
        protected = self.state / "node.dpapi"

        def reply(op, body):
            with protected.open("xb") as existing:
                existing.write(b"existing")
            return {"token": TOKEN}

        self.device(reply)
        self.manager.action("pair", PAIR)
        self.assertFalse(self.wait_for("error")["paired"])
        self.assertEqual(protected.read_bytes(), b"existing")

    def test_exit_while_pairing_does_not_block_the_next_launch(self):
        self.checked()
        started, release = Event(), Event()
        self.addCleanup(release.set)

        def delayed_pair(op, body):
            started.set()
            release.wait(8)
            return {"token": TOKEN}

        self.device(delayed_pair)
        self.manager.action("pair", PAIR)
        self.assertTrue(started.wait(2))
        with self.assertRaises(ValueError):
            self.manager.action("select", {"task": "semantic"})
        self.manager.close()
        self.assertFalse((self.state / "node.dpapi").exists())
        self.assertFalse(any(file.is_file() for file in self.state.rglob("*")))
        other = self.node()
        other.action("check", {})
        self.assertFalse(self.wait_for("idle", other)["paired"])
        release.set()
        self.wait_for("error")
        self.assertFalse((self.state / "node.dpapi").exists())


if __name__ == "__main__":
    unittest.main()
