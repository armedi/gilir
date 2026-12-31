import { createHash, randomBytes, randomUUID } from "node:crypto"
import { mkdir, readFile, rename, writeFile } from "node:fs/promises"
import { homedir } from "node:os"
import { dirname, join } from "node:path"
import { setTimeout as delay } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import { agent37, Agent37Error, type Agent37, type Instance, type Template } from "./agent37.ts"
import type {
  CollectedWorker,
  FormAnswer,
  WorkerAction,
  WorkerBackend,
  WorkerState,
  WorkerStatus,
} from "./backend.ts"
import {
  assertCollectable,
  boxGitStatus,
  changedFilesFromInput,
  collectBoxRepo,
  copyEnvFiles,
  gitBranch,
  gitCommonDir,
  gitHead,
  gitStatus,
  isAncestor,
  localGit,
  prepareBoxRepo,
  pushTargetToBox,
  shellQuote,
} from "./box-git.ts"
import { boxClient, type BoxClient } from "./box-http.ts"
import { agent37Key } from "./login.ts"
import { candidateShapes, chooseShape, shapeKey, type BoxShape } from "./shapes.ts"
import { openTunnel, ssh, sshCommand, sshHost, sshIdentity, type Remote, type Tunnel } from "./ssh.ts"
import {
  DEFAULT_SETUP_TIMEOUT_MS,
  applyBoxEnvFiles,
  assertEnvPathsIgnoredLocal,
  briefWithSetupFailure,
  loadWorkerSettings,
  runRemoteSetup,
  shapeMinimums,
  withNotice,
  type RepoEnvFile,
  type WorkerSettingsOptions,
} from "./repo-settings.ts"
import { reportWorkerNews } from "./subscription.ts"
import { settings, templateRecordKey } from "./template.ts"
import {
  annotateExports,
  exportSessionTree,
  localOrchestratorClient,
  outputReferences,
  type TranscriptOutcome,
} from "./transcript.ts"
import type { Worker } from "./worker.ts"

const BOX_PREFIX = "agent37/box/"
const INSTALLATION = "agent37/installation"
const WATCH_LEASE = "agent37/watch-lease"
const LEASE_MS = 60_000
/** Longer than any box start, including the 10 minute setup limit. */
const START_GRACE_MS = 30 * 60_000
const EVENT_TYPES = new Set([
  "session.execution.succeeded",
  "session.execution.failed",
  "session.execution.interrupted",
  "form.created",
  "permission.asked",
])
const AUTH_FAILURE = /auth|login|credential|401|unauthor|invalid_grant|oauth/i
const COPY_LOCKS = Symbol.for("opencode-gilir.copy-locks")
const sharedCopyLocks: Map<string, Promise<void>> = ((globalThis as any)[COPY_LOCKS] ??= new Map())

export interface BoxRecord {
  instance: string
  task: string
  orchestrator: string
  session: string
  title: string
  worktree: string
  branch: string
  home: string
  checkout: string
  password: string
  phase: "provisioning" | "running" | "collected" | "closing"
  createdAt: number
  projectID?: string
  url?: string
  mountPath?: string
  collectedHead?: string
  collectedClean?: boolean
  told: string[]
  stalledBusy?: number
  stalledSince?: number
  credentialHash?: string
  credentialCheckedAt?: number
  reloginFor?: string
  pendingReloginFor?: string
  /** Facts committed with `told` but not yet handed to the subscription. */
  outbox?: Array<{ id: string; reason: string }>
  /** Whether the last copy of the worker's transcript into local OpenCode succeeded. */
  transcript?: TranscriptCopy
}

interface TranscriptCopy {
  state: "copying" | "failed" | "copied"
  error?: string
  outcome?: TranscriptOutcome
  retries?: number
  observation?: string
}

export interface BoxOptions extends WorkerSettingsOptions {
  agent37Api?: Agent37
  baseURL?: string
  /** Gilir origin used to check whether a box's task is done during a sweep. */
  gilirUrl?: string
  key?: string
  identity?: { path: string; publicKey: string }
  ssh?: (id: string, identity: string, key: string) => Remote
  gitSshCommand?: (id: string, identity: string) => string
  openTunnel?: (input: { id: string; identity: string; key: string }) => Promise<Tunnel>
  fetch?: typeof fetch
  env?: NodeJS.ProcessEnv
  sleep?: (ms: number, signal?: AbortSignal) => Promise<void>
  now?: () => number
  pollMs?: number
  watchMs?: number
  stoppedMs?: number
  stoppedRecheckMs?: number
  credentialCheckMs?: number
  sweepMs?: number
  scanMs?: number
  locationTimeoutMs?: number
  localOpenCode?: { baseURL?: string; password?: string }
}

export interface SweepSummary {
  deleted: string[]
  kept: Array<{ instance: string; task: string; reason: string }>
  reported: string[]
}

type BoxAuth = { api: Agent37; key: string }

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)
const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""

const pause = (sleep: BoxOptions["sleep"], ms: number, signal?: AbortSignal) =>
  signal ? (sleep ? sleep(ms, signal) : delay(ms, undefined, { signal }).catch(() => {})) : sleep ? sleep(ms) : delay(ms)
    .catch(() => {})
const nowOf = (options: BoxOptions) => (options.now ?? Date.now)()

function envOf(options: BoxOptions): NodeJS.ProcessEnv {
  return options.env ?? process.env
}

function agent37Base(options: BoxOptions): string | undefined {
  if (options.baseURL) return options.baseURL
  const configured = process.env.AGENT37_API_URL
  if (!configured) return undefined
  const trimmed = configured.replace(/\/+$/, "")
  return trimmed.endsWith("/v1") ? trimmed : `${trimmed}/v1`
}

function identityDirectory(options: BoxOptions): string {
  const env = envOf(options)
  const home = env.HOME || homedir()
  const data = join(env.XDG_DATA_HOME || join(home, ".local/share"), "opencode")
  return join(data, "gilir/agent37")
}

async function resolveAuth(ctx: Plugin.Context, options: BoxOptions): Promise<BoxAuth | undefined> {
  const connection = await ctx.integration?.connection?.active?.("agent37")
  if (!connection) return undefined
  if (options.agent37Api) return { api: options.agent37Api, key: options.key ?? "" }
  if (options.key) return { api: agent37(options.key, agent37Base(options)), key: options.key }
  const key = await agent37Key(ctx)
  return { api: agent37(key, agent37Base(options)), key }
}

async function requireAuth(ctx: Plugin.Context, options: BoxOptions): Promise<BoxAuth> {
  const auth = await resolveAuth(ctx, options)
  if (!auth) throw new Error("Agent37: log in with opencode auth login and select Agent37.")
  return auth
}

async function ensureInstallation(ctx: Plugin.Context): Promise<string> {
  const saved = await ctx.storage.get(INSTALLATION)
  if (typeof saved === "string" && saved) return saved
  const id = randomUUID()
  await ctx.storage.set(INSTALLATION, id)
  const after = await ctx.storage.get(INSTALLATION)
  return typeof after === "string" && after ? after : id
}

async function readRecord(ctx: Plugin.Context, instance: string): Promise<BoxRecord | undefined> {
  const value = await ctx.storage.get(BOX_PREFIX + instance)
  return isRecord(value) ? (value as unknown as BoxRecord) : undefined
}

async function writeRecord(ctx: Plugin.Context, record: BoxRecord): Promise<void> {
  await ctx.storage.set(BOX_PREFIX + record.instance, JSON.parse(JSON.stringify(record)))
}

async function patchRecord(
  ctx: Plugin.Context,
  instance: string,
  update: (record: BoxRecord) => void,
): Promise<BoxRecord | undefined> {
  const record = await readRecord(ctx, instance)
  if (!record) return undefined
  update(record)
  await writeRecord(ctx, record)
  return record
}

