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
cp Luma.icns "$bundle/Contents/Resources/"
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
