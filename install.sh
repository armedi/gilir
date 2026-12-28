#!/bin/sh
# Install the prebuilt Gilir binary from GitHub Releases on macOS or Linux.
#
#   curl -fsSL https://raw.githubusercontent.com/armedi/gilir/main/install.sh | sh
#
# Options, after `sh -s --`:
#   --version <v>   Install a specific release, for example 0.6.0 (default: latest)
#   --dir <path>    Install into <path>/gilir (default: $XDG_BIN_HOME or ~/.local/bin)
#   -h, --help      Show this help
#
# Environment:
#   GILIR_VERSION              Same as --version
#   GILIR_INSTALL              Same as --dir
#   GILIR_INSTALL_DIR          Same as --dir, kept for scripts written against main
#   GILIR_REPO                 GitHub repository (default: armedi/gilir)
#   GILIR_RELEASE_BASE         Release origin, for tests and mirrors. Unset in normal use.
#   GILIR_RELEASE_ALLOW_HTTP   Allow a plain-HTTP mirror. Never applies to the GitHub origin.
#
# The installer downloads one static binary, verifies it against the release's
# SHA256SUMS, tests that it runs, and replaces <dir>/gilir atomically. It never
# needs Node.js and never calls sudo: choose a writable --dir instead.

set -eu

repo="${GILIR_REPO:-armedi/gilir}"
default_releases="https://github.com/${repo}/releases/latest/download"
releases="${GILIR_RELEASE_BASE:-$default_releases}"
while :; do
  case $releases in
    */) releases=${releases%/} ;;
    *) break ;;
  esac
done
# Any spelling of the canonical origin — either scheme, a different host-name
# case, an explicit default port, a trailing slash — is the GitHub origin, not
# a mirror. Asking GitHub over HTTP is never intended, and treating such a
# spelling as a mirror would skip the redirect downgrade check.
canonical=${releases}
case $(printf '%s' "$canonical" | tr '[:upper:]' '[:lower:]') in
  https://*) canonical=${canonical#*://} ;;
  http://*) canonical=${canonical#*://} ;;
