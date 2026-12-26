#!/bin/bash
# Install an already built GUI bundle. Never launch or terminate Luma.
set -euo pipefail
umask 077

fail() { echo "$*" >&2; exit 1; }
[[ $# == 1 && -d "$1" && ! -L "$1" ]] || fail '请指定 Luma 2.app 或 Luma 2.previous。'
source_app=$(cd -- "$1" && pwd -P)
case ${source_app##*/} in
    'Luma 2.app'|'Luma 2.previous') ;;
    *) fail '请选择 Luma 2.app 或 Luma 2.previous。' ;;
esac
[[ ${HOME:-} == /* && $HOME != / ]] || fail '当前用户主目录不可用。'
apps="$HOME/Applications"
target="$apps/Luma 2.app"
backups="$apps/.Luma2-Backups"
work="$apps/.Luma2-installing"
staged="$work/Luma 2.app"

verify_app() {
    local app=$1 plist="$1/Contents/Info.plist"
    [[ -d "$app" && ! -L "$app" && -x "$app/Contents/MacOS/Luma2" &&
       $(plutil -extract CFBundleIdentifier raw "$plist") == local.sakura.Luma2 &&
       $(plutil -extract CFBundleName raw "$plist") == 'Luma 2' &&
       $(plutil -extract CFBundleExecutable raw "$plist") == Luma2 ]] ||
        fail "应用标识或执行文件不符，已停止安装。$app"
    codesign --verify --strict -R='identifier "local.sakura.Luma2"' "$app" ||
        fail "签名校验失败。$app"
}

# Generic releases are intentionally shareable. Never copy private geometry
# into one, or silently remove it from an existing installation.
pose_level() {
    local pose="$1/Contents/Resources/Pose"
    if grep -Fq 'data-editable-sam="required"' "$pose/pose.html" &&
       grep -Fq 'PoseFemale[3]' "$pose/pose-female.js"; then
        echo 2
    elif grep -Fq 'PoseFemale.push(' "$pose/pose-female.js"; then
        echo 1
    else
        echo 0
    fi
}

[[ -f "$source_app/Contents/Info.plist" && -x "$source_app/Contents/MacOS/Luma2" ]] ||
    fail '指定目录不含完整的 Luma 2。'
[[ ! -L "$apps" && ! -L "$target" ]] || fail '安装位置是符号链接，已停止安装。'
mkdir -p "$apps"
mkdir "$work" || fail "正在安装或上次安装中断，请检查 $work"
backup=''
cleanup() {
    if [[ -n "$backup" && -d "$backup" && ! -e "$target" && ! -L "$target" ]]; then
        mv -n "$backup" "$target"
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Restore the .app suffix before checking a rollback copy.
ditto "$source_app" "$staged"
verify_app "$staged"
replacing=false
if [[ -e "$target" ]]; then
    replacing=true
    verify_app "$target"
    if [[ $(pose_level "$target") -gt $(pose_level "$staged") && ${LUMA_ALLOW_POSE_DOWNGRADE:-0} != 1 ]]; then
        fail '更新包缺少当前白模资源。请按 POSE.md 重新构建。确认要移除私有造型时才设置 LUMA_ALLOW_POSE_DOWNGRADE=1。'
    fi
    # Both bundles verified. The signed executable also seals Info.plist and resources.
    if cmp -s "$staged/Contents/MacOS/Luma2" "$target/Contents/MacOS/Luma2"; then
        echo '已安装同一签名的 Luma 2，无需替换。'
        exit 0
    fi
fi

if pgrep -x -u "$UID" Luma2 >/dev/null; then
    fail '请用 ⌘Q 正常退出 Luma 2 后重试。'
elif [[ $? != 1 ]]; then
    fail '无法确认 Luma 2 是否已退出，已停止安装。'
fi

if [[ $replacing == true ]]; then
    [[ ! -L "$backups" ]] || fail '备份目录是符号链接，已停止安装。'
    mkdir -p "$backups"
    folder=$(mktemp -d "$backups/$(date +%Y%m%d-%H%M%S).XXXXXXXX")
    backup="$folder/Luma 2.previous"
    mv -n "$target" "$backup"
    echo "旧版保留在 $backup"
fi
[[ ! -e "$target" && ! -L "$target" ]] || fail '安装位置发生变化，已停止安装。'
if ! mv -n "$staged" "$target" || [[ -e "$staged" ]]; then
    fail '未能安装 Luma 2，请检查安装目录。'
fi
echo "已安装 ${target}，请从此处打开。"
