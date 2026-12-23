#!/bin/bash
# Verify only the packaged files. Never launch the app or connect to Lightroom.
set -euo pipefail
out=$(cd "$1" && pwd -P)
cd "$(dirname "$0")/../.."
source deploy/luma2/release.sh
require_luma2_scripts
app="$out/Luma 2.app"
plugin="$out/Luma2Bridge.lrplugin"
plist="$app/Contents/Info.plist"
res="$app/Contents/Resources"
plutil -lint "$plist"
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = local.sakura.Luma2
test "$(plutil -extract CFBundleName raw "$plist")" = "Luma 2"
test "$(plutil -extract CFBundleExecutable raw "$plist")" = Luma2
if [[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" != "$LUMA2_VERSION" ||
      "$(plutil -extract CFBundleVersion raw "$plist")" != "$LUMA2_BUILD" ]]; then
    echo "请检查 Luma 2 的版本号与构建号，应为 $LUMA2_VERSION ($LUMA2_BUILD)。" >&2
    exit 1
fi
test -x "$app/Contents/MacOS/Luma2"
test ! -e "$res/Demo"
cmp Luma.icns "$res/Luma.icns"
cmp deploy/web/conditions.js "$res/conditions.js"
for file in pose.html pose.css pose-model.js pose.js pose-female.js pose-export.js; do
    if [[ "$file" == pose-female.js && ( ${LUMA_POSE_MESH+x} || ${LUMA_POSE_MHR+x} ) ]]; then
        python3 -I -S -B deploy/pack_pose.py "${LUMA_POSE_MESH-}" | cmp - "$res/Pose/$file"
    elif [[ "$file" == pose.html && ${LUMA_POSE_MHR+x} ]]; then
        python3 -I -S -B deploy/pack_pose.py --require-sam - < "deploy/web/$file" | cmp - "$res/Pose/$file"
    else
        cmp "deploy/web/$file" "$res/Pose/$file"
    fi
done
for file in Benchmarks/Search/{semantic,vectors}.py Benchmarks/Faces/detector.py; do
    cmp "$file" "$res/$file"
done
for file in Semantic/*.py; do
    [[ "$file" == Semantic/test_* ]] || cmp "$file" "$res/$file"
done
for file in Info Init Status Stop; do test -s "$plugin/$file.lua"; done
grep -Fq 'LrToolkitIdentifier = "local.sakura.luma2.import"' "$plugin/Info.lua"
grep -Fq 'Application Support/Luma2/Bridge/' "$plugin/Init.lua"
grep -Fq '_G.Luma2Stop = true' "$plugin/Stop.lua"
if grep -Eq 'Application Support/Luma/Bridge/|_G\.LumaStop|local\.sakura\.luma\.import' "$plugin/"*.lua; then
    echo '导出插件中包含旧版本路径或标识。' >&2
    exit 1
fi
codesign --verify --strict --verbose=2 "$app"
