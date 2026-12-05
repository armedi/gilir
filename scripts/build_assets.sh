#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

moon build client/app --target js --release
rm -f server/embedded/app_js.mbt server/embedded/styles_css.mbt
moon check server/embedded
echo "embedded dashboard assets regenerated"
