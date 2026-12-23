#!/bin/sh
# Disposable Linux Docker host, isolated SSD/HDD and unused 127.0.0.1:8443.
set -eu
cd "$(dirname "$0")"
ssd=$(mktemp -d "${1:?SSD directory}/luma-web.XXXXXX")
BACKUP=$(mktemp -d "${2:?HDD directory}/luma-web.XXXXXX")
export ORIGINALS="$ssd/photos" LIGHTROOM="$ssd/lightroom" MODELS="$ssd/models"
export DATA="$ssd/data" CACHE="$ssd/cache" PGDATA_SSD="$ssd/db"
export WEB_IP=127.0.0.1 WEB_STATE="$ssd/web" WEB_UID=1101 WEB_GID=1101
ADMIN_PASSWORD=$(openssl rand -hex 24)
LUMA_PASSWORD=$(openssl rand -hex 24)
export PGHOST=db PGPORT=5432 ADMIN_PASSWORD LUMA_PASSWORD BACKUP
mkdir "$ORIGINALS" "$LIGHTROOM" "$MODELS" "$DATA" "$CACHE" "$PGDATA_SSD"
chmod 755 "$ORIGINALS" "$LIGHTROOM" "$MODELS"
chmod 777 "$DATA" "$CACHE" "$BACKUP"
touch "$BACKUP/.luma-backup"
install -d -m 700 -o "$WEB_UID" -g "$WEB_GID" "$WEB_STATE/ca" "$WEB_STATE/run" "$CACHE/previews"
export LUMA_UID=99 LUMA_GID=100 DEVICE_IP=127.0.0.1 DEVICE_PORT=0
compose() {
    docker compose --env-file /dev/null -p "luma-web-$$" -f compose.yaml -f standalone.yaml -f web.yaml "$@"
}
trap 'compose down' EXIT
compose up --build -d --wait --wait-timeout 180
url=https://127.0.0.1:8443
compose exec -T caddy cat /data/caddy/pki/authorities/local/root.crt > "$ssd/root.crt"
if curl --noproxy '*' --fail "$url/"; then exit 1; fi
page() { curl --noproxy '*' --fail --cacert "$ssd/root.crt" "$url/" | grep 'type="password"'; }
page
compose up --force-recreate --no-deps -d --wait --wait-timeout 90 web caddy
page
compose stop caddy
if curl --noproxy '*' --fail --cacert "$ssd/root.crt" "$url/"; then exit 1; fi
compose exec -T server python /server.py --check
echo "Inspect disposable fixtures at $ssd and $BACKUP"
