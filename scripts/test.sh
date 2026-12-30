#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p .local
export GOCACHE="$PWD/.local/go-cache"
go vet ./...
go build -o .local/photobridge ./cmd/photobridge
swiftc -module-cache-path .local/swift-cache -parse-as-library \
    ios/PhotoBridge/{Transfer,Importer,DeviceLink,USBChannel,PairingWindow,Events,ReceiveReport}.swift tests/Offline.swift -o .local/offline
swiftc -module-cache-path .local/swift-cache -parse-as-library \
    ios/PhotoBridge/{Transfer,Importer,DeviceLink,USBChannel,PairingWindow,Events,ReceiveReport}.swift tests/LegacyReport.swift -o .local/legacy-report
.local/legacy-report
PHOTOBRIDGE_INTEGRATION=1 go test -count=1 ./...
python3 -B tests/integration.py
python3 -B tests/usb.py
python3 -B tests/append.py
python3 -B tests/manual_status.py
