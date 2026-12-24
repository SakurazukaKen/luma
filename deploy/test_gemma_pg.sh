#!/bin/sh
# sh deploy/test_gemma_pg.sh — tiny synthetic PNG fixtures, private PG socket only.
set -eu
cd "$(dirname "$0")"
case "${1:-}" in
    "") scenario=gemma_scenario.py ;;
    nodes|tasks|backfill|pipeline) scenario=backfill_scenario.py ;;
    *) exit 2 ;;
esac
exec env -i PATH="$PATH" SCENARIO="$scenario" MODE="${1:-}" /bin/sh -eu <<'SH'
umask 077
root=$(mktemp -d /private/tmp/luma-gemma.XXXXXXXX)
export HOME="$root" TMPDIR="$root" CFFIXED_USER_HOME="$root" PGHOST="$root"
export PGUSER=luma PGDATABASE=luma PGPASSFILE="$root/pgpass" LUMA_IO_PRESSURE="$root/io"
export WEB_ORIGINALS="$root/originals" LUMA_JOB_ORIGINALS="$root/originals" WEB_PREVIEWS="$root/previews"
cleanup() {
    if [ -f "$root/db/postmaster.pid" ]; then
        pg_ctl -D "$root/db" -m fast -w stop || return 1
    fi
    rm -rf "$root"
}
trap cleanup EXIT
initdb -D "$root/db" -U postgres --auth-local=trust --auth-host=reject -E UTF8 --no-locale >/dev/null
pg_ctl -D "$root/db" -o "-k $root -h ''" -l "$root/log" -w start
test "$(psql -XAt -U postgres -d postgres -c 'SHOW data_directory')" = "$root/db"
psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
python3 -B -s "$SCENARIO" "$root"
SH
