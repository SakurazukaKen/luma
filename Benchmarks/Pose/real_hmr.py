"""Offline real-frame test through the production worker. No device or account.

Only the allowlisted public benchmark bytes can reach inference. The in-memory
transport exercises chunk verification and the production result encoder. This
does not pair, contact a server or modify any existing queues.
"""
import argparse
import base64
from collections import Counter
import hashlib
import json
from pathlib import Path
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "deploy"), str(ROOT / "Semantic")]
import job_results
import rtmpose
import sam_body
import windows_worker as worker

# MMPose 1.3.2 test fixtures and RelativePose LSP real test split. No train frames.
DEV = {
    "coco-000000000785.jpg": "83981537a7baeafbeb9c8cb67b3484dc26433f574b3685d021fa537e277e4726",
    "coco-000000040083.jpg": "89b9c3771c9428e0e25134cde9bc0a962318a477d267ef47f8e1872526207da7",
    "crowdpose-103319.jpg": "10f9f678c8389a4d05c0d8a2eb3463fe4b96344dea07beb87aaf128594c7654c",
    "crowdpose-106848.jpg": "62b0d6b2896560f85f8a071e13b497bbd9f815f43c0fb434b926fc2ead43b487",
    "ochuman-003799.jpg": "db0cf8a6b06717625557dcb19c9af5ac89a2be798014c31b973a97335c8aca9a",
    "im1006.jpg": "ca2876bcee079fff42bf3a81b3fd773a1f557d037918c0da1ce1fe113b62e788",
    "im1007.jpg": "5b94f0d7530a12a5af4ed117180790248885901062d10e03664cebbc45c5d77c",
}
HOLD = {
    "coco-000000197388.jpg": "dec0fbb931cb609bf481e56b89cd2fbbab79839f22832c3bbe69a8fae2769cdd",
    "ochuman-003896.jpg": "632691301db88ecf28d7084947b86f94bcc8b25de63ef69f28e8f867850495bf",
    "im1008.jpg": "98d0cb3a64101e4708f9ea247a33b15a8f80f32506062464fcb21953f23fc2a7",
    "im1010.jpg": "3350a679e75fdd46e2085e850eb480e58def9d6c28025d60054ec2519948efec",
}


class PublicFrame:
    def __init__(self, data):
        self.data = data
        self.job = dict(profile=sam_body.PROFILE, lease="offline",
                        frame=base64.b64encode(hashlib.sha256(data).digest()).decode())
        self.payload = None

    def call(self, op, fields):
        if fields.get("profile") != self.job["profile"] or fields.get("lease") != self.job["lease"]:
            raise ValueError("cross-profile lease")
        if op == "jobs.input":
            start = fields["offset"]
            return dict(state="ok", size=len(self.data), extension="jpg", encoding="binary-v1",
                        data=self.data[start:start+32768], digest=self.job["frame"])
        if op == "jobs.submit":
            self.payload = json.loads(job_results.encode(fields))
            return dict(state="accepted")
        raise RuntimeError("worker refused the frame: " + str(fields.get("reason")))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--samples", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True, help="new private temporary directory")
    parser.add_argument("--device", choices=("cuda", "metal", "cpu"), required=True)
    parser.add_argument("--set", choices=("dev", "hold", "single"), default="dev")
    args = parser.parse_args()
    samples = HOLD if args.set == "hold" else DEV
    if args.set == "single":
        samples = dict(list(DEV.items())[:1])
    if worker.gaming():
        raise SystemExit("Game detected, stopping")
    args.out.mkdir(mode=0o700)
    start = time.monotonic()
    if args.device == "cuda":
        encode = worker.prepare_pose(args.model, sam=True, trace=args.out)
        end_profiling = encode.end_profiling
    else:
        infer = rtmpose.load(args.model, sam=True, metal=args.device == "metal", trace=args.out)
        end_profiling = infer.end_profiling

        def encode(data):
            return infer(worker.decode(data, pose=True))

    report = dict(device=args.device, profile=sam_body.PROFILE, loadMs=round(1000*(time.monotonic()-start)),
                  samples=[], kernels=[])
    for name, checksum in samples.items():
        data = rtmpose.verified(args.samples, name, checksum)
        client = PublicFrame(data)
        then = time.monotonic()
        result = worker.process(client, encode, client.job, worker.gaming, profile=sam_body.PROFILE)
        if result != "accepted" or not client.payload:
            raise RuntimeError("missing validated result")
        took = round(1000*(time.monotonic()-then))
        bodies = client.payload["bodies"]
        report["samples"].append(dict(ms=took, bodies=len(bodies), guides=sum("guide" in b for b in bodies),
            observed=sum(len(b["joints"]) for b in bodies),
            visible=sum(p["visibility"] == "visible" for b in bodies for p in b["joints"].values())))
        (args.out / (name+".json")).write_text(json.dumps(client.payload, allow_nan=False), encoding="utf-8")
    for path in end_profiling():
        events = json.loads(Path(path).read_text(encoding="utf-8"))
        kernels = Counter(e["args"]["provider"] for e in events
                          if e["cat"] == "Node" and e.get("args", {}).get("provider"))
        required = dict(cuda="CUDAExecutionProvider", metal="CoreMLExecutionProvider",
                        cpu="CPUExecutionProvider")[args.device]
        if not kernels[required]:
            raise RuntimeError("no operations on the requested provider")
        report["kernels"].append(dict(kernels))
    if args.device == "metal":
        import mlx.core as mx
        mx.synchronize()
        report.update(mlxDevice=str(mx.default_device()), mlxPeakBytes=mx.get_peak_memory())
    print(json.dumps(report, allow_nan=False))


if __name__ == "__main__":
    main()
