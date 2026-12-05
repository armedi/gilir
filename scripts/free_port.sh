#!/usr/bin/env sh
# Print a TCP port on 127.0.0.1 that is free right now, skipping any ports given
# as arguments. E2E scripts use this instead of fixed ports, which can collide
# with ephemeral client ports on CI runners.
exec python3 - "$@" <<'EOF'
import socket, sys

taken = set(sys.argv[1:])
while True:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = str(s.getsockname()[1])
    if port not in taken:
        print(port)
        break
EOF
