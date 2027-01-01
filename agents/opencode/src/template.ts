import { execFile } from "node:child_process"
import { randomUUID } from "node:crypto"
import { homedir } from "node:os"
import { join } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { promisify } from "node:util"
import type { Plugin } from "@opencode/plugin"
import { agent37, Agent37Error, type Agent37, type Instance } from "./agent37.ts"
import { setupArchive } from "./archive.ts"
import { agent37Key } from "./login.ts"
import { shellQuote, ssh, sshIdentity, type Remote } from "./ssh.ts"

interface BuildOptions {
  baseURL?: string
  env?: NodeJS.ProcessEnv
  version?: string
  ssh?: typeof ssh
  pollMs?: number
  signal?: AbortSignal
}

const TEMPLATE_DISK_GB = 20
export const templateRecordKey = (name: string) => `agent37/template/${name}`

export function settings(value: unknown = {}) {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Expected agent37 options")
  const { template = "gilir-box", region } = value as Record<string, unknown>
  if (typeof template !== "string" || !/^[a-z][a-z0-9-]{1,62}$/.test(template) || template.startsWith("agent37-")) {
    throw new Error("Invalid agent37.template: use a lowercase Agent37 template name")
  }
  if (region !== undefined && (typeof region !== "string" || !region.trim())) {
    throw new Error("agent37.region must be a non-empty string")
  }
  return { template, region }
}

async function localVersion(server: string): Promise<string> {
  const { stdout } = await promisify(execFile)("opencode", ["--version"], { timeout: 10_000 })
  const cli = stdout.trim().replace(/^(opencode\s+)?v?/, "")
  // The CLI on PATH can have been upgraded since the running server started.
  return server || cli
}

function install(version: string): string {
  return `bash -euo pipefail -c '
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y git openssh-client jq nodejs npm ca-certificates curl unzip
curl -fsSL https://bun.sh/install | bash
curl -fsSL https://opencode.ai/install | bash -s -- --version ${version}
ln -sf /root/.bun/bin/bun /usr/local/bin/bun
ln -sf /root/.opencode/bin/opencode /usr/local/bin/opencode
bun --version
opencode --version | grep -Fx -e "opencode v${version}" -e "${version}" -e "v${version}"
'`
}

/** The Claude Agent provider runs the Claude Code program, which OpenCode does not bring along. */
const INSTALL_CLAUDE = `bash -euo pipefail -c '
curl -fsSL https://claude.ai/install.sh | bash
ln -sf /root/.local/bin/claude /usr/local/bin/claude
claude --version
'`

function installPlugins(plugins: readonly string[]): string {
  const commands = plugins.map((plugin) => `opencode plugin add ${shellQuote(plugin)}`)
  return `set -e\ncd /root\n${commands.join("\n")}`
}

async function deleteVm(api: Agent37, id: string, pollMs: number) {
  for (let attempt = 1; ; attempt++) {
    try {
      return await api.deleteInstance(id)
    } catch (error) {
      if (attempt >= 3 || !(error instanceof Agent37Error && ["network", "try_again"].includes(error.code))) {
        throw new Error(`Could not delete Agent37 build VM ${id}; check it for ongoing charges: ${error}`)
      }
      await sleep(pollMs)
    }
  }
}

async function createVm(api: Agent37, template: string, region: string | undefined, pollMs: number) {
  const build = randomUUID()
  const name = `gilir-build-${build}`
  try {
    return await api.createInstance({
      template: "agent37-ubuntu", type: "vm", region, name,
      metadata: { gilir: "template-build", template, build },
      resources: { cpu: 2, memory: 4, disk: TEMPLATE_DISK_GB },
      auto_sleep: false,
    }, build)
  } catch (error) {
    if (!(error instanceof Agent37Error && ["network", "invalid_response", "request_failed"].includes(error.code))) {
      throw error
    }
    // A timeout can come after allocation. Never sweep another concurrent build of this template.
    let found = false
    try {
      for (let attempt = 0; attempt < 3; attempt++) {
        if (attempt) await sleep(pollMs)
        const matches = (await api.instances()).filter((vm) =>
          vm.name === name && vm.metadata?.gilir === "template-build" && vm.metadata.build === build)
        if (!matches.length) continue
        await Promise.all(matches.map((vm) => deleteVm(api, vm.id, pollMs)))
        found = true
        break
      }
    } catch (cleanup) {
      throw new Error(`${error.message} Check Agent37 for ${name}: cleanup failed: ${cleanup}`)
    }
    if (!found) throw new Error(`${error.message} Create outcome unknown. Check Agent37 for ${name}.`)
    throw error
  }
}

