"""Unraid photo renames. No database, IP network, overwrite, copy or unlink of originals."""
import ctypes
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import stat
import struct
import unicodedata
from contextlib import ExitStack, contextmanager

SOCKET = "/paths/rename.sock"
VIDEO = set("mp4 mov m4v avi mkv mts m2ts mxf mpg".split())
SIDE = set("xml thm lrv lrf srt".split())
PHOTO = set("arw raf cr2 cr3 nef nrw dng orf rw2 srw pef rwl 3fr jpg jpeg heic heif png tif tiff avif xmp acr".split())
FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY


class Review(Exception):
    pass


def require(test, reason):
    if not test:
        raise Review(reason)


def fold(s):
    return unicodedata.normalize("NFC", s).casefold()


def safe(part):
    return (isinstance(part, str) and part and part.isprintable() and not part.startswith(".")
            and "/" not in part and "\\" not in part and fold(part) not in {"#recycle", "$recycle.bin"})


def parts(path):
    names = path.split("/") if path else []
    require(all(map(safe, names)) and len(names) <= 96, "目录不受管理")
    return names


def marker(stem):
    return ".luma-transfer-" + hashlib.sha256(stem.encode()).hexdigest()[:32]


def member_stem(name):
    stem, _, ext = name.rpartition(".")
    base, dot, inner = stem.rpartition(".")
    if ext.lower() == "xml" and re.fullmatch(r"C[0-9]+(?:-[0-9a-f]{8})?M01", stem, re.I):
        return stem[:-3]
    return base if dot and ext.lower() in SIDE and inner.lower() in VIDEO else stem


def family(name):
    return fold(member_stem(name))


def video_members(video, names):
    for name in names:
        if name == video:
            continue
        base, _, ext = name.rpartition(".")
        if ext.lower() not in SIDE or family(name) != family(video):
            return False
        if base.rpartition(".")[2].lower() in VIDEO and fold(base) != fold(video):
            return False
    return True


def renamed(name, stem, target_stem):
    """Only insert/remove the collision suffix. Preserve case and sidecar spelling."""
    if stem == target_stem:
        return name
    prefix = member_stem(name)
    tail = name[len(prefix):]
    if target_stem.startswith(stem) and re.fullmatch("-[0-9a-fA-F]{8}", target_stem[len(stem):]):
        return prefix + target_stem[len(stem):] + tail
    require(stem.startswith(target_stem) and re.fullmatch("-[0-9a-fA-F]{8}", stem[len(target_stem):])
            and prefix[-9:].lower() == stem[-9:].lower(), "无效的同名后缀")
    return prefix[:-9] + tail


def stamp(info):
    return [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns]


def shared(proof, entry):
    # shfs exposes a virtual inode. Never infer the physical disk solely from
    # this bit layout. Require a unique real entry and matching stat as well.
    dev, ino, *times = proof
    return entry[1] == ((dev << 48) | ino) and entry[2:] == times and ino < (1 << 48)


@contextmanager
def directory(root, folder, create=False):
    fd = os.open(root, FLAGS)
    try:
        device = os.fstat(fd).st_dev
        for part in parts(folder):
            if create:
                try:
                    os.mkdir(part, 0o777, dir_fd=fd)
                except FileExistsError:
                    pass
            try:
                child = os.open(part, FLAGS, dir_fd=fd)
            except FileNotFoundError:
                if create:
                    raise
                yield None
                return
            os.close(fd)
            fd = child
            require(os.fstat(fd).st_dev == device, "跨越了物理挂载点")
        yield fd
    finally:
        os.close(fd)


def regular(fd, name):
    if fd is None:
        return None
    try:
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "不是单链接普通文件")
    return stamp(info)


LIBC = ctypes.CDLL(None, use_errno=True)


def rename(src, dst, name, target):
    if not hasattr(LIBC, "renameat2"):
        raise Review("系统不支持独占改名")
    if LIBC.renameat2(src, os.fsencode(name), dst, os.fsencode(target), 1):  # RENAME_NOREPLACE
        raise OSError(ctypes.get_errno(), "renameat2")


MOVED_FROM, MOVED_TO = 0x40, 0x80


def watch(fd):
    """Detect concurrent edits even if our own rename masks the directory timestamp."""
    if not hasattr(LIBC, "inotify_init1"):
        return None
    notify = LIBC.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    if notify < 0:
        return None
    # Moves, create, delete, delete-self, move-self. Fall back to rescanning on failure.
    if LIBC.inotify_add_watch(notify, f"/proc/self/fd/{fd}".encode(), 0xFC0) < 0:
        os.close(notify)
        return None
    return os.fdopen(notify, "rb", buffering=0)


