#!/usr/bin/env sh
# Gilir installer for macOS and Linux.
#
#   curl -fsSL https://raw.githubusercontent.com/armedi/gilir/main/install.sh | sh
#
# Environment:
#   GILIR_VERSION   release tag to install (default: latest)
#   GILIR_INSTALL   installation directory (default: ~/.local/bin)
#   GILIR_REPO      GitHub repository (default: armedi/gilir)

set -eu

repo="${GILIR_REPO:-armedi/gilir}"
version="${GILIR_VERSION:-latest}"
bindir="${GILIR_INSTALL:-$HOME/.local/bin}"

case "$(uname -s)" in
  Darwin) os="macos" ;;
  Linux) os="linux" ;;
  *) echo "gilir: unsupported operating system: $(uname -s)" >&2; exit 1 ;;
esac

case "$(uname -m)" in
  x86_64|amd64) arch="x64" ;;
  arm64|aarch64) arch="arm64" ;;
  *) echo "gilir: unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

if [ "$os" = macos ] && [ "$arch" = x64 ] && [ "$version" = latest ]; then
  echo "gilir: current releases require Apple Silicon on macOS" >&2
  exit 1
fi

asset="gilir-${os}-${arch}"

if [ "$version" = "latest" ]; then
  base="https://github.com/${repo}/releases/latest/download"
else
  base="https://github.com/${repo}/releases/download/${version}"
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT INT TERM

echo "Downloading ${asset} (${version})..."
curl -fsSL "${base}/${asset}" -o "${tmpdir}/${asset}"
curl -fsSL "${base}/SHA256SUMS" -o "${tmpdir}/SHA256SUMS"

expected="$(awk -v name="$asset" '$2 == name { print $1 }' "${tmpdir}/SHA256SUMS")"
if [ -z "$expected" ]; then
  echo "gilir: SHA256SUMS has no entry for ${asset}" >&2
  exit 1
fi

actual="$(shasum -a 256 "${tmpdir}/${asset}" 2>/dev/null | awk '{print $1}')"
if [ -z "$actual" ]; then
  actual="$(sha256sum "${tmpdir}/${asset}" | awk '{print $1}')"
fi
if [ "$expected" != "$actual" ]; then
  echo "gilir: checksum mismatch for ${asset}" >&2
  exit 1
fi

mkdir -p "$bindir"
install -m 0755 "${tmpdir}/${asset}" "${bindir}/gilir"
if ! "${bindir}/gilir" --version >/dev/null 2>&1; then
  echo "gilir: installed binary failed its --version check" >&2
  exit 1
fi

echo "Installed gilir to ${bindir}/gilir"
case ":$PATH:" in
  *":${bindir}:"*) ;;
  *) echo "Add ${bindir} to PATH to run gilir from any shell." ;;
esac
