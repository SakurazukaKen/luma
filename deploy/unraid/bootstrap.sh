#!/bin/sh
# Run once as the database service user, with an empty PGDATA bind mount.
set -eu
umask 077
: "${PGDATA:?Set PGDATA to an empty directory}"
if [ ! -d "$PGDATA" ] || [ "$(cd "$PGDATA" && pwd -P)" != "$PGDATA" ] || [ -n "$(ls -A "$PGDATA")" ]; then
    echo "PGDATA must be a new, empty physical directory" >&2
    exit 1
fi

# Bootstrap on a private socket, never a live instance supplied via libpq.
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS PGPORT PGUSER PGDATABASE PGPASSWORD PGPASSFILE
owner=$(id -un)
case "$owner" in ""|*[!A-Za-z0-9_]*) echo "Invalid database service user" >&2; exit 1 ;; esac
initdb -D "$PGDATA" -U "$owner" --auth-local=peer --auth-host=reject -E UTF8 --locale=C
printf 'local all %s peer\nlocal luma luma peer map=private\n' "$owner" > "$PGDATA/pg_hba.conf"
printf '%s\n' "private lumasvc luma" "private lumaweb luma" > "$PGDATA/pg_ident.conf"

socket=$(mktemp -d /tmp/luma-db.XXXXXX)
pg_ctl -D "$PGDATA" -o "-k $socket -h ''" -l "$socket/log" -w start
trap 'pg_ctl -D "$PGDATA" -m fast -w stop' EXIT
psql -Xw -h "$socket" -U "$owner" -d postgres -v ON_ERROR_STOP=1 <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
REVOKE ALL ON DATABASE luma FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE luma TO luma;
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
pg_ctl -D "$PGDATA" -m fast -w stop
trap - EXIT
rm "$socket/log"
rmdir "$socket"
touch "$PGDATA/.luma-ready"
