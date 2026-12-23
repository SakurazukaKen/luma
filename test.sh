#!/bin/bash
set -eu
cd "$(dirname "$0")"
umask 077
testdir=$(mktemp -d)
trap 'rm -rf "$testdir"' EXIT
mkdir "$testdir/tmp"
export HOME="$testdir" CFFIXED_USER_HOME="$testdir" TMPDIR="$testdir/tmp/"
sh Tests/build-isolated.sh "$testdir/LumaTest" -swift-version 5 $(find Sources -name '*.swift' ! -name main.swift) Tests/*.swift
"$testdir/LumaTest" "$testdir"
