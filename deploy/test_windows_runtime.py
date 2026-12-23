"""Exercise the offline builder using tiny substitutes for upstream archives."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile


DEPLOY = Path(__file__).resolve().parent


class WindowsRuntime(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.output = self.folder / "runtime.zip"
        self.script = self.folder / "build_windows_runtime.py"
        self.python = "python-3.11.9-embed-amd64.zip"
        self.pywin = "pywin32-312-cp311-cp311-win_amd64.whl"
        self.cuda = "torch-2.11.0+cu128-cp311-cp311-win_amd64.whl"
        self.sources = {
            self.python: {"python.exe": b"exe", "python311.zip": b"stdlib", "python311._pth": b".\n"},
            self.pywin: {"win32/win32crypt.pyd": b"dpapi", "pywin32_system32/pywintypes311.dll": b"dll"},
            self.cuda: {"torch/lib/torch_cuda.dll": b"cuda"},
        }

    def fixtures(self):
        shutil.copyfile(DEPLOY / self.script.name, self.script)
        pins = []
        for name, files in self.sources.items():
            path = self.folder / name
            with zipfile.ZipFile(path, "w") as archive:
                for entry, payload in files.items():
                    archive.writestr(entry, payload)
            base = ("https://www.python.org/ftp/python/3.11.9/" if name == self.python
                    else "https://files.pythonhosted.org/packages/")
            pins.append(dict(url=base + name,
                             bytes=path.stat().st_size, sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
        (self.folder / "windows-runtime.lock.json").write_text(json.dumps(pins))

    def build(self, *args):
        return subprocess.run([sys.executable, "-I", "-B", self.script, self.folder, self.output, *args],
                              text=True, capture_output=True, timeout=10)

    def test_dpapi_only_needs_no_cuda_download_or_system_install(self):
        self.fixtures()
        (self.folder / self.cuda).unlink()
        result = self.build("--dpapi-only")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), hashlib.sha256(self.output.read_bytes()).hexdigest())
        with zipfile.ZipFile(self.output) as runtime:
            self.assertEqual(runtime.read("python.exe"), b"exe")
            self.assertEqual(runtime.read("pywintypes311.dll"), b"dll")
            self.assertEqual(runtime.read("Lib/site-packages/win32/win32crypt.pyd"), b"dpapi")
            search = runtime.read("python311._pth").decode().splitlines()
            self.assertIn(r"Lib\site-packages\win32", search)
            self.assertNotIn("import site", search)
            self.assertFalse(any("torch" in name for name in runtime.namelist()))

    def test_changed_wheel_rejected_before_any_output(self):
        self.fixtures()
        wheel = self.folder / self.cuda
        wheel.write_bytes(wheel.read_bytes().replace(b"cuda", b"fake"))
        result = self.build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SHA-256", result.stderr)
        self.assertFalse(self.output.exists())

    def test_complete_runtime_can_be_verified_after_offline_extraction(self):
        self.fixtures()
        (self.folder / "unrelated.whl").write_bytes(b"untrusted")
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.output) as runtime:
            self.assertEqual(runtime.read("Lib/site-packages/torch/lib/torch_cuda.dll"), b"cuda")
            files = json.loads(runtime.read("runtime-manifest.json"))["files"]
            self.assertCountEqual([f["name"] for f in files] + ["runtime-manifest.json"], runtime.namelist())
            for entry in files:
                data = runtime.read(entry["name"])
                self.assertEqual(entry["bytes"], len(data))
                self.assertEqual(entry["sha256"], hashlib.sha256(data).hexdigest())
                self.assertNotIn("unrelated", entry["name"])

    def test_packaging_never_installs_helpers_or_startup_hooks(self):
        self.sources[self.pywin].update({"pywin32.pth": b"hook", "win32/pythonservice.exe": b"service",
                                         "pywin32-312.data/scripts/pywin32_postinstall.py": b"install"})
        self.sources[self.cuda]["torch/bin/protoc.exe"] = b"tool"
        self.fixtures()
        result = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(self.output) as runtime:
            self.assertEqual([n for n in runtime.namelist() if n.endswith((".exe", ".pth", "postinstall.py"))],
                             ["python.exe"])

    def test_zip_cannot_escape_or_replace_another_file_on_windows(self):
        for name in ("../../outside", r"..\outside", "C:/outside", "file:stream", "NUL", "trailing.",
                     "WIN32/WIN32CRYPT.PYD"):
            with self.subTest(name=name):
                self.sources[self.cuda] = {name: b"unsafe"}
                self.fixtures()
                self.assertNotEqual(self.build().returncode, 0)
                self.assertFalse(self.output.exists())

    def test_cache_cannot_substitute_a_link_to_another_copy(self):
        self.fixtures()
        wheel = self.folder / self.pywin
        original = self.folder / "other.whl"
        wheel.rename(original)
        wheel.symlink_to(original)
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_source_urls_cannot_name_files_outside_the_cache(self):
        self.fixtures()
        lock = self.folder / "windows-runtime.lock.json"
        pins = json.loads(lock.read_bytes())
        pins[1]["url"] = "https://files.pythonhosted.org/packages/..%2F" + self.pywin
        lock.write_text(json.dumps(pins))
        result = self.build()
        self.assertIn("invalid source", result.stderr)
        self.assertFalse(self.output.exists())

    def test_explicit_download_only_fetches_missing_validated_archives(self):
        self.fixtures()
        result = self.build("--download")
        self.assertEqual(result.returncode, 0, result.stderr)
        original = self.output.read_bytes()
        self.assertNotEqual(self.build().returncode, 0)
        self.assertEqual(self.output.read_bytes(), original)

    def test_only_the_embeddable_python_can_supply_the_launcher_and_search_path(self):
        names = ("python.exe", "sub/PYTHON.EXE", "python311._pth", "other._PTH", "sub/any._pth",
                 "sub/C:/other", "sub/../file.dll")
        for index, name in enumerate(names):
            with self.subTest(name=name):
                self.output = self.folder / f"test-{index}.zip"
                self.sources[self.cuda] = {name: b"untrusted"}
                self.fixtures()
                result = self.build()
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.output.exists())

    def test_python_named_wheel_is_not_an_interpreter_archive(self):
        self.sources["python-demo-py3-none-any.whl"] = {"python.exe": b"untrusted"}
        self.fixtures()
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_incomplete_embedded_distribution_cannot_be_published(self):
        self.sources[self.python].pop("python311._pth")
        self.fixtures()
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_unrelated_wheel_cannot_place_dll_beside_python(self):
        self.sources[self.cuda]["pywin32_system32/unexpected.dll"] = b"shadow"
        self.fixtures()
        self.assertNotEqual(self.build().returncode, 0)
        self.assertFalse(self.output.exists())