export async function listBoxRecords(ctx: Plugin.Context): Promise<BoxRecord[]> {
  const records: BoxRecord[] = []
  let after: string | undefined
  do {
    const page = await ctx.storage.scan({ prefix: BOX_PREFIX, after })
    const entries = page?.entries ?? []
    for (const entry of entries) {
      if (isRecord(entry.value)) records.push(entry.value as unknown as BoxRecord)
    }
    after = page?.next
  } while (after)
  return records
}

export async function findBoxBySession(ctx: Plugin.Context, session: string): Promise<BoxRecord | undefined> {
  return (await listBoxRecords(ctx)).find((record) => record.session === session)
}

async function removeRecord(ctx: Plugin.Context, instance: string): Promise<void> {
  await ctx.storage.remove(BOX_PREFIX + instance)
}

function factId(instance: string, key: string): string {
  return createHash("sha256").update(`${instance}\0${key}`).digest("hex").slice(0, 32)
}

async function flushOutbox(manager: BoxManager, instance: string): Promise<void> {
  const record = await readRecord(manager.ctx, instance)
  if (!record?.outbox?.length) return
  const pending = [...record.outbox]
  for (const item of pending) {
    await reportWorkerNews(manager.ctx, record.orchestrator, {
      id: item.id,
      ...(record.session ? { worker: record.session } : {}),
      task: record.task,
      reason: item.reason,
    })
  }
  const flushed = new Set(pending.map((item) => item.id))
  await patchRecord(manager.ctx, instance, (fresh) => {
    const rest = (fresh.outbox ?? []).filter((item) => !flushed.has(item.id))
    if (rest.length) fresh.outbox = rest
    else delete fresh.outbox
  })
}

async function subscriptionUrl(ctx: Plugin.Context, orchestrator: string, options: BoxOptions): Promise<string | undefined> {
  const raw = await ctx.storage.get(`subscription/${orchestrator}`)
  return isRecord(raw) && typeof raw.url === "string" ? raw.url : undefined
}

async function defaultCheckout(worktree: string): Promise<string> {
  try {
    const output = await localGit(worktree, ["worktree", "list", "--porcelain"])
    const first = output.split(/\r?\n/).find((line) => line.startsWith("worktree "))
    if (first) return first.slice("worktree ".length).trim()
  } catch {
    // Fall back to the worktree itself.
  }
  return worktree
}

async function gitIdentity(worktree: string): Promise<{ name: string; email: string }> {
  const read = async (key: string, fallback: string) => {
    try {
      const value = (await localGit(worktree, ["config", "--get", key])).trim()
      return value || fallback
    } catch {
      return fallback
    }
  }
  return {
    name: await read("user.name", "Gilir Worker"),
    email: await read("user.email", "gilir-worker@localhost"),
  }
}

