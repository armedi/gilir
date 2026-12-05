#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# server/embedded declares the bundle as a build input, so this must run before
# any native check, test, or build in a fresh checkout.
moon build client/app --target js --release
moon check server/embedded
echo "embedded dashboard assets regenerated"
