#!/usr/bin/env bash
# Unit suites run on KOReader's own LuaJIT so rapidjson, libcrypto, libz, libzstd and SQLite are the real ones.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader}
export KOVELIA_REQUIRE_NATIVE=${KOVELIA_REQUIRE_NATIVE:-1}
export KOVELIA_TEST_TMP=${KOVELIA_TEST_TMP:-/tmp/kovelia-unit}
mkdir -p "$KOVELIA_TEST_TMP"
cd "$runtime"
test "$(cat git-rev)" = v2026.07.1
exec ./luajit "$repo/scripts/unit-runner.lua" "$repo"
