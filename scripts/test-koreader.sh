#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader}
suite=${1:-load}
[[ "$suite" =~ ^[a-z-]+$ ]] && test -f "$repo/spec/koreader/$suite.lua"
# The serial-download scenarios exercise multiple full Worker runs and native reader opens.
if [[ "$suite" == ui-toc-download ]]; then KOVELIA_SUITE_TIMEOUT=${KOVELIA_SUITE_TIMEOUT:-150}; fi
if [[ "$suite" == ui-audit ]]; then
    plan="$repo/../ebooks/novelia/refactor-v2"
    export KOVELIA_FIXTURES=${KOVELIA_FIXTURES:-$plan/benchmarks/fixtures}
    export KOVELIA_COVER_DIR=${KOVELIA_COVER_DIR:-$plan/design/data/covers}
    if [[ -n "${KOVELIA_SHOT_DIR:-}" ]]; then mkdir -p "$KOVELIA_SHOT_DIR"; fi
fi
profile="$repo/.work/native-$suite-$(date +%Y%m%d-%H%M%S)-$$"
test ! -e "$profile"
mkdir -p "$profile/plugins"
ln -s "$repo" "$profile/plugins/kovelia.koplugin"
# Optional coexistence: install ESJLeaf (ESJReader until 2026-12-23, module root esjzone) next to Kovelia.
if [[ -n "${ESJ_SOURCE_DIR:-}" ]]; then
    ESJ_NAME=$(sed -n 's/^ *name *= *"\([a-z]*\)".*/\1/p' "$ESJ_SOURCE_DIR/_meta.lua")
    [[ -n "$ESJ_NAME" && -d "$ESJ_SOURCE_DIR/$ESJ_NAME" ]]
    export ESJ_NAME
    ln -s "$ESJ_SOURCE_DIR" "$profile/plugins/$ESJ_NAME.koplugin"
fi
export KO_HOME="$profile" KO_MULTIUSER=1 KOVELIA_SOURCE_DIR="$profile/plugins/kovelia.koplugin" KOVELIA_EVIDENCE_DIR="$profile"
export EMULATE_READER_W=${EMULATE_READER_W:-600} EMULATE_READER_H=${EMULATE_READER_H:-800} EMULATE_READER_DPI=${EMULATE_READER_DPI:-167}
cd "$runtime"
test "$(cat git-rev)" = v2026.07.1
printf 'Isolated KOReader profile: %s\n' "$profile"
timeout ${KOVELIA_SUITE_TIMEOUT:-90} xvfb-run -a ./luajit "$repo/spec/koreader/$suite.lua" 2>&1 | tee "$profile/native.log"
