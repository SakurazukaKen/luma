"""Reproducible scheduling comparison. No real model, NAS, credentials or photos."""
import base64
from collections import Counter
import hashlib
import io
import os
from pathlib import Path
from statistics import median
import sys
import time
from unittest.mock import patch

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "deploy"))
import windows_worker as worker

# Simulate fixed round trips, image transfer and model time. Real workers
# still verify bytes, own their leases, schedule threads and format results.
PROFILE = worker.FACE_PROFILE
COUNT = 48


def image(index):
    data = io.BytesIO()
    Image.new("RGB", (800, 600), (index * 5, 40, 0)).save(data, "JPEG", quality=98)
    return data.getvalue()


def digest(data):
    return base64.b64encode(hashlib.sha256(data).digest()).decode()


class Queue:
    host = "127.0.0.1"

    def __init__(self, photos, size):
        self.photos = photos
        self.size = size
        self.calls = Counter()
        self.offset = 0
        self.accepted = set()
        self.rows = [dict(profile=PROFILE, state="leased", lease=str(i), frame=digest(data), delay=0,
                          copyKey=f"1/{i}", direct=dict(path=f"{i}.jpg", size=len(data)))
                     for i, data in enumerate(photos)]

    def claim(self):
        if self.offset == len(self.rows):
            return None
        self.calls.update(["jobs.demand", "jobs.claim"])
        time.sleep(.004)
        rows = self.rows[self.offset:self.offset + self.size]
        self.offset += len(rows)
        first = dict(rows[0], batch=rows[1:])
        if self.size == 16:
            first["pipeline"] = 16
        return first

    def call(self, operation, fields):
        self.calls.update([operation])
        i = int(fields["lease"])
        if operation == "jobs.input":
            time.sleep(.006)
            return dict(state="ok", encoding="binary-v1", extension="jpg", data=self.photos[i],
                        size=len(self.photos[i]), digest=self.rows[i]["frame"])
        assert operation == "jobs.submit" and i not in self.accepted
        assert fields["faces"]["digest"] == self.rows[i]["frame"]
        time.sleep(.002)
        self.accepted.add(i)
        return dict(state="accepted")


def infer(data):
    time.sleep(.004)
    return dict(width=800, height=600, digest=digest(data), detections=[])


def idle():
    return False


def measure(photos, size):
    queue = Queue(photos, size)
    session = worker.WorkerSession(PROFILE)
    cache = worker.OriginalCache()
    start = time.perf_counter()
    while job := queue.claim():
        state = worker.perform_claim(queue, session, infer, job, busy=idle, notify=None, sleep=time.sleep,
                                     stopped=idle, cancelled=idle, automatic=True, refill=queue.claim, cache=cache)
        assert state == "accepted"
    elapsed = time.perf_counter() - start
    assert len(queue.accepted) == len(photos)
    return elapsed, queue.calls


if __name__ == "__main__":
    photos = [image(i) for i in range(COUNT)]
    assert len({digest(data) for data in photos}) == COUNT
    with patch.dict(os.environ, LUMA_SMB_ROOT="relative-disabled"):
        for window in (1, 4, 16):
            samples = [measure(photos, window) for _ in range(3)]
            seconds = median(s[0] for s in samples)
            calls = samples[0][1]
            print(f"window={window}  {COUNT / seconds:.1f} photos/s  {seconds:.3f}s  "
                  f"{sum(calls.values())} requests  {dict(calls)}")
