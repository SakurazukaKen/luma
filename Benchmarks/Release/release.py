"""Evaluate #26 release evidence locally. Never modifies runtime configuration."""
import math

LIMITS = {"1000": 900, "10000": None, "300000": None, "500000": 72 * 3600}
SPACE = ("database", "people", "thumb", "preview", "models", "localIndex", "secondVersion", "backups")
SAFETY = ("originals", "manual", "privacy", "isolation", "restore")
REQUIREMENTS = ("approved", "dependencies", "compatible", "usable")
TARGETS = {
    "search": dict(regular=85, complex=75),
    "faces": dict(precision=99, crossMakeupRecall=80, clusterError=1),
    "cos": dict(photoRole=90, artOnlyRole=75, costume=70, unknownHigh=5),
    "photography": dict(subject=95, visibleJoint=90, framing=90, pose=85, pitch=80),
    "mannequin": dict(direction=90),
    "preferences": {},
}
UPPER = {"clusterError", "unknownHigh"}
CHECKS = {
    "search": ("strict", "sameRanking", "shortAndEmptyReviewed", "referenceReviewed"),
    "faces": ("noOverride",),
    "cos": ("otherModels", "heldOutRoles", "workAndBindingReviewed"),
    "photography": ("exifAndSource",),
    "mannequin": ("projection", "leftRight", "depth", "completion", "groupPosition", "mac", "web", "iPad"),
    "preferences": ("burst", "deduplicate", "empty", "group", "editedPose"),
}


def metric(key, target, row):
    upper = key in UPPER
    result = dict(targetPercent=target, relation="<=" if upper else ">=", passed=False)
    if not row:
        return result
    if key in ("regular", "complex"):
        queries = row.get("queries")
        if not isinstance(queries, dict) or not queries:
            return result
        labels, failures = [], []
        for query, votes in queries.items():
            if (not query.strip() or not isinstance(votes, list) or len(votes) > 10
                    or any(v is not None and type(v) is not bool for v in votes)):
                raise ValueError(key)
            labels.extend(votes)
            if votes.count(True) < 10:
                failures.append(query)
        slots = len(queries) * 10
        row = dict(row, counts=[labels.count(True), slots], coverage=[len(labels), slots],
                   unknown=[labels.count(None), len(labels)], failures=failures)
    hits, total = row["counts"]
    covered, eligible = row["coverage"]
    unknown, population = row["unknown"]
    if (not all(type(v) is int and v >= 0 for v in
                (hits, total, covered, eligible, unknown, population, row["sessions"]))
            or hits > total or covered > eligible or unknown > population
            or not isinstance(row["failures"], list)):
        raise ValueError(key)
    complete = total and eligible and population and row["sessions"]
    if key in ("regular", "complex"):
        complete = complete and not unknown and total == eligible and population == covered and hits <= covered
    else:
        denominator = covered if key in ("precision", "clusterError") else eligible
        complete = (complete and eligible == population and covered + unknown == eligible
                    and total == denominator and hits <= covered)
    if hits != (0 if upper else total) and not row["failures"]:
        complete = False
    passed = hits * 100 <= total * target if upper else hits * 100 >= total * target
    result["passed"] = bool(complete and passed)
    return dict(row, **result, rate=hits / total if total else None,
                coverageRate=covered / eligible if eligible else None,
                unknownRate=unknown / population if population else None)


def module(name, row, blind):
    missing = [k for k in REQUIREMENTS if row.get(k) is not True]
    missing.extend(k for k in ("version", "license")
                   if not isinstance(row.get(k), str) or not row[k].strip())
    if "license" not in missing and row["license"].strip().casefold() in {
            "unknown", "incompatible", "unapproved", "none", "tbd", "n/a", "未知", "不明", "不兼容"}:
        missing.append("license")
    checks = [k for k in CHECKS[name] if row.get("checks", {}).get(k) is not True]
    metrics = {k: metric(k, t, row.get("metrics", {}).get(k)) for k, t in TARGETS[name].items()}
    quality = blind and not checks and all(m["passed"] for m in metrics.values())
    return dict(row, missing=missing, missingChecks=checks, metrics=metrics, qualityPassed=quality,
                mode="disabled" if missing else "experimental")


def number(x):
    return type(x) in (float, int) and math.isfinite(x) and x > 0


def p95(samples):
    if not isinstance(samples, list) or len(samples) < 20 or not all(map(number, samples)):
        return None
    return sorted(samples)[math.ceil(.95 * len(samples)) - 1]


def measure(row, limit):
    mac = p95(row.get("macMs"))
    web = p95(row.get("webMs"))
    basic = row.get("basicSeconds")
    sizes = [row.get("bytes", {}).get(k) for k in SPACE]
    total = sum(sizes) if all(type(x) is int and x > 0 for x in sizes) else None
    passed = (row.get("complete") is True and number(basic) and (limit is None or basic <= limit)
              and mac is not None and mac <= 300 and web is not None and web <= 800
              and number(row.get("wifiSeconds")) and total is not None)
    return dict(row, basicLimitSeconds=limit, macP95Ms=mac, webP95Ms=web, totalBytes=total, passed=passed)


def report(evidence):
    safety = evidence.get("safety", {})
    blocked = [k for k in SAFETY if safety.get(k) is not True]
    modules = {k: module(k, evidence.get("modules", {}).get(k, {}), evidence.get("blind") is True)
               for k in TARGETS}
    if modules["faces"].get("checks", {}).get("noOverride") is False and "manual" not in blocked:
        blocked.append("manual")
    stages = {k: measure(evidence.get("measured", {}).get(k, {}), limit) for k, limit in LIMITS.items()}
    passed = evidence.get("target") is True and all(stage["passed"] for stage in stages.values())
    if passed and not blocked:
        for row in modules.values():
            if not row["missing"] and row["qualityPassed"]:
                row["mode"] = "default"
    return dict(evidence, blockedBy=blocked, modules=modules, measured=stages, performancePassed=passed)


def template():
    modules = {k: dict(**dict.fromkeys(REQUIREMENTS), license=None, version=None,
                       checks=dict.fromkeys(CHECKS[k]), metrics=dict.fromkeys(TARGETS[k]))
               for k in TARGETS}
    stages = {k: dict(complete=None, basicSeconds=None, macMs=[], webMs=[], wifiSeconds=None,
                      wifiBytes=None, cosSeconds=None, fittingSeconds=None, bytes=dict.fromkeys(SPACE))
              for k in LIMITS}
    return dict(target=None, blind=None, safety=dict.fromkeys(SAFETY), modules=modules, measured=stages)


if __name__ == "__main__":
    import argparse
    import json

    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--template", action="store_true")
    source.add_argument("evidence", nargs="?", type=argparse.FileType("r", encoding="utf-8"))
    args = parser.parse_args()
    try:
        result = template() if args.template else report(json.load(args.evidence))
        print(json.dumps(result, ensure_ascii=False, allow_nan=False, indent=2))
    except (AttributeError, ValueError, KeyError, TypeError, OverflowError) as error:
        parser.error(f"Invalid evidence: {error}")
    if result.get("blockedBy"):
        raise SystemExit(1)
