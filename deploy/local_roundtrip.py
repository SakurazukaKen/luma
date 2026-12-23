"""Server-free Mac ↔ Lightroom acceptance. See deploy/README.md."""
import argparse
from contextlib import closing, nullcontext
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # Also works with the system Python's -ISB.
from roundtrip_catalog import Bridge, Catalog, LiveCatalog


def environment(root):
    (root / "tmp").mkdir()
    return dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(root), CFFIXED_USER_HOME=str(root),
                TMPDIR=str(root / "tmp") + "/", CLANG_MODULE_CACHE_PATH=str(root / "Modules"),
                SWIFT_MODULECACHE_PATH=str(root / "Modules"), VECLIB_MAXIMUM_THREADS="1")


def exercise(catalog, driver, live):
    root = catalog.root
    env = environment(root)

    def mac(phase, polls=None):
        catalog.check(ready=phase == "fixture")
        if phase != "fixture":
            check_files()
        command = [driver, phase, catalog.path, catalog.edition]
        if polls is None:
            subprocess.run(command, check=True, cwd=root, env=env, timeout=40)
            return
        count = 0
        with subprocess.Popen(command, cwd=root, env=env) as process:
            deadline = time.monotonic() + 40
            try:
                while process.poll() is None:
                    if time.monotonic() >= deadline:
                        raise TimeoutError(phase)
                    if catalog.poll():
                        count += 1
                    time.sleep(.03)
            finally:
                if process.poll() is None:
                    process.kill()
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, command)
        if count != polls:
            raise AssertionError(f"{phase}: expected {polls} plugin exchanges, got {count}")

    def check_files():
        # Keep the synthetic photo alone in its three-level directory, including sidecars.
        child = catalog.master
        while child.parent != root:
            if list(child.parent.iterdir()) != [child]:
                raise RuntimeError("测试原片目录有额外文件")
            child = child.parent
        if (root / "tmp").resolve(strict=True) != catalog.canonical / "tmp":
            raise RuntimeError("测试临时目录已更改")

    mac("fixture")
    catalog.check(ready=True)
    if live:
        print(f"仅限隔离测试账户。10 分钟内在 Lightroom Classic 完成两步。\n"
              f"1. 在 {root} 新建目录 test，确认路径为 {catalog.path}\n"
              f"2. 在增效工具管理器加载 {catalog.plugin}\n"
              "测试后先移除该插件并关闭测试目录，再清理本次临时文件。", flush=True)
    catalog.command("ready", 600 if live else 15)
    mac("import")
    identity, receipt = catalog.confirm_import()

    def verify(stars, action="read"):
        if catalog.command(action) != f"{identity} {stars} 5":
            raise AssertionError(f"expected master {stars}, virtual copy 5")

    mac("offline")
    verify(3)
    mac("wrong")
    verify(3)
    mac("recover", polls=1)
    verify(4)
    mac("manual", polls=1)
    verify(0)
    mac("off", polls=0)
    verify(0)
    mac("resume", polls=1)
    verify(2)
    verify(0, "clear")
    mac("receive", polls=1)
    verify(0, "done")
    catalog.check()
    check_files()
    if set(catalog.box.iterdir()) != {receipt, catalog.box / "preserve.job.result", catalog.box / "active"}:
        raise AssertionError("收件箱残留意外请求或回执")
    print(f"PASS · SDK {catalog.version}，主照片 0 星，虚拟副本 5 星，原片未改，收件箱无待处理请求")
    if live:
        print(f"本次回读保存在 {catalog.evidence}")


def run(live, bridge):
    if os.geteuid() == 0 or Path("/tmp").resolve(strict=True) != Path("/private/tmp"):
        raise RuntimeError("需要普通 macOS 账户和本机系统临时目录")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="luma38-build.", dir="/tmp") as build:
        build = Path(build)
        driver = build / "Mac"
        flags = ["-D", "LUMA2"] if bridge.edition == "Luma2" else []
        sources = sorted(p for p in (HERE.parent / "Sources").rglob("*.swift") if p.name != "main.swift")
        subprocess.run(["/bin/sh", HERE.parent / "Tests/build-isolated.sh", driver, *flags,
                        "-j1", "-whole-module-optimization", "-Onone", "-swift-version", "5",
                        *sources, HERE / "test_local_roundtrip.swift"],
                       check=True, cwd=build, env=environment(build))
        # Lightroom may keep the catalog locked. Retain only a live test's disposable home.
        options = dict(prefix="luma38-test.", dir="/tmp")
        directory = nullcontext(tempfile.mkdtemp(**options)) if live else tempfile.TemporaryDirectory(**options)
        with directory as name:
            with closing((LiveCatalog if live else Catalog)(Path(name), bridge)) as catalog:
                exercise(catalog, driver, live)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--lightroom", action="store_true", help="等待隔离的空白 Lightroom Classic 目录")
    modes.add_argument("--simulate", action="store_true", help="使用 Lua 5.1 SDK 替身（需 lupa）")
    parser.add_argument("--luma2-kit", type=Path, metavar="PATH", help="指定包含 Luma2Bridge.lrplugin 的 Luma 2 发行目录")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("requires macOS")
    try:
        bridge = Bridge(args.luma2_kit)
    except (OSError, RuntimeError) as error:
        parser.error(str(error))
    print(f"验收插件 {bridge.edition}Bridge · 隔离临时收件箱", flush=True)
    run(args.lightroom, bridge)


if __name__ == "__main__":
    main()
