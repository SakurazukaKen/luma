#!/bin/sh
# Run as an ordinary user with PostgreSQL 15+ client/server tools on PATH.
set -eu
unset PGHOSTADDR PGSERVICE PGOPTIONS PGPORT
cd "$(dirname "$0")"
root=$(mktemp -d /tmp/luma46.XXXXXX)
export PGHOST="$root" PGUSER=luma PGDATABASE=luma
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
CREATE SCHEMA luma_cache AUTHORIZATION luma;
SQL
python3 archive_scenario.py
python3 restore_scenario.py
