"""Offline grading of real_hmr.py outputs. No images or coordinates are reported.

Uses the viewer's mutual match, menu, projection, fixed-length skeleton, camera
and rasterizer. The more permissive 'matched' in grading.py is deliberately not
used for selecting identities for this viewer comparison.
"""
import argparse
from collections import Counter, defaultdict
import io
import json
import math
from pathlib import Path
from statistics import median
import subprocess
import sys
import zipfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from real_hmr import DEV, HOLD, job_results, rtmpose
import comparison
from grading import JOINTS, PROTOCOL


def joint(key):
    side, _, name = key.partition("_")
    return side + name.title()


def annotations(root, name):
    dataset, file = name.split("-", 1)
    digest = dict(coco="6dbaa1cc67f0bbe7a761abbaeb7e639c91aacbfc7e34dba146352303a528628f",
                  crowdpose="6b898e0795494cf11ec3063b71ec35247610bdf19c45f7fd2ca0e53fe395a920",
                  ochuman="e41e5197edfdd7d4eb76077d71ebb1206c89e570e9bb39c65d0be5c16317e421")
    data = json.loads(rtmpose.verified(root, dataset+"-test_"+dataset+".json", digest[dataset]))
    image = next(x for x in data["images"] if x["file_name"] == file)
    names = [joint(k) for k in data["categories"][0]["keypoints"]]
    truth = []
    for a in data["annotations"]:
        if a["image_id"] != image["id"] or a.get("iscrowd"):
            continue
        pts = iter(a["keypoints"])
        vis = {k: (x,y) for k,x,y,v in zip(names,pts,pts,pts) if k in JOINTS and v == 2}
        if vis:
            truth.append(dict(box=a["bbox"], visible=vis))
    return truth


def pairs(root):
    data = rtmpose.verified(root, "depth.zip", "0463b2b4d95edf8a64df7ff9559b0708a4e4aa134ca3f33a9808d503b16689d9")
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        labels = json.loads(z.read("relative_depth_lsp_v1.json"))
    names = [joint(k) for k in labels["joint_names"]]
    result = {}
    for item in labels["images"]:
        if item["is_train"]:
            continue
        x,y = item["keypoints"][::2], item["keypoints"][1::2]
        result[Path(item["im_file"]).name] = dict(
            box=[min(x),min(y),max(x)-min(x),max(y)-min(y)],
            pairs=[(names[a["kp0"]],names[a["kp1"]],a["label"])
                   for a in item["anns"] if min(a["kp0"],a["kp1"]) >= 2])
    return result


def select(pose, truth):
    w, h = pose["width"], pose["height"]
    edits = []
    for i, target in enumerate(truth):
        x,y,bw,bh = target["box"]
        edits.append(dict(id=i, person=dict(role="primary", box=[x/w,y/h,(x+bw)/w,(y+bh)/h])))
    handles = comparison.detections(pose, edits, "benchmark")
    return [(identity, comparison.projection(pose, edits, {}, k, "benchmark"))
            for k, (identity, _) in handles.items()]


def grade_2d(row, truth, selected, fitted, errors):
    row.update(people=len(truth), visible=sum(len(t["visible"]) for t in truth))
    for (idx,p), model in zip(selected, fitted):
        if idx is None:
            continue
        row["matched"] += 1
        target = truth[idx]
        limit = PROTOCOL["maxJointError"] * target["box"][3]
        w,h = p["width"],p["height"]
        for k, xy in target["visible"].items():
            row["matchedVisible"] += 1
            test = {}
            if k in p["joints"] and p["joints"][k]["confidence"] >= PROTOCOL["minConfidence"]:
                pt = p["joints"][k]
                test["raw"] = pt["x"]*w, pt["y"]*h
                if pt["visibility"] == "visible":
                    row["high"] += 1
                    test["highHit"] = test["raw"]
            if "guide" in p:
                a,b,_ = p["guide"][k]
                test["guide"] = a*w, b*h
            for version,fit in model.items():
                if fit:
                    test[version] = fit["projected"][k][:2]
            for method, point in test.items():
                distance = math.dist(xy, point)
                errors[method].append(100*distance/target["box"][3])
                other = "right"+k[4:] if k.startswith("left") else "left"+k[5:]
                if distance <= limit:
                    row[method] += 1
                elif other in target["visible"] and math.dist(point,target["visible"][other]) <= limit:
                    row[method+"OppositeSide"] += 1
                elif any(j!=idx and k in g["visible"] and math.dist(point,g["visible"][k]) <= limit
                         for j,g in enumerate(truth)):
                    row[method+"OtherPerson"] += 1


def grade_depth(row, targets, selected, fitted):
    row["pairs"] += len(targets)
    if len(selected) != 1:
        return
    row["pairsSelected"] += len(targets)
    p = selected[0][1]
    for a,b,label in targets:
        # RelativePose label 1 means joint a is farther away. The viewer
        # camera and the SAM camera use opposite signs for the Z axis.
        if "guide" in p:
            delta = p["guide"][a][2]-p["guide"][b][2]
            row["guideDepth"] += int(delta != 0 and (delta > 0) == label)
        for method,fit in fitted[0].items():
            if fit:
                delta = fit["projected"][a][2]-fit["projected"][b][2]
                row[method+"Depth"] += int(delta != 0 and (delta < 0) == label)


