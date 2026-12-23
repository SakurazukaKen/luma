#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="${LUMA_APP:-/Applications/Luma.app}"
parent=$(dirname "$app")
mkdir -p "$parent"
if [[ -e "$app" || -L "$app" ]]; then
    if [[ -L "$app" || "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null)" != local.sakura.Luma ]]; then
        echo "目标不是 Luma 应用，已停止安装。$app" >&2
        exit 1
    fi
fi

# Build and verify on the target volume before replacing the installed bundle.
stage=$(mktemp -d "$parent/.luma-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Luma.app"
mkdir -p "$bundle/Contents/"{MacOS,Resources}
cp Info.plist "$bundle/Contents/"
cp Luma.icns deploy/web/conditions.js "$bundle/Contents/Resources/"
mkdir "$bundle/Contents/Resources/Pose"
cp deploy/web/{pose.html,pose.css,pose-female.js,pose-model.js,pose.js,pose-export.js} "$bundle/Contents/Resources/Pose/"
if [[ ${LUMA_POSE_MESH+x} ]]; then
    chmod 600 "$bundle/Contents/Resources/Pose/pose-female.js"
    python3 -I -S -B deploy/pack_pose.py "$LUMA_POSE_MESH" > "$bundle/Contents/Resources/Pose/pose-female.js"
fi
mkdir -p "$bundle/Contents/Resources/"{Semantic,Benchmarks/Search}
mkdir -p "$bundle/Contents/Resources/Benchmarks/Faces"
cp Benchmarks/Faces/detector.py "$bundle/Contents/Resources/Benchmarks/Faces/"
cp Semantic/{encoder,embedding_gemma,faces}.py "$bundle/Contents/Resources/Semantic/"
cp Benchmarks/Search/{semantic,vectors}.py "$bundle/Contents/Resources/Benchmarks/Search/"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O -whole-module-optimization Sources/*.swift -o "$bundle/Contents/MacOS/Luma"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [[ -e "$app" ]]; then
    if pgrep -x Luma >/dev/null; then
        echo "请先退出 Luma，再重新构建。" >&2
        exit 1
    fi
    swift - "$app" "$bundle" <<'SWIFT'
import Foundation
let paths = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
_ = try FileManager.default.replaceItemAt(paths[0], withItemAt: paths[1], options: .usingNewMetadataOnly)
SWIFT
else
    mv "$bundle" "$app"
fi
codesign --verify --strict "$app"
echo "已安装 $app"
