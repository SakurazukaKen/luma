"""Local M0 trial for #31. Run only against isolated, authorized #27 copies."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import resource
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import baseline

from grading import PROTOCOL, TARGETS, CHECKS, LIMBS, SLICES, grade, matched, validate


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def snapshot(output):
    return {name: digest(output / name) for name in ("rows.json", "protocol.json", "frames.json")}


def prepare(manifest, output):
    root = manifest.resolve(strict=True).parent
    rows = baseline.read(manifest)
    baseline.validate(rows)
    for row in rows:
        photo = root / row["path"]
        if (row["authorization"] not in ("owner-local-only", "synthetic-v1")
                or photo.suffix.lower() not in (".jpeg", ".jpg")
                or photo.resolve(strict=True) != photo or not photo.is_file()):
            raise ValueError("Expected isolated authorized JPEG without links")
    output.mkdir(mode=0o700)
    baseline.write(output / "protocol.json", PROTOCOL)
    baseline.write(output / "rows.json", rows)
    start = time.monotonic()
    subprocess.run([HERE / ".build/pose", root], cwd=output, check=True)
    seconds = baseline.read(output / "seconds.json")
    seconds["elapsed"] = time.monotonic() - start
    frames = baseline.read(output / "frames.json")
    stamp = snapshot(output)
    review = {}
    for key, frame in frames.items():
        review[key] = dict(size=frame["size"], reviewed=False, subjects=[], pitch=None)
    baseline.write(output / "review.json", dict(snapshot=stamp, photos=review, splitVerified=False))
    trial = dict(snapshot=stamp, device=subprocess.check_output(
        ["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
        os=platform.mac_ver()[0], model="Apple Vision body 2D, 3D and rectangles revision 1",
        license="Apple system SDK, no bundled weights", seconds=seconds, peakVRAMBytes=None,
        preprocessing="upright JPEG long edge <=960, 3D grouped crops",
        peakRSSBytes=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
        frameBytes=(output / "frames.json").stat().st_size,
        renderBytes=sum(f.stat().st_size for f in output.glob("view-*.png")),
        errors={k:f["error"] for k, f in frames.items() if "error" in f})
    for split in ("tune", "blind"):
        sample = [r for r in rows if r["split"] == split]
        valid = [frames[r["path"]] for r in sample if r["path"] not in trial["errors"]]
        people = [p for f in valid for p in f["people"]]
        trial[split] = dict(groups=len(sample), completed=len(valid),
            sessions=len({r["session"] for r in sample}),
            pitch=sum("pitch" in f for f in valid), detections=len(people),
            noDetection=sum(not f["people"] for f in valid),
            multiple=sum(len(f["people"]) > 1 for f in valid),
            renders=sum("render" in p for p in people))
    baseline.write(output / "trial.json", trial)
    return trial


def load(output, source):
    review = baseline.read(source)
    trial = baseline.read(output / "trial.json")
    if (snapshot(output) != review["snapshot"] or review["snapshot"] != trial["snapshot"]
            or baseline.read(output / "protocol.json") != PROTOCOL):
        raise ValueError("Changed trial")
    rows = baseline.read(output / "rows.json")
    if {r["path"] for r in rows} != review["photos"].keys():
        raise ValueError("Changed sample")
    count = sum(f["reviewed"] is True for f in review["photos"].values())
    frames = baseline.read(output / "frames.json")
    for key, photo in review["photos"].items():
        validate(photo, frames[key]["size"])
    return rows, trial, review, frames, count


def audit(output, source):
    rows, _, review, frames, count = load(output, source)
    if count != len(rows):
        raise ValueError("Complete source annotations before viewing renders")
    cases = {}
    for key, photo in review["photos"].items():
        people = frames[key]["people"]
        for i, j in matched(photo["subjects"], people).items():
            view = people[j].get("render")
            if not view:
                continue
            hashes = {side:digest(output / (view + "-" + side + ".png")) for side in ("front", "side")}
            cases[view] = dict(path=key, subject=i, images=hashes, reviewed=False,
                               answers=dict.fromkeys((*CHECKS, *LIMBS)))
    return dict(source=digest(source), cases=cases)


def checked(output, source, second):
    template = audit(output, source)
    submitted = baseline.read(second)
    if submitted["source"] != template["source"] or submitted["cases"].keys() != template["cases"].keys():
        raise ValueError("Review or cases changed")
    checks = {}
    for view, case in submitted["cases"].items():
        original = template["cases"][view]
        if (any(case[k] != original[k] for k in ("path", "subject", "images"))
                or case["answers"].keys() != original["answers"].keys()
                or any(type(a) not in (bool, type(None)) for a in case["answers"].values())):
            raise ValueError("Invalid audit")
        if case["reviewed"] is True:
            checks[view] = case["answers"]
    return checks, len(template["cases"])


def report(output, source, second=None):
    rows, trial, review, frames, count = load(output, source)
    result = dict(passed=False, reviewed=[count, len(rows)], targets=TARGETS, errors=trial["errors"])
    if count != len(rows):
        result["blocked"] = ["incompleteSourceReview"]
        return result
    checks, total = checked(output, source, second) if second else ({}, len(audit(output, source)["cases"]))
    result["audited"] = [len(checks), total]
    for split in ("tune", "blind"):
        sample = [r for r in rows if r["split"] == split]
        result[split] = grade(sample, review["photos"], frames, checks)
    blind = result["blind"]
    blocked = []
    if review["splitVerified"] is not True:
        blocked.append("unverifiedSplit")
    if len(rows) < 10000 or any(r["authorization"] != "owner-local-only" for r in rows):
        blocked.append("requires10000RealGroups")
    if trial["errors"]:
        blocked.append("processingErrors")
    if not total or len(checks) != total:
        blocked.append("incompleteRenderAudit")
    for name, target in TARGETS.items():
        if (blind["metrics"][name]["rate"] or 0) < target:
            blocked.append(name)
    for name in CHECKS:
        if not blind["metrics"][name]["coverage"][0]:
            blocked.append("noEvidence:" + name)
    for name in SLICES:
        if not blind["slices"][name]["projection"]["correct"][1]:
            blocked.append("missing:" + name)
    result.update(passed=not blocked, blocked=blocked)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("prepare", "audit", "report"))
    parser.add_argument("first", type=Path)
    parser.add_argument("second", type=Path)
    parser.add_argument("--audit", type=Path)
    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.first, args.second)
    elif args.command == "audit":
        print(json.dumps(audit(args.first, args.second), indent=2))
    else:
        result = report(args.first, args.second, args.audit)
        print(json.dumps(result, indent=2))
        sys.exit(0 if result["passed"] else 1)
