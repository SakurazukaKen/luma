"""Exercise the shipping CLI on an isolated Git fixture. Never pair a worker."""
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from contextlib import contextmanager
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[2]
BUILDER = "deploy/luma2/addons.py"
RESOURCES = ("Semantic/encoder.py", "Semantic/embedding_gemma.py")
GEMMA = "Semantic/embedding_gemma.py"
WINDOWS_POSE = ("Semantic/rtmpose.py", "Semantic/sam_body.py", "Semantic/sam_surface.py")
WINDOWS_FACE = "Benchmarks/Faces/detector.py"
DESKTOP = ("deploy/nv_tray.py", "deploy/nv_engine.py", "deploy/nv_web.py",
           "deploy/nv/index.html", "deploy/nv/app.js", "deploy/nv/style.css")


def local_env():
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("GIT_") and key not in ("LUMA_POSE_MESH", "LUMA_POSE_MHR")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    return env


def git(directory, *args):
    return subprocess.check_output(
        ["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid",
         "-c", "core.hooksPath=" + os.devnull, *args], env=local_env(), cwd=directory)


def server_inputs():
    # Independently follow the Dockerfiles and Web tree so changes to Compose
    # dependencies must be reflected in the explicit shipping list.
    files = set(git(ROOT, "ls-files", "deploy/*.yaml", "deploy/Dockerfile*", "deploy/web/*").decode().splitlines())
    for dockerfile in [name for name in files if name.startswith("deploy/Dockerfile")]:
        for line in (ROOT / dockerfile).read_text().splitlines():
            if line.startswith("COPY "):
                parts = line.split()[1:-1]
                if parts[0] == "--from=search":
                    files.update("Benchmarks/Search/" + name for name in parts[1:])
                elif parts[0] == "--from=semantic":
                    files.update("Semantic/" + name for name in parts[1:])
                else:
                    files.update("deploy/" + name for name in parts if name != "web/")
    return files | {GEMMA, "Semantic/requirements-gemma560.txt",
                    "deploy/Caddyfile", "deploy/init.sh", "deploy/.dockerignore", "deploy/env.example",
                    "deploy/unraid/render.py", "deploy/unraid/bootstrap.sh", "deploy/unraid/admin.py"}


def fixture(root, *, worker=False):
    root.mkdir()
    git(root, "init", "-q")
    sources = ["deploy/build_windows_worker.py", BUILDER, "deploy/windows_worker.py", "deploy/device_client.py",
               "deploy/WINDOWS_WORKER.md", "deploy/precheck.cmd", "deploy/requirements-windows.txt",
               "deploy/build_windows_desktop.py", "deploy/WINDOWS_DESKTOP.md", "Luma.icns", *DESKTOP,
               "deploy/luma2/UNRAID.md", "deploy/luma2/ADDONS.md", "deploy/luma2/MHR-LICENSE.txt",
               "deploy/pack_pose.py", *server_inputs()]
    if worker:
        sources.extend(git(ROOT, "ls-files", "Sources/*.swift").decode().splitlines())
        sources.extend(["deploy/worker.swift", "deploy/PoseWorker.swift", "deploy/WorkerLoop.swift"])
    for name in sources:
        target = root / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / name, target)
    if not worker:
        # Tiny Swift project for archive tests. Relocation tests compile the actual worker.
        (root / "deploy/worker.swift").write_text("@main enum Fixture { static func main() {} }")
        (root / "deploy/PoseWorker.swift").touch()
        (root / "deploy/WorkerLoop.swift").touch()
    for name in (*RESOURCES, *WINDOWS_POSE, WINDOWS_FACE, "deploy/requirements-windows-gemma.txt"):
        target = root / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("# synthetic " + name)
    (root / "deploy/.env").write_text("secret")
    (root / "deploy/identity.pem").write_text("private")
    (root / "deploy/web/private.js").write_text("private")
    (root / "deploy/test_server.py").write_text("private")
    (root / "deploy/photo.jpg").write_text("private")
    (root / "Benchmarks/Search").mkdir(parents=True, exist_ok=True)
    (root / "Benchmarks/Search/model.safetensors").write_text("private")
    git(root, "add", "-f", ".")
    git(root, "commit", "-qm", "fixture")
    (root / "deploy/device_client.py").write_text("checkout only")
    (root / "deploy/nv/app.js").write_text("checkout only")
    (root / "deploy/web/compare.js").write_text("checkout only")
    (root / "deploy/luma2/MHR-LICENSE.txt").write_text("checkout only")
    for name in (RESOURCES[0], *WINDOWS_POSE, WINDOWS_FACE, GEMMA):
        (root / name).write_text("checkout only")
    return git(root, "rev-parse", "HEAD").decode().strip()


