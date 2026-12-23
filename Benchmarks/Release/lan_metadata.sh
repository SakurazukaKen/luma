#!/bin/sh
# Private fixture for one synthetic tier in an isolated container or Mac loopback.
# Reserve stdout for the authenticated benchmark stream.
set -eu
umask 077
[ "$#" = 2 ] || { [ "$#" = 3 ] && [ "$3" = --semantic ]; } || exit 2
case "$2" in 1000|10000|300000|500000) ;; *) exit 2 ;; esac
case "$1" in
    --container) PYTHONPATH="$(dirname "$0")" python3 -B -c 'import unraid_metadata; unraid_metadata.check_container()' ;;
    --loopback) [ "$(uname)" = Darwin ] || exit 2 ;;
    *) exit 2 ;;
esac
python3 -B -c '
import os, stat
for fd in (0, 1):
    mode = os.fstat(fd).st_mode
    if not (stat.S_ISSOCK(mode) or stat.S_ISFIFO(mode)):
        raise SystemExit("Use a private socket pair or pipes")
'
cd "$(dirname "$0")/../../deploy"
exec 3>&1 >&2
python3 --version
postgres --version
caddy version
unset PGHOSTADDR PGSERVICE PGOPTIONS PGPORT WEB_TEST_LIGHTROOM WEB_TEST_BROWSER LUMA_SCAN_INTERVAL LUMA_AUTO_ENQUEUE
unset LUMA_JOB_ORIGINALS LUMA_TEST_RUNTIME LUMA_ENCODER LUMA_SHARE_ENCODER
root=$(mktemp -d /tmp/luma48-test.XXXXXX)
export HOME="$root" CFFIXED_USER_HOME="$root" TMPDIR="$root/tmp/"
export PGHOST="$root" PGUSER=luma PGDATABASE=luma
export XDG_CONFIG_HOME="$root/config" WEB_SOCKET="$root/web.sock"
export WEB_IP=127.0.0.1 WEB_BIND=127.0.0.1 LUMA_DEVICE_DIR="$root/devices"
export WEB_PREVIEWS="$root/previews" WEB_ORIGINALS="$root/originals"
cleanup() {
    status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ -s "$root/db/postmaster.pid" ]; then
        pg_ctl -D "$root/db" -w -m fast stop || exit 1
    fi
    case "$root" in
        /tmp/luma48-test.??????) find "$root" -xdev -depth -delete || exit 1 ;;
        *) exit 1 ;;
    esac
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
mkdir "$WEB_PREVIEWS" "$WEB_ORIGINALS" "$root/tmp"
initdb -D "$root/db" -U postgres -A trust >/dev/null
options="-k $root -h '' -c max_parallel_workers=0 -c autovacuum=off -c max_wal_size=128MB -c temp_file_limit=256MB"
pg_ctl -D "$root/db" -o "$options" -l "$root/log" -w start
psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres -c 'CREATE ROLE luma LOGIN' -c 'CREATE DATABASE luma'
psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'GRANT CREATE ON SCHEMA public TO luma'
if [ "${3-}" = --semantic ]; then
    psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'CREATE SCHEMA luma_ai AUTHORIZATION luma'
    export OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1 GOMAXPROCS=1
    export LUMA_ENCODER="$root/query.sock"
    python3 -B -c 'import numpy; print("NumPy", numpy.__version__)'
fi
shift
python3 -B ../Benchmarks/Release/lan_metadata.py --fixture "$@"
