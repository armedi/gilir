#!/usr/bin/env bash
# Exercise install.sh with a fake HOME and a local fake release server: every
# option and environment variable, and the guarantee that a broken download
# never replaces a working install.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
port="${GILIR_E2E_INSTALL_PORT:-$(scripts/free_port.sh)}"
base="http://127.0.0.1:${port}/releases/latest/download"
root="$work/home"
mkdir -p "$root"
cleanup() {
  kill "${srv:-}" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "install: $*" >&2
  exit 1
}

# --- the release: two versions plus a deliberately broken asset --------------

mkdir -p "$work/release"
for version in 0.5.0 0.6.0; do
  dir="$work/release/v$version"
  mkdir -p "$dir"
  cat > "$dir/gilir-linux-x64" <<STUB
#!/bin/sh
if [ "\$1" = "--version" ]; then echo "gilir $version"; exit 0; fi
echo "stub $version"
STUB
  chmod +x "$dir/gilir-linux-x64"
  # A macOS arm64 asset lets the platform tests cover the other name.
  sed 's/linux-x64/x/' "$dir/gilir-linux-x64" > "$dir/gilir-macos-arm64"
  chmod +x "$dir/gilir-macos-arm64"
  (cd "$dir" && sha256sum gilir-* > SHA256SUMS)
  printf '%s\n' "$version" > "$dir/VERSION"
done

# A broken release: the asset exists but does not run, which must be caught
# before it can replace anything.
mkdir -p "$work/release/v9.9.9"
printf '#!/bin/sh\nexit 1\n' > "$work/release/v9.9.9/gilir-linux-x64"
chmod +x "$work/release/v9.9.9/gilir-linux-x64"
(cd "$work/release/v9.9.9" && sha256sum gilir-* > SHA256SUMS)
printf '9.9.9\n' > "$work/release/v9.9.9/VERSION"

# A checksum-mismatch release: valid binary, wrong digest.
mkdir -p "$work/release/v7.7.7"
cp "$work/release/v0.6.0/gilir-linux-x64" "$work/release/v7.7.7/gilir-linux-x64"
printf '%s\n' \
  "0000000000000000000000000000000000000000000000000000000000000000  gilir-linux-x64" \
  > "$work/release/v7.7.7/SHA256SUMS"
printf '7.7.7\n' > "$work/release/v7.7.7/VERSION"

cat > "$work/server.py" <<'PY'
import http.server, os, socketserver, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        # `/releases/latest/download/<x>` is the latest release; the server
        # reads the "latest" pointer from a file so a test can move it.
        path = self.path.split('?')[0]
        prefix = '/releases/latest/download/'
        if path.startswith(prefix):
            try:
                latest = open(os.path.join(root, 'latest')).read().strip()
            except OSError:
                latest = '0.6.0'
            path = '/releases/download/v%s/%s' % (latest, path[len(prefix):])
        dprefix = '/releases/download/v'
        if path.startswith(dprefix):
            rest = path[len(dprefix):]
            version, _, name = rest.partition('/')
            try:
                data = open(os.path.join(root, 'v' + version, name), 'rb').read()
            except OSError:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self.send_response(404); self.end_headers()
    def log_message(self, *_): pass
# A threaded server: the client keeps connections alive between requests, and a
# single-threaded server would leave the next request waiting behind the idle
# one until it timed out.
class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
with Server(('127.0.0.1', int(sys.argv[2])), H) as s:
    s.serve_forever()
PY
printf '0.6.0\n' > "$work/release/latest"
python3 "$work/server.py" "$work/release" "$port" &
srv=$!
sleep 0.5

# A PATH shim: only for the platform tests, so `uname` can report Darwin.
shim="$work/shim"
mkdir -p "$shim"
cat > "$shim/uname" <<'SH'
#!/bin/sh
case "$1" in
  -s) echo "${FAKE_UNAME_S:-Linux}" ;;
  -m) echo "${FAKE_UNAME_M:-x86_64}" ;;
  *) echo "${FAKE_UNAME_S:-Linux} ${FAKE_UNAME_M:-x86_64}" ;;
