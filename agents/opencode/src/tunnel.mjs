// Loaded by node --import in the Agent37 CLI process, before its entry point.
import { connect } from "node:net"
import { text } from "node:stream/consumers"

process.env.AGENT37_API_KEY = await text(connect(process.env.GILIR_KEY_SOCKET))
delete process.env.GILIR_KEY_SOCKET
