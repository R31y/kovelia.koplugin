#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
exec luajit "$repo/scripts/unit-runner.lua" "$repo"