def compare_peers(pose, peer, differences):
    # Strict parity check on the same bytes and detection order. A change
    # in subject count, raw keys or confidence class requires inspection.
    assert all(pose[k] == peer[k] for k in ("width", "height", "digest"))
    assert len(pose["bodies"]) == len(peer["bodies"])
    w,h = pose["width"],pose["height"]
    for a,b in zip(pose["bodies"],peer["bodies"]):
        assert a.keys() == b.keys() and a.get("turn") == b.get("turn")
        assert a["joints"].keys() == b["joints"].keys()
        for k,p in a["joints"].items():
            q = b["joints"][k]
            assert p["visibility"] == q["visibility"]
            differences["xyPx"].append(math.hypot(w*(p["x"]-q["x"]), h*(p["y"]-q["y"])))
            differences["score"].append(abs(p.get("rawScore",p["confidence"])-q.get("rawScore",q["confidence"])))
        for k,(x,y,z) in a.get("guide",{}).items():
            u,v,r = b["guide"][k]
            differences["guidePx"].append(math.hypot(w*(x-u),h*(y-v)))
            differences["relativeDepth"].append(abs(z-r))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=Path, required=True)
    parser.add_argument("--results", type=Path, required=True)
    parser.add_argument("--set", choices=("dev","hold"), required=True)
    parser.add_argument("--details", action="store_true")
    parser.add_argument("--reference", type=Path, help="isolated vision_hmr binary, writes v1 and v2 results")
    parser.add_argument("--profile", choices=("v1","v2","v4"), default="v4")
    parser.add_argument("--peer", type=Path, help="verified results from the other execution device")
    args = parser.parse_args()
    subset = DEV if args.set == "dev" else HOLD
    profiles = dict(v1=job_results.POSE_PROFILE, v2=job_results.POSE_V2, v4=job_results.POSE_V4)
    if args.reference:
        args.results.mkdir(mode=0o700)
        for key in ("v1","v2"):
            (args.results/key).mkdir(mode=0o700)
        for name, checksum in subset.items():
            data = rtmpose.verified(args.samples, name, checksum)
            results = json.loads(subprocess.check_output([str(args.reference.resolve())], input=data))
            for key in ("v1","v2"):
                payload = job_results.validate_pose(results[profiles[key]], profiles[key])
                (args.results/key/(name+".json")).write_text(json.dumps(payload))
        return
    depths = pairs(args.samples)
    cases, inputs, differences = [], [], defaultdict(list)
    for name, checksum in subset.items():
        rtmpose.verified(args.samples, name, checksum)
        path = args.results / (name+".json")
        pose = job_results.validate_pose(json.loads(path.read_bytes()), profiles[args.profile])
        if args.peer:
            peer = json.loads((args.peer/path.name).read_bytes())
            compare_peers(pose, job_results.validate_pose(peer, profiles[args.profile]), differences)
        # A supplementary score also allows a manually boxed subject.
        # Keep the stricter single-candidate denominator unchanged.
        truth = [depths[name]] if name in depths else annotations(args.samples, name)
        selected = select(pose, truth)
        cases.append((name,truth,len(pose["bodies"]),selected))
        inputs.extend(p for _,p in selected)
    fitted = json.loads(subprocess.check_output(["node", str(HERE/"bind_hmr.cjs")],
                                                input=json.dumps(inputs).encode()))
    assert len(fitted) == len(inputs)
    total, errors = Counter(), defaultdict(list)
    for name,truth,detected,selected in cases:
        fits, fitted = fitted[:len(selected)], fitted[len(selected):]
        row = Counter(frames=1, detected=detected, selected=len(selected))
        for (_,p), fit in zip(selected, fits):
            row["guided"] += int("guide" in p)
            row["turn"] += int("turn" in p.get("direction",{}))
            for method,result in fit.items():
                if result:
                    row[method+"Rendered"] += 1
                    row[method+"Original"] += result["original"]
                    row[method+"AllInferred"] += int(result["original"]==0)
        if name in depths:
            pairs_gt = depths[name]["pairs"]
            grade_depth(row, pairs_gt, selected, fits)
            matched = [(item,fit) for item,fit in zip(selected,fits) if item[0] == 0]
            boxed = Counter()
            grade_depth(boxed, pairs_gt, [item for item,_ in matched], [fit for _,fit in matched])
            row.update({"boxed_"+k:v for k,v in boxed.items()})
        else:
            grade_2d(row, truth, selected, fits, errors)
        total.update(row)
        if args.details:
            print(name.split("-")[0],dict(row))
    stats = {k:dict(n=len(v), medianPctHeight=round(median(v),2),
                    p90PctHeight=round(sorted(v)[math.ceil(.9*len(v))-1],2))
             for k,v in errors.items()}
    parity = {k: dict(count=len(v), maximum=max(v)) for k,v in differences.items()}
    print(json.dumps(dict(total, errors=stats, parity=parity), sort_keys=True))


if __name__ == "__main__":
    main()
