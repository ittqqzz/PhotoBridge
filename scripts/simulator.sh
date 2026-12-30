#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p .local
export GOCACHE="$PWD/.local/go-cache"
go build -o .local/photobridge ./cmd/photobridge
python3 -B tests/simulator.py "$@"
