#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-simulator}" in
    simulator) platform='iOS Simulator' ;;
    device) platform='iOS' ;;
    *) echo 'usage: scripts/build.sh [simulator|device]' >&2; exit 2 ;;
esac
xcodebuild -project ios/PhotoBridge.xcodeproj -scheme PhotoBridge -configuration Debug \
    -destination "generic/platform=$platform" -derivedDataPath "$PWD/.local/DerivedData" \
    CODE_SIGNING_ALLOWED=NO build
