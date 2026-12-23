#!/bin/sh
# Run in a private home with only the standalone viewer resources.
# Private builds must match the selected reviewed package, including its HTML.
set -eu
umask 077
cd "$(dirname "$0")"
samples=
if [ "$#" -eq 4 ] && [ "$1" = --sam ] && [ "$3" = --samples ]; then
    if [ "${4#/}" = "$4" ] || [ -e "$4" ] || [ -L "$4" ] || [ ! -d "$(dirname "$4")" ]; then
        echo '示范图请指定尚不存在的绝对路径，父目录须已存在。' >&2
        exit 2
    fi
    samples=$4
    set -- "$1" "$2"
fi
if [ "$#" -eq 0 ]; then
    source_dir=web
elif [ "$#" -eq 2 ] && { [ "$1" = --originals ] || [ "$1" = --sam ]; } &&
     [ "${2#/}" != "$2" ] && [ ! -L "$2" ]; then
    source_dir=$2
    set -- "$1"
else
    echo 'Usage: sh test_pose_window.sh [--originals /path/Pose | --sam /path/Pose [--samples /new/directory]]' >&2
    exit 2
fi
temp=$(cd "$(getconf DARWIN_USER_TEMP_DIR)" && pwd -P)
root=$(mktemp -d "$temp/luma-pose.XXXXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir "$root/Pose" "$root/home" "$root/tmp"
export HOME="$root/home" CFFIXED_USER_HOME="$root/home" TMPDIR="$root/tmp/"
export CLANG_MODULE_CACHE_PATH="$root/cache" SWIFT_MODULECACHE_PATH="$root/cache"
for file in pose.html pose.css pose-female.js pose-model.js pose.js pose-export.js; do
    if [ ! -f "$source_dir/$file" ] || [ -L "$source_dir/$file" ]; then
        echo "缺少白模资源或文件为符号链接 $file" >&2
        exit 1
    fi
    cp -X "$source_dir/$file" "$root/Pose/$file"
    # Check all copies before loading any JS. Never infer the mode from the files.
    if [ "$#" -gt 0 ] && [ "$file" = pose-female.js ]; then
        digest=$(shasum -a 256 < "$root/Pose/$file")
        expected=7face6bfbdfee5984de8b3cfa7e1c34e8a1a89c697fd0a210faf7a01dbdbbece
        if [ "$1" = --sam ]; then
            expected=afc4f619d1abcb149ad633265abad4c9977f3cc24d2f0a4ed1961193539ece00
        fi
        if [ "${digest%% *}" != "$expected" ]; then
            echo '白模资源校验失败' >&2
            exit 1
        fi
    elif [ "${1-}" = --sam ] && [ "$file" = pose.html ]; then
        python3 -I -S -B pack_pose.py --require-sam - < web/pose.html > "$root/required.html"
        cmp "$root/required.html" "$root/Pose/$file"
    else
        cmp "web/$file" "$root/Pose/$file"
    fi
done
if [ -n "$samples" ]; then
    mkdir "$root/samples"
    set -- "$@" --samples "$root/samples"
fi
compile_pose_test() {
    sh ../Tests/build-isolated.sh "$root/test" -j2 -swift-version 5 -whole-module-optimization -Onone \
        "$@" $(find ../Sources -name '*.swift' ! -name main.swift) test_pose_export.swift
}
if [ "${1-}" = --sam ]; then
    compile_pose_test -target arm64-apple-macosx14.0 -D LUMA2
else
    compile_pose_test
fi
"$root/test" "$@"
if [ -n "$samples" ]; then
    mkdir -m 700 "$samples"
    for name in 01-default.png 02-edited.png 03-twin.png; do
        cp -X "$root/samples/$name" "$samples/$name"
    done
fi
