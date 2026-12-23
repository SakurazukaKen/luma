#!/bin/sh
set -eu
unset PGHOSTADDR PGSERVICE PGOPTIONS PGPORT
cd "$(dirname "$0")"
root=$(mktemp -d /tmp/luma40.XXXXXX)
export PGHOST="$root" PGUSER=luma PGDATABASE=luma
initdb -D "$root/db" -U postgres -A trust >/dev/null
pg_ctl -D "$root/db" -o "-k $root -h ''" -l "$root/log" -w start
trap 'pg_ctl -D "$root/db" -m fast stop && rm -rf "$root"' EXIT
admin() { psql -X -v ON_ERROR_STOP=1 -U postgres -d "$1" -c "$2"; }
admin postgres "CREATE ROLE luma LOGIN"
admin postgres "CREATE DATABASE luma"
admin luma "REVOKE ALL ON DATABASE luma FROM PUBLIC"
admin luma "GRANT CONNECT ON DATABASE luma TO luma"
admin luma "REVOKE CREATE ON SCHEMA public FROM PUBLIC"
python3 server.py --database-only 2>&1 | grep "CREATE"
admin luma "GRANT CREATE ON SCHEMA public TO luma"
python3 server.py --database-only 2>&1 | grep "GRANT TEMPORARY ON DATABASE luma TO luma"
admin luma "GRANT TEMPORARY ON DATABASE luma TO luma"
python3 server.py --database-only
if [ "${1:-}" = "--ingest-batches" ]; then
    python3 ingest_batches_scenario.py
    exit
fi
export LUMA_DEVICE_DIR="$root/devices"
python3 device_scenario.py
if [ "$(uname)" = Darwin ]; then
    export TRANSFER_TEST="$root/transfer" HOME="$root" CFFIXED_USER_HOME="$root"
    sh ../Tests/build-isolated.sh "$TRANSFER_TEST" -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) test_transfer.swift test_sync.swift test_protection.swift
fi
if [ "${1:-}" = "--protection" ]; then
    CFFIXED_USER_HOME="$root" python3 protection_scenario.py
else
    CFFIXED_USER_HOME="$root" python3 ingest_scenario.py
fi
admin luma "ALTER ROLE luma CREATEDB"
LUMA_DEVICE_DIR="$root/devices" python3 devices.py list 2>&1 | grep "CREATEDB"
python3 server.py --database-only 2>&1 | grep "CREATEDB"