esac
# Drop an explicit default port from the host, keeping the rest of the path.
case $canonical in
  github.com:443/*) canonical="github.com/${canonical#github.com:443/}" ;;
  github.com:80/*) canonical="github.com/${canonical#github.com:80/}" ;;
esac
case $(printf '%s' "$canonical" | tr '[:upper:]' '[:lower:]') in
  "github.com/$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')/releases/latest/download")
    releases=$default_releases
    ;;
esac
allow_http=0
case ${GILIR_RELEASE_ALLOW_HTTP:-} in
  1 | true | TRUE | yes) allow_http=1 ;;
esac

err() {
  printf 'gilir-install: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Install the prebuilt Gilir binary from GitHub Releases on macOS or Linux.

Usage:
  curl -fsSL https://raw.githubusercontent.com/armedi/gilir/main/install.sh | sh
  curl -fsSL ... | sh -s -- --version 0.6.0 --dir "$HOME/bin"

Options:
  --version <v>   Install a specific release, for example 0.6.0 (default: latest)
  --dir <path>    Install into <path>/gilir (default: $XDG_BIN_HOME or ~/.local/bin)
  -h, --help      Show this help

Environment:
  GILIR_VERSION              Same as --version
  GILIR_INSTALL              Same as --dir
  GILIR_INSTALL_DIR          Same as --dir, kept for scripts written against main
  GILIR_REPO                 GitHub repository (default: armedi/gilir)
  GILIR_RELEASE_BASE         Release origin, for tests and mirrors. Unset in normal use.
  GILIR_RELEASE_ALLOW_HTTP   Allow a plain-HTTP mirror. Never applies to the GitHub origin.

Supported platforms: macOS on arm64, Linux on x64 and arm64.
EOF
}

have() {
  command -v "$1" >/dev/null 2>&1
}

require() {
  for tool in "$@"; do
    have "$tool" || err "required command '$tool' not found in PATH"
  done
}

# Every network call goes through one helper. The default origin is HTTPS on
# every hop, redirects included. A mirror needs the explicit opt-in before it
# may use plain HTTP or follow an HTTPS -> HTTP redirect, so a typo in a base
# cannot silently downgrade the download.
fetch() {
  if [ "$releases" = "$default_releases" ]; then
    curl -fsSL --retry 3 --connect-timeout 20 \
      --proto =https --proto-redir =https "$@"
  elif [ "$allow_http" = 1 ]; then
    curl -fsSL --retry 3 --connect-timeout 20 \
      --proto =https,http --proto-redir =https,http "$@"
  else
    curl -fsSL --retry 3 --connect-timeout 20 \
      --proto =https --proto-redir =https "$@"
  fi
}

# Only an explicit opt-in permits plain HTTP or a non-HTTP(S) scheme, and the
# check is case-insensitive so `HTTP://` cannot slip past it. The canonical
# origin is always https and never honours the opt-in.
ensure_origin_scheme() {
  [ "$allow_http" = 1 ] && return 0
  case $(printf '%s' "$releases" | tr '[:upper:]' '[:lower:]') in
    https://*) return 0 ;;
  esac
  err "release URL must use https: $releases (set GILIR_RELEASE_ALLOW_HTTP=1 for a mirror)"
}

# Hash the content, not the path: macOS shasum escapes filenames that contain a
# backslash, which a plain `shasum -a 256 "$file"` would print as a prefix.
sha256_of() {
  if have sha256sum; then
    sha256sum < "$1" | awk '{print $1}'
  elif have shasum; then
    shasum -a 256 < "$1" | awk '{print $1}'
  else
    err 'need sha256sum or shasum to verify the download'
  fi
}

lowercase() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

detect_platform() {
  os=$(uname -s)
  case $os in
    Darwin) os=macos ;;
    Linux) os=linux ;;
    *)
      err "unsupported OS '$os'; this installer supports macOS and Linux. Download the latest release from https://github.com/${repo}/releases"
      ;;
  esac

  cpu=$(uname -m)
  case $cpu in
    x86_64 | amd64) cpu=x64 ;;
    arm64 | aarch64) cpu=arm64 ;;
    *) err "unsupported CPU architecture '$cpu'" ;;
  esac

  # A shell running under Rosetta reports x86_64 on Apple silicon; the arm64
  # binary runs natively and is the one to install.
  if [ "$os" = macos ] && have sysctl; then
    translated=$(sysctl -n sysctl.proc_translated 2>/dev/null || true)
    if [ "$translated" = 1 ]; then
      cpu=arm64
    fi
  fi

  # The release workflow publishes exactly these platforms. Refusing here beats
  # downloading a 404 page and calling it a binary.
  case "${os}-${cpu}" in
    linux-x64 | linux-arm64 | macos-arm64) ;;
    macos-x64)
      err "current releases have no macOS x64 binary; Apple Silicon is required. Download from https://github.com/${repo}/releases"
      ;;
    *)
      err "no prebuilt binary for ${os}/${cpu}; download the latest release from https://github.com/${repo}/releases"
      ;;
  esac

  file="gilir-${os}-${cpu}"
}

validate_version() {
  case $1 in
    '' | *[!0-9A-Za-z.+-]*) err "invalid version '$1'" ;;
  esac
}

# The latest release is the VERSION artifact beside the assets, so a mirror
# works the same way and no GitHub API call or tag redirect is needed.
resolve_latest() {
  body=$(fetch "$releases/VERSION") ||
    err "could not query the latest release from $releases/VERSION"
  # The first line is the version; the artifact ends with a newline.
  version=$(printf '%s\n' "$body" | sed -n '1p' | tr -d '\r')
  [ -n "$version" ] ||
    err "could not determine the latest release from $releases/VERSION"
  validate_version "$version"
  printf '%s' "$version"
}

# Address the tag a version names. The latest base is rewritten to
# /download/v<version>; a base that cannot name the tag is refused rather than
# silently installing whatever it serves.
release_base() {
  version=$1
  case $releases in
    */latest/download)
      printf '%s' "${releases%/latest/download}/download/v${version}"
      ;;
    */download/v"$version")
      printf '%s' "$releases"
      ;;
    *)
      err "GILIR_RELEASE_BASE $releases cannot address release v$version; it must end in /latest/download"
      ;;
  esac
}