function parseModelRef(reference: string): { providerID: string; id: string; variant?: string } {
  const [, providerID, id, variant] = /^([^/#]+)\/([^#]+)(?:#(.+))?$/.exec(reference) ?? []
  if (!providerID || !id) throw new Error(`Not a provider/model#variant reference: ${reference}`)
  return { providerID, id, ...(variant ? { variant } : {}) }
}

function accessHash(access: string): string {
  return createHash("sha256").update(access).digest("hex")
}

async function openaiLogin(ctx: Plugin.Context) {
  const connection = await ctx.integration?.connection?.active?.("openai")
  if (!connection) {
    throw new Error(
      "No OpenAI login is active. Log in with `opencode auth login` and select OpenAI; box workers support only OpenAI.",
    )
  }
  const credential = await ctx.integration.connection.resolve(connection)
  if (!credential || credential.type !== "oauth") {
    throw new Error(
      "Only an OpenAI OAuth login can be sent to Agent37 boxes. Log in with `opencode auth login` and select OpenAI.",
    )
  }
  return credential
}

async function pushCredential(client: BoxClient, login: { methodID: string; access: string; metadata?: Record<string, unknown> }) {
  // expires: 0 means no known lifetime, so the box never tries to refresh. The
  // refresh token stays here: it works once and a copy would sign the user out.
  await client.createCredential({
    id: `cred_${randomUUID()}`,
    integrationID: "openai",
    label: "gilir",
    activate: true,
    value: {
      type: "oauth",
      methodID: login.methodID,
      access: login.access,
      refresh: "held-by-gilir",
      expires: 0,
      metadata: login.metadata ?? {},
    },
  })
}

class BoxManager {
  private readonly pending = new Map<string, Promise<BoxClient>>()
  private readonly connections = new Map<string, { client: BoxClient; tunnel: Tunnel }>()
  private readonly watches = new Map<string, { stop: AbortController; done: Promise<void> }>()
  private readonly provisioning = new Set<string>()
  private closing = false
  private identityPromise?: Promise<{ path: string; publicKey: string }>

  async withCopyLock<T>(instance: string, work: () => Promise<T>): Promise<T> {
    const locks = sharedCopyLocks
    const previous = locks.get(instance) ?? Promise.resolve()
    const run = previous.catch(() => {}).then(work)
    const tail = run.then(
      () => {},
      () => {},
    )
    locks.set(instance, tail)
    return run.finally(() => {
      if (locks.get(instance) === tail) locks.delete(instance)
    })
  }

  markProvisioning(instance: string): void {
    this.provisioning.add(instance)
  }

  unmarkProvisioning(instance: string): void {
    this.provisioning.delete(instance)
  }

  isProvisioning(instance: string): boolean {
    return this.provisioning.has(instance)
  }

  private readonly leaseOwner = randomUUID()

  async renewLease(): Promise<boolean> {
    if (this.closing) return false
    const now = Date.now()
    const lease = await this.ctx.storage.get(WATCH_LEASE)
    if (isRecord(lease) && lease.owner !== this.leaseOwner) {
      if (typeof lease.at === "number" && now - lease.at < LEASE_MS) return false
    }
    await this.ctx.storage.set(WATCH_LEASE, { owner: this.leaseOwner, at: now })
    return true
  }

  private async releaseLease(): Promise<void> {
    try {
      const lease = await this.ctx.storage.get(WATCH_LEASE)
      if (isRecord(lease) && lease.owner === this.leaseOwner) await this.ctx.storage.remove(WATCH_LEASE)
    } catch {
      // Storage unavailable during shutdown is harmless; the lease expires.
    }
  }

  constructor(
    readonly ctx: Plugin.Context,
    readonly options: BoxOptions,
  ) {}

  async identity() {
    if (!this.identityPromise) {
      this.identityPromise = this.options.identity
        ? Promise.resolve(this.options.identity)
        : sshIdentity(identityDirectory(this.options))
    }
    return this.identityPromise
  }

  async auth(): Promise<BoxAuth | undefined> {
    return resolveAuth(this.ctx, this.options)
  }

  async client(record: BoxRecord): Promise<BoxClient> {
    const existing = this.pending.get(record.instance)
    if (existing) return existing
    const promise = (async () => {
      const auth = await requireAuth(this.ctx, this.options)
      const identity = await this.identity()
      const tunnel = await (this.options.openTunnel
        ? this.options.openTunnel({ id: record.instance, identity: identity.path, key: auth.key })
        : openTunnel(record.instance, identity.path, auth.key))
      const client = boxClient(tunnel.port, record.password, { fetch: this.options.fetch })
      this.connections.set(record.instance, { client, tunnel })
      tunnel.exited.then(() => {
        if (this.connections.get(record.instance)?.tunnel === tunnel) {
          this.connections.delete(record.instance)
          this.pending.delete(record.instance)
        }
      }).catch(() => {})
      return client
    })()
    this.pending.set(record.instance, promise)
    try {
      return await promise
    } catch (error) {
      this.pending.delete(record.instance)
      throw error
    }
  }

  resetConnection(instance: string): void {
    const connection = this.connections.get(instance)
    connection?.tunnel.close()
    this.connections.delete(instance)
    this.pending.delete(instance)
  }

  async remote(record: BoxRecord, key: string): Promise<Remote> {
    const identity = await this.identity()
    return this.options.ssh ? this.options.ssh(record.instance, identity.path, key) : ssh(record.instance, identity.path, key)
  }

  async gitSsh(instance: string): Promise<string> {
    const identity = await this.identity()
    return this.options.gitSshCommand
      ? this.options.gitSshCommand(instance, identity.path)
      : sshCommand(instance, identity.path)
  }

  ensureWatch(record: BoxRecord): void {
    if (!record.session || this.watches.has(record.instance)) return
    const stop = new AbortController()
    const done = this.watch(record, stop.signal).catch(() => {}).finally(() => {
      if (this.watches.get(record.instance)?.stop === stop) this.watches.delete(record.instance)
    })
    this.watches.set(record.instance, { stop, done })
  }

  stopWatch(instance: string): void {
    const watch = this.watches.get(instance)
    if (!watch) return
    watch.stop.abort()
    this.watches.delete(instance)
  }

  stopUnseen(seen: Set<string>): void {
    for (const instance of this.watches.keys()) if (!seen.has(instance)) this.stopWatch(instance)
  }

  private async watch(initial: BoxRecord, signal: AbortSignal): Promise<void> {
    if (!(await this.renewLease().catch(() => false))) return
    let pokes = 0
    let wake: (() => void) | undefined
    const poke = () => {
      pokes++
      wake?.()
      wake = undefined
    }
    const wait = async (ms: number) => {
      if (signal.aborted) return
      if (pokes > 0) {
        pokes = 0
        return
      }
      await Promise.race([new Promise<void>((resolve) => (wake = resolve)), pause(this.options.sleep, ms, signal)])
      wake = undefined
      pokes = 0
    }

    const events = (async () => {
      while (!signal.aborted) {
        try {
          if (!(await this.renewLease())) return
          const current = await readRecord(this.ctx, initial.instance)
          if (!current || current.phase === "closing") return
          const client = await this.client(current)
          await client.events(EVENT_TYPES, signal, () => poke())
        } catch {
          // Reconnect below and look once the stream comes back or fails.
        }
        if (signal.aborted) return
        poke()
        await pause(this.options.sleep, 1000, signal)
      }
    })()

    try {
      while (!signal.aborted) {
        if (!(await this.renewLease().catch(() => false))) break
        const current = await readRecord(this.ctx, initial.instance)
        if (!current || current.phase === "closing") break
        try {
          await look(this, current)
        } catch {
          this.resetConnection(current.instance)
        }
        await wait(this.options.watchMs ?? 10_000)
      }
    } finally {
      await events.catch(() => {})
    }
  }

  async close(): Promise<void> {
    this.closing = true
    for (const watch of this.watches.values()) watch.stop.abort()
    const watches = [...this.watches.values()]
    this.watches.clear()
    for (const connection of this.connections.values()) connection.tunnel.close()
    this.connections.clear()
    this.pending.clear()
    await Promise.all(watches.map((watch) => watch.done))
    await this.releaseLease()
  }
}

const managers = new WeakMap<Plugin.Context, BoxManager>()

function managerFor(ctx: Plugin.Context, options: BoxOptions = {}): BoxManager {
  let manager = managers.get(ctx)
  if (!manager) {
    manager = new BoxManager(ctx, options)
    managers.set(ctx, manager)
  }
  return manager
}

async function waitForBox(
  manager: BoxManager,
  api: Agent37,
  initial: Instance,
  remote: Remote,
): Promise<Instance> {
  const pollMs = manager.options.pollMs ?? 2500
  const deadline = nowOf(manager.options) + 180_000
  let vm = initial
  let lastError: unknown
  while (nowOf(manager.options) < deadline) {
    if (vm.status === "running") {
      try {
        await remote("true", Math.max(1, Math.min(25_000, deadline - nowOf(manager.options))))
        return vm
      } catch (error) {
        lastError = error
      }
    } else if (vm.status === "failed" || vm.status === "stopped") {
      throw new Error(`Agent37 box ${vm.id} is ${vm.status}`)
    }
    await pause(manager.options.sleep, pollMs)
    vm = await api.instance(vm.id)
  }
  throw new Error(`Timed out waiting for Agent37 box SSH: ${lastError ?? vm.status}`)
}

async function setupHome(remote: Remote, home: string, mountPath?: string): Promise<void> {
  const mount = mountPath?.replace(/\/+$/, "")
  const inside = mount && (home === mount || home.startsWith(`${mount}/`))
  if (mount && !inside) {
    const boxHome = `${mount}/box-home`
    await remote(
      `mkdir -p ${shellQuote(boxHome)} ${shellQuote(home)} && mount --bind ${shellQuote(boxHome)} ${shellQuote(home)}`,
      60_000,
    )
  } else {
    await remote(`mkdir -p ${shellQuote(home)}`, 60_000)
  }
  if (home.replace(/\/+$/, "") !== "/root") {
    // The template keeps global config and skills under /root; bring them to
    // the worker's HOME, which has the same path as on this machine.
    await remote(
      `for dir in .config .agents; do ` +
        `if [ -d "/root/$dir" ] && [ ! -e ${shellQuote(home)}"/$dir" ]; then cp -a "/root/$dir" ${shellQuote(home)}"/"; fi; ` +
        `done`,
      60_000,
    )
  }
}

async function waitForLocation(manager: BoxManager, record: BoxRecord): Promise<BoxClient> {
  const deadline = nowOf(manager.options) + (manager.options.locationTimeoutMs ?? 60_000)
  let lastError: unknown
  while (nowOf(manager.options) < deadline) {
    try {
      const client = await manager.client(record)
      await client.location(record.worktree)
      return client
    } catch (error) {
      lastError = error
      await pause(manager.options.sleep, Math.min(1000, manager.options.pollMs ?? 1000))
    }
  }
  throw new Error(`Timed out waiting for OpenCode in box ${record.instance}: ${lastError}`)
}

function redact(text: string, secrets: string[]): string {
  let result = text
  for (const secret of secrets) if (secret) result = result.replaceAll(secret, "[redacted]")
  return result
}

export async function startBoxWorker(
  ctx: Plugin.Context,
  orchestrator: string,
  worker: Worker,
  options: BoxOptions = {},
): Promise<string> {
  const manager = managerFor(ctx, options)
  const auth = await requireAuth(ctx, options)
  const { settings: repoSettings, notice } = await loadWorkerSettings(ctx, worker.task, options)
  const { template, region } = settings(ctx.options?.agent37)
  let templateInfo: Template
  try {
    templateInfo = await auth.api.template(template)
  } catch (error) {
    if (error instanceof Agent37Error && error.code === "not_found") {
      throw new Error(`Agent37 template ${template} was not found. Ask the user to have it built with tools.gilir.build_template({}) first.`)
    }
    throw error
  }
  if (templateInfo.status === "failed") {
    throw new Error(`Agent37 template ${template} failed: ${templateInfo.status_reason ?? "unknown reason"}`)
  }
  let remembered: unknown
  try {
    remembered = await ctx.storage.get(templateRecordKey(template))
  } catch {
    remembered = undefined
  }
  const templateDisk =
    templateInfo.disk ??
    (isRecord(remembered) && typeof remembered.disk === "number" ? remembered.disk : undefined) ??
    0
  const minimum = shapeMinimums(repoSettings)
  if (!candidateShapes(minimum, templateDisk).length) chooseShape(minimum, { templateDisk })
  // Fail before buying a box when a settings env path could be committed.
  await assertEnvPathsIgnoredLocal(worker.worktree, repoSettings.envFiles)

  const branch = await gitBranch(worker.worktree)
  const commit = await gitHead(worker.worktree)
  const commonDir = await gitCommonDir(worker.worktree)
  const model = worker.model ? parseModelRef(worker.model) : undefined
  const login = await openaiLogin(ctx)
  const initialCredentialHash = accessHash(login.access)
  const identity = await manager.identity()
  await auth.api.registerKey(identity.publicKey, "opencode-gilir")

  const env = envOf(options)
  const home = env.HOME || homedir()
  const checkout = worker.checkout ?? (await defaultCheckout(worker.worktree))
  const installation = await ensureInstallation(ctx)
  const url = await subscriptionUrl(ctx, orchestrator, options)
  const password = randomBytes(24).toString("base64url")

  let instance: Instance | undefined
  let shape: BoxShape | undefined
  let capacityError: Agent37Error | undefined
  const soldOut: string[] = []
  for (const candidate of candidateShapes(minimum, templateDisk)) {
    const idempotency = randomUUID()
    try {
      instance = await auth.api.createInstance(
        {
          template,
          type: "vm",
          ...(region ? { region } : {}),
          name: `gilir-box-${worker.task.toLowerCase()}-${idempotency.slice(0, 8)}`,
          metadata: { gilir: "box", installation, task: worker.task, started: String(nowOf(options)) },
          resources: { cpu: candidate.cpu, memory: candidate.memory, disk: candidate.disk },
          auto_sleep: false,
        },
        idempotency,
      )
      shape = candidate
      break
    } catch (error) {
      if (error instanceof Agent37Error && error.code === "no_capacity") {
        capacityError = error
        soldOut.push(shapeKey(candidate))
        continue
      }
      throw error
    }
  }
  if (!instance || !shape) {
    // Every shape meeting the minimums answered sold out. The caller retries the task later.
    if (capacityError) throw capacityError
    chooseShape(minimum, { templateDisk, soldOut })
    throw new Error("Agent37 did not create a box")
  }
  manager.markProvisioning(instance.id)

  const record: BoxRecord = {
    instance: instance.id,
    task: worker.task,
    orchestrator,
    session: "",
    title: worker.title,
    worktree: worker.worktree,
    branch,
    home,
    checkout,
    password,
    phase: "provisioning",
    createdAt: nowOf(options),
    ...(isText(worker.projectID)
      ? { projectID: worker.projectID }
      : isText((ctx as any).location?.project?.id)
        ? { projectID: String((ctx as any).location.project.id) }
        : {}),
    ...(url ? { url } : {}),
    ...(instance.mount_path ? { mountPath: instance.mount_path } : {}),
    told: [],
  }
  try {
    await writeRecord(ctx, record)
    const remote = await manager.remote(record, auth.key)
    const running = await waitForBox(manager, auth.api, instance, remote)
    if (running.mount_path && running.mount_path !== record.mountPath) {
      record.mountPath = running.mount_path
      await writeRecord(ctx, record)
    }
    await setupHome(remote, home, record.mountPath)

    const user = await gitIdentity(worker.worktree)
    await prepareBoxRepo({
      commonDir,
      worktree: worker.worktree,
      branch,
      commit,
      remote,
      host: sshHost(instance.id),
      key: auth.key,
      sshCommand: await manager.gitSsh(instance.id),
      env,
      userName: user.name,
      userEmail: user.email,
    })
    const copiedEnvContents: RepoEnvFile[] = []
    for (const path of await changedFilesFromInput(worker.worktree, checkout).catch(() => [])) {
      const content = await readFile(join(checkout, path), "utf8").catch(() => undefined)
      if (content !== undefined) copiedEnvContents.push({ path, content })
    }
    const boxSecrets = [auth.key, login.refresh].filter(Boolean)
    await copyEnvFiles({
      remote,
      checkout,
      worktree: worker.worktree,
      checkoutOnBox: checkout,
      worktreeOnBox: worker.worktree,
      secrets: boxSecrets,
    })
    const boxEnvFiles = repoSettings.envFiles.filter(
      (file) => !boxSecrets.some((secret) => file.content.includes(secret)),
    )
    await applyBoxEnvFiles({
      remote,
      worktree: worker.worktree,
      checkout,
      files: boxEnvFiles,
    })
    const timeoutMs = options.setupTimeoutMs ?? DEFAULT_SETUP_TIMEOUT_MS
    const setup = repoSettings.setup
      ? await runRemoteSetup(remote, worker.worktree, repoSettings.setup, timeoutMs)
      : undefined
    const redactFiles = [...repoSettings.envFiles, ...copiedEnvContents]
    let brief = withNotice(worker.brief, notice)
    if (setup) brief = briefWithSetupFailure(brief, setup, redactFiles, timeoutMs)

    const serverCommand =
      `cd ${shellQuote(worker.worktree)} || exit 1\n` +
      `HOME=${shellQuote(home)} OPENCODE_PASSWORD=${shellQuote(password)} ` +
      `nohup sh -c 'while :; do opencode serve --port 4096; sleep 1; done' ` +
      `>${shellQuote(join(home, "server.log"))} 2>&1 </dev/null &`
    try {
      await remote(serverCommand, 60_000)
    } catch (error) {
      throw new Error(redact((error as Error).message, [password, auth.key]))
    }

    const client = await waitForLocation(manager, record)
    await pushCredential(client, login)
    const session = await client.createSession({
      title: `${worker.task} ${worker.title}`,
      ...(model ? { model } : {}),
      location: { directory: worker.worktree },
      metadata: { gilirDrain: { orchestrator, task: worker.task } },
      permissions: [{ action: "*", resource: "*", effect: "allow" }],
    })
    if (!isText(session.id)) throw new Error("Box OpenCode did not return a session ID")
    record.session = session.id
    record.credentialHash = initialCredentialHash
    record.credentialCheckedAt = nowOf(options)
    record.phase = "running"
    await writeRecord(ctx, record)
    try {
      await client.prompt(session.id, brief)
    } catch (error) {
      throw new Error(redact((error as Error).message, [brief, password, auth.key]))
    }
    manager.unmarkProvisioning(instance.id)
    manager.ensureWatch(record)
    return session.id
  } catch (error) {
    if (record.session) {
      try {
        await copyBoxTranscript(manager, record.instance, options, { force: true, fallback: "given-up" })
      } catch (copyError) {
        manager.unmarkProvisioning(instance.id)
        throw new Error(
          `${(error as Error).message}. Could not preserve box ${instance.id}'s transcript; kept the box: ${(copyError as Error).message}`,
        )
      }
    }
    let cleanupError: unknown
    try {
      await auth.api.deleteInstance(instance.id)
      manager.stopWatch(instance.id)
      manager.resetConnection(instance.id)
      await removeRecord(ctx, instance.id)
    } catch (cleanup) {
      cleanupError = cleanup
    } finally {
      manager.unmarkProvisioning(instance.id)
    }
    if (cleanupError) {
      throw new Error(
        `${(error as Error).message}. Could not delete Agent37 box ${instance.id}; check it for ongoing charges: ${cleanupError}`,
      )
    }
    throw error
  }
}

function terminalState(outcome: unknown): WorkerState | undefined {
  switch (outcome) {
    case "succeeded":
      return "finished"
    case "failed":
      return "failed"
    case "interrupted":
      return "interrupted"
    default:
      return undefined
  }
}

function isAssistant(message: Record<string, unknown>): boolean {
  return message.type === "assistant" || message.role === "assistant"
}

function timeOf(message: Record<string, unknown>): number {
  const time = message.time
  if (isRecord(time) && typeof time.created === "number") return time.created
  if (typeof message.created === "number") return message.created
  return 0
}

function messageText(message: Record<string, unknown>): string | undefined {
  const content = Array.isArray(message.content) ? message.content : Array.isArray(message.parts) ? message.parts : []
  const text = content
    .filter(isRecord)
    .filter((part) => part.type === "text" && typeof part.text === "string")
    .map((part) => String(part.text))
    .join("\n")
    .trim()
  if (text) return text
  return typeof message.text === "string" && message.text.trim() ? message.text.trim() : undefined
}

function formatError(error: unknown): string | undefined {
  if (error === undefined || error === null) return undefined
  if (typeof error === "string") return error.trim() || undefined
  if (isRecord(error)) {
    const message = isText(error.message) ? error.message : undefined
    const kind = isText(error.type) ? error.type : isText(error.name) ? error.name : undefined
    if (message) return kind && !message.toLowerCase().startsWith(kind.toLowerCase()) ? `${kind}: ${message}` : message
    try {
      return JSON.stringify(error)
    } catch {
      return String(error)
    }
  }
  return String(error)
}

const OUT_OF_MEMORY = /out of memory|\boom\b|oom[-_ ]?kill|enomem|cannot allocate memory|allocation failed|heap limit/i

function withMemoryHint(error: string | undefined): string | undefined {
  if (!error || !OUT_OF_MEMORY.test(error) || /memory setting/i.test(error)) return error
  return (
    `${error} The box ran out of memory; raise the repository's memory setting with ` +
    "`gilir repo settings <repo-id> --memory <gb>`."
  )
}

function messagesOfRemote(raw: any[]): { text?: string; error?: string; errorAt?: number } {
  const messages = raw.filter(isRecord).slice().sort((a, b) => timeOf(b) - timeOf(a))
  const assistants = messages.filter(isAssistant)
  const latest = assistants[0]
  const error = latest ? formatError(latest.error) : undefined
  let text: string | undefined
  for (const message of assistants) {
    text = messageText(message)
    if (text) break
  }
  return {
    ...(text ? { text } : {}),
    ...(error ? { error } : {}),
    ...(latest ? { errorAt: timeOf(latest) } : {}),
  }
}

interface Observation {
  status: WorkerStatus
  busy?: number
  idle?: number
  outcome?: string
  error?: string
  unfinished: boolean
  active: boolean
  messages: { text?: string; error?: string; errorAt?: number }
  signature?: string
}

async function observeBox(client: BoxClient, record: BoxRecord, options: BoxOptions): Promise<Observation> {
  const info = await client.session(record.session)
  if (!info) {
    return {
      status: {
        session: record.session,
        state: "missing",
        worktree: null,
        questions: [],
        permissions: [],
        lastAssistantText: null,
        error: null,
      },
      unfinished: false,
      active: false,
      messages: {},
    }
  }
  const worktree = isText(info.location?.directory) ? info.location.directory : record.worktree
  const [active, questions, permissions, rawMessages] = await Promise.all([
    client.active(),
    client.forms(worktree),
    client.permissions(worktree),
    client.messages(record.session),
  ])
  let activeInWorktree = active.has(record.session)
  if (!activeInWorktree && active.size > 0) {
    const others = [...active].filter((id) => id !== record.session)
    if (others.length) {
      try {
        const listed = new Set(await client.sessionsIn(worktree))
        activeInWorktree = others.some((id) => listed.has(id))
      } catch {
        // Older or stub servers may not implement session listing; the worker's own active ID is enough.
      }
    }
  }
  const messages = messagesOfRemote(rawMessages)
  const busy = typeof info.time?.busy === "number" ? info.time.busy : undefined
  const idle = typeof info.time?.idle === "number" ? info.time.idle : undefined
  const outcome = typeof info.outcome === "string" ? info.outcome : undefined
  const signature = `${typeof info.time?.updated === "number" ? info.time.updated : ""}:${idle ?? ""}:${outcome ?? ""}`
  const currentError =
    messages.error !== undefined &&
    (busy === undefined || messages.errorAt === undefined || messages.errorAt >= busy)
  const stopped = busy !== undefined && (idle === undefined || busy > idle) && !activeInWorktree
  const unfinished = busy !== undefined && !(idle !== undefined && idle >= busy) && !activeInWorktree
  // OpenCode keeps the previous execution's outcome while a resumed run is
  // busy. That old outcome must not make the crashed continuation look done.
  const terminal = !unfinished && !activeInWorktree ? terminalState(outcome) : undefined

  let state: WorkerState = "finished"
  let error: string | null = null
  if (questions.length > 0 || permissions.length > 0) state = "asking"
  else if (activeInWorktree) state = "running"
  else if (terminal) {
    state = terminal
    if (terminal === "failed") error = withMemoryHint(messages.error ?? "session failed") ?? "session failed"
  } else if (currentError) {
    state = "failed"
    error = withMemoryHint(messages.error ?? "session failed") ?? "session failed"
  } else if (stopped) state = "stopped"

  return {
    status: {
      session: record.session,
      state,
      worktree,
      questions,
      permissions,
      lastAssistantText: messages.text ?? null,
      error,
    },
    ...(busy === undefined ? {} : { busy }),
    ...(idle === undefined ? {} : { idle }),
    ...(outcome === undefined ? {} : { outcome }),
    ...(messages.error === undefined ? {} : { error: messages.error }),
    unfinished,
    active: activeInWorktree,
    messages,
    signature,
  }
}

function endingOutcome(status: string | undefined, fallback: TranscriptOutcome): TranscriptOutcome {
  if (status === "done") return "landed"
  if (status === "blocked") return "blocked"
  return fallback
}

interface TaskDetailInfo {
  status?: string
  retries: number
}

/** Read the task's final facts and the retry comments since its latest claim. */
async function taskDetail(
  ctx: Plugin.Context,
  record: BoxRecord,
  options: BoxOptions,
): Promise<TaskDetailInfo> {
  let url = record.url
  if (!url) {
    const raw = await ctx.storage.get(`subscription/${record.orchestrator}`)
    if (isRecord(raw) && typeof raw.url === "string") url = raw.url
  }
  url = (url ?? options.gilirUrl ?? envOf(options).GILIR_URL ?? "http://127.0.0.1:44547").replace(/\/+$/, "")
  let response: Response
  try {
    response = await (options.fetch ?? fetch)(`${url}/api/v1/rpc`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ command: "task.show", args: { id: record.task } }),
      signal: AbortSignal.timeout(3_000),
    })
  } catch (error) {
    throw new Error(`Could not read task ${record.task}: ${(error as Error)?.message ?? error}`)
  }
  if (!response.ok) throw new Error(`Could not read task ${record.task}: Gilir answered ${response.status}`)
  const body = (await response.json().catch(() => undefined)) as any
  const detail = isRecord(body?.result) ? body.result : body
  if (!isRecord(detail) || !isRecord(detail.task) || typeof detail.task.status !== "string") {
    throw new Error(`Could not read task ${record.task}: unexpected task.show response`)
  }
  const comments = Array.isArray(detail.comments) ? detail.comments.filter(isRecord) : []
  const activity = Array.isArray(detail.activity) ? detail.activity.filter(isRecord) : []
  let claimedAt = -Infinity
  for (const item of activity) {
    if (
      item.type === "task.status_changed" &&
      isRecord(item.data) &&
      item.data.reason === "claimed" &&
      typeof item.timestamp === "number"
    ) {
      claimedAt = Math.max(claimedAt, item.timestamp)
    }
  }
  const retries = comments.filter((comment) => {
    if (typeof comment.message !== "string" || !/^gilir:\s*drain:\s*retry\s+\d+\s*\/\s*\d+/i.test(comment.message.trim())) {
      return false
    }
    const at = typeof comment.created_at === "number" ? comment.created_at : claimedAt
    return at >= claimedAt
  }).length
  return { status: detail.task.status, retries }
}

