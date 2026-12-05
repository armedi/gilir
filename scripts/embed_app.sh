#!/usr/bin/env sh
set -eu

out="$1"
root="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
bundle="$root/_build/js/release/build/gilir/client/app/app.js"

if [ -f "$bundle" ]; then
  moon_bin="${MOON_HOME:+$MOON_HOME/bin/moon}"
  if [ -z "$moon_bin" ] || [ ! -x "$moon_bin" ]; then
    moon_bin="moon"
  fi
  "$moon_bin" tool embed --text --name embedded_app_js -i "$bundle" -o "$out"
else
  cat >"$out" <<'EOF'
// Placeholder generated because the JS dashboard has not been built yet.
// Run `scripts/build_assets.sh` to embed the compiled dashboard.

///|
let embedded_app_js : String =
  #|console.error("Gilir dashboard assets were not built; run scripts/build_assets.sh before building the server.");
  #|
EOF
fi
