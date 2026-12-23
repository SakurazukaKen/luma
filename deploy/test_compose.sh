#!/bin/sh
# Run on a disposable Linux Docker host with a second filesystem.
set -eu
cd "$(dirname "$0")"
ssd=$(mktemp -d "${1:?SSD directory}/luma.XXXXXX")
BACKUP=$(mktemp -d "${2:?HDD directory}/luma.XXXXXX")
export ORIGINALS="$ssd/photos" LIGHTROOM="$ssd/lightroom" MODELS="$ssd/models"
export DATA="$ssd/data" CACHE="$ssd/cache" PGDATA_SSD="$ssd/db"
ADMIN_PASSWORD=$(openssl rand -hex 24)
LUMA_PASSWORD=$(openssl rand -hex 24)
export PGHOST=db ADMIN_PASSWORD LUMA_PASSWORD BACKUP
mkdir "$ORIGINALS" "$LIGHTROOM" "$MODELS" "$DATA" "$CACHE" "$PGDATA_SSD"
chmod 755 "$ORIGINALS" "$LIGHTROOM" "$MODELS"
chmod 777 "$DATA" "$CACHE" "$BACKUP"
touch "$BACKUP/.luma-backup"
export LUMA_UID=99 LUMA_GID=100 DEVICE_IP=127.0.0.1 DEVICE_PORT=0
compose() { docker compose --env-file /dev/null -p "luma-test-$$" -f compose.yaml -f standalone.yaml "$@"; }
trap 'compose down' EXIT
compose up --build -d --wait --wait-timeout 120
compose up --force-recreate -d --wait --wait-timeout 120
compose exec -T server python /server.py --check
compose exec -T archives python /archives.py status | grep '"core": "20'
compose exec -T archives python /archives.py manual
compose exec -T restore sh /restore.sh run | grep '"stars": {}'
compose exec -T restore python /restore.py status | grep '"alert": null'
compose exec -T archives python /archives.py pre-upgrade
printf abc > "$ORIGINALS/sample.JPG"
chmod 644 "$ORIGINALS/sample.JPG"
compose exec -T server python /ingest.py scan
compose exec -T server python /ingest.py list | grep '"state": "settling"'
sleep 31
compose exec -T server python /ingest.py scan --full
compose exec -T server python /ingest.py list | grep 'ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0='
chmod 555 "$CACHE"
compose exec -T server python /server.py --check 2>&1 | grep 'writable mount /cache'
chmod 777 "$CACHE"
BACKUP="$DATA" compose run --rm --no-deps archives manual 2>&1 | grep 'separate HDD'
mv "$BACKUP/.luma-backup" "$BACKUP/marker"
compose exec -T archives python /archives.py manual 2>&1 | grep 'missing HDD'
compose exec -T server python /archives.py status | grep 'missing HDD'
compose exec -T server python /server.py --check
mv "$BACKUP/marker" "$BACKUP/.luma-backup"
compose exec -T archives python /archives.py scheduled
echo "Inspect disposable fixtures at $ssd and $BACKUP"
