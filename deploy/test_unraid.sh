#!/bin/bash
# Dedicated NAS restore drill. Never pass real original, database or backup directories.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
die() { echo "$*" >&2; exit 1; }
[[ $# = 2 ]] || die "usage: bash test_unraid.sh SSD-parent HDD-parent"
for base in "$@"; do
    [[ "$base" =~ ^/mnt/[a-zA-Z0-9_-]+/[a-zA-Z0-9_/-]+$ && "$base" != /mnt/user*/* &&
       -d "$base" && "$(realpath -e "$base")" = "$base" ]] || die "Use existing physical pool paths"
    mount=${base#/mnt/}
    [[ "$(findmnt -rn -T "$base" -o TARGET)" = "/mnt/${mount%%/*}" ]] || die "Missing pool mount"
    [[ "$(df -Pk "$base" | awk 'END { print $4 }')" -ge 2097152 ]] || die "Need 2 GiB free per pool"
done
ssd_dev=$(stat -c %d "$1")
hdd_dev=$(stat -c %d "$2")
[[ "$ssd_dev" != "$hdd_dev" ]] || die "Need independent filesystems"
[[ $EUID = 0 ]] || die "Run on the NAS console as root"
export DOCKER_BUILDKIT=0
engine() { docker --host unix:///var/run/docker.sock "$@"; }
engine image inspect postgres:15-alpine --format '{{.Id}}'
docker_root=$(engine info --format '{{.DockerRootDir}}')
check_space() {
    local free
    free=$(df -Pk "$docker_root" | awk 'END { print $4 }')
    echo "Docker free KiB: $free"
    [[ $free -ge "$1" ]] || die "Insufficient Docker space"
}
check_space 3145728
name="luma91-$(openssl rand -hex 12)"
source ./unraid_scratch.sh
reserve "$1" "$2"
echo "$name SSD=$ssd HDD=$hdd"
[[ "$(stat -c %d "$ssd")" = "$ssd_dev" && "$(stat -c %d "$hdd")" = "$hdd_dev" ]] || die "Pool changed"
install -d -o 70 -g 70 -m 700 "$ssd/data" "$ssd/cache" "$hdd/backup" "$hdd/photos"
echo "$name" > "$ssd/cache/.drill"
chmod 644 "$ssd/cache/.drill"
install -d -m 755 "$ssd/code"
install -m 644 server.py devices.py backup_verify.py device_client.py device_scenario.py pose_fixture.py archives.py restore.py \
    ai_paths.py ingest.py renditions.py protection.py jobs.py dispatch_jobs.py face_groups.py face_regroup.py face_history.py rated_jobs.py scheduler.py job_input.py job_results.py mirror.py query_cpu.py ratings.py \
    photo_sets.py people.py views.py poses.py retrieval.py gallery.py comparison.py surface_store.py analysis_admin.py two_pool_scenario.py "$ssd/code/"
# No source, credentials or library are in the build context.
engine build --pull=false --force-rm --memory 512m --cpu-quota 100000 -t "$name" - <<'DOCKERFILE'
FROM postgres:15-alpine
RUN apk add --no-cache openssl py3-psycopg py3-typing-extensions py3-exifread py3-pillow py3-numpy py3-aiohttp \
    && OPENBLAS_NUM_THREADS=1 python3 -c 'import psycopg, exifread, PIL, numpy, aiohttp; print(psycopg.__version__)'
DOCKERFILE
image=$(engine image inspect "$name" --format '{{.Id}}')
check_space 2621440
stage() {
    local action=$1
    shift
    echo "start $action $(date -u +%FT%TZ)"
    engine run --pull=never --rm --name "$name-$action" --network none --read-only --user 70:70 \
        --cap-drop ALL --security-opt no-new-privileges --cpus 1 --memory 512m --pids-limit 96 \
        --tmpfs /var/lib/postgresql/data:rw,size=16m --tmpfs /tmp:rw,size=32m,mode=1777 \
        --mount "type=bind,src=$ssd/code,dst=/code,readonly" --workdir /code \
        --mount "type=bind,src=$ssd/cache,dst=/cache" "$@" \
        --env OPENBLAS_NUM_THREADS=1 --env OMP_NUM_THREADS=1 \
        --env "LUMA_DRILL=$name" --entrypoint python3 "$image" -B two_pool_scenario.py "$action"
}
stage fixtures --mount "type=bind,src=$hdd/photos,dst=/originals" --mount "type=bind,src=$hdd/backup,dst=/backup" \
    --mount "type=bind,src=$ssd/data,dst=/data"
stage seed --mount "type=bind,src=$hdd/photos,dst=/originals,readonly" --mount "type=bind,src=$hdd/backup,dst=/backup" \
    --mount "type=bind,src=$ssd/data,dst=/data"
stage recover --mount "type=bind,src=$hdd/photos,dst=/originals,readonly" --mount "type=bind,src=$hdd/backup,dst=/backup,readonly"
