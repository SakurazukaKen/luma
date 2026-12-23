#!/bin/bash
# Isolated JPEG preview on a private Unraid installation. Never attach to a pre-existing DB.
set -euo pipefail
umask 077
die() { printf '%s\n' "$*" >&2; exit 1; }

cd -P -- "$(dirname -- "$0")"
readonly ssd=$PWD
[[ $EUID = 0 && -f /etc/unraid-version && -S /var/run/docker.sock &&
   $ssd =~ ^/mnt/meta/database/\.luma26-[0-9a-f]{12}$ &&
   $(stat -c '%u:%a' .) = 0:700 &&
   $(findmnt -rn -T . -o TARGET,FSTYPE) = "/mnt/meta btrfs" ]] ||
    die 'Expected a private Unraid directory on the meta SSD'
exec 9<.
flock -n 9 || die 'Another preview action is in progress'
readonly name=${ssd##*/.} hdd=/mnt/disk1/media/photos/${ssd##*/} state=$ssd/instance
unset DOCKER_CONTEXT DOCKER_HOST DOCKER_AUTH_CONFIG DOCKER_TLS_VERIFY DOCKER_CERT_PATH
export DOCKER_BUILDKIT=0

engine() {
    timeout --foreground -k 10 "${limit:-45}" docker --config "$state/client" --host unix:///var/run/docker.sock "$@"
}

private_directory() {
    [[ -d $1 && $(realpath -e "$1") = "$1" && $(stat -c '%u:%a' "$1") = 0:700 ]]
}

check_hdd() {
    local parent=${hdd%/*}
    [[ $(realpath -e "$parent") = "$parent" &&
       $(findmnt -rn -T "$parent" -o TARGET,FSTYPE) = "/mnt/disk1 xfs" &&
       $(stat -c %d "$parent") != "$(stat -c %d "$ssd")" ]] || die 'Missing independent HDD'
}

check_ports() {
    local sockets
    [[ $ip =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)[0-9.]+$ ]] ||
        die 'A private LAN address is required'
    ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$ip" || die 'Missing LAN IP'
    sockets=$(ss -Hlnt '( sport = :8443 or sport = :7443 )')
    [[ ! $sockets ]] || die 'TCP 8443 or 7443 already in use'
}

space() { df -Pk "$1" | awk 'END {print $4}'; }

reserve() {
    [[ ! -e $hdd && ! -L $hdd && ! -e $state && ! -L $state ]] || die 'Preview already exists'
    check_hdd
    check_ports
    [[ -f admin.hash && ! -L admin.hash && $(stat -c '%u:%a:%h' admin.hash) = 0:600:1 ]] ||
        die 'Expected a private admin verifier'
    sha256sum --quiet -c SHA256SUMS
    [[ $(space .) -ge 4194304 && $(space "${hdd%/*}") -ge 1048576 &&
       $(awk '/^MemAvailable:/ {print $2}' /proc/meminfo) -ge 6291456 ]] || die 'Insufficient space'
    mkdir "$state" "$state/client"
    printf '%s\n' "$ip" >"$state/ip"
    engine image inspect postgres:15-alpine --format '{{.Id}}'
    [[ $(space "$(engine info --format '{{.DockerRootDir}}')") -ge 2621440 ]] ||
        die 'Need 2.5 GiB free in Docker'
    mkdir "$hdd"
    stat -c '%d:%i' "$ssd" "$hdd" >"$state/roots"
    mkdir "$hdd/demo"
    for jpg in demo/*.jpg; do
        [[ $jpg =~ ^demo/[A-Za-z0-9_-]{1,80}\.jpg$ && -f $jpg && ! -L $jpg ]] || die 'Unexpected JPEG'
        (set -C; cat "$jpg" >"$hdd/$jpg")
        chmod 444 "$hdd/$jpg"
    done
    for jpg in demo/*.jpg; do cmp "$jpg" "$hdd/$jpg"; done
    chmod 555 "$hdd/demo"
    chmod 755 code code/web
    chmod 644 code/*.py code/web/* code/Caddyfile
    install -d -m 700 -o 70 -g 70 "$state/db"
    install -d -m 755 -o 70 -g 70 "$state/pg"
    install -d -m 700 -o 22626 -g 22626 "$state/data" "$state/cache"
    install -d -m 700 -o 22627 -g 22627 "$state/ca" "$state/run" "$state/previews"
    install -d -m 555 "$state/models" "$state/lightroom"
    printf 'Reserved %s and %s\n' "$ssd" "$hdd"
}

db_id= server_id= web_id= caddy_id=
verify() {
    local role id identity
    private_directory "$state" || die 'Missing private instance'
    [[ "$(stat -c '%d:%i' "$ssd")" = "$(head -n1 "$state/roots")" ]] || die 'SSD identity changed'
    ip=$(<"$state/ip")
    for role in db server web caddy; do
        [[ -f $state/$role.id && ! -L $state/$role.id ]] || continue
        id=$(<"$state/$role.id")
        [[ $id =~ ^[a-f0-9]{64}$ ]] || die 'Unexpected container ID'
        identity=$(engine container inspect --format '{{index .Config.Labels "luma.preview"}}:{{.Id}}' "$id")
        [[ $identity = "$name:$id" ]] || die "Container identity changed for $role"
        printf -v "${role}_id" "%s" "$id"
    done
}

stop_all() {
    local role key
    for role in caddy web server db; do
        key=${role}_id
        if [[ -n ${!key} ]]; then
            engine stop --time 25 "${!key}" >/dev/null
            echo "$role stopped"
        fi
    done
}

build_image() {
    local limit=240
    # Only the Dockerfile is sent to Docker. No data or credentials in build layers.
    engine build --pull=false --force-rm --memory 512m --cpu-quota 100000 --iidfile "$state/image.id" - <<'DOCKERFILE'
FROM postgres:15-alpine
RUN grep -q '^3\.23\.' /etc/alpine-release && test "$(id -u postgres):$(id -g postgres)" = 70:70 \
    && apk add --no-cache openssl caddy py3-psycopg py3-typing-extensions py3-exifread py3-pillow py3-numpy py3-aiohttp py3-argon2-cffi py3-cryptography \
    && exe="$(command -v caddy)" && cp "$exe" "$exe.local" && mv "$exe.local" "$exe" \
    && addgroup -g 22626 lumasvc && adduser -D -H -u 22626 -G lumasvc lumasvc \
    && addgroup -g 22627 lumaweb && adduser -D -H -u 22627 -G lumaweb lumaweb \
    && OPENBLAS_NUM_THREADS=1 python3 -c 'import psycopg, exifread, PIL, numpy, aiohttp, argon2, cryptography'
DOCKERFILE
    image=$(<"$state/image.id")
    [[ $image =~ ^sha256:[0-9a-f]{64}$ ]] || die 'Missing preview image'
}

create() {
    local role=$1 uid=$2 memory=$3
    shift 3
    engine create --pull=never --restart no --name "$name-$role" --label "luma.preview=$name" \
        --cidfile "$state/$role.id" --user "$uid:$uid" --read-only --cap-drop ALL \
        --security-opt no-new-privileges --log-driver none --init --cpus 1 --pids-limit 128 \
        --memory "$memory" --memory-swap "$memory" --tmpfs /tmp:rw,size=64m,mode=1777,nosuid,nodev,noexec \
        --env HOME=/tmp --env OPENBLAS_NUM_THREADS=1 --env OMP_NUM_THREADS=1 --env GOMAXPROCS=1 \
        --env PYTHONDONTWRITEBYTECODE=1 "$@" >/dev/null
}

containers() {
    local network
    network=$(engine network create --driver bridge --opt com.docker.network.bridge.enable_icc=false \
        --opt com.docker.network.bridge.enable_ip_masquerade=false --label "luma.preview=$name" "$name")
    [[ $network =~ ^[a-f0-9]{64}$ ]] || die 'Missing private network'
    printf '%s\n' "$network" >"$state/network.id"
    create db 70 768m --network none --mount "type=bind,src=$state/db,dst=/var/lib/postgresql/data" \
        --mount "type=bind,src=$state/pg,dst=/pg" --env PGHOST=/pg --entrypoint sh "$image" -ec '
            if [ ! -s "$PGDATA/PG_VERSION" ]; then
                initdb -D "$PGDATA" --auth-local=peer --auth-host=reject -E UTF8
                printf "%s\n" "local all postgres peer" "local luma luma peer map=preview" >"$PGDATA/pg_hba.conf"
                printf "%s\n" "preview lumasvc luma" "preview lumaweb luma" >"$PGDATA/pg_ident.conf"
            fi
            exec postgres -D "$PGDATA" -k /pg -h "" -c max_connections=48 -c shared_buffers=96MB'
    local -a app=(
        --tmpfs /var/lib/postgresql/data:ro,size=1m
        --mount "type=bind,src=$ssd/code,dst=/code,readonly" --workdir /code
        --mount "type=bind,src=$hdd/demo,dst=/originals,readonly"
        --mount "type=bind,src=$state/pg,dst=/pg,readonly" --env PGHOST=/pg
        --env PGUSER=luma --env PGDATABASE=luma --entrypoint python3
    )
    create server 22626 768m "${app[@]}" --network "$network" --publish "$ip:7443:7443/tcp" \
        --mount "type=bind,src=$state/models,dst=/models,readonly" \
        --mount "type=bind,src=$state/lightroom,dst=/lightroom,readonly" \
        --mount "type=bind,src=$state/data,dst=/data" --mount "type=bind,src=$state/cache,dst=/cache" \
        --env LUMA_GEMMA_AUTO_ENQUEUE=off --env LUMA_SCAN_INTERVAL=0 "$image" -B server.py
    create web 22627 1g "${app[@]}" --network none --env "WEB_IP=$ip" \
        --mount "type=bind,src=$state/previews,dst=/cache/previews" \
        --mount "type=bind,src=$state/run,dst=/run/luma" "$image" -B webapp.py serve
    create caddy 22627 256m --network "$network" --publish "$ip:8443:8443/tcp" \
        --tmpfs /var/lib/postgresql/data:ro,size=1m --env XDG_DATA_HOME=/data --env XDG_CONFIG_HOME=/tmp \
        --env "WEB_IP=$ip" --env WEB_BIND=0.0.0.0 \
        --mount "type=bind,src=$ssd/code/Caddyfile,dst=/etc/caddy/Caddyfile,readonly" \
        --mount "type=bind,src=$state/run,dst=/run/luma,readonly" \
        --mount "type=bind,src=$state/ca,dst=/data" \
        --entrypoint sh "$image" -ec 'umask 077; exec caddy run --config /etc/caddy/Caddyfile'
}

published() {
    local rule
    rule=$(engine container inspect --format '{{json .HostConfig.PortBindings}}' "$1")
    [[ $rule = '{"'"$2"'/tcp":[{"HostIp":"'"$ip"'","HostPort":"'"$2"'"}]}' ]] ||
        die 'Unexpected published port'
}

wait_for() {
    local stage=$1 end=$((SECONDS+40))
    shift
    until "$@" >/dev/null 2>&1; do
        (( SECONDS < end )) || die "$stage failed to start"
        sleep 1
    done
    echo "$stage ready"
}

readonly ca=$state/ca/caddy/pki/authorities/local/root.crt
web_ready() {
    [[ -s $ca ]] && curl -q --noproxy '*' --cacert "$ca" --max-time 3 -fsS "https://$ip:8443/" |
        grep -q 'action="/login"'
}

start_all() {
    [[ $db_id && $server_id && $web_id && $caddy_id ]] || die 'Incomplete installation'
    check_hdd
    private_directory "$hdd" && [[ "$(stat -c '%d:%i' "$hdd")" = "$(tail -n1 "$state/roots")" ]] ||
        die 'HDD identity changed'
    check_ports
    sha256sum --quiet -c SHA256SUMS
    published "$server_id" 7443
    published "$caddy_id" 8443
    trap 'echo "Startup failed. Stopping only this preview." >&2; stop_all' EXIT
    engine start "$db_id" >/dev/null
    wait_for PostgreSQL engine exec "$db_id" pg_isready -h /pg -U postgres
    if [[ $1 = install ]]; then
        engine exec -i "$db_id" psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
CREATE ROLE luma LOGIN;
CREATE DATABASE luma;
\connect luma
REVOKE ALL ON DATABASE luma FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE luma TO luma;
GRANT USAGE, CREATE ON SCHEMA public TO luma;
CREATE SCHEMA luma_ai AUTHORIZATION luma;
SQL
    fi
    engine start "$server_id" >/dev/null
    wait_for Server engine exec "$server_id" python3 -B server.py --check
    engine exec "$server_id" python3 -B preview_init.py photos
    engine start "$web_id" >/dev/null
    wait_for Web engine exec "$web_id" python3 -B -c \
        'import socket; socket.socket(socket.AF_UNIX).connect("/run/luma/web.sock")'
    if [[ $1 = install ]]; then
        engine exec -i "$web_id" python3 -B preview_init.py admin <admin.hash
        touch "$state/configured"
    fi
    engine start "$caddy_id" >/dev/null
    wait_for HTTPS web_ready
    trap - EXIT
    printf 'Web https://%s:8443/\nDevice TLS %s:7443\n' "$ip" "$ip"
}

main() {
    case "$*" in
        'install '*) [[ $# = 2 ]] || die 'install requires one private IPv4 address'
                     ip=$2
                     reserve
                     build_image
                     containers
                     verify
                     start_all install ;;
        stop) verify; stop_all ;;
        start) verify; [[ -f $state/configured ]] || die 'Incomplete installation'
               start_all start ;;
        status) verify
                engine container inspect --format '{{.Name}} {{.State.Status}}' "$db_id" "$server_id" "$web_id" "$caddy_id" ;;
        reset|'invite mac'|'invite worker')
            [[ -t 0 && -t 1 ]] || die 'Use a trusted interactive terminal'
            verify
            if [[ $1 = reset ]]; then
                limit=180 engine exec -it "$web_id" python3 -B webapp.py reset
            else
                engine exec "$server_id" python3 -B devices.py invite "$2"
            fi ;;
        *) die 'Expected install <private-IP>, start, stop, status, reset, invite mac or invite worker' ;;
    esac
}
main "$@"
