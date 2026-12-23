import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).with_name("windows_semantic.py")
ROOT = SCRIPT.resolve().parents[2]


def invoke(script, *args):
    return subprocess.run([sys.executable, "-I", "-B", script, *args], capture_output=True,
                          timeout=15, text=True)


class WindowsSemantic(unittest.TestCase):
    def test_portable_script_contains_only_the_measured_code_and_refuses_overwrite(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "test.pyz"
            result = invoke(SCRIPT, "--bundle", bundle)
            self.assertEqual(result.returncode, 0, result.stderr)
            import hashlib
            self.assertEqual(json.loads(result.stdout)["sha256"], hashlib.sha256(bundle.read_bytes()).hexdigest())
            with zipfile.ZipFile(bundle) as package:
                expected = ["deploy/device_client.py", "deploy/windows_worker.py", "Semantic/encoder.py",
                            "Benchmarks/Search/semantic.py", "Benchmarks/Search/vectors.py"]
                self.assertCountEqual(package.namelist(), ["__main__.py", *expected])
                for name in expected:
                    self.assertEqual(package.read(name), (ROOT / name).read_bytes())
            original = bundle.read_bytes()
            self.assertNotEqual(invoke(SCRIPT, "--bundle", bundle).returncode, 0)
            self.assertEqual(bundle.read_bytes(), original)

    def test_portable_script_refuses_other_hosts_and_image_arguments_without_echoing_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / "test.pyz"
            self.assertEqual(invoke(SCRIPT, "--bundle", bundle).returncode, 0)
            cases = [("--model", "secret-path", "private.jpg"), ("--bundle", "secret-path")]
            if sys.platform != "win32":
                cases.append(("--model", "secret-path"))
            for args in cases:
                with self.subTest(args=args):
                    result = invoke(bundle, *args)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stderr, "")
                    self.assertFalse(json.loads(result.stdout)["ok"])
                    self.assertNotIn("secret-path", result.stdout)

    def test_serial_measurement_includes_the_slowest_image_and_counts_real_output_bytes(self):
        from windows_semantic import measure
        clock = [0]

        def decode(payload):
            clock[0] += int(payload) * 1_000_000
            return int(payload)

        def encode(image):
            clock[0] += 1_000_000
            return unit_vector(image)

        result = measure([str(i).encode() for i in range(1, 21)], decode, encode,
                         lambda: None, lambda: clock[0])
        self.assertTrue(result["ok"])
        self.assertEqual(result["images"], 20)
        self.assertEqual(result["vectorBytes"], 81_920)
        self.assertEqual(result["jpegBytes"], 31)
        self.assertEqual(result["distinctVectors"], 20)
        self.assertEqual(result["decode"]["seconds"], .21)
        self.assertEqual(result["encode"]["seconds"], .02)
        self.assertEqual(result["serial"]["p95Ms"], 20)
        self.assertEqual(result["serial"]["maxMs"], 21)
        self.assertEqual(result["wallSeconds"], .23)
        self.assertAlmostEqual(result["imagesPerSecond"], 86.957, places=3)

    def test_rejects_missing_nonfinite_unnormalized_and_replayed_vectors(self):
        from windows_semantic import measure
        invalid = [None, bytes(3), unit_vector(2)[:3072], bytes(4096), b"\x00\x00\xc0\x7f" + bytes(4092),
                   unit_vector(1)]
        for vector in invalid:
            with self.subTest(length=len(vector) if vector else None):
                result = measure([b"A", b"B", b"C"], bytes,
                                 lambda image: unit_vector(1) if image == b"A" else vector,
                                 lambda: None)
                self.assertFalse(result["ok"])
                self.assertEqual(result["failed"], 1)
                self.assertEqual(result["images"], 1)
                self.assertEqual(result["unattempted"], 1)
                self.assertNotIn("imagesPerSecond", result)

    def test_fixture_is_unique_and_exercises_rotation_and_worker_resize(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow is optional on the build host")
        import io
        from windows_semantic import synthetic_jpegs
        images = synthetic_jpegs()
        self.assertEqual(len(images), 1000)
        self.assertEqual(len(set(images)), 1000)
        for index in (0, 1):
            with Image.open(io.BytesIO(images[index])) as image:
                self.assertEqual(image.format, "JPEG")
                self.assertEqual(image.size, (3072, 1536) if index == 0 else (1280, 832))
                self.assertEqual(image.getexif()[274], 1 if index == 0 else 6)

    def test_game_signal_and_deadline_interrupt_even_a_stalled_child(self):
        from windows_semantic import Refused, supervise
        import os

        def game_signal():
            raise Refused("game")

        stalled = [sys.executable, "-IB", "-c", "import time; time.sleep(10)"]
        for reason, check in [("game", game_signal), ("timeout", lambda: None)]:
            with self.subTest(reason=reason), self.assertRaisesRegex(Refused, reason):
                supervise(stalled, os.environ.copy(), check, .1)

    def test_worker_returns_only_its_report_and_exits_with_its_status(self):
        import os
        from windows_semantic import Refused, supervise

        def run(code):
            cmd = [sys.executable, "-IB", "-c", code]
            return supervise(cmd, os.environ.copy(), lambda: None, 5)

        self.assertEqual(run("print('{\"ok\":true}')"), {"ok": True})
        self.assertEqual(run("print('{\"ok\":false}'); raise SystemExit(1)"), {"ok": False})
        with self.assertRaises(Refused):
            run("print('{\"ok\":true}'); raise SystemExit(1)")

    def test_bundle_uses_the_production_decoder_and_rejects_unverified_weights(self):
        try:
            import PIL
        except ImportError:
            self.skipTest("Pillow is optional on the build host")
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            bundle = folder / "test.pyz"
            self.assertEqual(invoke(SCRIPT, "--bundle", bundle).returncode, 0)
            model = folder / "model-large256"
            model.mkdir()
            (model / "model.safetensors").write_bytes(b"wrong-model")
            script = """
from pathlib import Path
import runpy, sys
benchmark = runpy.run_path(sys.argv[1])
sources = benchmark["extract_sources"](Path(sys.argv[1]), Path(sys.argv[2]).parent)
worker, encoder = benchmark["production"](sources)
assert Path(worker.__file__) == sources / "deploy" / "windows_worker.py"
assert Path(encoder.__file__) == sources / "Semantic" / "encoder.py"
assert worker.PROFILE == "semantic/Siglip2-787800c8-sRGB2560-v1"
assert worker.MODEL_ID == encoder.LARGE_256
from io import BytesIO
from PIL import Image
with BytesIO() as out:
    Image.new("RGB", (3200,1600)).save(out, format="JPEG")
    assert worker.decode(out.getvalue()).size == (2560,1280)
try:
    encoder.load(Path(sys.argv[2]), "cuda", profile=worker.MODEL_ID)
except ValueError as error:
    assert "SHA-256 mismatch" in str(error)
    assert "torch" not in sys.modules
else:
    raise AssertionError("invalid weights accepted")
"""
            child = invoke("-c", script, bundle, model)
            self.assertEqual(child.returncode, 0, child.stderr)

    def test_offline_worker_excludes_user_caches_credentials_writes_and_sockets(self):
        import os
        from windows_semantic import isolated_environment, supervise
        with tempfile.TemporaryDirectory() as directory:
            private = Path(directory) / "scratch"
            private.mkdir()
            env = isolated_environment(private)
            self.assertTrue({"HOME", "TMP", "HF_HOME", "USERPROFILE", "TORCH_HOME"}
                            <= {k for k, v in env.items() if v == str(private)})
            self.assertNotIn("HF_TOKEN", env)
            probe = """
from pathlib import Path
import runpy, sys
benchmark = runpy.run_path(sys.argv[1])
benchmark["offline"](Path(sys.argv[2]))
temp = Path(sys.argv[2]) / "test"
temp.write_bytes(b"private")
temp.unlink()
try:
    (Path(sys.argv[2]).parent / "outside").open("xb").close()
except PermissionError:
    pass
else:
    raise AssertionError("write outside scratch")
try:
    sys.audit("socket.connect", None, ("127.0.0.1", 1))
except PermissionError:
    pass
else:
    raise AssertionError("socket accepted")
print('{"ok":true}')
"""
            cmd = [sys.executable, "-IB", "-c", probe, SCRIPT, private]
            self.assertTrue(supervise(cmd, env, lambda: None, 5)["ok"])
            self.assertEqual(list(private.iterdir()), [])

    def test_local_model_guard_refuses_files_linked_outside_the_six_file_directory(self):
        import os
        from windows_semantic import Refused, verify_folder
        with tempfile.TemporaryDirectory() as directory:
            parent = Path(directory)
            model = parent / "model-large256"
            model.mkdir()
            names = {"file%d" % index for index in range(6)}
            for name in names:
                (model / name).write_bytes(b"fixture")
            self.assertEqual(verify_folder(model, names), 42)
            (model / "extra").write_bytes(b"other")
            with self.assertRaises(Refused):
                verify_folder(model, names)
            (model / "extra").unlink()
            original = model / "file1"
            external = parent / "external"
            original.rename(external)
            os.link(external, original)
            with self.assertRaises(Refused):
                verify_folder(model, names)
            if os.name != "nt":
                original.unlink()
                original.symlink_to(external)
                with self.assertRaises(Refused):
                    verify_folder(model, names)

    def test_guard_stops_on_unknown_game_state_or_existing_benchmark(self):
        from windows_semantic import Refused, require_idle

        require_idle(False, 0, 5)
        for values, reason in [((True, 0, 5), "already-running"),
                               ((False, 1, 5), "game-query"),
                               ((False, 0, 3), "game-active")]:
            with self.subTest(values=values), self.assertRaisesRegex(Refused, reason):
                require_idle(*values)

    def test_refuses_fallback_devices_and_wrong_runtime_versions(self):
        from types import SimpleNamespace as NS
        from windows_semantic import Refused, verify_gpu
        target = "NVIDIA GeForce RTX 4080 SUPER"
        runtime = NS(__version__="2.11.0+cu128", version=NS(cuda="12.8"),
                     cuda=NS(is_available=lambda: True, get_device_name=lambda index: target))
        verify_gpu(runtime)
        runtime.cuda.get_device_name = lambda index: "other GPU"
        with self.assertRaises(Refused):
            verify_gpu(runtime)
        runtime.cuda.get_device_name = lambda index: target
        runtime.__version__ = "2.11.0+cpu"
        with self.assertRaises(Refused):
            verify_gpu(runtime)

    def test_launcher_passes_only_one_fixed_model_and_cleans_the_private_home(self):
        from windows_semantic import launch, Refused
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            script = root / "test.py"
            script.write_text("""
import json, os, sys
from pathlib import Path
home = Path(os.environ["HOME"])
assert home.parent == Path(__file__).parent
assert "HF_HUB_OFFLINE" in os.environ and "HF_TOKEN" not in os.environ
assert sys.argv[1:] == ["--measure", str(Path(__file__).parent / "model-large256")]
(home / "cache").write_bytes(b"temporary")
print(json.dumps({"ok": True}))
""")
            result = launch(script, root / "model-large256", lambda: None)
            self.assertTrue(result["ok"])
            self.assertEqual(list(root.iterdir()), [script])
            script.write_text("raise SystemExit(1)")
            with self.assertRaises(Refused):
                launch(script, root / "model-large256", lambda: None)
            self.assertEqual(list(root.iterdir()), [script])

    def test_launch_refuses_redirected_launchers_and_model_directories(self):
        from windows_semantic import Refused, verify_layout
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / "runtime").mkdir()
            (root / "model-large256").mkdir()
            exe = root / "runtime" / "python.exe"
            exe.write_bytes(b"synthetic")
            archive = root / "test.pyz"
            archive.write_bytes(b"synthetic")
            verify_layout(archive, root / "model-large256", exe, lambda _: True)
            (root / "model").mkdir()
            with self.assertRaises(Refused):
                verify_layout(archive, root / "model", exe, lambda _: True)
            with self.assertRaises(Refused):
                verify_layout(archive, root / "model-large256", exe, lambda _: False)
            with self.assertRaises(Refused):
                verify_layout(archive, root / "runtime", exe, lambda _: True)
            with self.assertRaises(Refused):
                verify_layout(archive, root / "model-large256", archive, lambda _: True)

    def test_windows_dependency_can_resolve_a_synthetic_username_without_posix_pwd(self):
        from windows_semantic import isolated_environment
        with tempfile.TemporaryDirectory() as directory:
            probe = """
import getpass, sys
sys.modules["pwd"] = None
assert getpass.getuser() == "LumaOfflineQA"
"""
            result = subprocess.run([sys.executable, "-IB", "-c", probe], timeout=5,
                                    env=isolated_environment(directory), capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_diagnostic_preserves_known_module_and_stage_but_never_exception_text(self):
        from windows_semantic import diagnostic
        for missing, expected in (("pwd", "pwd"), ("private_input.album", "other")):
            try:
                try:
                    code = compile('raise ModuleNotFoundError("secret-message", name=missing)',
                                   "secret-directory/getpass.py", "exec")
                    exec(code, {"missing": missing})
                except ModuleNotFoundError as cause:
                    raise RuntimeError("secret-from-library") from cause
            except RuntimeError as error:
                report = diagnostic(error, "load")
            self.assertEqual(report["error"], "RuntimeError")
            self.assertEqual(report["stage"], "load")
            self.assertEqual(report["missing"], expected)
            self.assertIn(["getpass.py", 1], report["frames"])
            self.assertNotIn("secret", json.dumps(report))
            self.assertNotIn("private_input", json.dumps(report))


def unit_vector(position):
    return bytes(position * 4) + b"\x00\x00\x80\x3f" + bytes(4092 - position * 4)
