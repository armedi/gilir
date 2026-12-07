#!/usr/bin/env bash
# Exercise `gilir self-update` against a local fake release server: update,
# --check, pinning, rollback, checksum mismatch, a symlinked install, a held
# lock and the refusals, always on a copied binary.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
port="${GILIR_E2E_UPDATE_PORT:-$(scripts/free_port.sh)}"
base="http://127.0.0.1:${port}/releases/latest/download"
cleanup() {
  kill "${srv:-}" 2>/dev/null || true
  if [ -s "${work:-}/server.log" ]; then cat "$work/server.log" >&2; fi
  if [ -n "${KEEP_WORK:-}" ]; then echo "selfupdate: kept $work" >&2; else rm -rf "$work"; fi
}
trap cleanup EXIT

fail() {
  echo "selfupdate: $*" >&2
  exit 1
}

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

# The binary under test must be a *release* build: an unstamped build reports
# dev and is refused by the gate. Build a stamped copy from a copied tree so
# the checkout itself is never stamped.
cp -R shared server scripts client assets moon.work "$work/src" 2>/dev/null || {
  mkdir -p "$work/src"
  cp -R shared server scripts client assets moon.work "$work/src/"
}
cp -R .mooncakes "$work/src/.mooncakes"
chmod +x "$work/src/scripts/"*.sh
(cd "$work/src" && ./scripts/stamp_version.sh 0.5.0 >/dev/null)
(cd "$work/src" && ./scripts/build_assets.sh)
(cd "$work/src" && moon build server/cmd/main --target native --release)
stamped="_build/native/release/build/gilir/server/cmd/main/main.exe"
stamped="$work/src/$stamped"
test -x "$stamped" || fail 'the stamped build is missing'
test "$("$stamped" --version)" = 'gilir 0.5.0' || fail 'the stamped build reports the wrong version'

asset="gilir-$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m | sed 's/x86_64/x64/;s/amd64/x64/;s/aarch64/arm64/')"
case $asset in
  gilir-darwin-*) asset="gilir-macos-${asset#gilir-darwin-}" ;;
esac

# --- the release: 0.6.0 latest, 0.4.0 and 0.5.5 also available --------------

make_release() {
  version=$1
  dir="$work/release/v$version"
  mkdir -p "$dir"
  cat > "$dir/$asset" <<STUB
#!/bin/sh
if [ "\$1" = "--version" ]; then echo "gilir $version"; exit 0; fi
echo "stub $version"
STUB
  chmod +x "$dir/$asset"
  printf '%s\n' "$version" > "$dir/VERSION"
  (cd "$dir" && sha256sum "$asset" > SHA256SUMS)
}
for version in 0.4.0 0.5.0 0.5.5 0.6.0; do make_release "$version"; done
# A broken release: the asset starts but reports the wrong version.
mkdir -p "$work/release/v6.6.6"
printf '#!/bin/sh\necho "gilir 0.0.1"\n' > "$work/release/v6.6.6/$asset"
chmod +x "$work/release/v6.6.6/$asset"
printf '6.6.6\n' > "$work/release/v6.6.6/VERSION"
(cd "$work/release/v6.6.6" && sha256sum "$asset" > SHA256SUMS)

cat > "$work/server.py" <<'PY'
import http.server, os, socketserver, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.environ.get('SERVER_LOG', '/dev/null'), 'a') as log:
            log.write(self.path + '\n')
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
            version, _, name = path[len(dprefix):].partition('/')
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
    def do_GET_logged(self): pass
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
SERVER_LOG="$work/requests.log" python3 "$work/server.py" "$work/release" "$port" >"$work/server.log" 2>&1 &
srv=$!
sleep 0.5

env_prefix() {
  printf 'GILIR_RELEASE_BASE=%s GILIR_RELEASE_ALLOW_HTTP=1' "$base"
}

# A fresh copy of the stamped binary in its own directory, which is what an
# update may replace.
fresh() {
  dir="$work/run-${1:-x}"
  rm -rf "$dir"
  mkdir -p "$dir"
  cp "$stamped" "$dir/gilir"
  # The update reports the resolved target, so resolve the directory the same
  # way the installer and main do (macOS /tmp is a symlink).
  (cd "$dir" && pwd -P)
}