# Read `<sha256>  <file>` lines, the sha256sum format in SHA256SUMS, accepting
# the `*file` binary marker as well.
checksum_from_file() {
  awk -v f="$2" '$2 == f || $2 == "*" f { print $1; exit }' "$1"
}

is_sha256() {
  case $1 in
    *[!0-9a-f]* | '') return 1 ;;
  esac
  [ "${#1}" -eq 64 ]
}

install_binary() {
  dir=$1
  source=$2

  mkdir -p "$dir" 2>/dev/null ||
    err "cannot create $dir; pass --dir with a writable location"
  [ -d "$dir" ] || err "$dir is not a directory"
  [ -w "$dir" ] ||
    err "cannot write to $dir; pass --dir with a writable location (no sudo needed)"

  # Stage inside a private directory in the target filesystem: nothing else can
  # plant a symlink for the copy to follow, and the final rename stays atomic.
  stage_dir=$(mktemp -d "$dir/.gilir-install.XXXXXX") || err "cannot write to $dir"
  cp "$source" "$stage_dir/gilir" || err "cannot write to $dir"
  chmod 755 "$stage_dir/gilir" || err "cannot set permissions on $stage_dir/gilir"

  # rename(2) replaces a regular file atomically. Any other existing entry is
  # removed first, so mv cannot move the staged file *into* it.
  if [ -L "$dir/gilir" ] || { [ -e "$dir/gilir" ] && [ ! -f "$dir/gilir" ]; }; then
    rm -f "$dir/gilir" || err "cannot replace $dir/gilir"
  fi
  mv -f "$stage_dir/gilir" "$dir/gilir" || err "cannot replace $dir/gilir"
  rmdir "$stage_dir" 2>/dev/null || true
  stage_dir=
}

path_hint() {
  dir=$1
  case ":$PATH:" in
    *":$dir:"*) return 0 ;;
  esac

  pretty=$dir
  if [ -n "${HOME:-}" ]; then
    case $dir in
      "$HOME"/*) pretty="\$HOME/${dir#"$HOME"/}" ;;
    esac
  fi

  shell=${SHELL:-}
  shell=${shell##*/}
  case $shell in
    fish) hint="fish_add_path $pretty" ;;
    zsh) hint="echo 'export PATH=\"$pretty:\$PATH\"' >> ~/.zshrc" ;;
    bash) hint="echo 'export PATH=\"$pretty:\$PATH\"' >> ~/.bashrc" ;;
    *) hint="export PATH=\"$pretty:\$PATH\"" ;;
  esac

  printf '\n%s is not on PATH. Add it with:\n  %s\nand restart your shell.\n' "$dir" "$hint"
  printf 'Coding agents run gilir too, so whatever launches them needs it on PATH as well.\n'
}

# Remove what a failed or interrupted run left behind and keep its status. An
# explicit status argument is used for signals, where `$?` inside the trap is
# 0 rather than the signal's conventional exit code.
cleanup() {
  status=${1:-$?}
  trap - EXIT INT TERM
  if [ -n "${stage_dir:-}" ]; then
    rm -rf "$stage_dir" 2>/dev/null || true
  fi
  if [ -n "${tmp:-}" ]; then
    rm -rf "$tmp" 2>/dev/null || true
  fi
  exit "$status"
}

