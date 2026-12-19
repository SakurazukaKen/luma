#!/bin/bash
set -eu
cd "$(dirname "$0")"
base="$HOME/Library/Application Support/Adobe/Lightroom/Modules"
mkdir -p "$base" "$HOME/Library/Application Support/Luma/Bridge"
ditto Lightroom/LumaBridge.lrplugin "$base/LumaBridge.lrplugin"
echo "已安装 Luma 选片导入插件。请重新启动 Lightroom Classic。"
