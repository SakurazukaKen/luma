#!/bin/bash
# With no arguments, run isolated synthetic transfer, cleanup and UI checks.
# --inspect <volume> <Mac photo folder> <ratings.sqlite or -> only scans.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../../.."
work=$(mktemp -d /private/tmp/luma-card-test.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir "$work/tmp" "$work/cache"
export HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/tmp/"
sources=()
for file in Sources/*.swift; do
    if [[ "$file" != Sources/main.swift ]]; then sources+=("$file"); fi
done
sh Tests/build-isolated.sh "$work/check" -module-cache-path "$work/cache" -j4 -swift-version 5 \
    -target arm64-apple-macosx14.0 -D LUMA2 -whole-module-optimization -Onone -num-threads 4 \
    "${sources[@]}" Tests/Luma2/Rating/CardReviewTests.swift Tests/Luma2/CardProbe/main.swift
"$work/check" "$@"