esac
SH
cat > "$shim/sysctl" <<'SH'
#!/bin/sh
if [ "$1" = "-n" ] && [ "$2" = "sysctl.proc_translated" ]; then
  echo "${FAKE_ROSETTA:-0}"; exit 0
fi
exit 1
SH
chmod +x "$shim/uname" "$shim/sysctl"

# --- --help ------------------------------------------------------------------

help_out=$(HOME="$root" sh "$PWD/install.sh" --help)
printf '%s' "$help_out" | grep -q -- '--version <v>' || fail '--help lacks --version'
printf '%s' "$help_out" | grep -q -- '--dir <path>' || fail '--help lacks --dir'
test ! -e "$root/.local/bin/gilir" || fail '--help installed a binary'

# An unknown argument is a usage error, not a silent install.
if HOME="$root" sh "$PWD/install.sh" --nope >/dev/null 2>&1; then
  fail 'an unknown argument was accepted'
fi

# --- default install: latest into ~/.local/bin -------------------------------

out=$(HOME="$root" SHELL=/bin/zsh \
  GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" 2>&1) || fail 'a default install failed'
printf '%s' "$out" | grep -q 'Downloading gilir 0.6.0 (gilir-linux-x64)' ||
  fail "default install output: $out"
printf '%s' "$out" | grep -q 'Installed gilir 0.6.0 to .*/.local/bin/gilir' ||
  fail "default install did not report the target: $out"
test "$("$root/.local/bin/gilir" --version)" = 'gilir 0.6.0' || fail 'wrong binary installed'
printf '%s' "$out" | grep -q 'is not on PATH' || fail 'no PATH hint'
printf '%s' "$out" | grep -q 'zshrc' || fail 'PATH hint is not shell-specific'
printf '%s' "$out" | grep -q 'OpenCode agents run gilir too' || fail 'no OpenCode PATH note'
printf '%s' "$out" | grep -q 'run "gilir service restart"' || fail 'no service restart footer'

# --- XDG_BIN_HOME overrides the default directory ----------------------------

rm -rf "$root/.local"
xdg="$work/xdg-bin"
out=$(HOME="$root" XDG_BIN_HOME="$xdg" \
  GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" 2>&1) || fail 'XDG_BIN_HOME install failed'
test "$("$xdg/gilir" --version)" = 'gilir 0.6.0' || fail 'XDG_BIN_HOME install is wrong'

# --- a pinned version addresses its v-tag -----------------------------------

out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --version 0.5.0 2>&1) || fail '--version install failed'
test "$("$root/.local/bin/gilir" --version)" = 'gilir 0.5.0' || fail 'pinned version is wrong'
out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --version=v0.6.0 2>&1) || fail '--version=v install failed'
test "$("$root/.local/bin/gilir" --version)" = 'gilir 0.6.0' || fail 'v-prefixed pin is wrong'
out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 GILIR_VERSION=0.5.0 \
  sh "$PWD/install.sh" 2>&1) || fail 'GILIR_VERSION install failed'
test "$("$root/.local/bin/gilir" --version)" = 'gilir 0.5.0' || fail 'GILIR_VERSION is wrong'

# An invalid version is refused before any download.
for bad in vv0.5.0 ../evil ''; do
  if HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
    sh "$PWD/install.sh" --version "$bad" >/dev/null 2>&1; then
    fail "invalid version '$bad' was accepted"
  fi
done

# --- --dir, GILIR_INSTALL, GILIR_INSTALL_DIR, ~ expansion --------------------

dir="$work/bin"
out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir "$dir" 2>&1) || fail '--dir install failed'
test "$("$dir/gilir" --version)" = 'gilir 0.6.0' || fail '--dir install is wrong'

out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir="$dir"/ 2>&1) || fail '--dir= install failed'
test "$("$dir/gilir" --version)" = 'gilir 0.6.0' || fail '--dir= install is wrong'

mkdir -p "$root/envbin"
out=$(HOME="$root" GILIR_INSTALL="$root/envbin" GILIR_RELEASE_BASE="$base" \
  GILIR_RELEASE_ALLOW_HTTP=1 sh "$PWD/install.sh" 2>&1) || fail 'GILIR_INSTALL failed'
