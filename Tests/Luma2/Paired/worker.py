#!/usr/bin/python3 -I
"""Single-person external SAM stand-in using a projected neutral reference."""
import json
from pathlib import Path
import sys
import time

assert sys.argv[-1] == "--photo-session"
model = Path(sys.argv[5])
fixture = json.loads((model / "subject").read_text())
stream = sys.stdin.buffer
size = int.from_bytes(stream.read(4), "big")
assert 1 <= size <= 32 * 1024**2
image = stream.read(size)
assert len(image) == size and image.startswith(b"\x89PNG\r\n\x1a\n")
with (model / "launches").open("a") as launches:
    print("photo", file=launches)
body = fixture["projection"]
print(json.dumps(dict(width=480, height=640, bodies=[dict(joints=body["joints"], guide=body["guide"])])), flush=True)
request = json.loads(stream.readline())
assert request["guide"] == body["guide"]
pending = model / "generating"
pending.touch()
deadline = time.monotonic() + 45
while pending.exists() and time.monotonic() < deadline:
    time.sleep(.01)
assert not pending.exists()
print(json.dumps(fixture["data"]), flush=True)
(model / "returned").touch()
