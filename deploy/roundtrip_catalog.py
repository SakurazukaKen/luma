"""One test-only bridge adapter for Lightroom Classic and the disposable SDK fixture."""
from pathlib import Path
import json
import os
import secrets
import sqlite3
import stat
import time

HERE = Path(__file__).resolve().parent


def single_file(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
        raise RuntimeError("linked or unexpected file")
    return info


def luma2_script(source):
    # Mirror deploy/luma2/bundle.sh. Any change to the exported Lua must be reviewed here too.
    for old, new in (("Application Support/Luma/Bridge/", "Application Support/Luma2/Bridge/"),
                     ("local.sakura.luma.import", "local.sakura.luma2.import"),
                     ("_G.LumaStop", "_G.Luma2Stop"), ("Luma · ", "Luma 2 · "),
                     ("拷贝完成后会自动添加到匹配的目录", "仅处理在 Luma 2 中确认的导入请求")):
        source = source.replace(old.encode(), new.encode())
    return source


class Bridge:
    """Snapshot the checked bytes before building Swift or waiting for a host."""
    def __init__(self, kit=None):
        source = HERE.parent / "Lightroom/LumaBridge.lrplugin"
        self.edition = "Luma" if kit is None else "Luma2"
        if kit is None:
            self.init = (source / "Init.lua").read_bytes()
            self.stop = (source / "Stop.lua").read_bytes()
            return

        plugin = kit.absolute() / "Luma2Bridge.lrplugin"
        # Check components in order, allowing only the standard aliases for macOS temporary paths.
        for folder in reversed((plugin, *plugin.parents)):
            if folder.is_symlink() and str(folder) not in ("/tmp", "/var"):
                raise RuntimeError("发行目录或插件包含链接")
        names = {"Info.lua", "Init.lua", "Status.lua", "Stop.lua"}
        if {p.name for p in plugin.iterdir()} != names:
            raise RuntimeError("Luma2Bridge.lrplugin 文件清单不匹配")
        scripts = {}
        for name in names:
            expected = luma2_script((source / name).read_bytes())
            path = plugin / name
            info = single_file(path)
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
                if not os.path.samestat(info, os.fstat(stream.fileno())):
                    raise RuntimeError(f"{name} 已替换")
                scripts[name] = stream.read(len(expected) + 1)
            if scripts[name] != expected:
                raise RuntimeError(f"{name} 与当前源码生成的 Luma 2 插件不一致")
        self.init = scripts["Init.lua"]
        self.stop = scripts["Stop.lua"]


class LiveCatalog:
    def __init__(self, root, bridge=None):
        self.root = root
        info = root.lstat()
        if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077
                or not root.name.startswith(("luma38-test.", "luma57-test."))):
            raise RuntimeError("linked or non-private test root")
        self.canonical = root.resolve(strict=True)
        if self.canonical not in (root, Path("/private") / root.relative_to("/")):
            raise RuntimeError("linked test root")
        bridge = bridge or Bridge()
        self.edition = bridge.edition
        self.box = root / "Library/Application Support" / self.edition / "Bridge"
        if self.box.resolve() != self.canonical / self.box.relative_to(root):
            raise RuntimeError("linked bridge")
        self.box.mkdir(parents=True)
        self.path = root / "test/test.lrcat"
        self.plugin = root / "RoundTrip.lrplugin"
        self.plugin.mkdir()
        registration = secrets.token_hex(6)
        (self.plugin / "Info.lua").write_text("""return {
            LrSdkVersion=13.0, LrToolkitIdentifier="local.sakura.luma.roundtrip.r%s",
            LrPluginName="Luma · 隔离评分测试 %s", LrInitPlugin="Init.lua", LrForceInitPlugin=true,
            LrShutdownPlugin="Stop.lua", LrShutdownApp="Stop.lua",
            VERSION={major=1, minor=0, revision=0, build=1},
        }""" % (registration, registration))
        (self.plugin / "Stop.lua").write_bytes(bridge.stop)
        (self.plugin / "Init.lua").write_text(
            f"local root = {json.dumps(str(root))}\nlocal canonical = {json.dumps(str(root.resolve()))}\n"
            f"local edition = {json.dumps(self.edition)}\n"
            "local function bridge(import, _G)\n" +
            bridge.init.decode() + "\nend\n" + (HERE / "acceptance.lua").read_text())
        self.master = root / "Mac/2026/2026-01-05/A.JPG"
        self.request = root / "command"
        self.evidence = root / "lightroom.jsonl"
        self.evidence.touch(exist_ok=False)
        self.identities = {"root": root.lstat(), "bridge": self.box.lstat()}
        self.original = None

    def step(self):
        time.sleep(.03)

    def check(self, ready=False):
        def pin(name, info):
            if not os.path.samestat(self.identities.setdefault(name, info), info):
                raise RuntimeError("changed test path")

        pin("root", self.root.lstat())
        if self.box.resolve(strict=True) != self.canonical / self.box.relative_to(self.root):
            raise RuntimeError("linked bridge")
        pin("bridge", self.box.lstat())
        if self.edition == "Luma2" and os.path.lexists(self.box.parent.with_name("Luma")):
            raise RuntimeError("发现普通版目录")
        single_file(self.evidence)
        for item in self.box.iterdir():
            single_file(item)
        for path, relative in ((self.path, "test/test.lrcat"), (self.master, "Mac/2026/2026-01-05/A.JPG")):
            if path.resolve() != self.canonical / relative:
                raise RuntimeError("linked catalog or original")
            if not ready or relative in self.identities or os.path.lexists(path):
                info = single_file(path)
                pin(relative, info)
                if path == self.master:
                    proof = info.st_mtime_ns, path.read_bytes()
                    if self.original is not None and self.original != proof:
                        raise RuntimeError("changed original")
                    self.original = proof
        library = self.root / "library.sqlite"
        if "library" in self.identities or os.path.lexists(library):
            pin("library", single_file(library))
        for db in (self.path, library):
            for suffix in ("-wal", "-shm", "-journal"):
                try:
                    single_file(db.with_name(db.name + suffix))
                except FileNotFoundError:
                    pass  # SQLite can remove its transient files between phases.

    def command(self, action, timeout=15):
        self.check(ready=action == "ready")
        deadline = time.monotonic() + timeout
        if action == "ready":
            # Keep Lightroom idle until the designated file is present and pinned.
            while not os.path.lexists(self.path):
                if time.monotonic() > deadline:
                    raise TimeoutError("waiting for empty catalog")
                self.step()
            self.check(ready=True)
        nonce = secrets.token_hex(12)
        expires = int(time.time() - 978307200 + (deadline - time.monotonic()))
        reply = self.request.with_suffix(".reply")
        tmp = self.request.with_suffix(".part")
        if any(os.path.lexists(p) for p in (self.request, tmp, reply, reply.with_suffix(".reply.part"))):
            raise RuntimeError("unexpected command file")
        with tmp.open("x") as output:
            output.write(f"{nonce} {expires} {action}")
        tmp.replace(self.request)
        try:
            while not reply.exists():
                if time.monotonic() > deadline:
                    raise TimeoutError(action)
                self.step()
            single_file(reply)
            key, status, result = reply.read_text().split(" ", 2)
            if key != nonce or status != "OK":
                raise RuntimeError(result)
            if action == "ready":
                version, path = result.split("\t")
                if Path(path) not in (self.path, self.root.resolve() / "test/test.lrcat"):
                    raise RuntimeError("wrong catalog")
                self.path = Path(path)
                self.check(ready=True)
                single_file(self.path)
                self.version = version
                result = "ready"
            single_file(self.evidence)
            with self.evidence.open("a") as evidence:
                print(json.dumps(dict(sdk=self.version, edition=self.edition, catalog=str(self.path), action=action,
                                      result=result, timestamp=time.time())), file=evidence)
            return result
        finally:
            self.request.unlink(missing_ok=True)
            reply.unlink(missing_ok=True)

    def poll(self):
        if any(self.box.glob("*.job")) or any(not p.with_suffix(".ratings.reply").exists()
                                             for p in self.box.glob("*.ratings")):
            self.command("poll")
            return True
        return False

    def confirm_import(self):
        self.poll()
        receipt, = self.box.glob("*.job.result")
        single_file(receipt)
        if receipt.read_text() != f"OK\t{self.master}\n":
            raise AssertionError("initial import failed")
        identity, master, copy = self.command("read").split()
        if (master, copy) != ("3", "-") or self.command("virtual") != f"{identity} 3 5":
            raise AssertionError("expected 3 and 5 stars after creating the virtual copy")
        self.probe_writes()
        return identity, receipt

    def probe_writes(self):
        identity, master, copy = self.command("read").split()
        if (master, copy) != ("3", "5"):
            raise AssertionError("expected 3 and 5 stars")

        def verify(wanted):
            actual = self.command("read")
            if actual != f"{identity} {wanted} 5":
                raise AssertionError(actual)

        job = self.box / "preserve.job"
        with job.open("x") as output:
            output.write(f"{self.path}\n0\t{self.master}\t\n")
        self.command("poll")
        receipt = job.with_suffix(".job.result")
        if receipt.read_text() != f"OK\t{self.master}\n":
            raise AssertionError(receipt.read_text())
        verify(3)
        for expected, wanted in [(3, 0), (3, 0), (0, 3)]:
            expires = int(time.time() - 978307200 + 15)
            request = self.box / "probe.ratings"
            with request.open("x") as output:
                output.write(f"{self.path}\n{expires}\n{identity}\t{expected}\t{wanted}\t{self.master}\n")
            self.command("poll")
            reply = request.with_suffix(".ratings.reply")
            if reply.read_text() != f"{identity}\t{wanted}\n":
                raise AssertionError(reply.read_text())
            verify(wanted)
            request.unlink()
            reply.unlink()
        print(f"PASS · 主照片 {identity} 零星导入保留 3，明确清分及重放 0，恢复 3，虚拟副本 5", flush=True)

    def close(self):
        # Each command cleans up its own files, never an unexpected existing request.
        pass


