#!/bin/bash
# Verify a preview bundle without starting Luma or reading any user database.
set -eu
set -o pipefail
cd "$(dirname "$0")/../.."
app=$1
res="$app/Contents/Resources"
plist="$app/Contents/Info.plist"
test -x "$app/Contents/MacOS/LumaPreview"
plutil -lint "$plist"
test "$(plutil -extract CFBundleIdentifier raw "$plist")" = local.sakura.LumaSpec26Preview
test "$(plutil -extract CFBundleExecutable raw "$plist")" = LumaPreview
test "$(plutil -extract CFBundleName raw "$plist")" = "Luma Preview"
test "$(plutil -extract CFBundleIconFile raw "$plist")" = LumaPreview
test -s "$res/LumaPreview.icns"
if cmp -s "$res/LumaPreview.icns" Luma.icns; then
    echo "The Preview and regular icons must differ." >&2
    exit 1
fi
for file in pose.html pose.css pose-female.js pose-model.js pose.js pose-export.js; do
    if [[ $file == pose-female.js && ${LUMA_POSE_MESH+x} ]]; then
        python3 -I -S -B deploy/pack_pose.py "$LUMA_POSE_MESH" | cmp - "$res/Pose/$file"
    else
        cmp "deploy/web/$file" "$res/Pose/$file"
    fi
done
cmp deploy/web/conditions.js "$res/conditions.js"
for file in Benchmarks/Faces/detector.py Semantic/{encoder,faces}.py Benchmarks/Search/{semantic,vectors}.py; do
    cmp "$file" "$res/$file"
done
for file in "$res"/Demo/*.jpg; do
    test -s "$file"
    test ! -L "$file"
    file -b "$file" | grep -q 'JPEG image data'
done
codesign --verify --strict --verbose=2 "$app"
