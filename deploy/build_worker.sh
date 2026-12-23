#!/bin/sh
set -eu
cd "$(dirname "$0")"
swiftc -j2 -swift-version 5 $(find ../Sources -name '*.swift' ! -name main.swift) "$PWD/WorkerLoop.swift" "$PWD/PoseWorker.swift" "$PWD/worker.swift" -o "${1:-luma-worker}"
