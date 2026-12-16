#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader}
profile="$repo/.work/emulator"
width=${EMULATE_READER_W:-1264}
height=${EMULATE_READER_H:-1680}
dpi=${EMULATE_READER_DPI:-300}
for number in "$width" "$height" "$dpi"; do [[ "$number" =~ ^[1-9][0-9]*$ ]] || exit 2; done
test -f "$runtime/koreader.sh"
if [[ -e "$profile" && ! -f "$profile/.kovelia-dev-profile" ]]; then
    echo 'Refusing to reuse an unowned profile; choose a separate Kovelia profile.' >&2
    exit 1
fi
mkdir -p "$profile/plugins"
printf '%s\n' "$repo" > "$profile/.kovelia-dev-profile"
if [[ ! -e "$profile/plugins/kovelia.koplugin" ]]; then ln -s "$repo" "$profile/plugins/kovelia.koplugin"; fi
export KO_HOME="$profile" KO_MULTIUSER=1
export EMULATE_READER_W="$width" EMULATE_READER_H="$height" EMULATE_READER_DPI="$dpi"
unset KOVELIA_TEST_MODE KOVELIA_TEST_ORIGIN KOVELIA_TEST_AUTH_ORIGIN
cd "$runtime"
./luajit "$repo/scripts/initialize-profile.lua" "$profile"
exec ./koreader.sh