async function waitForSsh(api: Agent37, vm: Instance, run: Remote, pollMs: number, signal?: AbortSignal) {
  const deadline = Date.now() + 180_000
  let lastError: unknown
  while (Date.now() < deadline) {
    signal?.throwIfAborted()
    if (vm.status === "running") {
      try {
        await run("true", Math.max(1, Math.min(25_000, deadline - Date.now())))
        return
      } catch (error) {
        lastError = error
      }
    } else if (vm.status === "failed" || vm.status === "stopped") {
      throw new Error(`Agent37 build VM ${vm.status}`)
    }
    await sleep(pollMs, undefined, { signal })
    vm = await api.instance(vm.id)
  }
  throw new Error(`Timed out waiting for Agent37 SSH: ${lastError ?? vm.status}`)
}

async function publish(api: Agent37, id: string, name: string, version: string, pollMs: number, signal?: AbortSignal) {
  signal?.throwIfAborted()
  const saved = await api.snapshot(id, name, `Gilir worker with OpenCode ${version}`)
  const deadline = Date.now() + 15 * 60_000
  while (Date.now() < deadline) {
    await sleep(pollMs, undefined, { signal })
    try {
      const current = await api.template(name)
      if (current.revision < saved.revision) continue
      if (current.revision > saved.revision) throw new Error(`Template ${name} superseded by another build`)
      if (current.status === "ready") return current.revision
      if (current.status === "failed") {
        throw new Error(`Agent37 snapshot failed: ${current.status_reason || name}`)
      }
    } catch (error) {
      if (!(error instanceof Agent37Error && error.code === "try_again")) throw error
    }
  }
  throw new Error(`Timed out waiting for Agent37 template ${name}`)
}

export async function buildTemplate(ctx: Plugin.Context, options: BuildOptions = {}): Promise<string> {
  const key = await agent37Key(ctx)
  const { template, region } = settings(ctx.options.agent37)
  const { env = process.env, pollMs = 2500, signal } = options
  const home = env.HOME || homedir()
  const api = agent37(key, options.baseURL)
  const version = options.version ?? await localVersion(ctx.app.version)
  if (!/^\d+\.\d+\.\d+(?:-[\w.-]+)?$/.test(version)) throw new Error("Unexpected opencode --version output")
  const config = join(env.XDG_CONFIG_HOME || join(home, ".config"), "opencode")
  const data = join(env.XDG_DATA_HOME || join(home, ".local/share"), "opencode")
  const { archive, plugins } = await setupArchive(home, config, env.OPENCODE_CONFIG)
  const claude = await ctx.integration.connection.active("claude-agent")
  const identity = await sshIdentity(join(data, "gilir/agent37"))
  await api.registerKey(identity.publicKey, "opencode-gilir")
  signal?.throwIfAborted()
  const vm = await createVm(api, template, region, pollMs)
  let failure: unknown
  try {
    const run = (options.ssh ?? ssh)(vm.id, identity.path, key, undefined, signal)
    await waitForSsh(api, vm, run, pollMs, signal)
    await run(install(version), 10 * 60_000)
    if (claude) await run(INSTALL_CLAUDE, 10 * 60_000)
    await run("tar -xzf - -C /root", 120_000, archive)
    if (plugins.length) await run(installPlugins(plugins), 10 * 60_000)
    // This loads configured plugins and exits, without starting a persistent OpenCode service.
    await run("cd /root && opencode auth list --standalone >/dev/null", 5 * 60_000)
    const revision = await publish(api, vm.id, template, version, pollMs, signal)
    // Remember the disk a fresh template was built with, for when GET /templates omits it.
    try {
      await ctx.storage?.set?.(templateRecordKey(template), { disk: TEMPLATE_DISK_GB })
    } catch {
      // Storage is optional for tests and older contexts.
    }
    return `Agent37 template ${template} revision ${revision} ready (OpenCode ${version}). Build VM ${vm.id} deleted.`
  } catch (error) {
    failure = error
    throw error
  } finally {
    try {
      await deleteVm(api, vm.id, pollMs)
    } catch (cleanup) {
      if (failure) throw new Error(`${failure}. ${cleanup}`)
      throw cleanup
    }
  }
}