async function copyBoxOutputFiles(
  remote: Remote,
  record: BoxRecord,
  references: readonly string[],
  options: BoxOptions,
): Promise<void> {
  if (!references.length) return
  const env = envOf(options)
  const home = env.HOME || homedir()
  const localRoot = join(env.XDG_DATA_HOME || join(home, ".local/share"), "opencode")
  const boxRoots = [
    ...new Set([
      ...(env.XDG_DATA_HOME ? [join(env.XDG_DATA_HOME, "opencode")] : []),
      join(record.home, ".local/share/opencode"),
    ]),
  ]
  for (const reference of references) {
    let payload: string | undefined
    for (const root of boxRoots) {
      const source = join(root, reference)
      let output: string | void
      try {
        output = await remote(
          `if [ -f ${shellQuote(source)} ]; then printf '__GILIR_PRESENT__'; base64 < ${shellQuote(source)}; else printf '__GILIR_MISSING__'; fi`,
          60_000,
        )
      } catch (error) {
        const message = String((error as Error)?.message ?? error)
        if (/no such file|missing|not found/i.test(message)) continue
        throw error
      }
      const text = String(output ?? "")
      if (text.startsWith("__GILIR_PRESENT__")) {
        payload = text.slice("__GILIR_PRESENT__".length)
        break
      }
    }
    if (payload === undefined) continue
    const destination = join(localRoot, reference)
    await mkdir(dirname(destination), { recursive: true, mode: 0o700 })
    const temporary = `${destination}.${randomUUID()}.tmp`
    await writeFile(temporary, Buffer.from(payload.replace(/\s+/g, ""), "base64"), { mode: 0o600 })
    await rename(temporary, destination)
  }
}

