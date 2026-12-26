"""从本地 Git HEAD 导出 Luma 2 附加组件。"""
import argparse
import base64
import gzip
import hashlib
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from build_windows_desktop import bundle as desktop_bundle
from build_windows_worker import bundle as windows_bundle, git, snapshot

RESOURCES = ("Semantic/encoder.py", "Semantic/embedding_gemma.py")
GEMMA = ("Semantic/embedding_gemma.py", "Semantic/requirements-gemma560.txt")
SERVER = """
    .dockerignore Dockerfile Dockerfile.archives Dockerfile.restore Dockerfile.web Dockerfile.gemma
    compose.yaml standalone.yaml web.yaml surface.yaml gemma.yaml Caddyfile env.example init.sh restore.sh
    path_disk.py path_plan.py path_tasks.py
    ai_paths.py analysis_admin.py archives.py comparison.py device_client.py devices.py backup_verify.py gallery.py ingest.py renditions.py
    job_input.py job_results.py jobs.py dispatch_jobs.py face_groups.py face_regroup.py face_history.py rated_jobs.py mirror.py people.py photo_sets.py poses.py protection.py query_cpu.py ratings.py
    restore.py retrieval.py scheduler.py server.py surface.py surface_store.py views.py webapp.py
    unraid/render.py unraid/bootstrap.sh unraid/admin.py
""".split()
WEB = """
    index.html login.html certificate.html luma.png pose.html luma.css pose.css analysis.js batch.js compare.js conditions.js filters.js
    gallery.js gestures.js live.js offline.js people.js pose-export.js pose-female.js pose-model.js pose.js
    paths.js ratings.js scene.js settings.js views.js face-groups.js face-groups.css
""".split()


def write(root, name, data):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb") as stream:
        stream.write(data)


def checksums(files):
    return "".join(f"{hashlib.sha256(files[name]).hexdigest()}  {name}\n" for name in sorted(files)).encode()


def server_bundle(revision, scratch):
    names = ["deploy/" + name for name in SERVER] + ["deploy/web/" + name for name in WEB]
    files = snapshot(revision, [*names, *GEMMA, "deploy/luma2/UNRAID.md"])
    if b"const bundledMannequin = false;" not in files["deploy/web/compare.js"].splitlines():
        raise ValueError("Web 比较页必须使用独立的白模资源")
    if "LUMA_POSE_MESH" in os.environ or "LUMA_POSE_MHR" in os.environ:
        script, model = "deploy/pack_pose.py", "deploy/web/pose-female.js"
        inputs = [script]
        if "LUMA_POSE_MHR" in os.environ:
            inputs.append("deploy/luma2/MHR-LICENSE.txt")
        for name, data in snapshot(revision, inputs).items():
            write(scratch, name, data)
        write(scratch, model, files[model])
        command = [sys.executable, "-I", "-S", "-B", script]
        packed = subprocess.run([*command, os.environ.get("LUMA_POSE_MESH", "")],
                                cwd=scratch, capture_output=True)
        if packed.returncode:
            raise ValueError("私有白模校验失败，已停止导出")
        files[model] = packed.stdout
        if "LUMA_POSE_MHR" in os.environ:
            for page in ("deploy/web/index.html", "deploy/web/pose.html"):
                files[page] = subprocess.run([*command, "--require-sam", "-"], cwd=scratch, check=True,
                                             input=files[page], stdout=subprocess.PIPE).stdout
    # The exported guide lives at the archive root.
    files["README.md"] = files.pop("deploy/luma2/UNRAID.md").replace(b"](../../Semantic/", b"](Semantic/")
    files["REVISION"] = (revision + "\n").encode()
    files["SHA256SUMS"] = checksums(files)
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in sorted(files.items()):
            item = tarfile.TarInfo(name)
            # Caddy and the PostgreSQL initializer read bind mounts as non-root.
            item.mode = 0o644
            item.size = len(data)
            archive.addfile(item, io.BytesIO(data))
    return gzip.compress(buffer.getvalue(), mtime=0)


