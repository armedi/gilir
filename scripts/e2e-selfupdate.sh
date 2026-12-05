#!/usr/bin/env bash
# Exercise `gilir self-update` against a local mock release server: a healthy
# redirect, a refused plain-HTTP endpoint, and a checksum mismatch.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
port="${GILIR_E2E_UPDATE_PORT:-$(scripts/free_port.sh)}"
base="http://127.0.0.1:${port}"
cleanup() { kill "${srv:-}" 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT

./scripts/build_assets.sh
moon build server/cmd/main --target native --release
bin="_build/native/release/build/gilir/server/cmd/main/main.exe"

mkdir -p "$work/release/assets"
# The release asset is a distinct stub that passes the `--version` smoke test,
# so the test can prove the installed file really was replaced.
cat > "$work/release/gilir-linux-x64" <<'STUB'
#!/bin/sh
if [ "$1" = "--version" ]; then echo "gilir 9.9.9"; exit 0; fi
echo "stub release binary"
STUB
chmod +x "$work/release/gilir-linux-x64"
echo "9.9.9" > "$work/release/VERSION"
(cd "$work/release" && sha256sum gilir-linux-x64 > SHA256SUMS)

cat > "$work/server.py" <<'PY'
import http.server, os, socketserver, sys
root = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/dl/'):
            self.send_response(302)
            self.send_header('Location', '/assets/' + self.path[len('/dl/'):])
            self.end_headers()
            return
        if self.path.startswith('/assets/'):
            try:
                data = open(os.path.join(root, self.path[len('/assets/'):]), 'rb').read()
            except OSError:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self.send_response(404); self.end_headers()
    def log_message(self, *_): pass
socketserver.TCPServer.allow_reuse_address = True
with socketserver.TCPServer(('127.0.0.1', int(sys.argv[2])), H) as s:
    s.serve_forever()
PY
python3 "$work/server.py" "$work/release" "$port" &
srv=$!
sleep 0.5

mkdir -p "$work/bin"
cp "$bin" "$work/bin/gilir"

# Plain HTTP is refused unless explicitly allowed for tests.
if GILIR_RELEASE_BASE="$base/dl" "$work/bin/gilir" self-update --check >/dev/null 2>&1; then
  echo "selfupdate: plain HTTP was accepted" >&2
  exit 1
fi

# A healthy release behind a redirect updates the binary.
GILIR_RELEASE_BASE="$base/dl" GILIR_RELEASE_ALLOW_HTTP=1 \
  "$work/bin/gilir" self-update >/dev/null
test "$("$work/bin/gilir" --version)" = "gilir 9.9.9"

# A checksum mismatch must abort without replacing the binary.
cp "$bin" "$work/bin/gilir"
printf '%s\n' "0000000000000000000000000000000000000000000000000000000000000000  gilir-linux-x64" \
  > "$work/release/SHA256SUMS"
if GILIR_RELEASE_BASE="$base/dl" GILIR_RELEASE_ALLOW_HTTP=1 \
  "$work/bin/gilir" self-update >/dev/null 2>&1; then
  echo "selfupdate: bad checksum was accepted" >&2
  exit 1
fi
test "$("$work/bin/gilir" --version)" = "gilir 0.5.0"

echo "selfupdate: ok"