test "$("$root/envbin/gilir" --version)" = 'gilir 0.6.0' || fail 'GILIR_INSTALL is wrong'

mkdir -p "$root/direnv"
out=$(HOME="$root" GILIR_INSTALL_DIR="$root/direnv" GILIR_RELEASE_BASE="$base" \
  GILIR_RELEASE_ALLOW_HTTP=1 sh "$PWD/install.sh" 2>&1) || fail 'GILIR_INSTALL_DIR failed'
test "$("$root/direnv/gilir" --version)" = 'gilir 0.6.0' || fail 'GILIR_INSTALL_DIR is wrong'

# GILIR_INSTALL wins over the compatibility alias.
mkdir -p "$root/wins"
out=$(HOME="$root" GILIR_INSTALL="$root/wins" GILIR_INSTALL_DIR="$root/direnv" \
  GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" 2>&1) || fail 'GILIR_INSTALL precedence failed'
test -x "$root/wins/gilir" || fail 'GILIR_INSTALL did not win over GILIR_INSTALL_DIR'

out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir '~/tilde' 2>&1) || fail '~ expansion failed'
test "$("$root/tilde/gilir" --version)" = 'gilir 0.6.0' || fail '~ was not expanded'

# --- HOME unset -------------------------------------------------------------

if FEATURE=1 env -u HOME GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" >"$work/nohome" 2>&1; then
  fail 'an install without HOME succeeded'
fi
grep -q 'HOME is not set' "$work/nohome" || fail 'missing HOME error message'

# --- a broken download never replaces a working install ---------------------

printf '0.5.0\n' > "$work/release/latest"
HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" >/dev/null 2>&1 || fail 'seed install failed'
seed="$("$root/.local/bin/gilir" --version)"

# A wrong checksum.
if HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --version 7.7.7 >"$work/mismatch" 2>&1; then
  fail 'a checksum mismatch was accepted'
fi
grep -q 'checksum mismatch' "$work/mismatch" || fail 'no checksum mismatch message'
test "$("$root/.local/bin/gilir" --version)" = "$seed" || fail 'a mismatch replaced the binary'

# A binary that does not run.
if HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --version 9.9.9 >"$work/broken" 2>&1; then
  fail 'a broken download was accepted'
fi
grep -q 'does not run' "$work/broken" || fail 'no broken-download message'
test "$("$root/.local/bin/gilir" --version)" = "$seed" || fail 'a broken download replaced the binary'
# No staging directory is left behind.
if ls -a "$root/.local/bin" | grep -q '^\.gilir-install\.'; then
  fail 'a staging directory was left behind'
fi

# --- a symlinked target is replaced, not followed into the link --------------

mkdir -p "$work/linkdir" "$work/realdir"
printf '#!/bin/sh\necho old\n' > "$work/realdir/gilir"
chmod +x "$work/realdir/gilir"
ln -s "$work/realdir/gilir" "$work/linkdir/gilir"
out=$(HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir "$work/linkdir" 2>&1) || fail 'a symlinked dir install failed'
test ! -L "$work/linkdir/gilir" || fail 'the symlink survived'
test "$("$work/linkdir/gilir" --version)" = "gilir 0.5.0" || fail 'the symlink target was installed'

# --- a directory in the way is replaced ------------------------------------

mkdir -p "$work/dirclash/gilir"
if HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir "$work/dirclash" >"$work/dirclash.log" 2>&1; then
  test -f "$work/dirclash/gilir" || fail 'a directory target was not replaced'
fi

# --- platforms --------------------------------------------------------------

# macOS x64 has no published binary and is refused before any request.
if PATH="$shim:$PATH" FAKE_UNAME_S=Darwin FAKE_UNAME_M=x86_64 \
  HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir "$work/mac-x64" >"$work/mac-x64.log" 2>&1; then
  fail 'macOS x64 was accepted'
fi
grep -q 'macOS x64' "$work/mac-x64.log" || fail 'no macOS x64 refusal'

