"""Read one input from the verified NAS. No client paths or staging area."""
import os
import stat
from pathlib import Path
from contextlib import ExitStack, contextmanager

import ingest
import people
import protection
import ratings


class PendingTransfer(ingest.Changed):
    """Keep queued work intact while the Mac owns the group."""


@contextmanager
def source(db, location, revision, frame, epoch):
    files = protection.authorize(db, location, revision, epoch)
    if (not files or protection.frame(ratings.identity(files), files) != frame or
            (location, frame) in protection.removed(db, [location])):
        raise ingest.Changed("Authorization changed")
    # Prefer a paired JPEG just like the native semantic index. No sidecars.
    primary = next(f for f in files if f["sha256"] == frame.split(".")[0]
                   and f["path"].rpartition(".")[2].lower() in ingest.PHOTOS)
    selected = people.paired_jpeg(files) or primary
    path = selected["path"]
    folder, _, name = path.rpartition("/")
    parts = folder.split("/") if folder else []
    if any(not p or p.startswith(".") for p in parts + [name]) or folder != location.rpartition("/")[0]:
        raise ingest.Changed("Invalid inventory path")
    stamps, device, inode = db.execute("""
        SELECT stamps,device,inode FROM public.nas_groups, public.nas_volume
        WHERE location=%s AND online FOR SHARE
    """, (location,)).fetchone() or ({}, None, None)
    with ExitStack() as stack:
        def opened(path, flags, parent=None):
            fd = os.open(path, flags | os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            stack.callback(os.close, fd)
            return fd

        root = os.environ.get("LUMA_JOB_ORIGINALS", "/originals")
        parent = opened(root, os.O_DIRECTORY)
        info = os.fstat(parent)
        if (info.st_dev, info.st_ino) != (device, inode):
            raise ingest.Changed("Volume changed")
        ancestry = []
        for part in parts:
            child = opened(part, os.O_DIRECTORY, parent)
            ancestry.append((parent, part, child))
            parent = child
        fd = opened(name, 0, parent)

        def verify(*, initial=False):
            ingest.require_volume(Path(root), (device, inode))
            for directory, part, child in ancestry:
                if not os.path.samestat(os.fstat(child), os.stat(part, dir_fd=directory, follow_symlinks=False)):
                    raise ingest.Changed("Folder changed")
            record = ingest.receipt(parent, location.rpartition("/")[2])
            if record == {}:
                raise PendingTransfer("Waiting for group readback")
            if record and record.get("aiExcluded"):
                raise ingest.Changed("Incomplete transfer")
            for item in (primary, selected):
                leaf = item["path"].rpartition("/")[2]
                info = os.stat(leaf, dir_fd=parent, follow_symlinks=False)
                current = ingest.stamp(info)
                if info.st_dev != device or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                    raise ingest.Changed("Image changed")
                if current != stamps.get(leaf):
                    if not initial or not ingest.matches_file(parent, leaf, stamps.get(leaf), current, item["sha256"]):
                        raise ingest.Changed("Image changed")
                    stamps[leaf] = current
            if ingest.stamp(os.fstat(fd)) != stamps.get(name):
                raise ingest.Changed("Input changed")

        verify(initial=True)
        yield selected, fd
        verify()