/** Copy a box worker's transcript and subagents into the local OpenCode. */
async function copyBoxTranscript(
  manager: BoxManager,
  recordOrInstance: string | BoxRecord,
  options: BoxOptions,
  input: { force?: boolean; observation?: string; fallback: TranscriptOutcome },
): Promise<void> {
  const instance = typeof recordOrInstance === "string" ? recordOrInstance : recordOrInstance.instance
  return manager.withCopyLock(instance, async () => {
    const ctx = manager.ctx
    const record = await readRecord(ctx, instance)
    if (!record) throw new Error(`Box record ${instance} no longer exists`)
    if (!record.session) throw new Error(`Box ${instance} has no worker session to copy`)
    try {
      const detail = await taskDetail(ctx, record, options)
      const outcome = endingOutcome(detail.status, input.fallback)
      const retries = detail.retries
      const existing = record.transcript
      const sameObservation = input.observation === undefined ? true : existing?.observation === input.observation
      if (
        !input.force &&
        existing &&
        existing.state !== "copying" &&
        sameObservation &&
        existing.outcome === outcome &&
        existing.retries === retries
      ) {
        return
      }
      await patchRecord(ctx, instance, (fresh) => {
        fresh.transcript = { state: "copying" }
      })
      const auth = await requireAuth(ctx, options)
      const local = await localOrchestratorClient({
        env: envOf(options),
        ...(options.fetch ? { fetch: options.fetch } : {}),
        ...(options.localOpenCode?.baseURL ? { baseURL: options.localOpenCode.baseURL } : {}),
        ...(options.localOpenCode?.password !== undefined ? { password: options.localOpenCode.password } : {}),
      })
      const client = await manager.client(record)
      const remote = await manager.remote(record, auth.key)
      const exported = await exportSessionTree(client, record.session)
      const references = outputReferences(exported)
      await copyBoxOutputFiles(remote, record, references, options)
      annotateExports(exported, {
        orchestrator: record.orchestrator,
        task: record.task,
        outcome,
        retries,
      })
      // Record the ID before replacing it, so the old copy's delete event is not mistaken for a live worker deletion.
      await ctx.storage.set(`transcript/${record.session}`, { task: record.task, at: nowOf(options) })
      if (existing) await local.removeSession(record.session)
      for (const item of exported) {
        await local.importSession({
          info: item.info,
          messages: item.messages,
          location: { directory: record.worktree },
        })
      }
      await patchRecord(ctx, instance, (fresh) => {
        fresh.transcript = {
          state: "copied",
          outcome,
          retries,
          ...(input.observation === undefined ? {} : { observation: input.observation }),
        }
      })
    } catch (error) {
      const message = redact(String((error as Error)?.message ?? error), [record.password])
      await patchRecord(ctx, instance, (fresh) => {
        fresh.transcript = {
          state: "failed",
          error: message,
          ...(input.observation === undefined ? {} : { observation: input.observation }),
        }
      }).catch(() => {})
      throw new Error(`Could not copy transcript of box ${instance} session ${record.session}: ${message}`)
    }
  })
}

