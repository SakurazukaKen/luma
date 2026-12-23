"""Protocol fixture for --synthetic only. No model, site data or photo path."""
import os
from pathlib import Path
import struct
import sys


def reply(data):
    sys.stdout.buffer.write(struct.pack(">I", len(data)) + data)
    sys.stdout.buffer.flush()


if __name__ == "__main__":
    if not (os.environ["TMPDIR"] == os.environ["HOME"] == os.environ["CFFIXED_USER_HOME"]):
        sys.exit(1)
    semantic = Path(__file__).name == "encoder.py"
    reply(b"ready")
    while header := sys.stdin.buffer.read(5):
        kind, size = struct.unpack(">cI", header)
        if kind != b"I" or not 0 < size <= 32 << 20:
            sys.exit(1)
        payload = sys.stdin.buffer.read(size)
        if len(payload) != size or not payload.startswith(b"\x89PNG\r\n\x1a\n"):
            sys.exit(1)
        reply(struct.pack("<f", 1) + bytes(767 * 4) if semantic else b"[]")