main() {
  version=${GILIR_VERSION:-}
  version_set=0
  if [ -n "$version" ]; then
    version_set=1
    version_arg=$version
  fi
  dir=${GILIR_INSTALL:-${GILIR_INSTALL_DIR:-}}
  dir_set=0
  if [ -n "$dir" ]; then
    dir_set=1
  fi

  while [ $# -gt 0 ]; do
    case $1 in
      --version)
        [ $# -ge 2 ] || err "--version needs a value"
        version=$2
        version_arg=$version
        version_set=1
        shift 2
        ;;
      --version=*)
        version=${1#*=}
        version_arg=$version
        version_set=1
        shift
        ;;
      --dir)
        [ $# -ge 2 ] || err "--dir needs a value"
        dir=$2
        dir_set=1
        shift 2
        ;;
      --dir=*)
        dir=${1#*=}
        dir_set=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        err "unknown argument '$1'; run with --help"
        ;;
    esac
  done

  require curl uname mktemp awk tr sed cp mv rm mkdir chmod
  ensure_origin_scheme
  detect_platform

  version=${version#v}
  if [ "$version_set" = 1 ]; then
    [ -n "$version" ] || err "invalid version '$version_arg'"
    validate_version "$version"
  else
    version=$(resolve_latest)
    [ -n "$version" ] || err "invalid version '$version'"
    validate_version "$version"
  fi

  if [ "$dir_set" = 0 ]; then
    [ -n "${HOME:-}" ] ||
      err 'HOME is not set; pass --dir with an install directory'
    dir=${XDG_BIN_HOME:-$HOME/.local/bin}
  fi
  case $dir in
    "~")
      [ -n "${HOME:-}" ] ||
        err 'HOME is not set; pass --dir with an install directory'
      dir=$HOME
      ;;
    "~"/*)
      [ -n "${HOME:-}" ] ||
        err 'HOME is not set; pass --dir with an install directory'
      dir=$HOME/${dir#"~/"}
      ;;
  esac
  while :; do
    case $dir in
      */) dir=${dir%/} ;;
      *) break ;;
    esac
  done
  [ -n "$dir" ] || err '--dir must not be empty'

  existing=$(command -v gilir 2>/dev/null || true)

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/gilir-install.XXXXXX") ||
    err 'cannot create a temporary directory'
  stage_dir=
  trap cleanup EXIT
  trap 'cleanup 130' INT
  trap 'cleanup 143' TERM

  base=$(release_base "$version")
  sums="$tmp/SHA256SUMS"
  if fetch -o "$sums" "$base/SHA256SUMS" 2>/dev/null; then
    expected=$(checksum_from_file "$sums" "$file")
  else
    expected=
  fi

  expected=$(lowercase "$expected")
  is_sha256 "$expected" ||
    err "release v$version has no usable checksum for $file; it is not installable with this installer. Download it from https://github.com/${repo}/releases/tag/v${version}"

  printf 'Downloading gilir %s (%s)...\n' "$version" "$file"
  binary="$tmp/$file"
  fetch -o "$binary" "$base/$file" ||
    err "could not download $base/$file"

  actual=$(lowercase "$(sha256_of "$binary")")
  is_sha256 "$actual" || err "could not hash $binary"
  [ "$actual" = "$expected" ] || err "checksum mismatch for $file: expected $expected, got $actual"

  chmod 755 "$binary"

  # The binary must run before it can replace anything: a broken download must
  # never be installed over a working one.
  "$binary" --version >/dev/null 2>&1 ||
    err "the $file binary does not run on this system"

  install_binary "$dir" "$binary"
  printf 'Installed gilir %s to %s/gilir\n' "$version" "$dir"

  path_hint "$dir"

  if [ -n "$existing" ] && [ "$existing" != "$dir/gilir" ]; then
    printf '\nNote: %s comes first on PATH. Remove it (for the npm launcher: npm uninstall -g @armedi/gilir)\n' "$existing"
  fi
  printf 'If the Gilir service is running, run "gilir service restart" to use the new binary.\n'
}

main "$@"
