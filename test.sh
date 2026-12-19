#!/bin/bash
set -eu
cd "$(dirname "$0")"
testdir=$(mktemp -d)
trap 'rm -rf "$testdir"' EXIT
swiftc -swift-version 5 $(find Sources -name '*.swift' ! -name main.swift) Tests/main.swift -o "$testdir/LumaTest"
"$testdir/LumaTest" "$testdir"
