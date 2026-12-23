"""The shipped Windows worker must run without a checkout or user-site packages."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[1]
POSE = ("Semantic/rtmpose.py", "Semantic/sam_body.py", "Semantic/sam_surface.py")
FACE = "Benchmarks/Faces/detector.py"
SOURCES = ("deploy/device_client.py", "deploy/windows_worker.py", "Semantic/encoder.py", "Semantic/embedding_gemma.py",
           *POSE, FACE)
BUILDER = "deploy/build_windows_worker.py"


def fixture_git(root, *arguments):
    # Hooks can export GIT_DIR/GIT_INDEX_FILE. Never stage in the caller's repository.
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    subprocess.run(["git", "-C", str(root), "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                    "-c", "core.hooksPath=" + os.devnull, *arguments], env=env, check=True)


def checkout(directory):
    """A real Git snapshot with synthetic private files, even for git archive QA."""
    root = directory / "source"
    for name in (*SOURCES, BUILDER, "deploy/precheck.cmd",
                 "deploy/WINDOWS_WORKER.md", "deploy/requirements-windows.txt", "deploy/requirements-windows-gemma.txt"):
        target = root / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / name, target)
    (root / "deploy/.env").write_text("secret")
    (root / "deploy/identity.pem").write_text("private")
    (root / "Benchmarks/Search").mkdir(parents=True, exist_ok=True)
    (root / "Benchmarks/Search/photo.jpg").write_bytes(b"private")
    for name in ("det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"):
        (root / "Benchmarks/Faces" / name).write_bytes(b"private")
    (root / "Semantic/pose_metal.py").write_text("# Mac only")
    (root / "Semantic/sam-3d-body-vith-body.onnx").write_bytes(b"private")
    (root / "Semantic/mhr").mkdir()
    for asset in ("rig.npz", "lod1.npz", "LICENSE.txt"):
        (root / "Semantic/mhr" / asset).write_bytes(b"private")
    fixture_git(root, "init", "-q")
    fixture_git(root, "add", "-f", ".")
    fixture_git(root, "commit", "-qm", "fixture")
    (root / "deploy/device_client.py").write_text("secret")
    for name in (*POSE, FACE):
        (root / name).write_text("uncommitted inference change")
    (root / "deploy/worker").write_text("untracked credential")
    return root


def build(root, output):
    return subprocess.run([sys.executable, "-I", "-B", root / BUILDER, output],
                          cwd=output.parent, text=True, capture_output=True, timeout=15)


def windows_probe(fault="", directory=ROOT / "deploy"):
    # Substitute only the unavailable OS, distribution registry and vendor SDKs.
    # A subprocess keeps their platform changes away from other tests.
    command = """
import importlib.metadata, os, sys, sysconfig
from pathlib import Path
from types import SimpleNamespace
directory, fault = Path(sys.argv[1]), sys.argv[2]
sys.path.insert(0, str(directory))
import windows_worker
requirements = directory / "requirements-windows.txt"
if not requirements.exists():  # The ZIP keeps this file at the kit root.
    requirements = directory.parent / requirements.name
packages = dict(row.split("==") for row in requirements.read_text().splitlines() if "==" in row)
def version(name):
    if fault in ("minimal", "dpapi-only") or name.lower().startswith(("onnxruntime", "opencv")):
        raise importlib.metadata.PackageNotFoundError(name)
    return packages[name]
importlib.metadata.version = version
import encoder
sys.argv = ["windows_worker.py", "--check-node"]
sys.platform = "darwin" if fault == "platform" else "win32"
sys.version_info = (3, 12 if fault == "python" else 11, 0, "final", 0)
sysconfig.get_platform = lambda: "win-amd64"
import device_client
device_client.os = SimpleNamespace(**{**vars(os), "name": "nt"})

def unprotect(value, entropy, reserved, prompt, flags):
    return "Luma", b"wrong" if fault == "dpapi" else value[7:]
sys.modules["win32crypt"] = SimpleNamespace(
    CryptProtectData=lambda data, description, entropy, reserved, prompt, flags: b"wrapped" + data,
    CryptUnprotectData=unprotect)
if fault in ("pywin32", "minimal"):
    sys.modules["win32crypt"] = None

