#!/bin/bash
# Exercise the release tools with a tiny executable and the real public resources.
set -euo pipefail
umask 077
unset LUMA_POSE_MESH LUMA_POSE_MHR LUMA_CODESIGN_IDENTITY
cd "$(dirname "$0")/../.."
root=$(mktemp -d /private/tmp/luma2-package-test.XXXXXXXX)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/src/Sources"
touch "$root/src/Sources/main.swift"
for file in Info.plist Luma.icns Semantic/*.py Benchmarks/Search/{semantic,vectors}.py \
    Benchmarks/Faces/detector.py Lightroom/LumaBridge.lrplugin/*.lua deploy/luma2/*.sh \
    deploy/pack_pose.py deploy/luma2/MHR-LICENSE.txt \
    deploy/web/{pose.html,pose.css,pose-model.js,pose.js,pose-female.js,pose-export.js,conditions.js}; do
    mkdir -p "$root/src/$(dirname "$file")"
    cp -X "$file" "$root/src/$file"
done
cd "$root/src"
source deploy/luma2/release.sh
out="$root/release"
app="$out/Luma 2.app"
plist="$app/Contents/Info.plist"
bash deploy/luma2/bundle.sh "$out"
test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = 2.5.0
test "$(plutil -extract CFBundleVersion raw "$plist")" = "$LUMA2_BUILD"
cmp Semantic/mac_worker.py "$app/Contents/Resources/Semantic/mac_worker.py"
cmp Semantic/sam_surface.py "$app/Contents/Resources/Semantic/sam_surface.py"
cmp Semantic/embedding_gemma.py "$app/Contents/Resources/Semantic/embedding_gemma.py"

# Requesting the editable SAM body without the reviewed original figures
# must never produce or accept a generic package.
if LUMA_POSE_MHR="$root/editable.mhr" bash deploy/luma2/check.sh "$out" ||
   LUMA_POSE_MHR="$root/editable.mhr" bash deploy/luma2/bundle.sh "$root/incomplete"; then
    echo '未阻止缺少原始白模的 SAM 包' >&2
    exit 1
fi
test ! -e "$root/incomplete/Luma 2.app"

# A bad package may still have a valid signature.
expect_rejection() {
    codesign --force --sign - --timestamp=none "$app"
    codesign --verify --strict "$app"
    if bash deploy/luma2/check.sh "$out"; then
        echo "校验未发现问题，$1" >&2
        exit 1
    fi
}
cp "$plist" "$root/original.plist"
plutil -replace CFBundleShortVersionString -string 2.4.0 "$plist"
expect_rejection '旧版本号'
cp "$root/original.plist" "$plist"
plutil -replace CFBundleVersion -string 40 "$plist"
expect_rejection '旧构建号'
cp "$root/original.plist" "$plist"

# A missing source also disappears from the package produced by a glob.
for file in Semantic/{embedding_gemma,rtmpose,pose_metal,sam_body,sam_surface,mac_worker}.py; do
    resource="$app/Contents/Resources/$file"
    mv "$file" "$root/source"
    mv "$resource" "$root/resource"
    expect_rejection "源码和包中均缺少 $file"
    mv "$root/source" "$file"
    mv "$root/resource" "$resource"
done

# The private files are never copied into the fixture source tree.
if [[ ${LUMA_TEST_LMF2+x} || ${LUMA_TEST_EDITABLE_SAM+x} ]]; then
    export LUMA_POSE_MESH="${LUMA_TEST_LMF2:?需提供原始白模}"
    bash deploy/luma2/bundle.sh "$root/originals"
    asset='Luma 2.app/Contents/Resources/Pose/pose-female.js'
    digest=$(shasum -a 256 < "$root/originals/$asset")
    test "${digest%% *}" = 7face6bfbdfee5984de8b3cfa7e1c34e8a1a89c697fd0a210faf7a01dbdbbece
    if [[ ${LUMA_TEST_EDITABLE_SAM+x} ]]; then
        export LUMA_POSE_MHR="$LUMA_TEST_EDITABLE_SAM"
        bash deploy/luma2/bundle.sh "$root/sam"
        digest=$(shasum -a 256 < "$root/sam/$asset")
        test "${digest%% *}" = afc4f619d1abcb149ad633265abad4c9977f3cc24d2f0a4ed1961193539ece00
        page='Luma 2.app/Contents/Resources/Pose/pose.html'
        cmp deploy/web/pose.html "$root/originals/$page"
        grep -Fxq '<html lang="zh-CN" data-editable-sam="required">' "$root/sam/$page"
        # The missing-file cases above restored the generic resources after
        # signing each deliberately broken bundle. Reseal the complete one.
        codesign --force --sign - --timestamp=none "$app"
        codesign --verify --strict "$app"
        # A valid generic package must not silently replace a private SAM build.
        mkdir -p "$root/user/Applications"
        ditto "$root/sam/Luma 2.app" "$root/user/Applications/Luma 2.app"
        for incoming in "$root/originals" "$out"; do
            if HOME="$root/user" LUMA_ALLOW_POSE_DOWNGRADE=0 bash deploy/luma2/install.sh "$incoming/Luma 2.app" > "$root/guard" 2>&1 ||
                ! grep -Fq LUMA_ALLOW_POSE_DOWNGRADE "$root/guard"; then
                cat "$root/guard" >&2
                echo "未拦截遗漏 SAM 造型的更新" >&2
                exit 1
            fi
            cmp "$root/user/Applications/$asset" "$root/sam/$asset"
        done
        # A valid signature and a SAM-marked page are insufficient when
        # the bundled geometry itself is stale, and conversely.
        for stale in "$page" "$asset"; do
            mv "$root/sam/$stale" "$root/current"
            cp -X "$root/originals/$stale" "$root/sam/$stale"
            codesign --force --sign - --timestamp=none "$root/sam/Luma 2.app"
            codesign --verify --strict "$root/sam/Luma 2.app"
            if bash deploy/luma2/check.sh "$root/sam" > "$root/check-log" 2>&1 ||
               grep -Fq Traceback "$root/check-log"; then
                echo "旧资源未被正确拦截 $stale" >&2
                exit 1
            fi
            mv "$root/current" "$root/sam/$stale"
        done
    fi
fi