def mac_worker(revision, scratch, out):
    swift = ["deploy/worker.swift", "deploy/WorkerLoop.swift", "deploy/PoseWorker.swift"]
    for name in git("ls-tree", "-rz", "--name-only", revision, "--", "Sources").split(b"\0"):
        if re.fullmatch(rb"Sources/[A-Za-z0-9_]+\.swift", name) and name != b"Sources/main.swift":
            swift.append(name.decode("ascii"))
    for name, data in snapshot(revision, swift).items():
        write(scratch, name, data)
    hashes = []
    for name, data in snapshot(revision, RESOURCES).items():
        write(out / "Resources", name, data)
        digest = base64.b64encode(hashlib.sha256(data).digest()).decode("ascii")
        hashes.append(f'"{name}": ({len(data)}, "{digest}")')
    for path in [*(out / "Resources").rglob("*"), out / "Resources"]:
        path.chmod(0o555 if path.is_dir() else 0o444)
    write(scratch, "Hashes.swift", ("let workerResources = [" + ",\n".join(hashes) + "]\n").encode())
    binary = out / "luma-worker"
    home = scratch / "home"
    home.mkdir()
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(scratch) + "/",
               CLANG_MODULE_CACHE_PATH=str(scratch / "cache"), SWIFT_MODULECACHE_PATH=str(scratch / "cache"))
    subprocess.run(["swiftc", "-j2", "-swift-version", "5", "-target", "arm64-apple-macosx14.0",
                    "-D", "LUMA2", "-D", "LUMA_PACKAGED_WORKER", "-O", "-whole-module-optimization",
                    *swift, "Hashes.swift", "-o", binary], cwd=scratch, env=env, check=True)
    subprocess.run(["codesign", "--sign", "-", "--timestamp=none", binary], check=True, env=env)
    subprocess.run(["codesign", "--verify", "--strict", binary], check=True, env=env)


def require_empty(out):
    if out.is_symlink() or out.exists() and (not out.is_dir() or any(out.iterdir())):
        raise ValueError("请选择全新或空的输出目录，已有内容保持不变")


def export(destination):
    out = destination.parent.resolve() / destination.name
    if (destination.name in ("", "..")
            or any(part.lower() in ("applications", ".git") or part.lower().endswith((".app", ".lrplugin"))
                   for part in out.parts) or "/lightroom/modules/" in str(out).lower() + "/"):
        raise ValueError("请在应用、插件与 Git 管理目录之外选择输出位置")
    require_empty(out)
    revision = git("rev-parse", "--verify", "HEAD^{commit}").decode("ascii").strip()
    out.parent.mkdir(parents=True, exist_ok=True)
    # Keep compiler intermediates private. Publish all components in one rename
    # on the destination filesystem, which also refuses a newly nonempty target.
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, tempfile.TemporaryDirectory(dir=out.parent) as stage:
        kit = Path(stage) / "kit"
        write(kit, "unraid-server-web.tar.gz", server_bundle(revision, Path(tmp)))
        write(kit, "windows-worker.zip", windows_bundle(revision))
        write(kit, "windows-desktop.zip", desktop_bundle(revision))
        mac_worker(revision, Path(tmp), kit / "MacWorker")
        write(kit, "REVISION", (revision + "\n").encode())
        guide = "deploy/luma2/ADDONS.md"
        write(kit, "README.md", snapshot(revision, [guide])[guide])
        files = ["README.md", "REVISION", "windows-worker.zip", "windows-desktop.zip",
                 "unraid-server-web.tar.gz", "MacWorker/luma-worker"]
        files.extend("MacWorker/Resources/" + name for name in RESOURCES)
        manifest = checksums({name: (kit / name).read_bytes() for name in files})
        write(kit, "SHA256SUMS", manifest)
        require_empty(out)
        kit.rename(out)
        print(hashlib.sha256(manifest).hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        export(args.output)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