def properties(index):
    print("private device serial", file=sys.stderr)
    if fault == "driver":
        raise RuntimeError("private device serial")
    return SimpleNamespace(name="private GPU name", major=8, minor=9,
                           total_memory=0 if fault == "memory" else 16384 * 1024**2)
sys.modules["torch"] = SimpleNamespace(
    version=SimpleNamespace(cuda=None if fault == "cpu" else "12.8"),
    cuda=SimpleNamespace(is_available=lambda: fault != "unavailable", get_device_properties=properties))
windows_worker.main()
"""
    return subprocess.run([sys.executable, "-I", "-B", "-S", "-c", command, directory, fault],
                          capture_output=True, text=True, timeout=10)


class WindowsKit(unittest.TestCase):
    def test_unpacked_precheck_uses_windows_text_and_documents_safe_stop(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            output = directory / "kit.zip"
            result = build(checkout(directory), output)
            self.assertEqual(result.returncode, 0, result.stderr)
            with zipfile.ZipFile(output) as kit:
                code = kit.read("precheck.cmd").decode("ascii")
                self.assertIn("\r\n", code)
                self.assertNotIn("\n", code.replace("\r\n", ""))
                self.assertNotIn(".ps1", code.lower())
                self.assertNotIn("executionpolicy", code.lower())
                self.assertNotIn("bypass", code.lower())
                self.assertLess(len(code), 8000)
                readme = kit.read("README.md").decode("utf-8")
                for word in ("precheck.cmd", "linkGbps", "LUMA_PRECHECK_UNAVAILABLE", "--check-node"):
                    self.assertIn(word, readme)

    @unittest.skipUnless(sys.platform == "win32", "requires Windows PowerShell 5.1")
    def test_precheck_cmd_reports_only_offline_capabilities_on_windows(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            output = directory / "kit.zip"
            result = build(checkout(directory), output)
            self.assertEqual(result.returncode, 0, result.stderr)
            with zipfile.ZipFile(output) as kit:
                kit.extractall(directory / "kit")
            command = Path(os.environ["SystemRoot"]) / "System32" / "cmd.exe"
            check = subprocess.run([command, "/d", "/c", r".\precheck.cmd"], cwd=directory / "kit",
                                   input=b"x\r\n", capture_output=True, timeout=30)
            self.assertEqual(check.returncode, 0)
            self.assertEqual(check.stderr, b"")
            line, prompt = check.stdout.splitlines()
            self.assertEqual(prompt, b"Press any key to close.")
            report = json.loads(line)
            self.assertEqual(set(report), {"x64", "nvidia", "gpus", "dpapi", "linkGbps"})
            self.assertIsInstance(report["x64"], bool)
            self.assertIn(report["dpapi"], ("ok", "unavailable"))
            self.assertIsInstance(report["gpus"], list)
            self.assertEqual(report["nvidia"], "ok" if report["gpus"] else "unavailable")
            for gpu in report["gpus"]:
                self.assertEqual(set(gpu), {"rtx4080super", "driver", "vramMiB"})
                self.assertIsInstance(gpu["rtx4080super"], bool)
                self.assertRegex(gpu["driver"], r"^[0-9]{1,4}\.[0-9]{1,4}$")
                self.assertIs(type(gpu["vramMiB"]), int)
            self.assertIsInstance(report["linkGbps"], list)
            for speed in report["linkGbps"]:
                self.assertIn(type(speed), (int, float))
                self.assertGreater(speed, 0)

    def test_minimal_windows_preflight_with_and_without_pywin32(self):
        for fault, dpapi in (("minimal", "missing"), ("dpapi-only", "ok")):
            with self.subTest(fault=fault):
                result = windows_probe(fault)
                self.assertEqual(result.returncode, 1, result.stderr)
                report = json.loads(result.stdout)
                self.assertTrue(report["windows"])
                self.assertEqual(report["dpapi"], dpapi)
                self.assertIn("torch==2.11.0", report["missing"])
                self.assertEqual(report["cuda"]["state"], "missing")

    def test_cli_detects_an_encoder_missing_the_large_profile_before_pairing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = checkout(Path(tmp))
            shutil.copyfile(ROOT / "deploy/device_client.py", root / "deploy/device_client.py")
            (root / "Semantic/encoder.py").write_text("MODELS = {}\ndef missing_packages(device): return []\n")
            result = windows_probe(directory=root / "deploy")
            self.assertEqual(result.returncode, 1, result.stderr)
            report = json.loads(result.stdout)
            self.assertFalse(report["ready"])
            self.assertIn("ZIP", " ".join(report["actions"]))

    def test_damaged_kit_missing_encoder_source_is_not_ready(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = checkout(Path(tmp))
            shutil.copyfile(ROOT / "deploy/device_client.py", root / "deploy/device_client.py")
            (root / "Semantic/embedding_gemma.py").unlink()
            result = windows_probe(directory=root / "deploy")
            self.assertEqual(result.returncode, 1, result.stderr)
            report = json.loads(result.stdout)
            self.assertFalse(report["ready"])
            self.assertIn("ZIP", " ".join(report["actions"]))

    def test_local_probe_fails_closed_with_actionable_redacted_diagnostics(self):
        for fault in ("platform", "python", "pywin32", "dpapi", "cpu", "unavailable", "driver", "memory"):
            with self.subTest(fault=fault):
                result = windows_probe(fault)
                self.assertEqual(result.returncode, 1, result.stderr)
                report = json.loads(result.stdout)
                self.assertFalse(report["ready"])
                self.assertTrue(report["actions"])
                self.assertNotIn("private", result.stdout + result.stderr)
                if fault == "pywin32":
                    self.assertIn("pywin32", report["missing"])
                if fault == "dpapi":
                    self.assertEqual(report["dpapi"], "failed")

    def test_unpacked_check_node_needs_only_the_large_runtime(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            output = directory / "worker.zip"
            result = build(checkout(directory), output)
            self.assertEqual(result.returncode, 0, result.stderr)
            kit = directory / "kit"
            with zipfile.ZipFile(output) as bundle:
                bundle.extractall(kit)
            result = windows_probe(directory=kit / "deploy")
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertTrue(report["ready"])
        self.assertEqual(report["dpapi"], "ok")
        self.assertEqual(report["profile"], "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1")
        self.assertEqual(report["dimensions"], 768)
        self.assertEqual(report["cuda"], dict(state="ok", runtime="12.8", capability="8.9", vramMiB=16384))
        self.assertNotIn("private", result.stdout + result.stderr)

    def test_export_is_reproducible_and_never_overwrites(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            root = checkout(directory)
            first = directory / "a.zip"
            second = directory / "b.zip"
            for output in (first, second):
                result = build(root, output)
                self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(first.read_bytes(), second.read_bytes())
            second.write_bytes(b"keep me")
            self.assertNotEqual(build(root, second).returncode, 0)
            self.assertEqual(second.read_bytes(), b"keep me")

    def test_missing_source_in_commit_cannot_be_replaced_from_worktree(self):
        for missing in ("Semantic/embedding_gemma.py", *POSE, FACE):
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as tmp:
                directory = Path(tmp)
                root = checkout(directory)
                fixture_git(root, "rm", "-q", "--cached", missing)
                fixture_git(root, "commit", "-qm", "missing")
                output = directory / "worker.zip"
                self.assertNotEqual(build(root, output).returncode, 0)
                self.assertFalse(output.exists())

    def test_unpacked_pose_options_resolve_local_modules_without_site_packages(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            output = directory / "worker.zip"
            result = build(checkout(directory), output)
            self.assertEqual(result.returncode, 0, result.stderr)
            kit = directory / "节点 kit"
            with zipfile.ZipFile(output) as bundle:
                bundle.extractall(kit)
            worker = kit / "deploy/windows_worker.py"
            python = [sys.executable, "-I", "-B", "-S"]
            help_text = subprocess.run([*python, worker, "--help"], cwd=directory, text=True,
                                       capture_output=True, timeout=10, check=True).stdout
            for option in ("--check-node", "--rtmpose", "--sam3d", "--gemma", "--face"):
                self.assertIn(option, help_text)
            # Let the worker set up its own search path. Compile the adapters without
            # executing them: sam_body imports NumPy, which the base interpreter lacks.
            probe = """
