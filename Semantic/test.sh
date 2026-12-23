#!/bin/bash
set -eu
usage() {
    cat <<'HELP'
Semantic/test.sh --profiles                 仅测升级清理、镜像、排除和排序，无需模型
Semantic/test.sh --gemma560 GEMMA           单独测试本机 EmbeddingGemma 2 560
各版本目录都需包含 .venv/bin/python 和 model/。只使用合成图库，不下载文件。
HELP
}
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --profiles) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; mode=--semantic-profiles ;;
    --gemma560) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; mode=--semantic-gemma560; shift ;;
    *) usage >&2; exit 2 ;;
esac
if [ "$mode" != --semantic-profiles ]; then
    runtime=$(cd -- "$1" && pwd)
fi
cd "$(dirname "$0")/.."
umask 077
testdir=$(mktemp -d)
trap 'rm -rf "$testdir"' EXIT
mkdir "$testdir/tmp"
export HOME="$testdir" CFFIXED_USER_HOME="$testdir" TMPDIR="$testdir/tmp/"
ulimit -c 0
mkdir -p "$testdir/Semantic"
cp Semantic/encoder.py "$testdir/Semantic/"
if [ "$mode" = --semantic-gemma560 ]; then
    cp Semantic/embedding_gemma.py "$testdir/Semantic/"
fi
sh Tests/build-isolated.sh "$testdir/LumaTest" -j3 -swift-version 5 $(find Sources -name '*.swift' ! -name main.swift) Tests/*.swift
"$testdir/LumaTest" "$testdir/profiles" --semantic-profiles
case "$mode" in
    --semantic-profiles) exit 0 ;;
    --semantic-gemma560) "$testdir/LumaTest" "$testdir" "$mode" "$runtime" "$testdir" ;;
esac