async function preserveAfterObservation(
  manager: BoxManager,
  record: BoxRecord,
  options: BoxOptions,
  observation: Observation,
  confirmedStopped = false,
): Promise<void> {
  const state = observation.status.state
  if (state !== "failed" && state !== "interrupted" && !(state === "stopped" && confirmedStopped)) return
  try {
    await copyBoxTranscript(manager, record.instance, options, {
      observation: observation.signature,
      fallback: "given-up",
    })
  } catch {
    // Status and watch stay usable; the failed copy is recorded and close will refuse.
  }
}

export async function boxStatus(
  ctx: Plugin.Context,
  record: BoxRecord,
  options: BoxOptions = {},
): Promise<WorkerStatus> {
  const manager = managerFor(ctx, options)
  const client = await manager.client(record)
  const first = await observeBox(client, record, options)
  if (first.status.state !== "stopped") {
    await preserveAfterObservation(manager, record, options, first)
    return first.status
  }
  await pause(options.sleep, options.stoppedRecheckMs ?? options.stoppedMs ?? 9000)
  const second = await observeBox(client, record, options)
  if (second.status.state !== "stopped") {
    await preserveAfterObservation(manager, record, options, second)
    return second.status
  }
  if (second.busy !== first.busy) {
    await preserveAfterObservation(manager, record, options, { ...second, status: { ...second.status, state: "running" } })
    return { ...second.status, state: "running" }
  }
  if (second.idle !== first.idle) {
    return { ...second.status, state: "finished" }
  }
  await preserveAfterObservation(manager, record, options, second, true)
  return second.status
}

async function look(manager: BoxManager, record: BoxRecord): Promise<void> {
  const ctx = manager.ctx
  const options = manager.options
  await flushOutbox(manager, record.instance).catch(() => {})
  const client = await manager.client(record)
  const observation = await observeBox(client, record, options)
  const now = nowOf(options)
  const current = await readRecord(ctx, record.instance)
  if (!current || current.phase === "closing") return

  const told = new Set(current.told ?? [])
  const facts: Array<{ key: string; reason: string }> = []
  const addFact = (key: string, reason: string) => {
    if (told.has(key)) return
    told.add(key)
    facts.push({ key, reason })
  }

  for (const form of observation.status.questions) {
    addFact(`form:${form.id}`, `${record.task}: session ${record.session} asks a question`)
  }
  for (const request of observation.status.permissions) {
    addFact(`permission:${request.id}`, `${record.task}: session ${record.session} asks for permission`)
  }

  let stalledBusy = current.stalledBusy
  let stalledSince = current.stalledSince
  let confirmedStopped = false
  if (!observation.unfinished) {
    stalledBusy = undefined
    stalledSince = undefined
  } else if (stalledBusy !== observation.busy) {
    stalledBusy = observation.busy
    stalledSince = now
  } else if (stalledSince !== undefined && now - stalledSince >= (options.stoppedMs ?? 9000)) {
    confirmedStopped = true
    addFact(
      `${record.session}${observation.busy}stopped`,
      `${record.task}: worker ${record.session} stopped mid-work`,
    )
  }
  if (observation.status.state === "failed" || observation.status.state === "interrupted" || confirmedStopped) {
    await preserveAfterObservation(manager, record, options, observation, confirmedStopped)
  }

  if (
    observation.outcome !== undefined &&
    observation.idle !== undefined &&
    !(observation.busy !== undefined && observation.busy > observation.idle) &&
    !observation.active
  ) {
    const reason =
      observation.outcome === "failed"
        ? `${record.task}: worker ${record.session} failed`
        : observation.outcome === "interrupted"
          ? `${record.task}: worker ${record.session} was interrupted`
          : `${record.task}: worker ${record.session} is idle`
    addFact(`${record.session}${observation.idle}`, reason)
  }

  let credentialHash = current.credentialHash
  let credentialCheckedAt = current.credentialCheckedAt
  let reloginFor = current.reloginFor
  let pendingReloginFor = current.pendingReloginFor
  const failureKey = `${record.session}${observation.idle ?? observation.busy ?? ""}`
  if (pendingReloginFor !== undefined && pendingReloginFor !== failureKey) pendingReloginFor = undefined
  const failedOverLogin =
    (observation.outcome === "failed" || observation.status.state === "failed") &&
    observation.error !== undefined &&
    AUTH_FAILURE.test(observation.error)
  const due = credentialCheckedAt === undefined || now - credentialCheckedAt >= (options.credentialCheckMs ?? 3_600_000)
  if (due || (failedOverLogin && reloginFor !== failureKey)) {
    try {
      const login = await openaiLogin(ctx)
      const hash = accessHash(login.access)
      if (hash !== credentialHash) {
        await pushCredential(client, login)
        credentialHash = hash
        // Only a credential that actually changed can make a failed login recover.
        if (failedOverLogin) pendingReloginFor = failureKey
      }
      credentialCheckedAt = now
    } catch {
      // A missing login is reported when a worker starts; keep watching the session.
    }
  }
  const promptAfterLogin =
    pendingReloginFor !== undefined && pendingReloginFor === failureKey && reloginFor !== failureKey

  await patchRecord(ctx, record.instance, (fresh) => {
    fresh.told = [...new Set([...(fresh.told ?? []), ...facts.map((fact) => fact.key)])]
    if (facts.length) {
      const outbox = fresh.outbox ?? []
      const ids = new Set(outbox.map((item) => item.id))
      for (const fact of facts) {
        const id = factId(record.instance, fact.key)
        if (ids.has(id)) continue
        ids.add(id)
        outbox.push({ id, reason: fact.reason })
      }
      fresh.outbox = outbox
    }
    if (stalledBusy === undefined) delete fresh.stalledBusy
    else fresh.stalledBusy = stalledBusy
    if (stalledSince === undefined) delete fresh.stalledSince
    else fresh.stalledSince = stalledSince
    if (credentialHash !== undefined) fresh.credentialHash = credentialHash
    if (credentialCheckedAt !== undefined) fresh.credentialCheckedAt = credentialCheckedAt
    if (reloginFor !== undefined) fresh.reloginFor = reloginFor
    if (pendingReloginFor !== undefined) fresh.pendingReloginFor = pendingReloginFor
    else delete fresh.pendingReloginFor
  })

  if (facts.length) await flushOutbox(manager, record.instance)
  if (promptAfterLogin) {
    try {
      await client.prompt(record.session, "Your OpenAI login was refreshed. Continue the task from where you stopped.")
      await patchRecord(ctx, record.instance, (fresh) => {
        fresh.reloginFor = failureKey
        delete fresh.pendingReloginFor
      })
    } catch {
      // Keep pendingReloginFor so the next look retries the prompt.
    }
  }
}

