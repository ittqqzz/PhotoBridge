#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
dest="$HOME/Applications/PhotoBridge.app"
test -d "$dest" && test ! -L "$dest" || exit 2
if pgrep -x PhotoBridge >/dev/null; then
    echo "请先退出正在运行的 Mac 版 PhotoBridge"
    exit 3
fi
for path in .local/PhotoBridge.app "$dest"; do
    test "$(plutil -extract CFBundleIdentifier raw "$path/Contents/Info.plist")" = "local.photobridge.mac"
    codesign --verify --strict --deep "$path"
done
safe=$(mktemp -d "$PWD/.local/upgrade.XXXXXX")
ditto .local/PhotoBridge.app "$safe/new.app"
codesign --verify --strict --deep "$safe/new.app"
mv "$dest" "$safe/previous.app"
if ! mv "$safe/new.app" "$dest"; then
    mv "$safe/previous.app" "$dest"
    exit 4
fi
codesign --verify --strict --deep "$dest"
scripts/refresh-mac-icon.sh
plutil -extract CFBundleShortVersionString raw "$dest/Contents/Info.plist"
