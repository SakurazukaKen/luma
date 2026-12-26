#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/../.."
work=$(mktemp -d /private/tmp/luma2-check.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/tmp"
cp deploy/web/conditions.js "$work/"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/cache}"
export SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-$work/cache}"
sh Tests/build-isolated.sh "$work/inherit" -j2 -swift-version 5 -D LUMA2 Sources/Edition.swift Tests/Luma2/Inheritance/main.swift
"$work/inherit"
"$work/inherit" --check-fresh
sh Tests/build-isolated.sh "$work/pairing" -j1 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 \
    Sources/MacDevice.swift Tests/Luma2/Pairing/main.swift
"$work/pairing"
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
sh Tests/build-isolated.sh "$work/check" -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 -whole-module-optimization -Onone \
    "${sources[@]}" Tests/PhotoSetTestSupport.swift Tests/Luma2/Rating/*.swift Tests/Luma2/main.swift
"$work/check"