export async function boxMessage(
  ctx: Plugin.Context,
  record: BoxRecord,
  action: WorkerAction,
  options: BoxOptions = {},
): Promise<void> {
  const manager = managerFor(ctx, options)
  const client = await manager.client(record)
  switch (action.type) {
    case "prompt":
      await client.prompt(record.session, action.text)
      await patchRecord(ctx, record.instance, (fresh) => {
        if (fresh.phase === "collected") fresh.phase = "running"
      })
      return
    case "interrupt":
      await client.interrupt(record.session)
      return
    case "answer": {
      const forms = await client.forms(record.worktree)
      const question = forms.find((item) => item.id === action.form)
      if (!question) throw new Error(`No pending question ${action.form} in ${record.worktree}`)
      await client.formReply(question.sessionID, action.form, action.answer as FormAnswer)
      return
    }
    case "cancel": {
      const forms = await client.forms(record.worktree)
      const question = forms.find((item) => item.id === action.form)
      if (!question) throw new Error(`No pending question ${action.form} in ${record.worktree}`)
      await client.formCancel(question.sessionID, action.form, action.message)
      return
    }
    case "permission": {
      const permissions = await client.permissions(record.worktree)
      const request = permissions.find((item) => item.id === action.request)
      if (!request) throw new Error(`No pending permission ${action.request} in ${record.worktree}`)
      await client.permissionReply(request.sessionID, action.request, action.decision, action.message)
      return
    }
  }
}

export async function boxCollect(
  ctx: Plugin.Context,
  record: BoxRecord,
  input: { target?: string } = {},
  options: BoxOptions = {},
): Promise<CollectedWorker> {
  const manager = managerFor(ctx, options)
  const auth = await requireAuth(ctx, options)
  const current = (await readRecord(ctx, record.instance)) ?? record
  // Check before a target is pushed, so a refusal never leaves the worker prompted.
  await assertCollectable(current.worktree, current.branch)
  const remote = await manager.remote(current, auth.key)
  const ssh = await manager.gitSsh(current.instance)
  const host = sshHost(current.instance)
  const commonDir = await gitCommonDir(current.worktree)

  if (input.target !== undefined) {
    const pushed = await pushTargetToBox({
      commonDir,
      worktree: current.worktree,
      target: input.target,
      host,
      key: auth.key,
      sshCommand: ssh,
      env: options.env,
    })
    const client = await manager.client(current)
    await client.prompt(
      current.session,
      `The target branch has newer commits. Merge or rebase commit ${pushed.commit} (available as ${pushed.ref}) ` +
        `into your branch, resolve any conflicts, run the relevant tests and commit.`,
    )
    await patchRecord(ctx, current.instance, (fresh) => {
      fresh.phase = "running"
    })
  }

  const collected = await collectBoxRepo({
    remote,
    worktree: current.worktree,
    boxWorktree: current.worktree,
    branch: current.branch,
    host,
    key: auth.key,
    sshCommand: ssh,
    env: options.env,
  })
  await patchRecord(ctx, current.instance, (fresh) => {
    fresh.collectedHead = collected.head
    fresh.collectedClean = collected.clean
    fresh.phase = collected.clean ? "collected" : "running"
  })
  try {
    await copyBoxTranscript(manager, current.instance, options, { force: true, fallback: "landed" })
  } catch {
    // The collected Git result stays available; the recorded failure makes close refuse until a later copy succeeds.
  }
  return { worktree: current.worktree, head: collected.head, clean: collected.clean }
}

function changesMessage(files: string[]): string {
  const shown = files.slice(0, 5).join(", ") + (files.length > 5 ? `, and ${files.length - 5} more` : "")
  return shown || "working tree"
}

async function checkLocalWorktree(ctx: Plugin.Context, record: BoxRecord): Promise<void> {
  const status = await gitStatus(record.worktree).catch(() => undefined)
  if (!status) throw new Error(`Local worktree ${record.worktree} no longer exists`)
  if (!status.clean) {
    throw new Error(
      `Refusing to close box ${record.instance}: local worktree ${record.worktree} has uncommitted changes (${changesMessage(status.files)})`,
    )
  }
  const head = await gitHead(record.worktree)
  if (!record.collectedHead) {
    throw new Error(`Refusing to close box ${record.instance}: it has uncollected work`)
  }
  if (head !== record.collectedHead) {
    throw new Error(
      `Refusing to close box ${record.instance}: local worktree is at ${head.slice(0, 12)}, not the collected ${record.collectedHead.slice(0, 12)}`,
    )
  }
  const branch = await gitBranch(record.worktree).catch(() => undefined)
  const refs = (await localGit(record.worktree, ["for-each-ref", "--format=%(refname)", "refs/heads"]))
    .split(/\r?\n/)
    .map((ref) => ref.trim())
    .filter((ref) => ref !== "" && ref !== (branch ? `refs/heads/${branch}` : undefined))
  let merged = false
  for (const ref of refs) {
    if (await isAncestor(record.worktree, head, ref)) {
      merged = true
      break
    }
  }
  if (!merged) {
    throw new Error(
      `Refusing to close box ${record.instance}: local worktree has unmerged work on ${branch ?? "detached HEAD"} at ${head.slice(0, 12)}`,
    )
  }
}

async function removeLocalWorktree(ctx: Plugin.Context, record: BoxRecord): Promise<void> {
  const projectID = record.projectID ?? (ctx as any).location?.project?.id
  if ((ctx as any).worktree?.remove && projectID) {
    try {
      await (ctx as any).worktree.remove({ projectID, directory: record.worktree, force: false })
      return
    } catch {
      // Fall back to git when the recorded project ID is for another repository.
    }
  }
  const output = await localGit(record.worktree, ["worktree", "list", "--porcelain"])
  const first = output.split(/\r?\n/).find((line) => line.startsWith("worktree "))
  const main = first ? first.slice("worktree ".length).trim() : undefined
  if (!main || main === record.worktree) throw new Error(`Cannot find the main repository for worktree ${record.worktree}`)
  await localGit(main, ["worktree", "remove", record.worktree])
}

