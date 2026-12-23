#!/bin/sh
# Explicit opt-in. This exercise starts a disposable PostgreSQL and Caddy on loopback.
set -eu
cd "$(dirname "$0")/../.."
report=$(python3 -B Benchmarks/Release/lan_metadata.py --loopback 1000)
printf '%s\n' "$report" | python3 -B -c '
import json, sys
data = json.load(sys.stdin)
assert data["identities"] == 1000 and data["databaseBytes"] > data["databaseBaseBytes"] > 0
assert data["transport"] == "loopback" and data["httpsConnections"] == 62
assert set(data["timingsMs"]) == {"focal", "stars", "rate"}
for series in data["timingsMs"].values():
    assert 0 < series["first"] < 30000
    for name in ("warm", "freshConnection"):
        values = series[name]
        assert len(values) == 20 and all(0 < value < 30000 for value in values)
        assert series[name + "P95"] == sorted(values)[18]
print("PASS 1,000 identities, 62 HTTPS connections, 123 timings and six P95s")
'
if error=$(sh Benchmarks/Release/lan_metadata.sh --container 1000 2>&1); then exit 1; fi
case "$error" in
    *"Run via unraid_metadata.sh"*) echo "PASS refused unmounted container invocation" ;;
    *) echo "Unexpected container check" >&2; exit 1 ;;
esac
PYTHONPATH=Benchmarks/Release python3 -B - <<'PY'
import signal, socket
import lan_metadata
signal.alarm(4)
with socket.socket() as raw:
    try:
        lan_metadata.measure(raw, 1000)
    except ValueError as exc:
        assert "authenticated" in str(exc)
    else:
        raise AssertionError("Unauthenticated stream was accepted")
print("PASS refused plain TCP")
PY
# Stop after a successful pilot when the client declines to confirm the result.
PYTHONPATH=Benchmarks/Release python3 -B - <<'PY'
import socket, subprocess
import lan_metadata

def decline(report):
    assert report["identities"] == 1000
    raise InterruptedError("No continuation")

client, service = socket.socketpair()
with client, service, subprocess.Popen(
    ["sh", "Benchmarks/Release/lan_metadata.sh", "--loopback", "1000"],
    stdin=service, stdout=service, stderr=subprocess.DEVNULL) as pilot:
    service.close()
    try:
        lan_metadata.measure(client, 1000, confirm=decline)
    except InterruptedError:
        pass
    else:
        raise AssertionError("Missing acknowledgement did not stop the pilot")
    finally:
        client.close()
    assert pilot.wait(timeout=15) != 0
print("PASS unconfirmed pilot stopped")
PY