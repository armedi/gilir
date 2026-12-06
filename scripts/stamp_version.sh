#!/usr/bin/env bash
# Stamp the release version into the single source of truth.
#
#   scripts/stamp_version.sh 0.6.0
#
# The release tag is `v0.6.0`; the caller strips that leading "v" exactly once
# and this file records `0.6.0`. The version must be one `SemVer::parse`
# accepts: a leading "v" here is not a version.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."

# The exact grammar of shared/domain/semver.mbt: three dot-separated numeric
# core parts with no leading zeroes, then an optional dot-separated prerelease
# and build metadata whose identifiers are [0-9A-Za-z-] and (when numeric) carry
# no leading zeroes.
number='(0|[1-9][0-9]*)'
identifier='(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
semver="^${number}\.${number}\.${number}(-${identifier}(\.${identifier})*)?(\+${identifier}(\.${identifier})*)?\$"
uint64_max=18446744073709551615

# Report whether a digit string fits in a uint64, which is what the parser
# refuses beyond.
fits_uint64() {
  (( ${#1} < ${#uint64_max} )) ||
    { (( ${#1} == ${#uint64_max} )) && [[ ! "$1" > "$uint64_max" ]]; }
}

# Report whether the argument is exactly a version `SemVer::parse` accepts.
valid_version() {
  [[ "$1" =~ $semver ]] || return 1
  fits_uint64 "${BASH_REMATCH[1]}" &&
    fits_uint64 "${BASH_REMATCH[2]}" &&
    fits_uint64 "${BASH_REMATCH[3]}"
}

if [[ $# -ne 1 ]] || ! valid_version "$1"; then
  echo "usage: $0 <version, e.g. 0.6.0>" >&2
  exit 2
fi
version=$1

# Rewrite the stamp in place, safely. A fixed `<target>.tmp` sibling could
# alias an existing symlink and clobber an unrelated file, so stage in a fresh
# `mktemp` file, keep the target's mode, and refuse a non-regular target.
target=server/version/version.mbt
if [[ -L "$target" ]] || [[ ! -f "$target" ]]; then
  echo "$0: $target is not a regular file" >&2
  exit 1
fi
mode="$(stat -c '%a' "$target" 2>/dev/null || stat -f '%Lp' "$target")"
temp="$(mktemp "${target}.XXXXXX")"
trap 'rm -f "$temp"' EXIT
sed -E "s/^pub const STAMP : String = \".*\"\$/pub const STAMP : String = \"${version}\"/" \
  "$target" >"$temp"
chmod "$mode" "$temp"
mv "$temp" "$target"
trap - EXIT

# The build-stamp split only works if the rewrite hit the one stamp line; a
# rename or a second declaration must fail here rather than ship an unstamped
# release binary that refuses to self-update.
if [[ "$(grep -c '^pub const STAMP : String = ' "$target")" != 1 ]]; then
  echo "$0: expected exactly one STAMP declaration in $target" >&2
  exit 1
fi
grep -n '^pub const STAMP' "$target"
