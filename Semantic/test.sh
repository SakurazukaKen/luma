#!/bin/bash
set -eu
usage() {
    cat <<'HELP'
Semantic/test.sh --profiles                 仅测模型选择、镜像、排除和排序，无需模型
Semantic/test.sh --gemma560 GEMMA           单独测试本机 EmbeddingGemma 2 560，不依赖 SigLIP
Semantic/test.sh LARGE256                   本机 Large 256 搜索与后台分析
Semantic/test.sh --large16 BASE224 LARGE256 从旧版本切换至 Large 256 并回退
Semantic/test.sh BASE224 BASE256            两个本机旧版本的兼容性测试
LARGE256 为 SigLIP 2 Large patch16 256（787800c8）的可信本机环境根目录。
各版本目录都需包含 .venv/bin/python 和 model/。只使用合成图库，不下载文件。
HELP
}
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --profiles) [ "$#" -eq 1 ] || { usage >&2; exit 2; }; mode=--semantic-profiles ;;
    --gemma560) [ "$#" -eq 2 ] || { usage >&2; exit 2; }; mode=--semantic-gemma560; shift ;;
    --large16) [ "$#" -eq 3 ] || { usage >&2; exit 2; }; mode=--semantic-large16; shift ;;
    -*|'') usage >&2; exit 2 ;;
    *) case "$#" in
           1) mode=--semantic ;;
           2) mode=--semantic-models ;;
           *) usage >&2; exit 2 ;;
       esac ;;
esac
if [ "$mode" != --semantic-profiles ]; then
    runtime=$(cd -- "$1" && pwd)
    if [ "$#" -eq 2 ]; then upgrade=$(cd -- "$2" && pwd); fi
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
else
    mkdir -p "$testdir/Benchmarks/Search"
    cp Benchmarks/Search/{semantic,vectors}.py "$testdir/Benchmarks/Search/"
fi
sh Tests/build-isolated.sh "$testdir/LumaTest" -j3 -swift-version 5 $(find Sources -name '*.swift' ! -name main.swift) Tests/*.swift
"$testdir/LumaTest" "$testdir/profiles" --semantic-profiles
case "$mode" in
    --semantic-profiles) exit 0 ;;
    --semantic|--semantic-gemma560) "$testdir/LumaTest" "$testdir" "$mode" "$runtime" "$testdir" ;;
    *) "$testdir/LumaTest" "$testdir" "$mode" "$runtime" "$testdir" "$upgrade" ;;
esac
