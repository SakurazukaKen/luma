"""Summarize the same serial HTTPS requests as deploy/test_web.sh metadata."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys


def check_container():
    token = os.getenv("LUMA_BENCHMARK")
    if not token or os.getuid() != 70 or os.getgid() != 70 or Path.cwd() != Path("/code"):
        sys.exit("Run via unraid_metadata.sh")
    mounts = {line.split()[4] for line in Path("/proc/self/mountinfo").read_text().splitlines()}
    if (not {"/code", "/tmp"} <= mounts or not os.statvfs("/code").f_flag & os.ST_RDONLY
            or not os.statvfs("/").f_flag & os.ST_RDONLY
            or Path("/tmp/.benchmark").read_text().strip() != token):
        sys.exit("Wrong benchmark mounts")
    active = [name for _, name in socket.if_nameindex()
              if int((Path("/sys/class/net") / name / "flags").read_text(), 16) & 1]
    if active != ["lo"]:
        sys.exit("Expected only loopback")


def row(data):
    def timings(series):
        if not len(series["warm"]) == len(series["freshConnection"]) == 20:
            raise ValueError("Expected two groups of 20 timings")
        first = series["first"]
        warm = sorted(series["warm"])[18]
        fresh = sorted(series["freshConnection"])[18]
        return f"{first:.2f}/{warm:.2f}/{fresh:.2f}"

    return " ".join([str(data["identities"]), f'{data["seedSeconds"]:.3f}',
                     str(data["databaseBaseBytes"]), str(data["databaseBytes"]),
                     *(timings(data["timingsMs"][key]) for key in ("focal", "stars", "rate"))])


def measure(count):
    if count not in (1000, 10000, 300000, 500000):
        sys.exit("Unexpected metadata tier")
    result = subprocess.run(["sh", "deploy/test_web.sh", "metadata", str(count)],
                            capture_output=True, text=True)
    if result.returncode:
        sys.stderr.write(result.stdout + result.stderr)
        sys.exit(result.returncode)
    data, = (json.loads(line) for line in result.stdout.splitlines() if line.startswith('{"identities":'))
    if data["identities"] != count:
        sys.exit("Wrong metadata tier")
    summary = row(data)
    print(json.dumps(data, separators=(",", ":")))
    print(summary, flush=True)


if __name__ == "__main__":
    check_container()
    print(sys.version.split()[0], flush=True)
    subprocess.run(["postgres", "--version"], check=True)
    subprocess.run(["caddy", "version"], check=True)
    measure(int(sys.argv[1]))
