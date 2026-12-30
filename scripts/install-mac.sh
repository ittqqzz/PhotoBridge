#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$#" -ne 1 ] || [ ! -d "$1" ] || [[ "$1" != /* ]]; then
    echo '请指定用来选择相簿的父文件夹绝对路径' >&2
    exit 1
fi
app="$HOME/Applications/PhotoBridge.app"
if [ -e "$app" ] || [ -L "$app" ]; then
    echo 'PhotoBridge.app 已存在，未覆盖' >&2
    exit 1
fi
mkdir -p "$HOME/Applications"
codesign --verify --deep --strict .local/PhotoBridge.app
ditto .local/PhotoBridge.app "$app"
codesign --verify --deep --strict "$app"
defaults write local.photobridge.mac lastParent -string "$1"
scripts/refresh-mac-icon.sh
echo "$app"
