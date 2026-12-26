#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/../../.."
if [[ $# != 2 || $1 != /* || ! -d "$1/@electric-sql/pglite-socket" || ( $2 != --sets && $2 != --links && ( $2 != /* || ! -f "$2" || ! -f "$(dirname "$2")/standard.lumamhr" ) ) ]]; then
    echo 'Usage: bash Tests/Luma2/Paired/test.sh /absolute/node_modules /absolute/standard.lumamesh|--sets|--links' >&2
    exit 2
fi
work=$(mktemp -d /private/tmp/luma-paired.XXXXXXXX)
mkdir "$work"/{tmp,home,Pose}
exec env -i PATH="$PATH" HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" \
    PGHOST="$work" PGDATABASE=luma PGUSER=luma PGPORT=5432 LUMA_DEVICE_DIR="$work/devices" \
    LUMA_IO_PRESSURE="$work/io" LUMA_JOB_ORIGINALS="$work/originals" WEB_ORIGINALS="$work/originals" \
    PYTHONPATH="$PWD/deploy" bash -eu -s -- "$@" <<'RUN'
umask 077
work="$PGHOST"
trap 'rm -rf "$work"' EXIT
ln -s "$1" "$work/node_modules"
testcase=Tests/Luma2/Paired
if [[ $2 == --sets || $2 == --links ]]; then
    testcase="$testcase/Sets"
else
mesh="$2"
rig="$(dirname "$mesh")/standard.lumamhr"
cp deploy/web/{pose.html,pose.css,pose-model.js,pose.js,pose-export.js} "$work/Pose/"
# WKWebView suspends requestAnimationFrame for a fully offscreen window.
# Only schedule the viewer's drawing callbacks. All Mac timers use wall time.
sed -i '' 's|<script defer src="pose.js">|<script defer src="offscreen.js"></script><script defer src="pose.js">|' "$work/Pose/pose.html"
printf '%s\n' 'window.requestAnimationFrame = f => setTimeout(() => f(performance.now()), 16)' > "$work/Pose/offscreen.js"
python3 -I -B -S deploy/pack_pose.py "$mesh" > "$work/Pose/pose-female.js"
export LUMA_SAM3D_HOME="$work/worker"
mkdir -p "$work/worker/.venv/bin" "$work/worker/model/mhr"
cp Tests/Luma2/Paired/worker.py "$work/worker/.venv/bin/python"
chmod 700 "$work/worker/.venv/bin/python"
for asset in yolox.onnx rtmpose-m.onnx sam-3d-body-vith-body.onnx LICENSE-SAM.txt mhr/{rig.npz,lod1.npz,LICENSE.txt}; do
    printf '%s' 'test' > "$work/worker/model/$asset"
done
python3 -I -B -S Tests/Luma2/Paired/subject.py "$rig" > "$work/worker/model/subject"
cp Tests/Luma2/Paired/inspect.js "$work/"
fi
cp Tests/Luma2/Paired/database.mjs "$work/"
export CLANG_MODULE_CACHE_PATH="$work/cache" SWIFT_MODULECACHE_PATH="$work/cache"
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
sh Tests/build-isolated.sh "$work/check" -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 -whole-module-optimization -Onone \
    "${sources[@]}" "$testcase"/*.swift
node "$work/database.mjs" &
pg=$!
trap 'kill "$pg" || true; wait "$pg" || true; rm -rf "$work"' EXIT
for ((i=0;i<200;i++)); do [[ ! -S "$work/.s.PGSQL.5432" ]] || break; sleep .1; done
test -S "$work/.s.PGSQL.5432"
python3 -u -s -B Tests/Luma2/Paired/fixture.py "$work/check" "$2"
RUN