def events(stream):
    data = stream.read(65536) or b""
    pos = 0
    while pos < len(data):
        _, mask, _, length = struct.unpack_from("iIII", data, pos)
        pos += 16
        yield mask, os.fsdecode(data[pos:pos + length].rstrip(b"\0"))
        pos += length


class Disks:
    def __init__(self, roots):
        self.roots = roots
        self.devices = {k: os.stat(v).st_dev for k, v in roots.items()}
        require(roots and len(set(self.devices.values())) == len(roots), "物理盘映射重复")
        self.cache = {}

    def listing(self, folder):
        children, files, other = set(), {}, False
        for disk, root in self.roots.items():
            with directory(root, folder) as fd:
                if fd is None:
                    continue
                with os.scandir(fd) as entries:
                    for entry in entries:
                        name = entry.name
                        if safe(name) and entry.is_dir(follow_symlinks=False):
                            children.add(name)
                        elif (safe(name) and name.rpartition(".")[2].lower() in PHOTO | VIDEO | SIDE
                              or name.startswith(".luma-transfer-")):
                            try:
                                value = regular(fd, name)
                                files[name] = [disk, value] if value and name not in files else None
                            except Review:
                                files[name] = None
                        else:
                            other = True
        return dict(children=sorted(children), files=files, other=other)

    def siblings(self, fd, key):
        if fd is None:
            return set()
        s = os.fstat(fd)
        root = (s.st_dev, s.st_ino)
        version = (s.st_mtime_ns, s.st_ctime_ns)
        cached = self.cache.get(root)
        if not cached or cached[0] != version or (cached[2] and next(events(cached[2]), None)):
            stream = watch(fd)
            index = {}
            for n in os.listdir(fd):
                if n.rpartition(".")[2].lower() in PHOTO | VIDEO | SIDE:
                    index.setdefault(family(n), set()).add(n)
            after = os.fstat(fd)
            require((after.st_mtime_ns, after.st_ctime_ns) == version and
                    not (stream and next(events(stream), None)), "扫描时目录发生变化")
            if len(self.cache) > 48:
                self.cache.clear()
            self.cache[root] = version, index, stream
        return self.cache[root][1].get(key, set())

    def record(self, fd, key, action, names, allowed):
        # Keep the index only when the entire event stream matches our operations.
        # A missing watch, queue overflow, or foreign event forces a fresh listing.
        s = os.fstat(fd)
        root = (s.st_dev, s.st_ino)
        cached = self.cache.pop(root, None)
        if cached and cached[2] and list(events(cached[2])) == [(action, n) for n in names]:
            _, index, stream = cached
            if action == MOVED_FROM:
                index.pop(key, None)
            else:
                index[key] = {n for n in allowed if safe(n)}
            self.cache[root] = (s.st_mtime_ns, s.st_ctime_ns), index, stream
        else:
            require(self.siblings(fd, key) <= allowed, "整理时同组出现新文件")

    def move(self, plan):
        old, new, files = plan["src"], plan["dst"], plan["files"]
        require(old != new and 1 <= len(files) <= 64, "无效整理范围")
        dated = parts(old if plan["undo"] else new)
        require(len(dated) in (2, 3, 4) and dated[0] == dated[1][:4]
                and datetime.date.fromisoformat(dated[1]).isoformat() == dated[1]
                and all(x in ("video", "保留本机副本", "不参与 AI 分析", "保留本机副本、不参与 AI 分析")
                        for x in dated[2:]), "目标不是规范拍摄日")
        stem = plan["stem"]
        target_stem = plan.get("target_stem", stem)
        key, receipt = fold(stem), marker(stem)
        target_key, target_receipt = fold(target_stem), marker(target_stem)
        require(safe(stem) and safe(target_stem) and any(safe(n) for n in files), "无效照片组")
        names = plan.get("renames", {n: n for n in files})
        require(isinstance(names, dict) and names.keys() == files.keys()
                and len(set(names.values())) == len(files), "整组改名不完整")
        if stem != target_stem:
            require(receipt not in files and (len(stem) > len(target_stem)) == plan["undo"],
                    "回执或改名方向不匹配")
        for name in files:
            target = names[name]
            require(target == renamed(name, stem, target_stem), "不允许修改文件名或扩展名")
            require(name == receipt or safe(name) and family(name) == key and safe(target)
                    and family(target) == target_key and name.rpartition(".")[2].lower() in PHOTO | VIDEO | SIDE,
                    "非本组成员")
        members = files.keys() - {receipt}
        for name in members:
            if name.rpartition(".")[2].lower() in VIDEO:
                require(video_members(name, members), "伴随文件归属待核对")
        target_names = set(names.values())
        with ExitStack() as stack:
            def dirs(folder, create):
                return {d: stack.enter_context(directory(root, folder, d in create))
                        for d, root in self.roots.items()}
            src, dst = dirs(old, ()), dirs(new, ())
            for view, group, members, token in ((src, key, files.keys(), receipt),
                                                 (dst, target_key, target_names, target_receipt)):
                for fd in view.values():
                    require(self.siblings(fd, group) <= members, "同组出现新文件或目标同名")
                    if token not in members:
                        require(regular(fd, token) is None, "传输回执已变化")
            pending = []
            for name, (disk, proof) in files.items():
                target = names[name]
                require(self.devices.get(disk) == proof[0], "物理盘已改变")
                for other in src:
                    if other != disk:
                        require(regular(src[other], name) is None and regular(dst[other], target) is None,
                                "相同路径分布在多块盘")
                before, after = regular(src[disk], name), regular(dst[disk], target)
                if before is None and plan.get("recover") and after and after[:4] == proof[:4]:
                    continue
                require(before == proof and after is None, "源文件已变化或目标被占用")
                pending.append((name, disk, proof))
            for disk in {d for _, d, _ in pending}:
                if dst[disk] is None:
                    dst[disk] = stack.enter_context(directory(self.roots[disk], new, True))
                    require(not self.siblings(dst[disk], target_key) and regular(dst[disk], target_receipt) is None,
                            "目标出现同名文件")
            moved = []
            try:
                for name, disk, proof in pending:
                    require(regular(src[disk], name) == proof, "预览后文件已变化")
                    rename(src[disk], dst[disk], name, names[name])
                    moved.append((name, disk, proof))
                result = {}
                for name, (disk, proof) in files.items():
                    check = regular(dst[disk], names[name])
                    require(check and check[:4] == proof[:4], "文件标识已变化")
                    result[names[name]] = [disk, check]
                for disk in {d for _, d, _ in moved}:
                    group = [n for n, d, _ in moved if d == disk]
                    self.record(src[disk], key, MOVED_FROM, group, set())
                    self.record(dst[disk], target_key, MOVED_TO, [names[n] for n in group],
                                {names[n] for n, (d, _) in files.items() if d == disk})
                    for fd in (src[disk], dst[disk]):
                        os.fsync(fd)
                return result
            except Exception:
                self.cache.clear()
                for name, disk, proof in reversed(moved):
                    current = regular(dst[disk], names[name])
                    if current and current[:4] == proof[:4]:
                        rename(dst[disk], src[disk], names[name], name)
                raise


