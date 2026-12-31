import { execFile } from "node:child_process"
import { chmod, link, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises"
import { createServer } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"

const exec = promisify(execFile)

/** Publish the private key atomically: multiple OpenCode locations can build at once. */
export async function sshIdentity(directory: string) {
  await mkdir(directory, { recursive: true, mode: 0o700 })
  await chmod(directory, 0o700)
  const path = join(directory, "id_ed25519")
  try {
    await chmod(path, 0o600)
  } catch (error: any) {
    if (error.code !== "ENOENT") throw error
    const staging = await mkdtemp(join(directory, "generate-"))
    try {
      const key = join(staging, "key")
      await exec("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "gilir", "-f", key], { timeout: 10_000 })
      await link(key, path).catch((error) => {
        if (error.code !== "EEXIST") throw error
      })
    } finally {
      await rm(staging, { recursive: true, force: true })
    }
  }
  // Derive from the winner even after a crash between publishing the two files.
  const publicKey = (await exec("ssh-keygen", ["-y", "-P", "", "-f", path], { timeout: 10_000 })).stdout.trim()
  await writeFile(`${path}.pub`, `${publicKey}\n`, { mode: 0o600 })
  await chmod(`${path}.pub`, 0o600)
  return { path, publicKey }
}

const quote = (arg: string) => `'${arg.replaceAll("'", "'\\''").replaceAll("%", "%%")}'`

export type Remote = (command: string, timeoutMs: number, input?: Buffer) => Promise<void>

export function ssh(
  id: string,
  identity: string,
  key: string,
  bin = fileURLToPath(import.meta.resolve("agent37/bin/agent37.js")),
  signal?: AbortSignal,
): Remote {
  if (!/^[a-zA-Z0-9_-]+$/.test(id)) throw new Error("Invalid Agent37 instance id")
  const preload = new URL("./tunnel.mjs", import.meta.url).href
  const options = [
    "IdentitiesOnly=yes", "BatchMode=yes", "ConnectTimeout=20", "LogLevel=ERROR", "ServerAliveInterval=15",
    // Agent37 regenerates host keys on moves. The proxy authenticates the tunnel over TLS.
    "StrictHostKeyChecking=no", "UserKnownHostsFile=/dev/null",
    `ProxyCommand=node --import ${quote(preload)} ${quote(bin)} tunnel %h`,
  ]
  return async (command, timeoutMs, input) => {
    // A private, single-use Unix socket keeps even ssh and its shell free of the key.
    const directory = await mkdtemp(join(tmpdir(), "gilir-"))
    const socket = join(directory, "key")
    const server = createServer((client) => {
      server.close()
      client.on("error", () => {}).end(key)
    })
    try {
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject).listen(socket, resolve)
      })
      const args = ["-F", "/dev/null", "-i", identity, ...options.flatMap((o) => ["-o", o]), `root@${id}.agent37.app`, command]
      await new Promise<void>((resolve, reject) => {
        const child = execFile("ssh", args, {
          env: { PATH: process.env.PATH, HOME: process.env.HOME, GILIR_KEY_SOCKET: socket },
          signal,
          timeout: timeoutMs,
          killSignal: "SIGKILL",
          maxBuffer: 8 * 1024 * 1024,
        }, (error, _, stderr) => {
          if (!error) return resolve()
          const detail = error.killed ? "timed out" : stderr.replaceAll(key, "[redacted]").trim().slice(-1000)
          reject(new Error(`Agent37 SSH ${error.code ?? "failed"}: ${detail}`))
        })
        // An early remote exit can close stdin. Report the SSH exit status above.
        child.stdin?.on("error", () => {}).end(input)
      })
    } finally {
      server.close()
      await rm(directory, { recursive: true, force: true })
    }
  }
}
