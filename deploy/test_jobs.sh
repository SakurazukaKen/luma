#!/bin/sh
set -eu
unset PGHOSTADDR PGSERVICE PGOPTIONS PGPORT
cd "$(dirname "$0")"
root=$(mktemp -d /tmp/luma62.XXXXXX)
export PGHOST="$root" PGUSER=luma PGDATABASE=luma HOME="$root" CFFIXED_USER_HOME="$root"
export LUMA_IO_PRESSURE="$root/io" LUMA_DEVICE_DIR="$root/devices" LUMA_JOB_ORIGINALS="$root/originals"
initdb -D "$root/db" -U postgres -A trust >/dev/null
pg_ctl -D "$root/db" -o "-k $root -h ''" -l "$root/log" -w start
trap 'pg_ctl -D "$root/db" -m fast stop && rm -rf "$root"' EXIT
psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
REVOKE ALL ON DATABASE luma FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE luma TO luma;
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
if [ -n "${LUMA_TEST_RUNTIME:-}" ] || [ "${LUMA_TEST_WORKER:-}" = 1 ]; then
    sh build_worker.sh "$root/node"
    swiftc -j2 -swift-version 5 ../Sources/MacDevice.swift WorkerLoop.swift test_worker_loop.swift -o "$root/worker-test"
fi
if [ "${LUMA_TEST_WORKER:-}" = 1 ]; then
    swiftc -j2 -swift-version 5 ../Sources/NormalizedBox.swift ../Sources/SubjectPose.swift PoseWorker.swift test_pose_worker.swift -o "$root/pose-test"
    "$root/pose-test"
fi
python3 job_scenario.py