set_latest() {
  printf '%s\n' "$1" > "$work/release/latest"
}

run_in() {
  dir=$1
  shift
  env GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 "$dir/gilir" "$@"
}

# --- --check is read-only ----------------------------------------------------

dir=$(fresh check)
before="$(cat "$dir/gilir" | sha256sum)"
out=$(run_in "$dir" self-update --check)
printf '%s' "$out" | grep -q 'gilir 0.5.0 -> 0.6.0 is available' ||
  fail "--check output: $out"
test "$(cat "$dir/gilir" | sha256sum)" = "$before" || fail '--check replaced the binary'
json=$(run_in "$dir" self-update --check --json)
printf '%s' "$json" | grep -q '"update_available": true' || fail "--check JSON: $json"
printf '%s' "$json" | grep -q '"target": "0.6.0"' || fail "--check JSON target: $json"

# --- a real update -----------------------------------------------------------

dir=$(fresh update)
out=$(run_in "$dir" self-update)
printf '%s' "$out" | grep -q "Updated gilir 0.5.0 -> 0.6.0 ($dir/gilir)" ||
  fail "update output: $out"
test "$("$dir/gilir" --version)" = 'gilir 0.6.0' || fail 'the update did not install 0.6.0'
# No staging directory is left behind.
if ls -a "$dir" | grep -q '^\.gilir-self-update-'; then
  fail 'a staging directory was left behind'
fi
# After the update the file is the release stub, which how an up-to-date
# binary behaves is covered by the white-box no-op test; here only that the
# replaced copy is the asset.
printf '%s' "$(cat "$dir/gilir")" | grep -q 'stub 0.6.0' || fail 'the installed file is not the asset'

# --- up to date is a no-op ---------------------------------------------------

set_latest 0.5.0
dir=$(fresh uptodate)
before="$(sha256sum < "$dir/gilir")"
out=$(run_in "$dir" self-update)
printf '%s' "$out" | grep -q 'is up to date' || fail "no-op output: $out"
test "$(sha256sum < "$dir/gilir")" = "$before" || fail 'an up-to-date run replaced the binary'
set_latest 0.6.0

# --- pinning and rollback ----------------------------------------------------

dir=$(fresh pin)
out=$(run_in "$dir" self-update v0.5.5)
test "$("$dir/gilir" --version)" = 'gilir 0.5.5' || fail 'a pinned update is wrong'
dir=$(fresh rollback)
out=$(run_in "$dir" self-update 0.4.0)
test "$("$dir/gilir" --version)" = 'gilir 0.4.0' || fail 'a rollback is wrong'
printf '%s' "$out" | grep -q 'Updated gilir 0.5.0 -> 0.4.0' || fail "rollback output: $out"

# An explicit same version is a no-op.
dir=$(fresh same)
out=$(run_in "$dir" self-update 0.5.0)
printf '%s' "$out" | grep -q 'is up to date' || fail "same-version output: $out"

# --- no implicit downgrade --------------------------------------------------

set_latest 0.4.0
dir=$(fresh downgrade)
out=$(run_in "$dir" self-update)
printf '%s' "$out" | grep -q 'is up to date' || fail "downgrade output: $out"
test "$("$dir/gilir" --version)" = 'gilir 0.5.0' || fail 'an implicit downgrade happened'
set_latest 0.6.0

# --- checksum mismatch, missing sums and a lying binary ---------------------

dir=$(fresh mismatch)
seed="$("$dir/gilir" --version)"
printf '%s\n' \
  "0000000000000000000000000000000000000000000000000000000000000000  $asset" \
  > "$work/release/v0.6.0/SHA256SUMS"
if run_in "$dir" self-update >"$work/mismatch" 2>&1; then
  fail 'a checksum mismatch was accepted'
