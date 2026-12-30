#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p .local
export GOCACHE="$PWD/.local/go-cache"
APP="$PWD/.local/PhotoBridge.app"
mkdir -p "$APP/Contents/"{Helpers,MacOS}
go build -o "$APP/Contents/Helpers/photobridge" ./cmd/photobridge
swiftc -parse-as-library -target "$(uname -m)-apple-macos14.0" -module-cache-path .local/swift-cache \
    mac/*.swift -o "$APP/Contents/MacOS/PhotoBridge"
cat >"$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.photobridge.mac</string>
<key>CFBundleName</key><string>PhotoBridge</string>
<key>CFBundleDisplayName</key><string>PhotoBridge</string>
<key>CFBundleExecutable</key><string>PhotoBridge</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.8.2</string>
<key>CFBundleIconFile</key><string>PhotoBridgeUnified.icns</string>
<key>CFBundleVersion</key><string>8</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSDesktopFolderUsageDescription</key><string>用于显示你指定的测试子文件夹，并在你确认同步后读取所选相簿的第一层图片。</string>
<key>NSLocalNetworkUsageDescription</key><string>发现已配对的 iPhone，通过同一局域网传输并核验原图。</string>
<key>NSBonjourServices</key><array><string>_photobridge._tcp</string></array>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
icon=ios/PhotoBridge/Assets.xcassets/AppIcon.appiconset/PhotoBridge.png
mkdir -p .local/AppIcon.iconset "$APP/Contents/Resources"
swift -module-cache-path .local/swift-cache scripts/mac-icon.swift "$icon" .local/AppIcon.iconset
iconutil -c icns .local/AppIcon.iconset -o "$APP/Contents/Resources/PhotoBridgeUnified.icns"
codesign --force --sign - "$APP/Contents/Helpers/photobridge"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
touch "$APP"
echo "$APP"