from importlib.util import find_spec
from pathlib import Path
import runpy, sys
runpy.run_path(sys.argv[1])
for name in ("rtmpose", "sam_body", "sam_surface", "detector"):
    spec = find_spec(name)
    if spec is None:
        raise SystemExit(f"missing module: {name}")
    spec.loader.get_code(name)
    print(Path(spec.origin).resolve().relative_to(Path(sys.argv[1]).resolve().parents[1]).as_posix())
"""
            modules = subprocess.run([*python, "-c", probe, worker], cwd=directory, text=True,
                                     capture_output=True, timeout=10)
            self.assertEqual(modules.returncode, 0, modules.stderr)
            self.assertEqual(modules.stdout.splitlines(), [*POSE, FACE])

    def test_check_node_reports_missing_wheels_offline_in_unpacked_kit(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            output = directory / "worker.zip"
            result = build(checkout(directory), output)
            self.assertEqual(result.returncode, 0, result.stderr)
            with zipfile.ZipFile(output) as bundle:
                bundle.extractall(directory / "kit")
            worker = directory / "kit/deploy/windows_worker.py"
            env = dict(os.environ, HOME=tmp, LOCALAPPDATA=tmp, USERPROFILE=tmp)
            check = subprocess.run([sys.executable, "-I", "-B", "-S", worker, "--check-node"],
                                   cwd=directory, env=env, text=True, capture_output=True, timeout=10)
            self.assertEqual(check.returncode, 1, check.stderr)
            report = json.loads(check.stdout)
            self.assertFalse(report["ready"])
            self.assertEqual(report["profile"], "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1")
            self.assertEqual(report["dimensions"], 768)
            self.assertIn("torch==2.11.0", report["missing"])
            self.assertTrue(report["actions"])
            self.assertNotIn(tmp, check.stdout + check.stderr)
            self.assertFalse((directory / ".luma").exists())
            if sys.platform != "win32":
                self.assertFalse(report["windows"])
                self.assertEqual(report["dpapi"], "unsupported")
                self.assertEqual(report["cuda"]["state"], "unsupported")

    def test_ships_only_committed_worker_and_offline_instructions(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            root = checkout(directory)
            output = directory / "worker.zip"
            result = build(root, output)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), hashlib.sha256(output.read_bytes()).hexdigest())
            with zipfile.ZipFile(output) as bundle:
                files = [*SOURCES, "README.md", "requirements-windows.txt", "requirements-windows-gemma.txt", "precheck.cmd"]
                gemma = bundle.read("requirements-windows-gemma.txt").decode().splitlines()
                self.assertIn("torch==2.11.0+cu128", gemma)
                self.assertIn("torchvision==0.26.0+cu128", gemma)
                self.assertIn("transformers==5.27.1", gemma)
                self.assertNotIn("transformers==4.57.6", gemma)
                self.assertCountEqual(bundle.namelist(), [*files, "manifest.json"])
                manifest = json.loads(bundle.read("manifest.json"))
                self.assertEqual(manifest["commit"], subprocess.check_output(
                    ["git", "-C", root, "rev-parse", "HEAD"], text=True).strip())
                hashes = manifest["sha256"]
                self.assertEqual(hashes, {name: hashlib.sha256(bundle.read(name)).hexdigest() for name in files})
                readme = bundle.read("README.md").decode("utf-8")
                self.assertIn(f"$entries.Count -ne {len(files)} -or", readme)
                for name in ("det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"):
                    self.assertIn(name, readme)
                    self.assertNotIn("Benchmarks/Faces/" + name, hashes)
                self.assertIn(r"face-v2\model", readme)
                self.assertIn("device=cuda", readme)
                self.assertIn("dimensions=512", readme)
                for name in SOURCES:
                    self.assertEqual(bundle.read(name), (ROOT / name).read_bytes())
                bundle.extractall(directory / "kit")
            worker = directory / "kit/deploy/windows_worker.py"
            check = subprocess.run([sys.executable, "-I", "-B", "-S", worker, "--check-runtime"],
                                   cwd=directory, text=True, capture_output=True, timeout=10)
            self.assertNotEqual(check.returncode, 0)
            pins = (directory / "kit/requirements-windows.txt").read_text().splitlines()
            self.assertIn("pywin32", pins)
            self.assertIn("torch==2.11.0+cu128", pins)
            self.assertNotIn("usearch", check.stderr)
            for pin in set(pins) - {"pywin32"}:
                self.assertIn(pin.removesuffix("+cu128"), check.stderr)
