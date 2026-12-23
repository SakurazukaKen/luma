#!/bin/bash
# No service, library, models or actual credentials. The synthetic child
# starts inside the same deny-network sandbox used by the application.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../../.."
work=$(mktemp -d /private/tmp/luma-worker-test.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/home" "$work/tmp"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/cache}"
export SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-$work/cache}"
unset LUMA_SAM3D_HOME LUMA_RTMPOSE_HOME LUMA_POSE_MESH LUMA_POSE_MHR
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
sh Tests/build-isolated.sh "$work/check" -j2 -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA2 \
    -whole-module-optimization -Onone "${sources[@]}" Tests/Luma2/IdleWorker/*.swift
"$work/check"
# Optional interpreter with Pillow and NumPy for wire and RGB parity checks.
if [[ $# == 1 ]]; then
    /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$1" -IB Tests/Luma2/IdleWorker/test_engine.py
fi