export async function boxClose(
  ctx: Plugin.Context,
  record: BoxRecord,
  options: BoxOptions = {},
): Promise<void> {
  const manager = managerFor(ctx, options)
  const auth = await requireAuth(ctx, options)
  const current = (await readRecord(ctx, record.instance)) ?? record

  if (current.phase === "closing") {
    // The VM is deleted only after its collected state was verified; finish local cleanup.
    await auth.api.deleteInstance(current.instance)
    await removeLocalWorktree(ctx, current)
    await removeRecord(ctx, current.instance)
    manager.stopWatch(current.instance)
    manager.resetConnection(current.instance)
    await reportWorkerNews(ctx, current.orchestrator, { deleted: current.session }).catch(() => {})
    return
  }

  const remote = await manager.remote(current, auth.key)
  const status = await boxGitStatus(remote, current.worktree)
  if (!status.clean) {
    throw new Error(
      `Refusing to close box ${current.instance}: it has uncommitted changes (${changesMessage(status.files)})`,
    )
  }
  if (!current.collectedHead) {
    throw new Error(
      `Refusing to close box ${current.instance}: it has uncollected work (last commit ${status.head.slice(0, 12)} has not been collected)`,
    )
  }
  if (status.head !== current.collectedHead) {
    throw new Error(
      `Refusing to close box ${current.instance}: it has uncollected work (last commit ${status.head.slice(0, 12)} has not been collected)`,
    )
  }
  await checkLocalWorktree(ctx, current)
  const latest = (await readRecord(ctx, current.instance)) ?? current
  if (latest.transcript?.state === "failed") {
    throw new Error(
      `Refusing to close box ${latest.instance}: transcript copy failed (${latest.transcript.error ?? "unknown error"}). ` +
        `Collect the worker again to retry the copy.`,
    )
  }
  await copyBoxTranscript(manager, latest.instance, options, { force: true, fallback: "landed" })

  // Delete only while the collected checks hold; a failed delete leaves the
  // record open so a retry checks the box again before trying.
  await auth.api.deleteInstance(current.instance)
  await patchRecord(ctx, current.instance, (fresh) => {
    fresh.phase = "closing"
  })
  await removeLocalWorktree(ctx, current)
  await removeRecord(ctx, current.instance)
  manager.stopWatch(current.instance)
  manager.resetConnection(current.instance)
  await reportWorkerNews(ctx, current.orchestrator, { deleted: current.session }).catch(() => {})
}

async function taskStatus(ctx: Plugin.Context, record: BoxRecord, options: BoxOptions): Promise<string | undefined> {
  try {
    return (await taskDetail(ctx, record, options)).status
  } catch {
    return undefined
  }
}

async function runSweep(
  ctx: Plugin.Context,
  manager: BoxManager,
  options: BoxOptions,
  auth: BoxAuth,
): Promise<SweepSummary> {
  const summary: SweepSummary = { deleted: [], kept: [], reported: [] }
  const installation = await ensureInstallation(ctx)
  // List VMs before records so a VM created between the two is not called unknown.
  const instances = await auth.api.instances()
  const records = await listBoxRecords(ctx)
  const byInstance = new Map(records.map((record) => [record.instance, record]))
  for (const vm of instances) {
    if (vm.metadata?.installation !== installation) continue
    if (manager.isProvisioning(vm.id)) continue
    const record = byInstance.get(vm.id)
    // Each open directory has its own manager, so another one can still be starting this box.
    const starting = nowOf(options) - Number(vm.metadata.started) < START_GRACE_MS
    if (starting && !record?.session) continue
    if (!record) {
      await auth.api.deleteInstance(vm.id)
      manager.stopWatch(vm.id)
      manager.resetConnection(vm.id)
      summary.deleted.push(vm.id)
      continue
    }
    if (record.phase === "provisioning" && !record.session) {
      // A crash during provisioning leaves a known VM with no worker session.
      await auth.api.deleteInstance(vm.id)
      manager.stopWatch(vm.id)
      manager.resetConnection(vm.id)
      await removeRecord(ctx, vm.id)
      summary.deleted.push(vm.id)
      continue
    }
    const status = await taskStatus(ctx, record, options)
    if (status === "blocked" && record.session) {
      await copyBoxTranscript(manager, record.instance, options, { fallback: "blocked" }).catch(() => {})
    }
    if (status !== "done") continue
    let boxStatusResult: { head: string; clean: boolean; files: string[] }
    try {
      const remote = await manager.remote(record, auth.key)
      boxStatusResult = await boxGitStatus(remote, record.worktree)
    } catch (error) {
      summary.kept.push({
        instance: vm.id,
        task: record.task,
        reason: `could not inspect box ${vm.id}: ${(error as Error).message}`,
      })
      continue
    }
    const collected = !!record.collectedHead && record.collectedHead === boxStatusResult.head && boxStatusResult.clean
    if (collected) {
      try {
        await copyBoxTranscript(manager, record.instance, options, { force: true, fallback: "landed" })
      } catch (error) {
        summary.kept.push({
          instance: vm.id,
          task: record.task,
          reason: `${record.task}: box ${vm.id} transcript copy failed; kept (${(error as Error).message})`,
        })
        continue
      }
      await auth.api.deleteInstance(vm.id)
      await removeRecord(ctx, vm.id)
      manager.stopWatch(vm.id)
      manager.resetConnection(vm.id)
      summary.deleted.push(vm.id)
    } else {
      const reason = `${record.task}: box ${vm.id} has uncollected work; kept`
      summary.kept.push({ instance: vm.id, task: record.task, reason })
      const fact = `sweep-uncollected:${boxStatusResult.head}:${boxStatusResult.clean}`
      const told = record.told ?? []
      if (!told.includes(fact)) {
        await patchRecord(ctx, vm.id, (fresh) => {
          fresh.told = [...new Set([...(fresh.told ?? []), fact])]
        })
        await reportWorkerNews(ctx, record.orchestrator, {
          ...(record.session ? { worker: record.session } : {}),
          task: record.task,
          reason,
        })
        summary.reported.push(vm.id)
      }
    }
  }
  return summary
}

/** Sweep this installation's boxes once. Makes no Agent37 call when not logged in. */
export async function sweepBoxes(ctx: Plugin.Context, options: BoxOptions = {}): Promise<SweepSummary> {
  const manager = managerFor(ctx, options)
  const auth = await manager.auth()
  if (!auth) return { deleted: [], kept: [], reported: [] }
  return runSweep(ctx, manager, options, auth)
}

export async function closeBoxes(ctx: Plugin.Context): Promise<void> {
  await managers.get(ctx)?.close()
}

/** Keep tunnels, box watchers and the periodic sweep running while the plugin lives. */
export function serveBoxes(ctx: Plugin.Context, options: BoxOptions = {}): () => Promise<void> {
  const manager = managerFor(ctx, options)
  const stop = new AbortController()
  const loop = (async () => {
    // Let setup finish before touching integrations; callers can inspect setup synchronously.
    await pause(options.sleep, 50, stop.signal)
    let lastSweep = 0
    while (!stop.signal.aborted) {
      try {
        const auth = await manager.auth()
        if (auth && (await manager.renewLease())) {
          const now = nowOf(options)
          if (now - lastSweep >= (options.sweepMs ?? 60_000)) {
            lastSweep = now
            await runSweep(ctx, manager, options, auth).catch(() => {})
          }
          const records = await listBoxRecords(ctx)
          const seen = new Set<string>()
          for (const record of records) {
            if (!record.session || record.phase === "closing") continue
            seen.add(record.instance)
            manager.ensureWatch(record)
          }
          manager.stopUnseen(seen)
        }
      } catch {
        // Storage or integration may be unavailable during shutdown.
      }
      await pause(options.sleep, options.scanMs ?? 1000, stop.signal)
    }
  })().catch(() => {})
  return async () => {
    stop.abort()
    await loop
    await manager.close()
  }
}
