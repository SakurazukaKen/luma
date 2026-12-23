#!/bin/sh
# Synthetic data only. Never accepts a database target, backup or photo path.
set -eu
cd "$(dirname "$0")"
: "${LUMA_TEST_RUNTIME:?provide the trusted offline semantic runtime}"
root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)luma91.XXXXXX")
trap 'rm -rf "$root"' EXIT
export HOME="$root" CFFIXED_USER_HOME="$root" TMPDIR="$root"
export LUMA_JOB_ORIGINALS="$root/originals" LUMA_DEVICE_DIR="$root/devices"
export WEB_ORIGINALS="$root/originals" WEB_PREVIEWS="$root/previews"
unset LUMA_SHARE_ENCODER LUMA_LEASE_SECONDS LUMA_IO_PRESSURE
sh ../Tests/build-isolated.sh "$root/mac" -j3 -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) test_recovery.swift
sandbox-exec -p '(version 1)(allow default)(deny network-outbound (remote ip))(allow network-outbound (remote ip "localhost:*"))' python3 -B recovery_scenario.py
