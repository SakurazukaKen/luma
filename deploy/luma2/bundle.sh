#!/bin/bash
# Export a side-by-side internal build only. Do not launch or install anything.
set -euo pipefail
umask 077
if [[ $# != 1 || -z "$1" || -L "$1" ]]; then
    echo '请指定新的空发布目录。' >&2
    exit 2
fi
parent=$(cd -- "$(dirname "$1")" && pwd -P)
name=$(basename "$1")
out="$parent/$name"
case "$(printf '%s/' "$out" | tr '[:upper:]' '[:lower:]')" in
    */applications/*|*.app/*|*.lrplugin/*|*/lightroom/modules/*|*/./|*/../)
        echo '请在应用和插件安装位置之外选择发布目录。' >&2
        exit 2 ;;
esac
if [[ ! -e "$out" ]]; then mkdir "$out"; fi
require_empty_output() {
    shopt -s nullglob dotglob
    local files=("$out"/*)
    shopt -u nullglob dotglob
    if [[ ! -d "$out" || -L "$out" || ${#files[@]} != 0 ]]; then
        echo '发布目录必须为空，已保留所有现有文件。' >&2
        exit 1
    fi
}
require_empty_output
cd "$(dirname "$0")/../.."
source deploy/luma2/release.sh
require_luma2_scripts
work=$(mktemp -d /private/tmp/luma2-build.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/tmp" "$work/cache"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export CLANG_MODULE_CACHE_PATH="$work/cache" SWIFT_MODULECACHE_PATH="$work/cache"
app="$work/Luma 2.app"
plugin="$work/Luma2Bridge.lrplugin"
res="$app/Contents/Resources"
plist="$app/Contents/Info.plist"
mkdir -p "$app/Contents/MacOS" "$res/"{Pose,Semantic,Benchmarks/Search,Benchmarks/Faces} "$plugin"
cp -X Info.plist "$plist"
plutil -replace CFBundleIdentifier -string local.sakura.Luma2 "$plist"
plutil -replace CFBundleName -string 'Luma 2' "$plist"
plutil -replace CFBundleExecutable -string Luma2 "$plist"
plutil -replace CFBundleShortVersionString -string "$LUMA2_VERSION" "$plist"
plutil -replace CFBundleVersion -string "$LUMA2_BUILD" "$plist"
plutil -replace NSLocalNetworkUsageDescription -string '手动配对后，通过局域网连接你的 Luma 共享图库。' "$plist"
plutil -insert NSRemovableVolumesUsageDescription -string '从你确认的存储卡读取和导入照片。' "$plist"
cp -X Luma.icns deploy/web/conditions.js "$res/"
cp -X deploy/web/{pose.html,pose.css,pose-model.js,pose.js,pose-female.js,pose-export.js} "$res/Pose/"
if [[ ${LUMA_POSE_MESH+x} || ${LUMA_POSE_MHR+x} ]]; then
    chmod 600 "$res/Pose/pose-female.js"
    python3 -I -S -B deploy/pack_pose.py "${LUMA_POSE_MESH-}" > "$res/Pose/pose-female.js"
fi
if [[ ${LUMA_POSE_MHR+x} ]]; then
    chmod 600 "$res/Pose/pose.html"
    python3 -I -S -B deploy/pack_pose.py --require-sam - < deploy/web/pose.html > "$res/Pose/pose.html"
fi
cp -X Benchmarks/Search/{semantic,vectors}.py "$res/Benchmarks/Search/"
cp -X Benchmarks/Faces/detector.py "$res/Benchmarks/Faces/"
# Include new runtime helpers beside encoder.py, never test fixtures or local environments.
for file in Semantic/*.py; do
    [[ "$file" == Semantic/test_* ]] && continue
    test -f "$file" && test ! -L "$file" || exit 1
    cp -X "$file" "$res/Semantic/"
done
for file in Lightroom/LumaBridge.lrplugin/*.lua; do
    sed -e 's|Application Support/Luma/Bridge/|Application Support/Luma2/Bridge/|g' \
        -e 's/local\.sakura\.luma\.import/local.sakura.luma2.import/g' \
        -e 's/_G\.LumaStop/_G.Luma2Stop/g' -e 's/Luma · /Luma 2 · /g' \
        -e 's/拷贝完成后会自动添加到匹配的目录/仅处理在 Luma 2 中确认的导入请求/g' \
        "$file" > "$plugin/${file##*/}"
done
swiftc -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 \
    -O -whole-module-optimization Sources/*.swift -o "$app/Contents/MacOS/Luma2"
codesign --sign "${LUMA_CODESIGN_IDENTITY:--}" --timestamp=none "$app"
bash deploy/luma2/check.sh "$work"
require_empty_output
mv -n "$app" "$plugin" "$out/"
test ! -e "$app" && test ! -e "$plugin"
bash deploy/luma2/check.sh "$out"
printf '%s\n' "$out/Luma 2.app" "$out/Luma2Bridge.lrplugin"
