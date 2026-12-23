#!/bin/sh
# Dedicated temporary database, CA, Unix socket and loopback TLS listener.
set -eu
if [ "${1:-}" = first-sync ] || [ "${1:-}" = hot-semantic ] || [ "${1:-}" = web-cos ]; then
    case "${2-1000}:$#" in
        1000:1|1000:2|10000:2|300000:2|500000:2) ;;
        *) echo "usage: sh deploy/test_web.sh $1 [1000|10000|300000|500000]" >&2; exit 2 ;;
    esac
fi
unset PGHOSTADDR PGSERVICE PGOPTIONS PGPORT WEB_TEST_LIGHTROOM WEB_TEST_BROWSER LUMA_SCAN_INTERVAL LUMA_GEMMA_AUTO_ENQUEUE
unset LUMA_SURFACE_SOCKET LUMA_SURFACE_WEB_UID LUMA_SURFACE_SERVER_UID
cd "$(dirname "$0")"
if [ "${1:-}" = roundtrip ]; then
    [ "$(uname)" = Darwin ] || { echo 'roundtrip requires macOS' >&2; exit 1; }
    shift
    usage_roundtrip() {
        echo 'usage: sh test_web.sh roundtrip [--webkit|--chromium|--pwa] [--lightroom] [--mounted-smb scratch host/share nonce]' >&2
        exit 2
    }
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --webkit|--chromium|--pwa)
                [ -z "${WEB_TEST_BROWSER:-}" ] || { echo 'choose one browser' >&2; exit 2; }
                export WEB_TEST_BROWSER="${1#--}"
                ;;
            --lightroom) export WEB_TEST_LIGHTROOM=1 ;;
            --mounted-smb)
                [ "$#" = 4 ] || usage_roundtrip
                break
                ;;
            *) usage_roundtrip ;;
        esac
        shift
    done
    set -- roundtrip "$@"
    # /tmp is a symlink on macOS. Real release checks refuse linked ancestors.
    root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)luma57-test.XXXXXX")
    mkdir "$root/tmp"
    export TMPDIR="$root/tmp/"
elif [ "${1:-}" = semantic ] || [ "${1:-}" = outage ] || [ "${1:-}" = outage-core ]; then
    if [ "$1" != semantic ] && [ "$#" -gt 1 ]; then
        if [ "$1" != outage-core ]; then
            echo '--mounted-smb and --windows require outage-core' >&2
            exit 2
        fi
        (shift; python3 -B outage_peer.py "$@")
    fi
    # Exercise the native reference reader without traversing the /tmp symlink.
    root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)luma48-test.XXXXXX")
