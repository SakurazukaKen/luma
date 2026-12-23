"""Requirements for serving the isolated JPEG preview on the small NAS image."""
import subprocess
import sys
import unittest
from pathlib import Path


class Preview(unittest.TestCase):
    def test_preview_bundle_ships_login_assets_but_rejects_unrelated_images(self):
        import shutil
        import tarfile
        import tempfile
        source = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            deploy = root / "deploy"
            deploy.mkdir()
            for file in [*source.glob("*.py"), source / "Caddyfile", source / "preview.sh"]:
                shutil.copyfile(file, deploy / file.name)
            shutil.copytree(source / "web", deploy / "web")

            def git(*args):
                return subprocess.check_output(["git", "-c", "user.name=test", "-c",
                                                "user.email=test@example.invalid", "-c",
                                                "core.hooksPath=/dev/null", *args], cwd=deploy)

            demo = root / "demo"
            demo.mkdir()
            (demo / "example.jpg").write_bytes(b"\xff\xd8synthetic\xff\xd9")
            output = root / "source.tgz"

            def bundle():
                git("add", "-f", ".")
                git("commit", "-qm", "fixture")
                return subprocess.run([sys.executable, "-B", "preview_bundle.py",
                                       git("rev-parse", "HEAD").strip(), demo, output],
                                      cwd=deploy, capture_output=True, text=True)

            git("init", "-q", root)
            git("config", "commit.gpgsign", "false")
            (root / ".git" / "info" / "exclude").write_text("/demo/\n/source.tgz\n")
            result = bundle()
            self.assertEqual(result.returncode, 0, result.stderr)
            with tarfile.open(output) as archive:
                for name in ["login.html", "certificate.html", "luma.png"]:
                    self.assertEqual(archive.extractfile("code/web/" + name).read(), (source / "web" / name).read_bytes())
            output.unlink()
            (deploy / "web/private.png").write_bytes(b"example")
            result = bundle()
            self.assertIn("Unexpected Web asset", result.stderr)
            self.assertFalse(output.exists())

    def test_show_jpeg_without_optional_heif_codec(self):
        # First request in a clean process, as in the Alpine preview image.
        subprocess.run([sys.executable, "-B", "-c", """
import io, sys
sys.modules["pillow_heif"] = None
from PIL import Image
from gallery import jpeg

source = io.BytesIO()
Image.new("RGB", (960, 480)).save(source, "JPEG")
source.seek(0)
thumbnail = Image.open(io.BytesIO(jpeg(source, "jpg", "thumb")))
assert thumbnail.format == "JPEG" and thumbnail.size == (480, 240)
thumbnail.load()
"""], cwd=Path(__file__).parent, check=True)

    def test_preview_bundle_never_overwrites_or_traverses_demo_links(self):
        import tempfile
        with tempfile.TemporaryDirectory() as stage:
            folder = Path(stage)
            demo, output = folder / "demo", folder / "source.tgz"
            demo.mkdir()
            (folder / "outside.jpg").write_bytes(b"\xff\xd8other\xff\xd9")
            (demo / "example.jpg").symlink_to(folder / "outside.jpg")
            def run():
                return subprocess.run([sys.executable, "-B", Path(__file__).with_name("preview_bundle.py"),
                                       "0" * 40, demo, output], capture_output=True, text=True)
            result = run()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("regular JPEG", result.stderr)
            self.assertFalse(output.exists())
            output.write_bytes(b"preserve")
            result = run()
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("exists", result.stderr)
            self.assertEqual(output.read_bytes(), b"preserve")

    def test_preview_host_refuses_installation_outside_private_pool(self):
        import tempfile
        script = Path(__file__).with_name("preview.sh").resolve()
        with tempfile.TemporaryDirectory() as stage:
            for action in ("install", "start", "stop", "status"):
                result = subprocess.run(["bash", script, action], cwd=stage, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("private Unraid", result.stderr)
                self.assertEqual(list(Path(stage).iterdir()), [])

    def test_bundle_requires_exact_git_revision(self):
        import tempfile
        with tempfile.TemporaryDirectory() as stage:
            folder = Path(stage)
            demo, output = folder / "demo", folder / "source.tgz"
            demo.mkdir()
            (demo / "example.jpg").write_bytes(b"\xff\xd8synthetic\xff\xd9")
            result = subprocess.run([sys.executable, "-B", Path(__file__).with_name("preview_bundle.py"),
                                     "0" * 40, demo, output], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("pinned revision", result.stderr)
            self.assertFalse(output.exists())
