#!/usr/bin/env bash
# Real-account write verification (BENCHMARK 4). Usage:
#   scripts/write-probe.sh <provider/novel> <wenku id> <web folder A> <web folder B> [wenku folder]
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader}
cd "$runtime"
exec ./luajit "$repo/scripts/write-probe.lua" "$repo" "$@"