class Catalog(LiveCatalog):
    def __init__(self, root, bridge=None):
        from lupa.lua51 import LuaRuntime

        super().__init__(root, bridge)
        self.path.parent.mkdir()
        self.db = sqlite3.connect(self.path, isolation_level=None)
        self.db.executescript("""
            CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
            CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
            CREATE TABLE AgLibraryFile(id_local,folder,idx_filename);
            CREATE TABLE Adobe_images(rootFile,captureTime,rating,id_local PRIMARY KEY,masterImage);
            INSERT INTO AgLibraryFolder VALUES (1,1,'');
        """)
        self.db.execute("INSERT INTO AgLibraryRootFolder VALUES (1,?)", (str(self.master.parent) + "/",))
        self.lua = LuaRuntime()
        self.lua.globals().sdk_fixture = str(HERE.parent / "Tests/BridgeSDK.lua")
        self.lua.globals().sdk_home = str(root)
        self.lua.globals().sdk_catalog = str(self.path)
        self.lua.globals().sdk_add = self.add
        self.lua.globals().sdk_master = str(self.master)
        self.lua.globals().sdk_get = lambda index: self.ratings()[index]
        self.lua.globals().sdk_copy = self.copy_virtual
        self.lua.globals().sdk_set = self.set_rating
        self.lua.globals().sdk_count = lambda: len(self.ratings())
        self.lua.globals().sdk_files = lambda: self.lua.table_from(map(str, self.box.iterdir()))
        self.lua.globals().sdk_time = lambda: time.time() - 978307200  # Lightroom seconds since 2001
        self.lua.execute("""
            local photo, copy = {localIdentifier=11}, {localIdentifier=12}
            function photo:getRawMetadata(key)
                if key=="path" then return sdk_master end
                if key=="isVirtualCopy" then return self==copy end
                if key=="masterPhoto" and self==copy then return photo end
                assert(key=="rating")
                return sdk_get(self.localIdentifier-11)
            end
            function photo:setRawMetadata(key, value)
                assert(key=="rating" and (not value or (value>=1 and value<=5)))
                sdk_set(self.localIdentifier, value)
            end
            copy.getRawMetadata = photo.getRawMetadata
            copy.setRawMetadata = photo.setRawMetadata
            local function add(path) sdk_add(path); return photo end
            local cat, sdk = dofile(sdk_fixture)(sdk_catalog, {}, add, sdk_home, {
                files = function()
                    local names, i = sdk_files(), 0
                    return function() i = i + 1; return names[i] end
                end,
                exists = function(path)
                    local file = io.open(path, "rb")
                    if file then file:close(); return "file" end
                end,
                readFile = function(path)
                    local file = assert(io.open(path, "rb"))
                    local text = file:read("*a")
                    file:close()
                    return text
                end,
                createAllDirectories = function() end, move = os.rename, delete = os.remove
            }, sdk_time)
            function cat:getAllPhotos()
                if sdk_count()==2 then return {copy, photo} end
                return sdk_count()>0 and {photo} or {}
            end
            sdk.LrApplication.versionString = function() return "simulated" end
            cat.kAllPhotos = "all"
            function cat:setActiveSources(src) assert(src[1]==self.kAllPhotos) end
            function cat:setSelectedPhotos(active) self.selected=active end
            function cat:getTargetPhotos() return {self.selected} end
            function cat:createVirtualCopies()
                assert(self.selected==photo)
                sdk_copy(sdk_get(0))
                return {copy}
            end
            sdk.LrTasks.sleep=coroutine.yield
        """)

    def step(self):
        self.lua.globals().plugin = str(self.plugin / "Init.lua")
        self.lua.execute("tick = tick or coroutine.wrap(assert(loadfile(plugin))); tick()")

    def add(self, path):
        if Path(path) != self.master or self.ratings():
            raise AssertionError("unexpected import")
        self.db.execute("INSERT INTO AgLibraryFile VALUES (1,1,'A.JPG')")
        self.db.execute("INSERT INTO Adobe_images VALUES (1,NULL,NULL,11,NULL)")

    def ratings(self):
        return [rating for rating, in self.db.execute("SELECT rating FROM Adobe_images ORDER BY id_local")]

    def set_rating(self, identity, rating):
        self.db.execute("UPDATE Adobe_images SET rating=? WHERE id_local=?", (rating, identity))

    def copy_virtual(self, rating):
        self.db.execute("INSERT INTO Adobe_images VALUES (1,NULL,?,12,11)", (rating,))

    def close(self):
        self.db.close()
