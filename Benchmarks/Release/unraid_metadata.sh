#!/bin/bash
# Private SSD scratch only. No existing database, photo library, credentials or published ports.
set -euo pipefail
umask 077

die() { echo "$*" >&2; exit 1; }

engine() { docker --config "$scratch/client" --host unix:///var/run/docker.sock "$@"; }

free_kib() { df -Pk "$1" | awk 'END {print $4}'; }

check_pool() {
    [[ "$parent" = /mnt/meta/database && -d "$parent" && "$(realpath -e "$parent")" = "$parent" &&
       "$(findmnt -rn -T "$parent" -o TARGET,FSTYPE)" = "/mnt/meta btrfs" ]] || die "Missing meta SSD mount"
    [[ "$(free_kib "$parent")" -ge 4194304 ]] || die "Need 4 GiB free on SSD"
}

check_resources() {
    local free memory load cpus
    check_pool
    owned || die "Scratch identity changed"
    free=$(free_kib "$docker_root")
    memory=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    read -r load _ < /proc/loadavg
    cpus=$(nproc)
    echo "free KiB docker=$free SSD=$(free_kib "$parent") RAM=$memory load1=$load cpus=$cpus"
    [[ $free -ge $1 && $memory -ge 4194304 ]] || die "Insufficient Docker space or memory"
    awk -v host_load="$load" -v n="$cpus" 'BEGIN {exit !(host_load < 0.75*n)}' || die "Host busy"
}

identity() {
    if [[ "$OSTYPE" = darwin* ]]; then stat -f '%d:%i' "$1"; else stat -c '%d:%i' "$1"; fi
}

owned() {
    [[ "$scratch" = "$parent"/.luma90.???????????? && -d "$scratch" && ! -L "$scratch" &&
       "${scratch_id%%:*}" = "${parent_id%%:*}" &&
       "$(identity "$parent")" = "$parent_id" && "$(identity "$scratch")" = "$scratch_id" ]]
}

cleanup() {
    local status=$? id remaining
    trap - EXIT
    trap '' INT TERM HUP
    owned || die "Scratch identity changed, refusing cleanup"
    if [[ -f "$scratch/container.id" ]]; then
        id=$(<"$scratch/container.id")
        remaining=$(engine container ls -aq --no-trunc --filter "label=luma.benchmark=$name")
        if [[ -n "$remaining" ]]; then
            [[ "$id" =~ ^[0-9a-f]{64}$ && "$remaining" = "$id" ]] || die "Container identity changed"
            engine container rm -f "$id" >/dev/null
        fi
    fi
    if [[ -s "$scratch/image.id" ]]; then
        id=$(<"$scratch/image.id")
        if [[ "$id" =~ ^sha256:[0-9a-f]{64}$ && "$(engine image inspect "$name" --format '{{.Id}}')" = "$id" ]]; then
            engine image rm --no-prune "$name" >/dev/null || status=1
        else
            echo "Image identity changed, retaining tag" >&2
            status=1
        fi
    fi
    owned || die "Scratch identity changed, refusing cleanup"
    find "$scratch" -xdev -depth -delete || status=1
    echo "metadata exit $status"
    exit "$status"
}

reserve() {
    parent_id=$(identity "$parent")
    scratch=$(mktemp -d "$parent/.luma90.XXXXXXXXXXXX")
    scratch_id=$(identity "$scratch")
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
}

stage_code() {
    local dest="$scratch/code"
    install -d -m 755 "$dest" "$dest/deploy" "$dest/deploy/web" "$dest/Benchmarks" "$dest/Benchmarks/Release"
    install -m 644 deploy/{Caddyfile,test_web.sh,web_scenario.py,webapp.py,server.py,device_client.py,pose_fixture.py} \
        deploy/{ai_paths,analysis_admin,comparison,gallery,ingest,job_input,job_results,jobs,mirror,people,poses,protection}.py \
        deploy/{query_cpu,ratings,retrieval,scheduler,views}.py "$dest/deploy/"
    install -m 644 deploy/web/login.html "$dest/deploy/web/"
    install -m 644 Benchmarks/Release/{unraid_metadata,metadata,web}.py "$dest/Benchmarks/Release/"
}

launch() {
    local n
    name="luma90-$(openssl rand -hex 12)"
    echo "$name SSD=$scratch"
    unset DOCKER_CONTEXT DOCKER_HOST DOCKER_AUTH_CONFIG DOCKER_TLS_VERIFY DOCKER_CERT_PATH
    export DOCKER_BUILDKIT=0
    install -d -m 700 "$scratch/client"
    docker_root=$(engine info --format '{{.DockerRootDir}}')
    check_resources 2883584
    engine image inspect postgres:15-alpine --format '{{.Id}}'
    stage_code
    # Standard input contains only the Dockerfile. Copy Caddy without file
    # capabilities so execution with ALL dropped works even if packaged with setcap.
    engine build --pull=false --force-rm --memory 512m --cpu-quota 100000 --iidfile "$scratch/image.id" \
        -t "$name" - <<'DOCKERFILE'
FROM postgres:15-alpine
RUN grep -q '^3\.23\.' /etc/alpine-release && test "$(id -u postgres):$(id -g postgres)" = 70:70 \
    && apk add --no-cache caddy py3-psycopg py3-typing-extensions py3-exifread py3-pillow py3-numpy py3-aiohttp py3-argon2-cffi \
    && exe="$(command -v caddy)" && cp "$exe" "$exe.local" && mv "$exe.local" "$exe" \
    && OPENBLAS_NUM_THREADS=1 OMP_NUM_THREADS=1 python3 -c 'import psycopg, exifread, PIL, numpy, aiohttp, argon2'
DOCKERFILE
    image=$(<"$scratch/image.id")
    [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || die "Missing test image"
    echo "n seed_s base_B db_B focal_ms stars_ms rate_ms (first/warm95/fresh95)"
    install -d -o 70 -g 70 -m 700 "$scratch/tmp"
    echo "$name" > "$scratch/tmp/.benchmark"
    chmod 644 "$scratch/tmp/.benchmark"
    for n in "${tiers[@]}"; do
        check_resources 2621440
        echo "start $n $(date -u +%FT%TZ)"
        engine run --pull=never --rm --name "$name-$n" --label "luma.benchmark=$name" \
            --cidfile "$scratch/container.id" --network none --user 70:70 --read-only \
            --cap-drop ALL --security-opt no-new-privileges --cpus 1 --memory 768m --memory-swap 768m --pids-limit 96 \
            --tmpfs /var/lib/postgresql/data:ro,size=1m \
            --mount "type=bind,src=$scratch/code,dst=/code,readonly" --workdir /code \
            --mount "type=bind,src=$scratch/tmp,dst=/tmp" --env "LUMA_BENCHMARK=$name" \
            --env OPENBLAS_NUM_THREADS=1 --env OMP_NUM_THREADS=1 --env GOMAXPROCS=1 --env PYTHONDONTWRITEBYTECODE=1 \
            --entrypoint python3 "$image" -B Benchmarks/Release/unraid_metadata.py "$n"
        if [[ -e "$scratch/container.id" ]]; then mv "$scratch/container.id" "$scratch/$n.id"; fi
    done
    echo "Docker free KiB after tiers: $(free_kib "$docker_root")"
}

reserve_on_unraid() {
    [[ $EUID = 0 && "$(uname -sm)" = "Linux x86_64" ]] || die "Use the Unraid root console"
    exec 9<"$0"
    flock -n 9 || die "Another benchmark is running"
    cd "$(dirname "$0")/../.."
    readonly parent=/mnt/meta/database
    check_pool
    reserve
}

main() {
    [[ $# = 1 ]] || die "Use pilot, remaining or all, without paths"
    case "$1" in
        pilot) tiers=(1000) ;;
        remaining) tiers=(10000 300000 500000) ;;
        all) tiers=(1000 10000 300000 500000) ;;
        *) die "Use pilot, remaining or all" ;;
    esac
    reserve_on_unraid
    launch
}

if [[ "$0" = "${BASH_SOURCE[0]}" ]]; then main "$@"; fi