def call(**payload):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(90)
        sock.connect(SOCKET)
        sock.sendall(json.dumps(payload).encode() + b"\n")
        data = json.loads(sock.makefile("rb").readline(64 * 1024**2))
        if "error" in data:
            raise Review(data["error"])
        return data["result"]


def serve():
    roots = {name: Path("/disks") / name for name in os.environ["LUMA_DISKS"].split(",")}
    mounted = {line.split()[4] for line in Path("/proc/self/mountinfo").read_text().splitlines()}
    require(all(str(root) in mounted for root in roots.values()), "物理挂载缺失")
    worker = Disks(roots)
    os.umask(0o002)
    with socket.socket(socket.AF_UNIX) as listener:
        if os.path.lexists(SOCKET):
            require(stat.S_ISSOCK(os.lstat(SOCKET).st_mode), "套接字位置异常")
            os.unlink(SOCKET)
        listener.bind(SOCKET)
        os.chmod(SOCKET, 0o660)
        listener.listen(4)
        while True:
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(20)
                _, uid, _ = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
                if uid != 22627:
                    continue
                try:
                    data = json.loads(conn.makefile("rb").readline(262144))
                    if "move" in data:
                        result = worker.move(data["move"])
                    elif "list" in data:
                        result = worker.listing(data["list"])
                    else:
                        result = worker.devices
                    response = dict(result=result)
                except Review as e:
                    response = dict(error=str(e))
                except Exception:
                    response = dict(error="无法核对目录或独占改名，请检查权限、磁盘和文件占用")
                try:
                    conn.sendall(json.dumps(response).encode() + b"\n")
                except OSError:
                    pass


if __name__ == "__main__":
    serve()
