#!/usr/bin/env sh
set -eu

out="$1"
root="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
bundle="$root/_build/js/release/build/gilir/client/app/app.js"

if [ ! -f "$bundle" ]; then
  echo "embed_app.sh: $bundle is missing; run scripts/build_assets.sh" >&2
  exit 1
fi

moon_bin="${MOON_HOME:+$MOON_HOME/bin/moon}"
if [ -z "$moon_bin" ] || [ ! -x "$moon_bin" ]; then
  moon_bin="moon"
fi
"$moon_bin" tool embed --text --name embedded_app_js -i "$bundle" -o "$out"
