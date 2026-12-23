import json
import signal
import struct
import sys
import time


def send(fields):
    data = json.dumps(fields).encode()
    sys.stdout.buffer.write(struct.pack(">I", len(data)) + data)
    sys.stdout.buffer.flush()


def receive():
    h, n = struct.unpack(">II", sys.stdin.buffer.read(8))
    assert len(sys.stdin.buffer.read(h + n)) == h + n


if sys.argv[3] == "0":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(5)
else:
    send({"ready": True})
    receive()
    time.sleep(.65)
    send({"retained": True})
    receive()
    send({"error": "unmatched"})
