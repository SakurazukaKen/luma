"""Synthetic, deliberately unresponsive model process for the idle worker."""
import json
import os
import signal
import struct
import sys
import time

assert len(sys.argv) == 4 and sys.argv[1:] == [
    "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", "/offline/gemma/model", "0"]
assert sys.flags.isolated and sys.dont_write_bytecode and os.path.samefile(os.getcwd(), os.environ["HOME"])


def send(fields):
    data = json.dumps(fields).encode()
    sys.stdout.buffer.write(struct.pack(">I", len(data)) + data)
    sys.stdout.buffer.flush()


def receive(expected):
    h, n = struct.unpack(">II", sys.stdin.buffer.read(8))
    assert json.loads(sys.stdin.buffer.read(h)) == {}
    assert sys.stdin.buffer.read(n) == expected


send({"ready": True})
receive(bytes([1, 2, 3]))
send({"error": "decode"})
receive(bytes([4, 5, 6]))
signal.signal(signal.SIGTERM, signal.SIG_IGN)
time.sleep(5)
send({"error": "encode"})
