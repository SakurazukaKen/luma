#!/bin/bash
# Builds a new standalone app. Never installs, opens or replaces an application.
set -eu
umask 077
if [[ $# != 2 ]]; then
    echo "Usage: $0 <folder with demo JPEGs> <new or existing output directory>" >&2
    exit 2
fi
host=${LUMA_PREVIEW_HOST:-}
label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
if [[ -n $host && ( ${#host} -gt 253 || ! $host =~ ^$label(\.$label)*$ ) ]]; then
    echo "LUMA_PREVIEW_HOST must be a single hostname or IPv4 address without a port." >&2
    exit 2
fi
demo=$(cd "$1" && pwd -P)
mkdir -p "$2"
out=$(cd "$2" && pwd -P)
cd "$(dirname "$0")/../.."
app="$out/Luma Preview.app"
if [[ -e "$app" || -L "$app" ]]; then
    echo "Choose a new output directory. An app already exists at $app." >&2
    exit 1
fi
work=$(mktemp -d "$out/.preview-build.XXXXXXXX")
mkdir "$work/home" "$work/tmp" "$work/cache"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/cache}" SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-$work/cache}"
bundle="$work/Luma Preview.app"
res="$bundle/Contents/Resources"
plist="$bundle/Contents/Info.plist"
mkdir -p "$bundle/Contents/MacOS" "$res/"{Demo,Pose,Semantic,Benchmarks/Search,Benchmarks/Faces}
for file in "$demo"/*.jpg; do
    if [[ ! -s "$file" || ! -f "$file" || -L "$file" ]]; then
        echo "A flat directory of ordinary .jpg files is required." >&2
        exit 1
    fi
    cp -X "$file" "$res/Demo/"
done
cp Info.plist "$plist"
if [[ -n $host ]]; then
    plutil -insert LumaPreviewHost -string "$host" "$plist"
fi
plutil -replace CFBundleIdentifier -string local.sakura.LumaSpec26Preview "$plist"
plutil -replace CFBundleName -string 'Luma Preview' "$plist"
plutil -replace CFBundleExecutable -string LumaPreview "$plist"
plutil -replace CFBundleIconFile -string LumaPreview "$plist"
plutil -replace NSNetworkVolumesUsageDescription -string '只读浏览您手动选择的照片文件夹。' "$plist"
plutil -replace NSLocalNetworkUsageDescription -string '主动配对后连接测试图库。' "$plist"
swift -j2 deploy/preview/icon.swift "$res/LumaPreview.icns"
cp deploy/web/conditions.js "$res/"
cp deploy/web/{pose.html,pose.css,pose-female.js,pose-model.js,pose.js,pose-export.js} "$res/Pose/"
if [[ ${LUMA_POSE_MESH+x} ]]; then
    chmod 600 "$res/Pose/pose-female.js"
    python3 -I -S -B deploy/pack_pose.py "$LUMA_POSE_MESH" > "$res/Pose/pose-female.js"
fi
cp Benchmarks/Faces/detector.py "$res/Benchmarks/Faces/"
cp Semantic/{encoder,faces}.py "$res/Semantic/"
cp Benchmarks/Search/{semantic,vectors}.py "$res/Benchmarks/Search/"
swiftc -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA_PREVIEW \
    -whole-module-optimization -Onone Sources/*.swift -o "$bundle/Contents/MacOS/LumaPreview"
codesign --sign - "$bundle"
deploy/preview/check.sh "$bundle"
mv -n "$bundle" "$out/"
printf '%s\n' "$app"
