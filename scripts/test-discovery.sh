#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p .local
swiftc -D PREVIEW_APP -parse-as-library -module-cache-path .local/swift-cache \
    mac/*.swift tests/Discovery.swift -o .local/test-discovery
.local/test-discovery