def build(root, out, **env):
    return subprocess.run([sys.executable, "-I", "-S", "-B", root / BUILDER, out],
                          env=dict(local_env(), **env), cwd=root.parent, text=True, capture_output=True)


@contextmanager
def writable(path):
    mode = path.stat().st_mode
    path.chmod(mode | 0o200)
    try:
        yield
    finally:
        path.chmod(mode)


class DesktopRevision(unittest.TestCase):
    def test_desktop_bundle_keeps_the_selected_commit_after_head_moves(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            root = Path(tmp) / "source"
            revision = fixture(root)
            git(root, "commit", "-qam", "new desktop and worker")
            payload = subprocess.check_output([
                sys.executable, "-I", "-S", "-B", "-c",
                "import sys; sys.path.insert(0, 'deploy'); import build_windows_desktop as desktop; "
                "sys.stdout.buffer.write(desktop.bundle(sys.argv[1]))", revision,
            ], cwd=root, env=local_env())
            with zipfile.ZipFile(io.BytesIO(payload)) as kit:
                self.assertEqual(json.loads(kit.read("manifest.json"))["commit"], revision)
                for name in ("deploy/nv/app.js", "deploy/device_client.py", RESOURCES[0], GEMMA, *WINDOWS_POSE, WINDOWS_FACE):
                    self.assertEqual(kit.read(name), git(root, "show", revision + ":" + name))


@unittest.skipUnless("LUMA_TEST_LMF2" in os.environ, "requires the reviewed private LMF2 file")
class PoseAssets(unittest.TestCase):
    def pack(self, **env):
        return subprocess.run([sys.executable, "-I", "-S", "-B", ROOT / "deploy/pack_pose.py",
                               os.environ["LUMA_TEST_LMF2"]], env=dict(local_env(), **env), capture_output=True)

    def test_invalid_mhr_emits_neither_originals_nor_input_paths(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            altered = Path(tmp) / "altered.mhr"
            altered.write_bytes(b"LMR1" + bytes(811380 - 4))
            link = Path(tmp) / "link.mhr"
            link.symlink_to(os.environ.get("LUMA_TEST_EDITABLE_SAM", altered))
            for path in ("", "relative.mhr", tmp, str(altered), str(link), os.environ["LUMA_TEST_LMF2"]):
                result = self.pack(LUMA_POSE_MHR=path)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(len(result.stdout), 0)
                if path:
                    self.assertNotIn(os.fsencode(path), result.stderr)

    def test_originals_only_archive_preserves_the_original_script_and_entry_points(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            root, out = Path(tmp) / "source", Path(tmp) / "kit"
            revision = fixture(root)
            result = build(root, out, LUMA_POSE_MESH=os.environ["LUMA_TEST_LMF2"])
            self.assertEqual(result.returncode, 0, result.stderr)
            with tarfile.open(out / "unraid-server-web.tar.gz") as kit:
                script = kit.extractfile("deploy/web/pose-female.js").read()
                self.assertEqual(hashlib.sha256(script).hexdigest(),
                                 "7face6bfbdfee5984de8b3cfa7e1c34e8a1a89c697fd0a210faf7a01dbdbbece")
                for page in ("deploy/web/pose.html", "deploy/web/index.html"):
                    self.assertEqual(kit.extractfile(page).read(), git(root, "show", revision + ":" + page))

    @unittest.skipUnless("LUMA_TEST_EDITABLE_SAM" in os.environ, "requires the static MHR edit rig")
    def test_sam_extends_the_reviewed_originals_with_one_rig_and_its_license(self):
        originals = self.pack()
        self.assertEqual(originals.returncode, 0)
        self.assertEqual(hashlib.sha256(originals.stdout).hexdigest(),
                         "7face6bfbdfee5984de8b3cfa7e1c34e8a1a89c697fd0a210faf7a01dbdbbece")
        packed = self.pack(LUMA_POSE_MHR=os.environ["LUMA_TEST_EDITABLE_SAM"])
        self.assertEqual(packed.returncode, 0)
        self.assertTrue(packed.stdout.startswith(originals.stdout))
        extra = packed.stdout[len(originals.stdout):]
        literal = re.findall(rb'PoseFemale\.push\("([A-Za-z0-9+/=]+)"\);', extra)
        self.assertEqual(len(literal), 1)
        rig = base64.b64decode(literal[0], validate=True)
        self.assertEqual(rig[:4], b"LMR1")
        self.assertEqual(len(rig), 811380)
        self.assertEqual(hashlib.sha256(rig).hexdigest(),
                         "ef906c95dd2de66a4f7996d512471d1a7d01d4fe1535ae2d000bcaf87294724f")
        license_text = (ROOT / "deploy/luma2/MHR-LICENSE.txt").read_bytes()
        self.assertEqual(hashlib.sha256(license_text).hexdigest(),
                         "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30")
        self.assertTrue(all(text in extra for text in
                            (b"MHR v1.2.2", b"Meta Platforms", b"Modified by Luma", license_text)))

    @unittest.skipUnless("LUMA_TEST_EDITABLE_SAM" in os.environ, "requires the static MHR edit rig")
    def test_server_uses_the_same_sam_script_and_committed_license_without_new_requests(self):
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            root, out = Path(tmp) / "source", Path(tmp) / "kit"
            revision = fixture(root)
            result = build(root, out, LUMA_POSE_MESH=os.environ["LUMA_TEST_LMF2"],
                           LUMA_POSE_MHR=os.environ["LUMA_TEST_EDITABLE_SAM"])
            self.assertEqual(result.returncode, 0, result.stderr)
            with tarfile.open(out / "unraid-server-web.tar.gz") as kit:
                self.assertCountEqual(kit.getnames(), server_inputs() | {"README.md", "REVISION", "SHA256SUMS"})
                self.assertEqual(kit.extractfile("REVISION").read().decode().strip(), revision)
                script = "deploy/web/pose-female.js"
                digest = hashlib.sha256(kit.extractfile(script).read()).hexdigest()
                self.assertEqual(digest, "afc4f619d1abcb149ad633265abad4c9977f3cc24d2f0a4ed1961193539ece00")
                self.assertIn(f"{digest}  {script}", kit.extractfile("SHA256SUMS").read().decode().splitlines())
                for page in ("deploy/web/pose.html", "deploy/web/index.html"):
                    html = kit.extractfile(page).read()
                    self.assertEqual(html.count(b'<html lang="zh-CN" data-editable-sam="required">'), 1)
                    self.assertEqual(html.replace(b' data-editable-sam="required"', b""),
                                     git(root, "show", revision + ":" + page))


class Archives(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory(dir="/private/tmp")
        cls.addClassCleanup(scratch.cleanup)
        cls.base = Path(scratch.name)
        cls.root, cls.out = cls.base / "source", cls.base / "kit"
        cls.revision = fixture(cls.root)
        cls.out.mkdir()
        result = build(cls.root, cls.out)
        if result.returncode:
            raise AssertionError(result.stderr)
        cls.digest = result.stdout.strip()

    def test_outer_checksums_cover_exactly_the_transferable_files(self):
        files = {"REVISION", "README.md", "windows-worker.zip", "windows-desktop.zip",
                 "unraid-server-web.tar.gz", "MacWorker/luma-worker",
                 *["MacWorker/Resources/" + name for name in RESOURCES]}
        self.assertEqual({str(p.relative_to(self.out)) for p in self.out.rglob("*") if p.is_file()},
                         files | {"SHA256SUMS"})
        self.assertEqual((self.out / "REVISION").read_text().strip(), self.revision)
        manifest = self.out / "SHA256SUMS"
        self.assertEqual(self.digest, hashlib.sha256(manifest.read_bytes()).hexdigest())
        self.assertCountEqual([line[66:] for line in manifest.read_text().splitlines()], files)
        subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=self.out, check=True, capture_output=True)
        for name in files:
            data = (self.out / name).read_bytes()
            self.assertNotIn(str(self.base).encode(), data, name)
            self.assertNotIn(b"/Users/", data, name)

    def test_windows_archive_is_the_standalone_git_export(self):
        standalone = self.base / "worker.zip"
        subprocess.run([sys.executable, "-I", "-S", "-B", self.root / "deploy/build_windows_worker.py",
                        standalone], env=local_env(), check=True, capture_output=True)
        archive = self.out / "windows-worker.zip"
        self.assertEqual(archive.read_bytes(), standalone.read_bytes())
        with zipfile.ZipFile(archive) as kit:
            self.assertEqual(kit.read(RESOURCES[0]), b"# synthetic Semantic/encoder.py")

    def test_desktop_archive_matches_the_standalone_export_and_contains_the_same_cli(self):
        standalone = self.base / "desktop.zip"
        subprocess.run([sys.executable, "-I", "-S", "-B", self.root / "deploy/build_windows_desktop.py",
                        standalone], env=local_env(), check=True, capture_output=True)
        archive = self.out / "windows-desktop.zip"
        self.assertEqual(archive.read_bytes(), standalone.read_bytes())
        with zipfile.ZipFile(archive) as kit, zipfile.ZipFile(self.out / "windows-worker.zip") as cli:
            shared = {*RESOURCES, *WINDOWS_POSE, WINDOWS_FACE, GEMMA, "deploy/windows_worker.py", "deploy/device_client.py",
                      "precheck.cmd", "requirements-windows.txt", "requirements-windows-gemma.txt", "README.md"}
            files = shared | {*DESKTOP, "WINDOWS_DESKTOP.md", "Luma.ico"}
            self.assertCountEqual(cli.namelist(), shared | {"manifest.json"})
            self.assertCountEqual(kit.namelist(), files | {"manifest.json"})
            self.assertEqual(len(json.loads(cli.read("manifest.json"))["sha256"]), len(shared))
            manifest = json.loads(kit.read("manifest.json"))
            self.assertEqual(len(manifest["sha256"]), len(files))
            self.assertEqual(manifest["commit"], self.revision)
            self.assertEqual(manifest["sha256"], {
                name: hashlib.sha256(kit.read(name)).hexdigest() for name in files})
            for name in shared:
                self.assertEqual(kit.read(name), cli.read(name), name)

    def test_server_guide_explains_sam_fallback_and_resolves_local_links_offline(self):
        with tarfile.open(self.out / "unraid-server-web.tar.gz") as kit:
            guide = kit.extractfile("README.md").read().decode()
            self.assertIn("造型不可用，已保留原始 SAM", guide)
            for target in re.findall(r"\]\(([^)\s]+)", guide):
                link = urlsplit(target)
                if link.path and not link.scheme and not link.netloc:
                    self.assertIn(str(Path(link.path)), kit.getnames(), target)

    def test_offline_gemma_scripts_and_dependency_list_come_from_the_release_commit(self):
        with tarfile.open(self.out / "unraid-server-web.tar.gz") as kit:
            for name in (GEMMA, "Semantic/requirements-gemma560.txt", "deploy/query_cpu.py",
                         "deploy/gemma.yaml", "deploy/Dockerfile.gemma"):
                self.assertIn(name, kit.getnames())
                self.assertEqual(kit.extractfile(name).read(), git(self.root, "show", self.revision + ":" + name))

    def test_both_services_can_import_the_shared_surface_store_from_the_archive(self):
        with tarfile.open(self.out / "unraid-server-web.tar.gz") as kit:
            self.assertIn("deploy/surface_store.py", kit.getnames())
            self.assertIn(b"!surface_store.py", kit.extractfile("deploy/.dockerignore").read().splitlines())
            for dockerfile in ("deploy/Dockerfile", "deploy/Dockerfile.web"):
                copied = {name for line in kit.extractfile(dockerfile).read().splitlines()
                          if line.startswith(b"COPY ") for name in line.split()[1:-1]}
                self.assertIn(b"surface_store.py", copied, dockerfile)

    def test_device_service_modules_reach_the_docker_build_context(self):
        with tarfile.open(self.out / "unraid-server-web.tar.gz") as kit:
            rules = kit.extractfile("deploy/.dockerignore").read().splitlines()
            copied = {name for line in kit.extractfile("deploy/Dockerfile").read().splitlines()
                      if line.startswith(b"COPY ") for name in line.split()[1:-1]}
            self.assertIn(b"photo_sets.py", copied)
            for name in copied:
                self.assertIn("deploy/" + name.decode(), kit.getnames())
                self.assertIn(b"!" + name, rules)

    def test_server_contains_only_committed_compose_inputs_and_a_verifiable_manifest(self):
        with tarfile.open(self.out / "unraid-server-web.tar.gz") as kit:
            self.assertCountEqual(kit.getnames(), server_inputs() | {"SHA256SUMS", "README.md", "REVISION"})
            self.assertTrue(all(member.isfile() and member.mode == 0o644 for member in kit))
            self.assertEqual(kit.extractfile("REVISION").read().decode().strip(), self.revision)
            self.assertIn(b"const bundledMannequin = false;", kit.extractfile("deploy/web/compare.js").read())
            for name in server_inputs():
                self.assertEqual(kit.extractfile(name).read(), git(self.root, "show", "HEAD:" + name), name)
            target = self.base / "unraid"
            kit.extractall(target)
        subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=target, check=True, capture_output=True)


class Rejections(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir="/private/tmp")
        self.addCleanup(scratch.cleanup)
        self.base = Path(scratch.name)
        self.root = self.base / "source"
        fixture(self.root)

    def test_explicit_but_invalid_mesh_never_publishes_a_default_kit(self):
        mesh = self.base / "private.lumamesh"
        mesh.write_bytes(b"not a reviewed mesh")
        out = self.base / "kit"
        result = build(self.root, out, LUMA_POSE_MESH=str(mesh))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("白模", result.stderr)
        self.assertNotIn(str(mesh), result.stderr)
        self.assertFalse(out.exists())

    def test_mhr_without_originals_cannot_publish_a_generic_kit(self):
        out = self.base / "kit"
        result = build(self.root, out, LUMA_POSE_MHR=str(self.base / "editable.mhr"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("白模", result.stderr)
        self.assertNotIn(str(self.base), result.stderr)
        self.assertFalse(out.exists())

    def test_refuses_existing_contents_and_linked_destinations(self):
        existing = self.base / "existing"
        existing.mkdir()
        (existing / ".keep").write_text("unchanged")
        self.assertNotEqual(build(self.root, existing).returncode, 0)
        self.assertEqual(list(existing.iterdir()), [existing / ".keep"])
        self.assertEqual((existing / ".keep").read_text(), "unchanged")
        target = self.base / "empty"
        target.mkdir()
        link = self.base / "link"
        link.symlink_to(target)
        self.assertNotEqual(build(self.root, link).returncode, 0)
        self.assertEqual(list(target.iterdir()), [])

    def test_link_in_git_cannot_be_replaced_by_a_regular_file_from_the_checkout(self):
        path = self.root / "deploy/windows_worker.py"
        path.unlink()
        path.symlink_to("identity.pem")
        git(self.root, "add", "-f", str(path))
        git(self.root, "commit", "-qm", "linked worker")
        path.unlink()
        path.write_text("unsigned checkout")
        out = self.base / "kit"
        result = build(self.root, out)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(out.exists())


class MacWorker(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory(dir="/private/tmp")
        cls.addClassCleanup(scratch.cleanup)
        cls.base = Path(scratch.name)
        cls.root, cls.out = cls.base / "source", cls.base / "new kit"
        cls.revision = fixture(cls.root, worker=True)
        result = build(cls.root, cls.out)
        if result.returncode:
            raise AssertionError(result.stderr)
        cls.root.rename(cls.base / "old source")
        cls.moved = cls.base / "搬移后的节点"
        (cls.out / "MacWorker").rename(cls.moved)

    def verify(self):
        return subprocess.run([self.moved / "luma-worker", "verify-resources"],
                              cwd=self.base, text=True, capture_output=True)

    def test_signed_worker_survives_relocation_without_its_checkout(self):
        subprocess.run(["codesign", "--verify", "--strict", self.moved / "luma-worker"], check=True)
        binary = (self.moved / "luma-worker").read_bytes()
        self.assertNotIn(b"/Users/", binary)
        self.assertNotIn(str(self.base).encode(), binary)
        result = self.verify()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("local.sakura.Luma2.devices", result.stdout)
        for name in RESOURCES:
            self.assertEqual((self.moved / "Resources" / name).read_text(), "# synthetic " + name)

    def test_worker_only_trusts_the_exact_read_only_tree_beside_the_binary(self):
        resources = self.moved / "Resources"
        # Even an exact duplicate at the launch location is never a fallback.
        cwd = self.base / "Resources"
        shutil.copytree(resources, cwd)
        script = resources / RESOURCES[-1]
        saved = self.base / "saved.py"
        for name in [*RESOURCES, "Semantic", "."]:
            with self.subTest(writable=name), writable(resources / name):
                self.assertNotEqual(self.verify().returncode, 0)
        with writable(script.parent):
            script.rename(saved)
        try:
            self.assertNotEqual(self.verify().returncode, 0)
            with writable(script.parent):
                script.symlink_to(saved)
            self.assertNotEqual(self.verify().returncode, 0)
            with writable(script.parent):
                script.unlink()
                script.write_text("# changed")
                script.chmod(0o444)
            self.assertNotEqual(self.verify().returncode, 0)
        finally:
            with writable(script.parent):
                script.unlink(missing_ok=True)
                saved.rename(script)
        shadow = script.parent / "__pycache__"
        with writable(script.parent):
            shadow.mkdir()
        try:
            self.assertNotEqual(self.verify().returncode, 0)
        finally:
            with writable(script.parent):
                shadow.rmdir()


if __name__ == "__main__":
    unittest.main()
