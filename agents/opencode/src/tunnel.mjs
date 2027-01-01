// Loaded by node --import in the Agent37 CLI process, before its entry point.
// One-shot commands feed the key through this socket; Git runs with the key in
// its own environment and leaves GILIR_KEY_SOCKET unset.
import { connect } from "node:net"
import { text } from "node:stream/consumers"

if (process.env.GILIR_KEY_SOCKET) {
  process.env.AGENT37_API_KEY = await text(connect(process.env.GILIR_KEY_SOCKET))
  delete process.env.GILIR_KEY_SOCKET
}
