import { execFile, spawn, type ChildProcess } from "node:child_process"
import { existsSync } from "node:fs"
import { chmod, link, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises"
import { connect, createServer } from "node:net"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"

const execFileAsync = promisify(execFile)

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
      await execFileAsync("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "gilir", "-f", key], { timeout: 10_000 })
      await link(key, path).catch((error) => {
        if (error.code !== "EEXIST") throw error
      })
    } finally {
      await rm(staging, { recursive: true, force: true })
    }
  }
  // Derive from the winner even after a crash between publishing the two files.
  const publicKey = (await execFileAsync("ssh-keygen", ["-y", "-P", "", "-f", path], { timeout: 10_000 })).stdout.trim()
  await writeFile(`${path}.pub`, `${publicKey}\n`, { mode: 0o600 })
  await chmod(`${path}.pub`, 0o600)
  return { path, publicKey }
}

/** Quote a value for a POSIX shell and double percent signs so ssh keeps them literally. */
const quotePercent = (arg: string) => `'${arg.replaceAll("'", "'\\''").replaceAll("%", "%%")}'`
export const shellQuote = (arg: string) => `'${arg.replaceAll("'", "'\\''")}'`

export type Remote = (command: string, timeoutMs: number, input?: Buffer) => Promise<string | void>

function agent37Bin(): string {
  return fileURLToPath(import.meta.resolve("agent37/bin/agent37.js"))
}

function proxyCommand(preload: string, bin: string): string {
  return `node --import ${quotePercent(preload)} ${quotePercent(bin)} tunnel %h`
}

function sshOptions(id: string, preload: string, bin: string): string[] {
  if (!/^[a-zA-Z0-9_-]+$/.test(id)) throw new Error("Invalid Agent37 instance id")
  return [
    "IdentitiesOnly=yes", "BatchMode=yes", "ConnectTimeout=20", "LogLevel=ERROR", "ServerAliveInterval=15",
    // Agent37 regenerates host keys on moves. The proxy authenticates the tunnel over TLS.
    "StrictHostKeyChecking=no", "UserKnownHostsFile=/dev/null",
    `ProxyCommand=${proxyCommand(preload, bin)}`,
  ]
}

export function sshHost(id: string): string {
  if (!/^[a-zA-Z0-9_-]+$/.test(id)) throw new Error("Invalid Agent37 instance id")
  return `${id}.agent37.app`
}

/** Run over an open tunnel's connection; ssh connects by itself when its control socket is gone. */
const sharing = (control: string | undefined) => (control ? ["-S", control] : [])

/**
 * The command Git receives as `GIT_SSH_COMMAND`. Git appends the host and its
 * command, and the Agent37 API key comes from the environment of that process.
 */
export function sshCommand(id: string, identity: string, control?: string): string {
  const preload = new URL("./tunnel.mjs", import.meta.url).href
  const options = sshOptions(id, preload, agent37Bin())
  const args = ["ssh", "-F", "/dev/null", "-i", identity, ...options.flatMap((o) => ["-o", o]), ...sharing(control)]
  return args.map(shellQuote).join(" ")
}

