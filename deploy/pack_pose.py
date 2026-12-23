"""Pack the reviewed figures, or mark an HTML entry point that requires SAM."""
import base64
import hashlib
import os
from pathlib import Path
import stat
import sys

BASE = (695896, "190d1f8a809e0f543e851c5b4b11a95c9612d8e3a950932d7a34f733ed6569e4")
SHAPES = (1399250, "cb951a74f9d5518e2ba21c124033e6373ba6b9703a36c82683671898ba8d8ce9")
RIG = (811380, "ef906c95dd2de66a4f7996d512471d1a7d01d4fe1535ae2d000bcaf87294724f")
LICENSE = (11358, "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30")
NOTICE = b"""/* The following PoseFemale[3] data only:
MHR v1.2.2 (https://github.com/facebookresearch/MHR)
Copyright (c) Meta Platforms, Inc. and affiliates.
Modified by Luma: extracted the neutral LOD 1 geometry and skin weights,
derived joint pivots and remapped bone indices for the pose editor.
"""


def verified(path, expected):
    length, digest = expected
    if not path.is_absolute() or not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size != length:
            raise ValueError
        data = stream.read(length + 1)
    if len(data) != length or hashlib.sha256(data).hexdigest() != digest:
        raise ValueError
    return data


def main():
    if sys.argv[1:] == ["--require-sam", "-"]:
        # Mark the host page separately so a stale pose-female.js cannot
        # silently turn a SAM package into the old mannequin demo.
        html = sys.stdin.buffer.read()
        opening = b'<html lang="zh-CN">'
        if html.count(opening) != 1 or b"data-editable-sam=" in html:
            raise SystemExit("无法标记要求 SAM 造型的白模页面")
        sys.stdout.buffer.write(html.replace(opening, b'<html lang="zh-CN" data-editable-sam="required">'))
        return
    if len(sys.argv) != 2:
        raise SystemExit("Usage: pack_pose.py /absolute/path/standard.lumamesh | --require-sam -")
    try:
        directory = Path(__file__).resolve().parent
        source = verified(directory / "web/pose-female.js", BASE)
        mesh = verified(Path(sys.argv[1]), SHAPES)
        data = source + b'PoseFemale.push("' + base64.b64encode(mesh) + b'");\n'
        if "LUMA_POSE_MHR" in os.environ:
            rig = verified(Path(os.environ["LUMA_POSE_MHR"]), RIG)
            if not rig.startswith(b"LMR1"):
                raise ValueError
            license_text = verified(directory / "luma2/MHR-LICENSE.txt", LICENSE)
            data += NOTICE + license_text + b'*/\nPoseFemale.push("' + base64.b64encode(rig) + b'");\n'
    except (ValueError, OSError):
        raise SystemExit("白模资源缺失、路径无效或校验失败") from None
    # The only data entering the script literal is standard, unbroken Base64.
    try:
        sys.stdout.buffer.write(data)
    except BrokenPipeError:
        # check.sh may stop reading as soon as cmp detects a different package.
        raise SystemExit("白模资源输出中断") from None


if __name__ == "__main__":
    main()
