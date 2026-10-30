#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader}
suite=${1:-integration}
[[ "$suite" =~ ^[a-z-]+$ ]] && test -f "$repo/spec/koreader/$suite.lua"
profile="$repo/.work/native-$suite-$(date +%Y%m%d-%H%M%S)-$$"
test ! -e "$profile"
mkdir -p "$profile/plugins"
ln -s "$repo" "$profile/plugins/novelia.koplugin"
export KO_HOME="$profile" KO_MULTIUSER=1 NOVELIA_SOURCE_DIR="$repo" NOVELIA_EVIDENCE_DIR="$profile"
export EMULATE_READER_W=${EMULATE_READER_W:-600} EMULATE_READER_H=${EMULATE_READER_H:-800} EMULATE_READER_DPI=${EMULATE_READER_DPI:-167}
cd "$runtime"
test "$(cat git-rev)" = v2026.07.1
printf 'Isolated KOReader profile: %s\n' "$profile"
timeout 90 xvfb-run -a ./luajit "$repo/spec/koreader/$suite.lua" 2>&1 | tee "$profile/native.log"
