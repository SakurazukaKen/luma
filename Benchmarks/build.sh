#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -swift-version 5 $(find Sources -name '*.swift' ! -name main.swift) Benchmarks/main.swift -o .build/luma-bench