export function ssh(
  id: string,
  identity: string,
  key: string,
  bin = agent37Bin(),
  signal?: AbortSignal,
  control: () => string | undefined = () => undefined,
): Remote {
  if (!/^[a-zA-Z0-9_-]+$/.test(id)) throw new Error("Invalid Agent37 instance id")
  const preload = new URL("./tunnel.mjs", import.meta.url).href
  const options = sshOptions(id, preload, bin)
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
      const args = ["-F", "/dev/null", "-i", identity, ...options.flatMap((o) => ["-o", o]), ...sharing(control()), `root@${sshHost(id)}`, command]
      return await new Promise<string | void>((resolve, reject) => {
        const child = execFile("ssh", args, {
          env: { PATH: process.env.PATH, HOME: process.env.HOME, GILIR_KEY_SOCKET: socket },
          signal,
          timeout: timeoutMs,
          killSignal: "SIGKILL",
          maxBuffer: Number.MAX_SAFE_INTEGER,
        }, (error, stdout, stderr) => {
          if (!error) return resolve(String(stdout))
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

export interface Tunnel {
  readonly port: number
  /** Control socket through which other ssh commands can use this connection. */
  readonly control?: string
  readonly exited: Promise<void>
  close(): void
}

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const server = createServer()
    server.once("error", reject)
    server.listen(0, "127.0.0.1", () => {
      const address = server.address()
      const port = typeof address === "object" && address ? address.port : 0
      server.close((error) => (error ? reject(error) : resolve(port)))
    })
  })
}

function canConnect(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = connect(port, "127.0.0.1")
    const done = (ok: boolean) => {
      socket.removeAllListeners()
      socket.destroy()
      resolve(ok)
    }
    socket.once("connect", () => done(true))
    socket.once("error", () => done(false))
    socket.once("timeout", () => done(false))
    socket.setTimeout(500)
  })
}

/**
 * Open `ssh -N -L 127.0.0.1:<local>:127.0.0.1:<remote>` to a box. The Agent37
 * key reaches only the local ProxyCommand, through a one-use socket.
 */
export async function openTunnel(id: string, identity: string, key: string): Promise<Tunnel> {
  const preload = new URL("./tunnel.mjs", import.meta.url).href
  const connectionOptions = sshOptions(id, preload, agent37Bin())
  const port = await freePort()
  const directory = await mkdtemp(join(tmpdir(), "gilir-tunnel-"))
  const socket = join(directory, "key")
  const path = join(directory, "ssh")
  // ssh refuses a socket path over about 100 bytes, including the suffix it adds while creating it.
  const control = path.length <= 80 ? path : undefined
  const server = createServer((client) => {
    server.close()
    client.on("error", () => {}).end(key)
  })
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject).listen(socket, resolve)
  })

  const args = [
    "-F", "/dev/null", "-i", identity, ...connectionOptions.flatMap((o) => ["-o", o]),
    "-N", "-o", "ExitOnForwardFailure=yes", ...(control ? ["-M", "-S", control] : []),
    "-L", `127.0.0.1:${port}:127.0.0.1:4096`,
    `root@${sshHost(id)}`,
  ]
  const child: ChildProcess = spawn("ssh", args, {
    env: { PATH: process.env.PATH, HOME: process.env.HOME, GILIR_KEY_SOCKET: socket },
    stdio: ["ignore", "ignore", "pipe"],
  })
  let stderr = ""
  child.stderr?.on("data", (chunk) => {
    if (stderr.length < 4000) stderr += String(chunk)
  })

  let closed = false
  const cleanup = async () => {
    if (closed) return
    closed = true
    server.close()
    await rm(directory, { recursive: true, force: true }).catch(() => {})
  }
  const exited = new Promise<void>((resolve) => {
    child.once("exit", () => {
      cleanup().finally(resolve)
    })
    child.once("error", () => {
      cleanup().finally(resolve)
    })
  })

  const deadline = Date.now() + 30_000
  let failure: string | undefined
  child.once("exit", (code) => {
    failure = `Agent37 tunnel exited (${code ?? "signal"}): ${stderr.replaceAll(key, "[redacted]").trim().slice(-1000)}`
  })
  while (Date.now() < deadline) {
    if (failure) break
    if ((!control || existsSync(control)) && (await canConnect(port))) {
      return {
        port,
        ...(control ? { control } : {}),
        exited,
        close: () => {
          if (!closed) child.kill("SIGTERM")
        },
      }
    }
    await new Promise((resolve) => setTimeout(resolve, 100))
  }
  if (!closed) child.kill("SIGTERM")
  await exited
  if (failure) throw new Error(failure)
  throw new Error(`Agent37 tunnel to ${id} was not ready in time`)
}
