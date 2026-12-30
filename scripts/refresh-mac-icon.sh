#!/bin/bash
# Refresh just this application. ditto preserves the bundle directory's
# timestamps even if a later build changed its plist or icon resources.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$HOME/Applications/PhotoBridge.app"
test -d "$app" && test ! -L "$app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "local.photobridge.mac"
codesign --verify --strict --deep "$app"
touch "$app"
register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ -x "$register" ]; then
    "$register" -f "$app"
fi
mkdir -p .local/swift-cache
swift -module-cache-path .local/swift-cache scripts/check-mac-icon.swift