elif [ "${1:-}" = hot-semantic ] || [ "${1:-}" = web-cos ]; then
    base=${TMPDIR:-/tmp}
    case "$base" in /*[!a-zA-Z0-9_./-]*|[!/]*) echo 'Use a simple absolute TMPDIR' >&2; exit 2 ;; esac
    root=$(mktemp -d "${base%/}/luma48-test.XXXXXX")
else
    root=$(mktemp -d /tmp/luma48-test.XXXXXX)
fi
export HOME="$root" CFFIXED_USER_HOME="$root"
export PGHOST="$root" PGUSER=luma PGDATABASE=luma
export XDG_DATA_HOME="$root/data" XDG_CONFIG_HOME="$root/config" WEB_SOCKET="$root/web.sock"
export WEB_IP=127.0.0.1 WEB_BIND=127.0.0.1
export WEB_PREVIEWS="$root/previews" WEB_ORIGINALS="$root/originals"
mkdir "$WEB_PREVIEWS" "$WEB_ORIGINALS"
export LUMA_DEVICE_DIR="$root/devices"
initdb -D "$root/db" -U postgres -A trust >/dev/null
options="-k $root -h ''"
if [ "${1:-}" = metadata ] || [ "${1:-}" = first-sync ] || [ "${1:-}" = hot-semantic ] || [ "${1:-}" = web-cos ]; then
    options="$options -c max_parallel_workers=0 -c autovacuum=off -c max_wal_size=128MB -c temp_file_limit=256MB"
fi
pg_ctl -D "$root/db" -o "$options" -l "$root/log" -w start
cleanup() {
    pg_ctl -D "$root/db" -m fast stop || return 1
    if [ "${WEB_TEST_LIGHTROOM:-}" = 1 ]; then
        echo "保留隔离目录。停用测试插件、关闭测试目录后可删除 $root"
    else
        rm -rf "$root"
    fi
}
trap cleanup EXIT
psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres -c 'CREATE ROLE luma LOGIN' -c 'CREATE DATABASE luma'
psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'GRANT CREATE ON SCHEMA public TO luma'
unset WEB_TEST_MAC WEB_TEST_OFFLINE
if [ "${1:-}" = offline ]; then
    export WEB_TEST_OFFLINE="$root/offline"
    sh ../Tests/build-isolated.sh "$WEB_TEST_OFFLINE" -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 \
        -whole-module-optimization -Onone $(find ../Sources -name '*.swift' ! -name main.swift) test_offline.swift
    python3 web_scenario.py Gallery.test_offline_thumbnails
    exit
fi
if [ "${1:-}" = web-cos ]; then
    unset LUMA_GEMMA_ENCODER LUMA_SHARE_ENCODER LUMA_TEST_RUNTIME LUMA_JOB_ORIGINALS
    mkdir "$root/tmp"
    export TMPDIR="$root/tmp/" OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1 GOMAXPROCS=1
    PYTHONPATH=. python3 ../Benchmarks/Release/web_cos.py "${2:-1000}"
    exit
fi
if [ "${1:-}" = outage-core ] || [ "${1:-}" = outage ]; then
    swiftc -j1 -swift-version 5 -parse-as-library test_outage_browser.swift -o "$root/browser"
fi
if [ "${1:-}" = outage-core ]; then
    export LUMA_JOB_ORIGINALS="$WEB_ORIGINALS" LUMA_IO_PRESSURE="$root/io"
    unset LUMA_GEMMA_ENCODER LUMA_SHARE_ENCODER LUMA_TEST_RUNTIME
    psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'CREATE SCHEMA luma_ai AUTHORIZATION luma'
    sh ../Tests/build-isolated.sh "$root/offline" -j1 -whole-module-optimization -Onone -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) WorkerLoop.swift test_smb_target.swift test_outage.swift
    if [ "$#" = 1 ]; then
        python3 -m unittest -v outage_scenario.Outage.test_caddy_core
    else
        shift
        python3 outage_scenario.py "$@"
    fi
    exit
fi
if [ "${1:-}" = comparison ] || [ "${1:-}" = surface ]; then
    scenario=$1
    shift
    case "${1:-}" in
        --webkit|--chromium) export WEB_TEST_BROWSER="${1#--}"; shift ;;
    esac
    mkdir "$root/tmp"
    export TMPDIR="$root/tmp/" LUMA_JOB_ORIGINALS="$WEB_ORIGINALS" LUMA_IO_PRESSURE="$root/io"
    unset LUMA_GEMMA_ENCODER LUMA_SHARE_ENCODER LUMA_TEST_RUNTIME
    psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'CREATE SCHEMA luma_ai AUTHORIZATION luma'
    if [ "$scenario" = surface ]; then
        mkdir -m 700 "$root/surface"
        export LUMA_SURFACE_SOCKET="$root/surface/worker.sock"
    fi
    python3 "${scenario}_scenario.py" "$@"
    exit
fi
if [ "${1:-}" = first-sync ] || [ "${1:-}" = hot-semantic ]; then
    unset LUMA_GEMMA_ENCODER LUMA_SHARE_ENCODER LUMA_TEST_RUNTIME LUMA_JOB_ORIGINALS
    psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'CREATE SCHEMA luma_ai AUTHORIZATION luma'
    mkdir "$root/tmp"
    export TMPDIR="$root/tmp/"
    if [ "$1" = hot-semantic ]; then
        export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1 GOMAXPROCS=1
        export LUMA_GEMMA_ENCODER="$root/query.sock"
        PYTHONPATH=. python3 ../Benchmarks/Release/hot_semantic.py "${2:-1000}"
        exit
    fi
    sh ../Tests/build-isolated.sh "$root/first" -j1 -whole-module-optimization -Onone -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) ../Benchmarks/Release/FirstSync.swift
    PYTHONPATH=. python3 ../Benchmarks/Release/first_sync.py "${2:-1000}"
    exit
fi
if [ "${1:-}" = sync-scale ]; then
    sh ../Tests/build-isolated.sh "$root/sync" -j2 -whole-module-optimization -Onone -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) ../Benchmarks/Release/SyncScale.swift
    PYTHONPATH=. python3 ../Benchmarks/Release/sync_scale.py "${2:-1000}"
    exit
fi
if [ "${1:-}" = scale ]; then
    PYTHONPATH=. python3 ../Benchmarks/Release/web.py "${2:-1000}"
    exit
fi
if [ "${1:-}" = metadata ]; then
    PYTHONPATH=. python3 ../Benchmarks/Release/metadata.py "${2:-1000}"
    exit
fi
if [ "${1:-}" = schedule ] || [ "${1:-}" = scope ] || [ "${1:-}" = modules ] || [ "${1:-}" = inventory ]; then
    mkdir "$root/tmp"
    export TMPDIR="$root/tmp/"
    export LUMA_JOB_ORIGINALS="$WEB_ORIGINALS"
    export LUMA_IO_PRESSURE="$root/io" LUMA_WORKER_TTL=2
    if [ "$1" = modules ]; then export LUMA_GEMMA_ENCODER="$root/query.sock"; fi
    if [ "$1" != inventory ]; then
        psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c "CREATE SCHEMA luma_ai AUTHORIZATION luma"
    fi
    if [ "$1" = schedule ] && [ "${LUMA_TEST_WORKER_LOOP:-}" = 1 ]; then
        swiftc -j1 -swift-version 5 ../Sources/MacDevice.swift WorkerLoop.swift test_worker_loop.swift -o "$root/worker-test"
    fi
    python3 -m unittest -v "${1}_scenario"
    exit
fi
if [ "${1:-}" = semantic ] || [ "${1:-}" = outage ]; then
    : "${LUMA_TEST_RUNTIME:?provide a trusted runtime}"
    export LUMA_JOB_ORIGINALS="$WEB_ORIGINALS"
    export LUMA_GEMMA_ENCODER="$root/query.sock"
    psql -X -v ON_ERROR_STOP=1 -U postgres -d luma -c 'CREATE SCHEMA luma_ai AUTHORIZATION luma'
    if [ "$1" = outage ]; then
        sh build_worker.sh "$root/node"
    fi
    sh ../Tests/build-isolated.sh "$root/offline" -j2 -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) WorkerLoop.swift test_smb_target.swift "test_$1.swift"
    if [ "$1" = outage ]; then
        python3 -m unittest -v outage_scenario.Outage.test_caddy_only
    else
        python3 -m unittest -v semantic_scenario
    fi
    exit
fi
if [ "${1:-}" = roundtrip ]; then
    export WEB_TEST_MAC="$root/driver"
    sh ../Tests/build-isolated.sh "$WEB_TEST_MAC" -j2 -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) test_smb_target.swift test_roundtrip.swift
    if [ "$#" = 1 ]; then
        python3 -m unittest -v roundtrip_catalog_scenario roundtrip_scenario
    else
        shift
        python3 -m unittest -v roundtrip_catalog_scenario
        python3 roundtrip_scenario.py "$@"
    fi
    exit
fi
if [ "$(uname)" = Darwin ]; then
    export WEB_TEST_MAC="$root/mac_reader"
    sh ../Tests/build-isolated.sh "$WEB_TEST_MAC" -j3 -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) test_web_rating.swift
fi
CFFIXED_USER_HOME="$root" python3 web_scenario.py "$@"
