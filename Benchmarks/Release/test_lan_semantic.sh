#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
report=$(python3 -B Benchmarks/Release/lan_metadata.py --loopback 1000 --semantic)
printf '%s\n' "$report" | python3 -B -c '
import json, sys
r = json.load(sys.stdin)
assert r["identities"] == 1000 and r["databaseBytes"] > r["databaseBaseBytes"] > 0
assert r["transport"] == "loopback" and r["httpsConnections"] == 1
assert r["eligibleAndCovered"] == {"all": [990, 932], "strict": [396, 374]}
assert r["maxRSSBytes"] > 0
assert set(r["timingsMs"]) == {"all", "strict"}
for series in r["timingsMs"].values():
    assert 0 < series["first"] < 90000
    assert len(series["warm"]) == 20 and series["p95"] == sorted(series["warm"])[18]
print("PASS authenticated semantic HTTPS, 42 measurements and coverage")
'