fi
grep -q 'checksum mismatch' "$work/mismatch" || fail 'no checksum mismatch message'
test "$("$dir/gilir" --version)" = "$seed" || fail 'a mismatch replaced the binary'
(cd "$work/release/v0.6.0" && sha256sum "$asset" > SHA256SUMS)

dir=$(fresh missing)
seed="$("$dir/gilir" --version)"
mv "$work/release/v0.6.0/SHA256SUMS" "$work/release/v0.6.0/SHA256SUMS.off"
if run_in "$dir" self-update >"$work/missing" 2>&1; then
  fail 'a missing SHA256SUMS was accepted'
fi
grep -q 'SHA256SUMS' "$work/missing" || fail 'no missing-sums message'
test "$("$dir/gilir" --version)" = "$seed" || fail 'a missing sums replaced the binary'
mv "$work/release/v0.6.0/SHA256SUMS.off" "$work/release/v0.6.0/SHA256SUMS"

dir=$(fresh liar)
seed="$("$dir/gilir" --version)"
if run_in "$dir" self-update 6.6.6 >"$work/liar" 2>&1; then
  fail 'a lying binary was accepted'
fi
grep -q 'reports' "$work/liar" || fail 'no smoke-test message'
test "$("$dir/gilir" --version)" = "$seed" || fail 'a lying binary replaced the install'

# --- a symlinked install replaces its target --------------------------------

dir=$(fresh symlink)
mkdir -p "$dir/real"
mv "$dir/gilir" "$dir/real/gilir"
ln -s "$dir/real/gilir" "$dir/gilir"
out=$(run_in "$dir" self-update)
test -L "$dir/gilir" || fail 'the symlink was destroyed'
test "$("$dir/real/gilir" --version)" = 'gilir 0.6.0' || fail 'the symlink target was not replaced'

# --- a held lock refuses a second run --------------------------------------

dir=$(fresh lock)
seed="$("$dir/gilir" --version)"
python3 - "$dir/gilir" <<'PY' &
import fcntl, hashlib, os, sys, time
target = os.path.realpath(sys.argv[1])
digest = hashlib.sha256(target.encode()).hexdigest()[:16]
path = os.path.join(os.environ.get('TMPDIR') or '/tmp',
                    'gilir-self-update-%s.lock' % digest)
f = open(path, 'a+')
fcntl.flock(f, fcntl.LOCK_EX)
time.sleep(30)
PY
locker=$!
sleep 0.5
if run_in "$dir" self-update >"$work/lock" 2>&1; then
  fail 'a concurrent update was accepted'
fi
grep -q 'already running' "$work/lock" || fail 'no lock refusal message'
test "$("$dir/gilir" --version)" = "$seed" || fail 'a locked run replaced the binary'
kill "$locker" 2>/dev/null || true
wait "$locker" 2>/dev/null || true

# --- a dev build is refused before any request ------------------------------

devdir="$work/dev-build"
mkdir -p "$devdir"
cp "$bin" "$devdir/gilir"
if env GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  "$devdir/gilir" self-update >"$work/dev.log" 2>&1; then
  fail 'a dev build self-updated'
fi
grep -q 'install.sh' "$work/dev.log" || fail 'no dev-build hint'
json=$(env GILIR_RELEASE_BASE="$base" GILIR_RELEASE_ALLOW_HTTP=1 \
  "$devdir/gilir" self-update --json 2>/dev/null || true)
printf '%s' "$json" | grep -q '"can_self_update": false' || fail "dev JSON: $json"

# --- plain HTTP is refused without the opt-in ------------------------------

dir=$(fresh http)
if env GILIR_RELEASE_BASE="$base" "$dir/gilir" self-update --check >"$work/http" 2>&1; then
  fail 'plain HTTP was accepted'
fi
grep -q 'must use https' "$work/http" || fail 'no plain-HTTP refusal'

# --- argument validation exits before anything else -----------------------

dir=$(fresh args)
if run_in "$dir" self-update --check 1.2.3 >"$work/args" 2>&1; then
  fail '--check with a target was accepted'
fi
grep -q 'cannot be combined' "$work/args" || fail 'no --check conflict message'

echo "selfupdate: ok"
