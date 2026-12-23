"""Read a physically resolved preview. Only indexed, unchanged photo groups are eligible."""
from collections import defaultdict
from datetime import date, datetime, timedelta, timezone
import os
from zoneinfo import ZoneInfo
import struct
import zlib
import re

from ai_paths import parents
from path_disk import (VIDEO, PHOTO, video_members, renamed, call, fold, family, marker, directory, parts,
                       Review, require, shared)
import ingest


def join(folder, name):
    return folder + "/" + name if folder else name


def rule_set(db):
    return [(fold(folder), ai) for folder, ai in db.execute("SELECT folder,ai FROM public.nas_exclusions")]


def policy(rules, folder):
    path = set(parents(join(folder, "_")))
    flags = {ai for base, ai in rules if base in path}
    return "、".join(label for key, label in [(False, "保留本机副本"), (True, "不参与 AI 分析")] if key in flags)


def recorded_day(fd, video, names, zone):
    # DJI records a local timestamp in the clip name. Sony stores the
    # original offset in CreationDate in the paired NonRealTimeMeta file.
    match = re.match(r"(?i)^DJI_(\d{14})_", video)
    if match:
        return datetime.strptime(match[1], "%Y%m%d%H%M%S").date().isoformat()
    for name in names:
        if name.lower().endswith("m01.xml"):
            with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as file:
                captured = re.search(rb'<CreationDate\s+value="(\d{4}-\d{2}-\d{2})T', file.read(65536))
                if captured:
                    return day(captured[1].decode("ascii"))
    return video_day(fd, video, zone)


def video_day(fd, name, zone):
    """Read only QuickTime movie headers. UTC needs an explicit shooting zone."""
    if not zone or name.split(".")[-1].lower() not in ("mp4", "mov", "m4v"):
        return None
    with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd), "rb") as f:
        end = os.fstat(f.fileno()).st_size
        for _ in range(1024):
            start = f.tell()
            if start + 8 > end:
                break
            size, kind = struct.unpack(">I4s", f.read(8))
            if size == 1:
                size, = struct.unpack(">Q", f.read(8))
            if size <= f.tell() - start or start + size > end:
                break
            if kind == b"moov":
                end = start + size
                continue
            if kind == b"mvhd" and start + size >= f.tell() + 12:
                version = f.read(4)[0]
                tick = int.from_bytes(f.read(8 if version else 4), "big")
                if 2082844800 < tick < 2082844800 + datetime.now().timestamp() + 86400:
                    dt = datetime(1904, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=tick)
                    return dt.astimezone(ZoneInfo(zone)).date().isoformat()
                break
            f.seek(start + size)
    return None


def day(value):
    if not value:
        return ""
    parsed = date.fromisoformat(value)
    require(1900 <= parsed.year <= 2199 and parsed.isoformat() == value, "归档日无效")
    return value


def candidates(db, scope="", fallback="", zone=""):
    parts(scope)
    day(fallback)
    if zone:
        ZoneInfo(zone)
    rules = rule_set(db)
    inventory = {key: (revision, captured, stamps) for key, revision, captured, stamps in
                 db.execute("""SELECT location,revision,capture->>'day',stamps FROM public.nas_groups
                            WHERE state='ready' AND starts_with(location,%s)""", (scope + "/" if scope else "",))}
    db.commit()
    targets = {}
    reserved = set()
    pending = [scope]
    while pending:
        folder = pending.pop()
        scan = call(list=folder)
        pending.extend(join(folder, name) for name in reversed(scan["children"]))
        groups = defaultdict(list)
        for name in scan["files"]:
            if not name.startswith("."):
                groups[family(name)].append(name)
        with directory("/originals", folder) as fd:
            require(fd is not None, "共享路径已变化，请重新扫描")
            for key, names in sorted(groups.items()):
                names.sort()
                video = [n for n in names if n.rpartition(".")[2].lower() in VIDEO]
                photo = [n for n in names if n.rpartition(".")[2].lower() in ingest.PHOTOS]
                stem = ingest.group_key((photo or video or names)[0])
                item = dict(src=folder, stem=stem, dst="", names=names, disks=[], rule=policy(rules, folder))
                try:
                    require(not (photo and video) and (photo or len(video) == 1), "伴随文件归属待核对")
                    require(not video or video_members(video[0], names), "伴随文件归属待核对")
                    require(not photo or all(n.rpartition(".")[2].lower() in PHOTO for n in names), "伴随文件归属待核对")
                    location = join(folder, stem)
                    if photo:
                        require(location in inventory, "等待整组核验")
                        rev, captured, stamps = inventory[location]
                        item["revision"] = rev
                        require(set(stamps) == set(names), "组成员已变化")
                    else:
                        captured = None
                    proof = {n: scan["files"][n] for n in names}
                    receipt = marker(stem)
                    if receipt in scan["files"]:
                        proof[receipt] = scan["files"][receipt]
                        record = ingest.receipt(fd, stem)
                        require(record and set(record["sha256"]) == set(names), "传输回执未完成")
                        if video:
                            captured = record.get("videoDay")
                    require(all(proof.values()), "多盘重名、链接或文件缺失")
                    item["disks"] = sorted({v[0] for v in proof.values()})
                    if photo:
                        require(all(shared(proof[n][1], stamps[n]) for n in names), "磁盘与索引不一致")
                    if video and not captured:
                        captured = recorded_day(fd, video[0], names, zone)
                    when = day(captured or fallback)
                    require(when, "缺少拍摄日")
                    dest = when[:4] + "/" + when + ("/video" if video else "")
                    if item["rule"] != policy(rules, dest):
                        require(item["rule"] and not policy(rules, dest), "目标已有不同保护设置")
                        dest += "/" + item["rule"]
                    item["dst"] = dest
                    require(dest != folder, "已规范")
                    if dest not in targets:
                        listing = call(list=dest)
                        targets[dest] = ({family(n) for n in listing["files"]}, set(listing["files"]),
                                         listing["children"] or listing.get("other", True))
                    stems, existing, children = targets[dest]
                    require(key not in stems and receipt not in existing, "目标已存在同名组")
                    if (dest, key) in reserved:
                        require(receipt not in proof, "回执中的同名组需要核对")
                        # The suffix depends only on the original relative path.
                        suffix = f"-{zlib.crc32(location.encode()):08x}"
                        key += suffix
                        require(key not in stems and (dest, key) not in reserved, "目标后缀已被占用")
                        item["target_stem"] = stem + suffix
                        item["renames"] = {n: renamed(n, stem, stem + suffix) for n in names}
                    if item["rule"] and not policy(rules, dest):
                        require(not existing and not children, "目标保护目录已被占用")
                    reserved.add((dest, key))
                    item["files"] = proof
                    item["reason"] = "可整理"
                except Review as exc:
                    item["reason"] = str(exc)
                except (ValueError, OSError, struct.error, TypeError):
                    item["reason"] = "元数据待核对"
                yield item
