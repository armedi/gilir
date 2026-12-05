#!/usr/bin/env bash
# Stamp the release version into the single source of truth.
#
#   scripts/stamp_version.sh 0.6.0
#
# The release tag is `v0.6.0`; the file records `0.6.0`.
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1#v}"
if ! printf '%s' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'; then
  echo "usage: $0 <semver>" >&2
  exit 2
fi

sed -i -E "s/^pub const VERSION : String = \".*\"$/pub const VERSION : String = \"${version}\"/" \
  server/version/version.mbt

grep -n '^pub const VERSION' server/version/version.mbt