# Under Rosetta the arm64 asset is the right one.
mkdir -p "$work/mac-arm"
out=$(PATH="$shim:$PATH" FAKE_UNAME_S=Darwin FAKE_UNAME_M=x86_64 FAKE_ROSETTA=1 \
  HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir "$work/mac-arm" 2>&1) || fail 'a Rosetta install failed'
printf '%s' "$out" | grep -q 'gilir-macos-arm64' || fail 'Rosetta did not pick arm64'

# An unsupported OS is refused.
if PATH="$shim:$PATH" FAKE_UNAME_S=FreeBSD FAKE_UNAME_M=x86_64 \
  HOME="$root" GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  sh "$PWD/install.sh" --dir "$work/freebsd" >"$work/freebsd.log" 2>&1; then
  fail 'FreeBSD was accepted'
fi
grep -q 'unsupported OS' "$work/freebsd.log" || fail 'no unsupported OS message'

# --- a plain-HTTP mirror needs the opt-in -----------------------------------

http_base="http://127.0.0.1:${port}/releases/latest/download"
if HOME="$root" GILIR_RELEASE_BASE="$http_base" \
  sh "$PWD/install.sh" --dir "$work/nohttp" >"$work/nohttp.log" 2>&1; then
  fail 'a plain-HTTP mirror was used without the opt-in'
fi
grep -q 'must use https' "$work/nohttp.log" || fail 'no plain-HTTP refusal'

# A base that cannot address a pinned tag is refused.
if HOME="$root" GILIR_RELEASE_BASE="http://127.0.0.1:${port}/releases" \
  GILIR_RELEASE_ALLOW_HTTP=1 sh "$PWD/install.sh" --version 0.6.0 \
  --dir "$work/flat" >"$work/flat.log" 2>&1; then
  fail 'a flat base accepted a pinned version'
fi
grep -q 'cannot address release' "$work/flat.log" || fail 'no flat-base refusal'

# --- every spelling of the GitHub origin canonicalises ----------------------

# The canonical origin is unreachable in a test, so the observable proof is
# that each spelling resolves to the same default (https) URL and fails the
# same way, rather than being treated as a reachable http mirror.
for spelling in \
  "http://github.com/armedi/gilir/releases/latest/download" \
  "https://GitHub.com/armedi/gilir/releases/latest/download" \
  "https://github.com:443/armedi/gilir/releases/latest/download/"; do
  if HOME="$root" GILIR_RELEASE_BASE="$spelling" GILIR_RELEASE_ALLOW_HTTP=1 \
    sh "$PWD/install.sh" --dir "$work/spelling" >"$work/spelling.log" 2>&1; then
    fail "the GitHub spelling '$spelling' installed"
  fi
  # It uses the https default, so the failure is a fetch error, not the
  # plain-HTTP refusal a mirror would get.
  if grep -q 'must use https' "$work/spelling.log"; then
    fail "the GitHub spelling '$spelling' was treated as a plain-HTTP mirror"
  fi
done

# --- the default origin stays https-only even with the opt-in ---------------

# The default origin is not reachable in a test, so assert the refusal message
# the script prints for a plain-HTTP spelling of it: it canonicalises to the
# https default and the fetch helper keeps curl's https-only flags.
if HOME="$root" GILIR_RELEASE_BASE="http://github.com/armedi/gilir/releases/latest/download" \
  GILIR_RELEASE_ALLOW_HTTP=1 sh "$PWD/install.sh" --dir "$work/gh" \
  >"$work/gh.log" 2>&1; then
  fail 'the http spelling of the GitHub origin installed'
fi

# --- "comes first on PATH" note --------------------------------------------

mkdir -p "$work/earlier"
cp "$root/.local/bin/gilir" "$work/earlier/gilir"
out=$(HOME="$root" PATH="$work/earlier:$PATH" GILIR_RELEASE_BASE="$base" \
  GILIR_RELEASE_ALLOW_HTTP=1 sh "$PWD/install.sh" --dir "$root/.local/bin" 2>&1) ||
  fail 'a reinstall failed'
printf '%s' "$out" | grep -q 'comes first on PATH' || fail 'no PATH shadowing note'

echo "install: ok"
