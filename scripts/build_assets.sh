#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

moon build client/app --target js --release
cp _build/js/release/build/gilir/client/app/app.js server/embedded/app.js
cp client/styles.css server/embedded/styles.css
rm -f server/embedded/app_js.mbt server/embedded/styles_css.mbt
(cd server && moon check embedded)
echo "embedded dashboard assets regenerated"
