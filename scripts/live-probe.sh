#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader}
output="$repo/.work/live-$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$output"
cd "$runtime"
printf 'Anonymous live probe output: %s\n' "$output"
exec ./luajit "$repo/scripts/live-probe.lua" "$repo" "$output"
