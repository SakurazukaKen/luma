#!/bin/bash
set -eu
umask 077
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/luma-preview-test.XXXXXXXX")
work=$(cd "$work" && pwd -P)
mkdir "$work/home" "$work/tmp"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/cache}"
export SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-$work/cache}"
sources=()
for source in Sources/*.swift; do
    if [[ "$source" != Sources/main.swift ]]; then sources+=("$source"); fi
done
sh Tests/build-isolated.sh "$work/preview-test" -j2 -Onone -whole-module-optimization -swift-version 5 -target arm64-apple-macosx14.0 -D LUMA_PREVIEW \
    "${sources[@]}" deploy/preview/main.swift
"$work/preview-test"
sh Tests/build-isolated.sh "$work/invitation-test" -j2 -swift-version 5 -D LUMA_PREVIEW Sources/MacDevice.swift Sources/PreviewInvitation.swift \
    deploy/preview/InvitationTests.swift
"$work/invitation-test"

contents="$work/Test.app/Contents"
mkdir -p "$contents/MacOS"
cp "$work/invitation-test" "$contents/MacOS/invitation-test"
plutil -create xml1 "$contents/Info.plist"
plutil -insert CFBundleExecutable -string invitation-test "$contents/Info.plist"
plutil -insert LumaPreviewHost -string nas.example.test "$contents/Info.plist"
"$contents/MacOS/invitation-test" nas.example.test
