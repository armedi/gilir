import { afterEach, expect, test } from "bun:test"
import { execFile, spawn } from "node:child_process"
import { existsSync } from "node:fs"
import { chmod, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { promisify } from "node:util"
import { agent37, Agent37Error } from "../src/agent37.ts"
import { boxClient } from "../src/box-http.ts"
import { collectLogins, pushLogins } from "../src/box-logins.ts"
import type { BoxOptions } from "../src/boxes.ts"
import { closeBoxes, listBoxRecords, serveBoxes, startBoxWorker, sweepBoxes } from "../src/boxes.ts"
import { copyEnvFiles, localGit } from "../src/box-git.ts"
import { serveSubscriptions, subscribe } from "../src/subscription.ts"
import { workerBackend } from "../src/backend.ts"
import { startWorker } from "../src/worker.ts"
import type { GilirCommandResult, GilirRunner } from "../src/repo-settings.ts"

const execFileAsync = promisify(execFile)
const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

const SECRET = "sk_test_box_secret"

async function until(done: () => boolean | Promise<boolean>, ms = 5000) {
  const end = Date.now() + ms
  while (!(await done())) {
    if (Date.now() > end) throw new Error("timed out")
    await Bun.sleep(10)
  }
}

function memoryStorage() {
  const values = new Map<string, any>()
  const clone = (value: any) => (value === undefined ? undefined : JSON.parse(JSON.stringify(value)))
  return {
    values,
    get: async (key: string) => clone(values.get(key)),
    set: async (key: string, value: unknown) => void values.set(key, clone(value)),
    remove: async (key: string) => void values.delete(key),
    scan: async ({ prefix, after }: { prefix: string; after?: string }) => {
      const entries = [...values]
        .filter(([key]) => key.startsWith(prefix) && (after === undefined || key > after))
        .sort(([a], [b]) => (a < b ? -1 : 1))
        .map(([key, value]) => ({ key, value: clone(value) }))
      return { entries, next: undefined }
    },
  }
}

async function git(cwd: string, args: string[]): Promise<string> {
  const result = await execFileAsync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
  })
  return String(result.stdout)
}

async function repo() {
  const root = await mkdtemp(join(tmpdir(), "gilir-box-test-"))
  cleanups.push(() => rm(root, { recursive: true, force: true }))
  const main = join(root, "main")
  const worktree = join(root, "worktree")
  const boxWorktree = join(root, "box", "worktree")
  const home = join(root, "home")
  await mkdir(main)
  await mkdir(home)
  await mkdir(join(root, "box"), { recursive: true })
  await git(main, ["init", "-b", "main"])
  await git(main, ["config", "user.email", "test@example.com"])
  await git(main, ["config", "user.name", "Test User"])
  await writeFile(join(main, "README.md"), "initial\n")
  await git(main, ["add", "README.md"])
  await git(main, ["commit", "-m", "initial"])
  await git(main, ["worktree", "add", "-b", "gilir-1", worktree])
  return { root, main, worktree, boxWorktree, home }
}

function fakeRemote(worktree: string, boxWorktree: string, commands: string[]) {
  return async (command: string, _timeout: number, input?: Buffer): Promise<string> => {
    commands.push(command)
    if (command === "true" || command.includes("mount --bind") || command.includes("nohup")) return ""
    if (!command.includes("git") && !command.includes("tar") && !command.includes("GILIR_SETUP_") && !command.includes("__GILIR_PRESENT__")) return ""
    const translated = command.replaceAll(worktree, boxWorktree)
    return await new Promise<string>((resolve, reject) => {
      const child = spawn("sh", ["-c", translated], { env: process.env })
      let stdout = ""
      let stderr = ""
      child.stdout.on("data", (chunk) => (stdout += String(chunk)))
      child.stderr.on("data", (chunk) => (stderr += String(chunk)))
      child.on("error", reject)
      child.on("close", (code) => {
        if (code === 0) resolve(stdout)
        else reject(new Error(`fake ssh failed (${code}): ${stderr.trim()}`))
      })
      child.stdin.end(input)
    })
  }
}

async function gitSshScript(root: string, from: string, to: string): Promise<string> {
  const path = join(root, "fake-ssh.sh")
  const script =
    "#!/bin/sh\n" +
    `cmd="$2"\n` +
    `cmd=$(printf '%s' "$cmd" | sed 's|${from}|${to}|g')\n` +
    `exec sh -c "$cmd"\n`
  await writeFile(path, script, { mode: 0o700 })
  await chmod(path, 0o700)
  return path
}

function fakeAgent37(options: { capacity?: (body: any, count: number) => boolean; capacityError?: string; disk?: number; missingTemplate?: boolean } = {}) {
  const instances = new Map<string, any>()
  const createRequests: any[] = []
  const createBodies: any[] = []
  const deleted: string[] = []
  const requests: string[] = []
  let next = 0
  let templateStatus = "ready"
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const url = new URL(req.url)
      const path = url.pathname
      requests.push(`${req.method} ${path}`)
      if (req.headers.get("Authorization") !== `Bearer ${SECRET}`) {
        return Response.json({ error: { code: "invalid_api_key", message: SECRET } }, { status: 401 })
      }
      if (path === "/v1/ssh-keys" && req.method === "POST") {
        return Response.json({ id: "key_1", fingerprint: "SHA256:test" })
      }
      if (path.startsWith("/v1/templates/") && req.method === "GET") {
        if (options.missingTemplate) return Response.json({ error: { code: "not_found" } }, { status: 404 })
        return Response.json({
          status: templateStatus,
          revision: 1,
          ...(options.disk === undefined ? {} : { disk: options.disk }),
        })
      }
      if (path === "/v1/instances" && req.method === "POST") {
        const body = await req.json() as any
        createBodies.push(body)
        createRequests.push({
          body,
          idempotency: req.headers.get("Idempotency-Key"),
        })
        if (options.capacity?.(body, createBodies.length)) {
          return Response.json({ error: { code: options.capacityError ?? "no_capacity", message: SECRET } }, { status: 503 })
        }
        const id = `vm${++next}`
        const instance = {
          id,
          status: "running",
          name: body.name,
          metadata: body.metadata,
          mount_path: "/root",
          resources: body.resources,
          auto_sleep: body.auto_sleep,
        }
        instances.set(id, instance)
        return Response.json(instance)
      }
      if (path === "/v1/instances" && req.method === "GET") {
        return Response.json({ data: [...instances.values()] })
      }
      if (path.startsWith("/v1/instances/") && req.method === "GET") {
        const id = path.split("/").pop()!
        const instance = instances.get(id)
        if (!instance) return Response.json({ error: { code: "not_found" } }, { status: 404 })
        return Response.json(instance)
      }
      if (path.startsWith("/v1/instances/") && req.method === "DELETE") {
        const id = path.split("/").pop()!
        deleted.push(id)
        instances.delete(id)
        return Response.json({ id, deleted: true })
      }
      return Response.json({ error: { code: "not_found" } }, { status: 404 })
    },
  })
  cleanups.push(() => server.stop(true))
  return {
    base: `${server.url}v1`,
    instances,
    createRequests,
    createBodies,
    deleted,
    requests,
    setTemplateStatus: (status: string) => { templateStatus = status },
  }
}

function fakeBoxOpenCode() {
  const sessions = new Map<string, any>()
  const active = new Set<string>()
  const messages = new Map<string, any[]>()
  const forms: any[] = []
  const permissions: any[] = []
  const credentials: any[] = []
  const catalog = {
    models: [{ providerID: "openai", id: "gpt-test" }],
    default: { providerID: "openai", id: "gpt-test" } as any,
  }
  const prompts: Array<{ sessionID: string; text: string }> = []
  const replies = { form: [] as any[], cancel: [] as any[], permission: [] as any[], interrupt: [] as any[] }
  const streams = new Set<ReadableStreamDefaultController<Uint8Array>>()
  const exportFailures = new Set<string>()
  let next = 0
  let clock = 100
  const tick = () => ++clock
  let lastAuth = ""

  const json = (value: unknown, status = 200) =>
    Response.json(value, { status, headers: { "content-type": "application/json" } })

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(req) {
      const url = new URL(req.url)
      const path = url.pathname
      const auth = req.headers.get("Authorization") ?? ""
      lastAuth = auth
      if (!auth.startsWith("Basic ")) return json({ error: { message: "unauthorized" } }, 401)
      const decoded = Buffer.from(auth.slice(6), "base64").toString()
      if (!decoded.startsWith("opencode:") || decoded.length <= "opencode:".length) {
        return json({ error: { message: "unauthorized" } }, 401)
      }
      if (path === "/api/event" && req.method === "GET") {
        const stream = new ReadableStream<Uint8Array>({
          start(controller) {
            streams.add(controller)
            req.signal.addEventListener("abort", () => {
              streams.delete(controller)
              try {
                controller.close()
              } catch {
                // already closed
              }
            }, { once: true })
          },
        })
        return new Response(stream, { headers: { "content-type": "text/event-stream" } })
      }
      if (path === "/api/location" && req.method === "GET") {
        return json({ data: { directory: url.searchParams.get("location[directory]"), project: { id: "proj_box" } } })
      }
      if (path === "/api/model" && req.method === "GET") return json({ data: catalog.models })
      if (path === "/api/model/default" && req.method === "GET") return json({ data: catalog.default })
      if (path === "/api/credential" && req.method === "POST") {
        const body = await req.json() as any
        credentials.push(body)
        return json({ data: { id: body.id } })
      }
      if (path === "/api/session" && req.method === "POST") {
        const body = await req.json() as any
        const id = `ses_box_${++next}`
        const busy = tick()
        const parent = body.parentID ? sessions.get(body.parentID) : undefined
        const info = {
          id,
          ...(body.parentID ? { parentID: body.parentID } : {}),
          projectID: "proj_box",
          title: body.title,
          model: body.model,
          location: parent?.location ?? body.location,
          metadata: body.metadata ?? parent?.metadata,
          permissions: body.permissions,
          time: { created: busy, updated: busy, busy, idle: busy - 1 },
        }
        sessions.set(id, info)
        active.add(id)
        messages.set(id, [])
        return json({ data: info })
      }
      if (path === "/api/session" && req.method === "GET") {
        const parentID = url.searchParams.get("parentID")
        const directory = url.searchParams.get("directory")
        let list = [...sessions.values()]
        if (parentID !== null) list = list.filter((session) => session.parentID === parentID)
        if (directory !== null) list = list.filter((session) => session.location?.directory === directory)
        const limitText = url.searchParams.get("limit")
        const limit = limitText === null ? 50 : Math.max(1, Number(limitText) || 50)
        const cursor = url.searchParams.get("cursor")
        const offset = cursor === null ? 0 : Number(cursor) || 0
        const page = list.slice(offset, offset + limit)
        const nextOffset = offset + page.length
        return json({ data: page, cursor: nextOffset < list.length ? { next: String(nextOffset) } : {} })
      }
      const exportMatch = /^\/api\/experimental\/session\/([^/]+)\/export$/.exec(path)
      if (exportMatch && req.method === "GET") {
        const exportID = decodeURIComponent(exportMatch[1])
        if (exportFailures.has(exportID)) return json({ error: { message: "export failed" } }, 500)
        const info = sessions.get(exportID)
        if (!info) return json({ error: { type: "SessionNotFoundError", message: "not found" } }, 404)
        return json({ data: { info, messages: messages.get(exportID) ?? [] } })
      }
      if (path === "/api/session/active" && req.method === "GET") {
        return json({ data: Object.fromEntries([...active].map((id) => [id, { type: "running" }])) })
      }
      if (path === "/api/form" && req.method === "GET") {
        return json({ location: { directory: url.searchParams.get("location[directory]") }, data: forms })
      }
      if (path === "/api/permission/request" && req.method === "GET") {
        return json({ location: { directory: url.searchParams.get("location[directory]") }, data: permissions })
      }
      const sessionMatch = /^\/api\/session\/([^/]+)(?:\/(.*))?$/.exec(path)
      if (sessionMatch) {
        const sessionID = decodeURIComponent(sessionMatch[1])
        const rest = sessionMatch[2] ?? ""
        const info = sessions.get(sessionID)
        if (rest === "" && req.method === "GET") {
          if (!info) return json({ error: { type: "SessionNotFoundError", message: "not found" } }, 404)
          return json({ data: info })
        }
        if (!info) return json({ error: { type: "SessionNotFoundError", message: "not found" } }, 404)
        if (rest === "prompt" && req.method === "POST") {
          const body = await req.json() as any
          prompts.push({ sessionID, text: body.text })
          info.time.busy = tick()
          info.time.updated = info.time.busy
          info.outcome = undefined
          active.add(sessionID)
          return json({ data: { id: `msg_${prompts.length}` } })
        }
        if (rest === "interrupt" && req.method === "POST") {
          replies.interrupt.push({ sessionID })
          active.delete(sessionID)
          info.time.idle = tick()
          info.outcome = "interrupted"
          return json({ data: { interrupted: true } })
        }
        if (rest === "message" && req.method === "GET") {
          return json({ data: messages.get(sessionID) ?? [], cursor: {} })
        }
        const formReply = /^form\/([^/]+)\/reply$/.exec(rest)
        if (formReply && req.method === "POST") {
          const body = await req.json() as any
          replies.form.push({ sessionID, formID: decodeURIComponent(formReply[1]), ...body })
          const index = forms.findIndex((form) => form.id === decodeURIComponent(formReply[1]))
          if (index >= 0) forms.splice(index, 1)
          return new Response(null, { status: 204 })
        }
        const formCancel = /^form\/([^/]+)$/.exec(rest)
        if (formCancel && req.method === "DELETE") {
          replies.cancel.push({
            sessionID,
            formID: decodeURIComponent(formCancel[1]),
            message: url.searchParams.get("message"),
          })
          const index = forms.findIndex((form) => form.id === decodeURIComponent(formCancel[1]))
          if (index >= 0) forms.splice(index, 1)
          return new Response(null, { status: 204 })
        }
        const permissionReply = /^permission\/([^/]+)\/reply$/.exec(rest)
        if (permissionReply && req.method === "POST") {
          const body = await req.json() as any
          replies.permission.push({ sessionID, requestID: decodeURIComponent(permissionReply[1]), ...body })
          const index = permissions.findIndex((request) => request.id === decodeURIComponent(permissionReply[1]))
          if (index >= 0) permissions.splice(index, 1)
          return new Response(null, { status: 204 })
        }
      }
      return json({ error: { message: `unknown ${req.method} ${path}` } }, 404)
    },
  })
  cleanups.push(() => {
    for (const stream of streams) {
      try {
        stream.close()
      } catch {
        // already closed
      }
    }
    server.stop(true)
  })
  return {
    port: server.port!,
    sessions,
    active,
    messages,
    forms,
    permissions,
    credentials,
    catalog,
    prompts,
    replies,
    exportFailures,
    lastAuth: () => lastAuth,
    streamCount: () => streams.size,
    addChild(parentID: string, id?: string, overrides: Record<string, any> = {}) {
      const parent = sessions.get(parentID)
      if (!parent) throw new Error(`No parent session ${parentID}`)
      const childID = id ?? `ses_box_${++next}`
      const now = tick()
      sessions.set(childID, {
        id: childID,
        parentID,
        projectID: parent.projectID,
        title: `Subagent ${childID}`,
        location: parent.location,
        metadata: parent.metadata,
        time: { created: now, updated: now, idle: now },
        ...overrides,
      })
      messages.set(childID, [])
      return childID
    },
    finish(sessionID: string, outcome: "succeeded" | "failed" | "interrupted", options: { text?: string; error?: any } = {}) {
      const info = sessions.get(sessionID)!
      active.delete(sessionID)
      info.time.idle = tick()
      info.time.updated = info.time.idle
      info.outcome = outcome
      const message: any = {
        type: "assistant",
        time: { created: info.time.idle },
        content: options.text ? [{ type: "text", text: options.text }] : [],
      }
      if (options.error !== undefined) message.error = options.error
      messages.set(sessionID, [...(messages.get(sessionID) ?? []), message])
    },
    crash(sessionID: string, keepOutcome = false) {
      const info = sessions.get(sessionID)!
      active.delete(sessionID)
      info.time.busy = tick()
      delete info.time.idle
      if (!keepOutcome) info.outcome = undefined
    },
    emit(type: string) {
      const bytes = new TextEncoder().encode(`data: ${JSON.stringify({ type })}\n\n`)
      for (const stream of streams) {
        try {
          stream.enqueue(bytes)
        } catch {
          // closed
        }
      }
    },
  }
}

function fakeOrchestrator(password = "orchpass") {
  const sessions = new Map<string, any>()
  const messages = new Map<string, any[]>()
  const imports: any[] = []
  const deletes: string[] = []
  const calls: string[] = []
  let failImports = false
  const json = (value: unknown, status = 200) => Response.json(value, { status })
  const projectFor = (directory: string | undefined): string => {
    if (!directory) return "proj_default"
    try {
      const proc = Bun.spawnSync(["git", "-C", directory, "rev-parse", "--path-format=absolute", "--git-common-dir"], {
        stdout: "pipe",
        stderr: "ignore",
      })
      if (proc.exitCode === 0) {
        const common = proc.stdout.toString().trim()
        if (common) return `proj_${Buffer.from(common).toString("base64url")}`
      }
    } catch {
      // Fall through to the default project.
    }
    return "proj_default"
  }
  const removeTree = (id: string) => {
    const children = [...sessions.values()].filter((session) => session.parentID === id).map((session) => session.id)
    for (const child of children) removeTree(child)
    sessions.delete(id)
    messages.delete(id)
  }
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const url = new URL(req.url)
      const path = url.pathname
      calls.push(`${req.method} ${path}`)
      const auth = req.headers.get("Authorization") ?? ""
      const expected = "Basic " + Buffer.from(`opencode:${password}`).toString("base64")
      if (auth !== expected) return json({ error: { message: "unauthorized" } }, 401)
      if (path === "/api/experimental/session/import" && req.method === "POST") {
        if (failImports) return json({ error: { message: "import failed" } }, 500)
        const body = await req.json() as any
        imports.push(body)
        const info = body?.info
        if (!info || typeof info.id !== "string") return json({ error: { message: "invalid session" } }, 400)
        if (sessions.has(info.id)) return json({ error: { type: "ConflictError", message: "session exists" } }, 409)
        if (info.parentID && !sessions.has(info.parentID)) {
          return json({ error: { type: "SessionNotFoundError", message: "parent missing" } }, 404)
        }
        const directory = body?.location?.directory
        if (typeof directory !== "string" || !existsSync(directory)) {
          return json({ error: { type: "LocationNotFoundError", message: "location missing" } }, 404)
        }
        const saved = {
          ...info,
          projectID: projectFor(directory),
          location: { directory },
          time: info.time ?? { created: Date.now(), updated: Date.now() },
        }
        sessions.set(saved.id, saved)
        messages.set(saved.id, Array.isArray(body.messages) ? body.messages : [])
        return json({ data: saved })
      }
      const sessionMatch = /^\/api\/session\/([^/]+)$/.exec(path)
      if (sessionMatch && req.method === "DELETE") {
        const id = decodeURIComponent(sessionMatch[1])
        deletes.push(id)
        if (!sessions.has(id)) return json({ error: { type: "SessionNotFoundError", message: "not found" } }, 404)
        removeTree(id)
        return new Response(null, { status: 204 })
      }
      if (sessionMatch && req.method === "GET") {
        const id = decodeURIComponent(sessionMatch[1])
        const info = sessions.get(id)
        if (!info) return json({ error: { type: "SessionNotFoundError", message: "not found" } }, 404)
        return json({ data: info })
      }
      return json({ error: { message: `unknown ${req.method} ${path}` } }, 404)
    },
  })
  cleanups.push(() => server.stop(true))
  return {
    url: `http://127.0.0.1:${server.port}`,
    password,
    sessions,
    messages,
    imports,
    deletes,
    calls,
    setFailImports(value: boolean) {
      failImports = value
    },
    createLocal(id: string, directory: string, overrides: Record<string, any> = {}) {
      const info = {
        id,
        projectID: projectFor(directory),
        title: `Local ${id}`,
        location: { directory },
        metadata: { gilirRun: { orchestrator: "ses_o", task: "GILIR-LOCAL" } },
        time: { created: 1, updated: 1 },
        ...overrides,
      }
      sessions.set(id, info)
      messages.set(id, [])
      return info
    },
  }
}

function fakeGilir() {
  const statuses = new Map<string, string>()
  const details = new Map<string, { comments?: any[]; activity?: any[] }>()
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(req) {
      const url = new URL(req.url)
      if (url.pathname === "/api/v1/rpc" && req.method === "POST") {
        const body = await req.json() as any
        if (body.command === "task.show") {
          const id = String(body.args?.id)
          const status = statuses.get(id) ?? "in-progress"
          const extra = details.get(id) ?? {}
          return Response.json({ result: { task: { id, status }, ...extra } })
        }
        return Response.json({ result: {} })
      }
      if (url.pathname === "/api/v1/health") return Response.json({ ok: true })
      return new Response(null, { status: 404 })
    },
  })
  cleanups.push(() => server.stop(true))
  return {
    url: `http://127.0.0.1:${server.port}`,
    statuses,
    details,
    setTask(id: string, status: string, detail: { comments?: any[]; activity?: any[] } = {}) {
      statuses.set(id, status)
      details.set(id, detail)
    },
  }
}

function fakeContext(
  storage: ReturnType<typeof memoryStorage>,
  options: { agent37?: boolean; openai?: boolean; checkout: string },
) {
  let agent37Login = options.agent37 ?? true
  let openai = options.openai ?? true
  const openaiLogin = {
    type: "oauth",
    methodID: "method_1",
    access: "access_token_1",
    refresh: "refresh_secret_must_not_reach_box",
    expires: Date.now() + 1_000_000,
    metadata: { accountID: "acct_1" },
  }
  /** Further logins by integration ID. An Error stands for a login that cannot be renewed. */
  const logins: Record<string, any> = {}
  /** Integrations listed as they are, such as signed-out ones. */
  const integrations: any[] = []
  const localModels: any[] = []
  const localDefault: { data: any } = { data: { providerID: "openai", id: "gpt-test" } }
  const created: any[] = []
  const prompts: any[] = []
  const removedWorktrees: any[] = []
  const ctx: any = {
    storage,
    options: {},
    location: { directory: options.checkout, project: { id: "proj_1" } },
    model: { default: async () => localDefault, list: async () => ({ data: localModels }) },
    integration: {
      list: async () => ({
        data: [
          ...(agent37Login ? [{ id: "agent37", name: "Agent37", connections: [{ id: 1 }] }] : []),
          ...(openai ? [{ id: "openai", name: "OpenAI", connections: [{ id: 2 }] }] : []),
          ...Object.keys(logins).map((id) => ({ id, name: `Name of ${id}`, connections: [{ id }] })),
          ...integrations,
          { id: "unused", name: "Unused", connections: [] },
        ],
      }),
      connection: {
        active: async (id: string) => {
          if (id === "agent37") return agent37Login ? { id: 1 } : undefined
          if (id === "openai") return openai ? { id: 2 } : undefined
          return id in logins ? { id } : undefined
        },
        resolve: async (connection: any) => {
          if (connection.id === 1) return { type: "key", key: SECRET }
          if (connection.id === 2) return openaiLogin
          if (logins[connection.id] instanceof Error) throw logins[connection.id]
          return logins[connection.id]
        },
      },
    },
    session: {
      create: async (body: any) => {
        created.push(body)
        return { id: `ses_local_${created.length}` }
      },
      prompt: async (body: any) => {
        prompts.push(body)
        return { id: "msg" }
      },
      remove: async () => {},
      wait: async () => {},
      get: async () => {
        throw Object.assign(new Error("Session not found"), { _tag: "SessionNotFoundError" })
      },
    },
    worktree: {
      remove: async (input: any) => {
        removedWorktrees.push(input)
      },
    },
    event: {
      subscribe: async function* ({ signal }: { signal: AbortSignal }) {
        await new Promise<void>((resolve) => {
          if (signal.aborted) resolve()
          else signal.addEventListener("abort", () => resolve(), { once: true })
        })
      },
    },
  }
  return {
    ctx,
    openaiLogin,
    logins,
    integrations,
    localModels,
    localDefault,
    created,
    prompts,
    removedWorktrees,
    setAgent37: (value: boolean) => { agent37Login = value },
    setOpenAI: (value: boolean) => { openai = value },
  }
}

function fakeGilirRunner(settings: Record<string, unknown> = {}) {
  const calls: string[][] = []
  const run: GilirRunner = async (args): Promise<GilirCommandResult> => {
    calls.push([...args])
    if (args[0] === "show") {
      return { code: 0, stdout: JSON.stringify({ task: { repo_id: 7 } }), stderr: "" }
    }
    if (args[0] === "repo" && args[1] === "settings") {
      return { code: 0, stdout: JSON.stringify({ repo_id: 7, env_files: [], ...settings }), stderr: "" }
    }
    return { code: 1, stdout: "", stderr: "unknown command" }
  }
  return { run, calls }
}

async function setup(options: {
  capacity?: (body: any, count: number) => boolean
  capacityError?: string
  disk?: number
  missingTemplate?: boolean
  settings?: Record<string, unknown>
  gilir?: GilirRunner
  setupTimeoutMs?: number
} = {}) {
  const r = await repo()
  const store = memoryStorage()
  const context = fakeContext(store, { checkout: r.main })
  const agent = fakeAgent37(options)
  const box = fakeBoxOpenCode()
  const gilir = fakeGilir()
  const settingsRunner = fakeGilirRunner(options.settings)
  const orch = fakeOrchestrator()
  const stateHome = join(r.root, "state")
  await mkdir(join(stateHome, "opencode"), { recursive: true })
  await writeFile(
    join(stateHome, "opencode", "service.json"),
    JSON.stringify({ url: orch.url, password: orch.password }),
  )
  const script = await gitSshScript(r.root, r.worktree, r.boxWorktree)
  const commands: string[] = []
  const inputs = new Map<string, string>()
  const runRemote = fakeRemote(r.worktree, r.boxWorktree, commands)
  const remote: typeof runRemote = (command, timeout, input) => {
    if (input) inputs.set(command, input.toString())
    return runRemote(command, timeout, input)
  }
  const boxOptions: BoxOptions = {
    agent37Api: agent37(SECRET, agent.base),
    key: SECRET,
    identity: { path: join(r.root, "fake-key"), publicKey: "ssh-ed25519 AAAATEST" },
    openTunnel: async () => ({
      port: box.port,
      close() {},
      exited: new Promise<void>(() => {}),
    }),
    ssh: () => remote,
    gitSshCommand: () => `'${script}'`,
    env: { ...process.env, HOME: r.home, XDG_STATE_HOME: stateHome, XDG_DATA_HOME: join(r.root, "data") },
    gilir: options.gilir ?? settingsRunner.run,
    gilirUrl: gilir.url,
    ...(options.setupTimeoutMs === undefined ? {} : { setupTimeoutMs: options.setupTimeoutMs }),
    pollMs: 0,
    watchMs: 20,
    stoppedMs: 25,
    stoppedRecheckMs: 0,
    credentialCheckMs: 60_000,
    sweepMs: 60_000,
    scanMs: 20,
  }
  const worker = {
    task: "GILIR-1",
    title: "Test box task",
    worktree: r.worktree,
    brief: "Implement this in the current worktree and commit.",
    checkout: r.main,
  }
  const backend = (session: string, overrides: Partial<BoxOptions> = {}) =>
    workerBackend(context.ctx, session, { ...boxOptions, ...overrides })
  cleanups.push(() => closeBoxes(context.ctx))
  return { ...r, store, context, agent, box, gilir, settingsRunner, orch, stateHome, commands, inputs, boxOptions, worker, backend }
}

test("a box worker goes from create to delete with the expected shape, credential and git transfer", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(session).toBe("ses_box_1")

  expect(f.agent.createRequests).toHaveLength(1)
  const create = f.agent.createRequests[0]
  expect(create.idempotency).toBeTruthy()
  expect(create.body).toMatchObject({
    template: "gilir-box",
    type: "vm",
    resources: { cpu: 4, memory: 8, disk: 20 },
    auto_sleep: false,
    metadata: { gilir: "box", task: "GILIR-1" },
  })
  expect(create.body.metadata.installation).toBeTruthy()

  expect(f.box.credentials).toHaveLength(1)
  const credential = f.box.credentials[0]
  expect(credential).toMatchObject({
    integrationID: "openai",
    activate: true,
    label: "gilir",
    value: {
      type: "oauth",
      methodID: "method_1",
      access: "access_token_1",
      refresh: "held-by-gilir",
      expires: 0,
      metadata: { accountID: "acct_1" },
    },
  })
  expect(credential.id).toStartWith("cred_")
  expect(JSON.stringify(credential)).not.toContain("refresh_secret_must_not_reach_box")

  expect(f.box.sessions.get(session).metadata).toEqual({ gilirRun: { orchestrator: "ses_o", task: "GILIR-1" } })
  expect(f.box.sessions.get(session).permissions).toEqual([{ action: "*", resource: "*", effect: "allow" }])
  expect(f.box.prompts[0]).toEqual({ sessionID: session, text: f.worker.brief })
  expect(f.box.lastAuth()).toStartWith("Basic ")

  const records = await listBoxRecords(f.context.ctx)
  expect(records).toHaveLength(1)
  expect(records[0]).toMatchObject({
    instance: "vm1",
    task: "GILIR-1",
    session,
    worktree: f.worktree,
    phase: "running",
  })
  const stored = JSON.stringify([...f.store.values])
  expect(stored).not.toContain(SECRET)
  expect(stored).not.toContain("refresh_secret_must_not_reach_box")
  expect(stored).not.toContain("access_token_1")

  expect((await f.backend(session).status()).state).toBe("running")

  f.box.finish(session, "succeeded", { text: "Implemented and tested." })
  const status = await f.backend(session).status()
  expect(status.state).toBe("finished")
  expect(status.lastAssistantText).toBe("Implemented and tested.")

  await writeFile(join(f.boxWorktree, "work.txt"), "hello\n")
  await git(f.boxWorktree, ["add", "work.txt"])
  await git(f.boxWorktree, ["commit", "-m", "work"])
  const boxHead = (await git(f.boxWorktree, ["rev-parse", "HEAD"])).trim()
  const collected = await f.backend(session).collect()
  expect(collected.clean).toBe(true)
  expect(collected.head).toBe(boxHead)
  expect((await git(f.worktree, ["rev-parse", "HEAD"])).trim()).toBe(boxHead)
  expect(await Bun.file(join(f.worktree, "work.txt")).text()).toBe("hello\n")

  await git(f.main, ["merge", "--no-ff", "gilir-1", "-m", "land"])
  await f.backend(session).close()
  expect(f.agent.deleted).toEqual(["vm1"])
  expect(f.context.removedWorktrees).toEqual([{ projectID: "proj_1", directory: f.worktree, force: false }])
  expect(await listBoxRecords(f.context.ctx)).toEqual([])
})

test("every active login reaches the box in a usable form, except Agent37's and refresh tokens", async () => {
  const f = await setup()
  Object.assign(f.context.logins, {
    commandcode: { type: "key", key: "cmd_key", metadata: { team: "a" } },
    mcp_linear: { type: "oauth", methodID: "mcp_linear", access: "mcp_access", refresh: "mcp_refresh_secret", expires: 5 },
    "github-copilot": { type: "oauth", methodID: "device", access: "session", refresh: "copilot_token", expires: 0 },
    "same-token": { type: "oauth", methodID: "device", access: "one_token", refresh: "one_token", expires: 0 },
    "azure-cli": { type: "external", methodID: "azure-cli" },
    "signed-out": { type: "oauth", methodID: "m", access: "", refresh: "", expires: 0, metadata: { rejected: true } },
    broken: new Error("invalid_grant broken_refresh_secret"),
  })
  await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  const sent = Object.fromEntries(f.box.credentials.map((item) => [item.integrationID, item.value]))
  expect(Object.keys(sent).sort()).toEqual(["commandcode", "github-copilot", "mcp_linear", "openai", "same-token"])
  expect(sent.commandcode).toEqual({ type: "key", key: "cmd_key", metadata: { team: "a" } })
  expect(sent.mcp_linear).toMatchObject({ access: "mcp_access", refresh: "held-by-gilir", expires: 0 })
  expect(sent["github-copilot"].refresh).toBe("copilot_token")
  expect(sent["same-token"].refresh).toBe("one_token")
  expect(JSON.stringify(f.box.credentials)).not.toContain("refresh_secret")
  expect(JSON.stringify(f.box.credentials)).not.toContain(SECRET)
  const brief = f.box.prompts[0].text
  for (const name of ["azure-cli", "signed-out", "broken"]) expect(brief).toContain(`Name of ${name} (`)
  expect(brief).not.toContain("broken_refresh_secret")
  expect(JSON.stringify([...f.store.values])).not.toContain("cmd_key")
})

test("a box worker runs this machine's default model with a key login and no OpenAI login", async () => {
  const f = await setup()
  f.context.setOpenAI(false)
  f.context.logins.commandcode = { type: "key", key: "cmd_key" }
  f.context.localDefault.data = { providerID: "commandcode", id: "deepseek/flash" }
  f.box.catalog.models.push({ providerID: "commandcode", id: "deepseek/flash" })
  // The template still has an older default.
  const stale = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(f.box.sessions.get(stale).model).toEqual({ providerID: "commandcode", id: "deepseek/flash" })
  // With the same default, the box's config decides, which keeps its variant.
  f.box.catalog.default = { providerID: "commandcode", id: "deepseek/flash" }
  const same = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(f.box.sessions.get(same).model).toBeUndefined()
})

test("a shared sign-in is pushed once, under its identity, and recovers every provider that uses it", async () => {
  const f = await setup()
  const shared = (id: string) => ({
    id,
    name: id,
    methods: [{ id: "identity:corp", type: "oauth", label: "Sign in with Corp SSO" }],
    connections: [{ type: "credential", id: "corp_login", method: "oauth", experimental: { identity: "Corp SSO" } }],
  })
  f.context.integrations.push(shared("gateway"), shared("mcp_wiki"))
  const login = { type: "oauth", methodID: "oidc", access: "corp_1", refresh: "corp_refresh_secret", expires: 0 }
  // Resolved by connection ID; the integration list must not show it a second time.
  Object.defineProperty(f.context.logins, "corp_login", { value: login, enumerable: false })
  const { logins } = await collectLogins(f.context.ctx)
  const corp = logins.filter(({ integrationID }) => integrationID !== "openai")
  expect(corp.map(({ integrationID, usedBy }) => [integrationID, usedBy])).toEqual([
    ["identity:corp", ["gateway", "mcp_wiki"]],
  ])
  const sent: any[] = []
  const client: any = { createCredential: async (body: any) => { sent.push(body) } }
  expect(await pushLogins(client, corp)).toEqual(["gateway", "mcp_wiki"])
  expect(sent).toHaveLength(1)
  expect(sent[0]).toMatchObject({ integrationID: "identity:corp", value: { access: "corp_1", refresh: "held-by-gilir" } })
})

test("a signed-out provider stops before a box is created, unless its model works without a login", async () => {
  const f = await setup()
  f.context.integrations.push({ id: "zen", name: "Zen", methods: [], connections: [] })
  const worker = { ...f.worker, model: "zen/free" }
  await expect(startBoxWorker(f.context.ctx, "ses_o", worker, f.boxOptions)).rejects.toThrow("Zen is not signed in")
  expect(f.agent.createRequests).toHaveLength(0)
  const model = { providerID: "zen", id: "free" }
  f.context.localModels.push(model)
  f.box.catalog.models.push(model)
  await startBoxWorker(f.context.ctx, "ses_o", worker, f.boxOptions)
  expect(f.agent.createRequests).toHaveLength(1)
})

test("a model the box never offers fails the start and deletes the box", async () => {
  const f = await setup()
  await expect(
    startBoxWorker(f.context.ctx, "ses_o", { ...f.worker, model: "nowhere/model" }, { ...f.boxOptions, modelTimeoutMs: 20 }),
  ).rejects.toThrow("nowhere/model is not available on the box")
  expect(f.agent.deleted).toEqual(["vm1"])
  expect(f.box.prompts).toHaveLength(0)
})

test("Claude Agent needs its box token, which reaches only the server's private environment file", async () => {
  const f = await setup()
  f.context.logins["claude-agent"] = { type: "external", methodID: "claude-login" }
  f.box.catalog.models.push({ providerID: "claude-agent", id: "opus" })
  const worker = { ...f.worker, model: "claude-agent/opus" }
  await expect(startBoxWorker(f.context.ctx, "ses_o", worker, f.boxOptions)).rejects.toThrow("claude setup-token")
  expect(f.agent.createRequests).toHaveLength(0)

  f.context.logins["gilir-claude-agent"] = { type: "key", key: "claude_box_token" }
  await startBoxWorker(f.context.ctx, "ses_o", worker, f.boxOptions)
  expect(f.box.credentials.map((item) => item.integrationID).sort()).toEqual(["claude-agent", "openai"])
  expect([...f.inputs.values()]).toContain("export CLAUDE_CODE_OAUTH_TOKEN='claude_box_token'\n")
  expect(f.commands.join("\n")).not.toContain("claude_box_token")
  expect(JSON.stringify([...f.store.values])).not.toContain("claude_box_token")
})

test("an Antigravity model, named or this machine's default, stops before a box is created", async () => {
  const f = await setup()
  const named = { ...f.worker, model: "acp-agy/gemini-4-neon#high" }
  await expect(startBoxWorker(f.context.ctx, "ses_o", named, f.boxOptions)).rejects.toThrow("--local")
  f.context.localDefault.data = { providerID: "acp-agy", id: "gemini-4-neon" }
  await expect(startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)).rejects.toThrow("--local")
  expect(f.agent.createRequests).toHaveLength(0)
})

test("a slow first prompt outlasts the limit for other requests", async () => {
  const slow = ((_url: string, init: RequestInit) =>
    new Promise<Response>((resolve, reject) => {
      init.signal?.addEventListener("abort", () => reject(new Error("timed out")))
      setTimeout(() => resolve(Response.json({ data: {} })), 100)
    })) as unknown as typeof fetch
  const client = boxClient(1, "pw", { fetch: slow, timeoutMs: 10 })
  await expect(client.location("/w")).rejects.toThrow("timed out")
  await client.prompt("ses_a", "hi")
})

test("a login is pushed again once it was due for renewal, and only that login", async () => {
  const f = await setup()
  f.context.logins.commandcode = { type: "key", key: "cmd_key" }
  f.context.openaiLogin.expires = Date.now() + 1000
  await startBoxWorker(f.context.ctx, "ses_o", f.worker, {
    ...f.boxOptions, credentialCheckMs: 3_600_000, renewalRetryMs: 20,
  })
  expect(f.box.credentials).toHaveLength(2)
  f.context.openaiLogin.access = "access_token_renewed"
  f.context.openaiLogin.expires = Date.now() + 3_600_000
  await until(() => f.box.credentials.length === 3)
  await Bun.sleep(100)
  expect(f.box.credentials).toHaveLength(3)
  expect(f.box.credentials[2]).toMatchObject({ integrationID: "openai", value: { access: "access_token_renewed" } })
})

test("close deletes a box whose work was squashed into the named target", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  await Bun.write(join(f.boxWorktree, "work.txt"), "hello\n")
  await git(f.boxWorktree, ["add", "work.txt"])
  await git(f.boxWorktree, ["commit", "-m", "work"])
  await f.backend(session).collect()
  await git(f.main, ["merge", "--squash", "gilir-1"])
  await git(f.main, ["commit", "-m", "squash"])
  await expect(f.backend(session).close()).rejects.toThrow(/unmerged/)
  expect(f.agent.deleted).toEqual([])
  const target = (await git(f.main, ["branch", "--show-current"])).trim()
  await f.backend(session).close({ target })
  expect(f.agent.deleted).toEqual(["vm1"])
})

test("questions and permissions are answered through the box API", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.forms.push({ id: "form_1", sessionID: session, title: "Pick one", fields: [{ key: "choice" }] })
  f.box.permissions.push({ id: "perm_1", sessionID: session, action: "bash", resources: ["npm test"] })
  const status = await f.backend(session).status()
  expect(status.state).toBe("asking")
  expect(status.questions.map((item) => item.id)).toEqual(["form_1"])
  expect(status.permissions.map((item) => item.id)).toEqual(["perm_1"])

  await f.backend(session).message({ type: "answer", form: "form_1", answer: { choice: "yes" } })
  expect(f.box.replies.form).toEqual([{ sessionID: session, formID: "form_1", answer: { choice: "yes" } }])
  await f.backend(session).message({
    type: "permission",
    request: "perm_1",
    decision: "always",
    message: "allowed",
  })
  expect(f.box.replies.permission).toEqual([
    { sessionID: session, requestID: "perm_1", decision: "always", message: "allowed" },
  ])
  expect((await f.backend(session).status()).state).toBe("running")
})

test("a failed session reports its error", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.finish(session, "failed", { text: "Trying", error: { type: "ProviderError", message: "provider exploded" } })
  const status = await f.backend(session).status()
  expect(status.state).toBe("failed")
  expect(status.error).toBe("ProviderError: provider exploded")
})

test("a crashed box server is stopped and a prompt continues the same session", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.crash(session)
  const first = await f.backend(session).status()
  expect(first.state).toBe("stopped")
  await f.backend(session).message({ type: "prompt", text: "Please go on." })
  expect(f.box.prompts.at(-1)).toEqual({ sessionID: session, text: "Please go on." })
  expect((await f.backend(session).status()).state).toBe("running")
  expect(f.box.sessions.has(session)).toBe(true)
})

test("a crashed resumed box keeps the old outcome but reports stopped, not finished", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.finish(session, "succeeded", { text: "first run" })
  expect((await f.backend(session).status()).state).toBe("finished")
  // A new execution starts and crashes while OpenCode still retains the old outcome.
  f.box.crash(session, true)
  expect((await f.backend(session).status()).state).toBe("stopped")
})

test("a failed login only prompts to continue after a new credential is pushed", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, { ...f.boxOptions, credentialCheckMs: 3_600_000 })
  f.box.finish(session, "failed", { error: { type: "AuthError", message: "401 Unauthorized" } })
  await Bun.sleep(100)
  expect(f.box.prompts).toHaveLength(1)
  expect(f.box.credentials).toHaveLength(1)

  f.context.openaiLogin.access = "access_token_after_failure"
  await until(() => f.box.prompts.length === 2)
  expect(f.box.credentials).toHaveLength(2)
  expect(f.box.prompts[1].text).toContain("login was refreshed")
  await Bun.sleep(100)
  expect(f.box.prompts).toHaveLength(2)
})

test("a token replaced mid-run is pushed as a new credential without deleting the old one", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, { ...f.boxOptions, credentialCheckMs: 0 })
  expect(f.box.credentials).toHaveLength(1)
  const firstID = f.box.credentials[0].id
  f.context.openaiLogin.access = "access_token_2"
  await until(() => f.box.credentials.some((credential) => credential.value.access === "access_token_2"))
  expect(f.box.credentials).toHaveLength(2)
  expect(f.box.credentials[1].id).not.toBe(firstID)
  expect(f.box.credentials[1].value.refresh).toBe("held-by-gilir")
  expect(f.box.credentials[1].value.expires).toBe(0)
  expect(f.box.credentials[0].value.access).toBe("access_token_1")
  expect(f.box.sessions.has(session)).toBe(true)
})

test("collect moves the local worktree to a rebased box branch, and target commits can be pushed", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  await writeFile(join(f.boxWorktree, "a.txt"), "a\n")
  await git(f.boxWorktree, ["add", "a.txt"])
  await git(f.boxWorktree, ["commit", "-m", "first"])
  const before = (await f.backend(session).collect()).head

  const base = (await git(f.boxWorktree, ["rev-parse", "HEAD~1"])).trim()
  await git(f.boxWorktree, ["reset", "--hard", base])
  await writeFile(join(f.boxWorktree, "b.txt"), "b\n")
  await git(f.boxWorktree, ["add", "b.txt"])
  await git(f.boxWorktree, ["commit", "-m", "rebased"])
  const rebased = (await git(f.boxWorktree, ["rev-parse", "HEAD"])).trim()
  const after = await f.backend(session).collect()
  expect(after.head).toBe(rebased)
  expect(after.head).not.toBe(before)
  expect((await git(f.worktree, ["rev-parse", "HEAD"])).trim()).toBe(rebased)
  expect(await Bun.file(join(f.worktree, "b.txt")).text()).toBe("b\n")
  await expect(git(f.worktree, ["merge-base", "--is-ancestor", before, after.head])).rejects.toBeTruthy()

  await writeFile(join(f.main, "target.txt"), "target\n")
  await git(f.main, ["add", "target.txt"])
  await git(f.main, ["commit", "-m", "target"])
  const target = (await git(f.main, ["rev-parse", "HEAD"])).trim()
  await f.backend(session).collect({ target })
  expect(f.box.prompts.at(-1)!.text).toContain(target)
  expect(f.box.prompts.at(-1)!.text).toContain("rebase")
  const boxRefs = await git(f.boxWorktree, ["for-each-ref", "--format=%(refname)", "refs/heads/gilir-target-*"])
  expect(boxRefs).toContain(target.slice(0, 12))
})

test("collect refuses a local worktree with uncommitted changes or on another branch", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  await writeFile(join(f.boxWorktree, "work.txt"), "box\n")
  await git(f.boxWorktree, ["add", "work.txt"])
  await git(f.boxWorktree, ["commit", "-m", "work"])
  const before = (await git(f.worktree, ["rev-parse", "HEAD"])).trim()
  const branch = (await git(f.worktree, ["symbolic-ref", "--short", "HEAD"])).trim()
  const prompts = f.box.prompts.length

  await writeFile(join(f.worktree, "work.txt"), "local\n")
  await git(f.worktree, ["add", "work.txt"])
  await expect(f.backend(session).collect({ target: before })).rejects.toThrow(/uncommitted changes \(work\.txt\)/)
  expect(await Bun.file(join(f.worktree, "work.txt")).text()).toBe("local\n")
  expect(f.box.prompts).toHaveLength(prompts)

  await git(f.worktree, ["rm", "-q", "-f", "work.txt"])
  await git(f.worktree, ["switch", "-q", "-c", "elsewhere"])
  await expect(f.backend(session).collect()).rejects.toThrow(/is on elsewhere/)
  expect((await git(f.worktree, ["rev-parse", "HEAD"])).trim()).toBe(before)

  await git(f.worktree, ["switch", "-q", branch])
  expect((await f.backend(session).collect()).clean).toBe(true)
  expect(await Bun.file(join(f.worktree, "work.txt")).text()).toBe("box\n")
})

test("close refuses uncollected and uncommitted box work without deleting the box", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  await writeFile(join(f.boxWorktree, "work.txt"), "work\n")
  await git(f.boxWorktree, ["add", "work.txt"])
  await git(f.boxWorktree, ["commit", "-m", "work"])
  await expect(f.backend(session).close()).rejects.toThrow(/uncollected/)
  expect(f.agent.deleted).toEqual([])

  await f.backend(session).collect()
  await writeFile(join(f.boxWorktree, "dirty.txt"), "dirty\n")
  await expect(f.backend(session).close()).rejects.toThrow(/uncommitted/)
  expect(f.agent.deleted).toEqual([])
  expect((await listBoxRecords(f.context.ctx)).length).toBe(1)
})

test("without capacity the next larger shape is tried, and no shape fails without falling back", async () => {
  const f = await setup({
    capacity: (body) => body.resources.cpu === 4 && body.resources.memory === 8,
  })
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(session).toBe("ses_box_1")
  expect(f.agent.createBodies.map((body) => `${body.resources.cpu}/${body.resources.memory}`)).toEqual([
    "4/8",
    "4/16",
  ])
  expect(f.context.created).toEqual([])

  const g = await setup({ capacity: () => true })
  const error = await startBoxWorker(g.context.ctx, "ses_o", g.worker, g.boxOptions).catch((error) => error)
  expect(error).toBeInstanceOf(Agent37Error)
  expect(error.code).toBe("no_capacity")
  expect(g.agent.createBodies.map((body) => `${body.resources.cpu}/${body.resources.memory}`)).toEqual([
    "4/8",
    "4/16",
    "4/32",
    "8/32",
    "8/64",
  ])
  expect(await listBoxRecords(g.context.ctx)).toEqual([])
})

test("logged-in --local stays local, and balance or memory-limit failures do not fall back", async () => {
  const f = await setup()
  const localSession = await startWorker(f.context.ctx, "ses_o", { ...f.worker, local: true }, f.boxOptions)
  expect(localSession).toBe("ses_local_1")
  expect(f.agent.createBodies).toEqual([])
  expect(f.context.created).toHaveLength(1)
  expect(await listBoxRecords(f.context.ctx)).toEqual([])

  for (const code of ["insufficient_balance", "workspace_memory_limit"]) {
    const g = await setup({ capacity: () => true, capacityError: code })
    const error = await startBoxWorker(g.context.ctx, "ses_o", g.worker, g.boxOptions).catch((error) => error)
    expect(error).toBeInstanceOf(Agent37Error)
    expect(error.code).toBe(code)
    expect(g.context.created).toEqual([])
  }
})

test("a missing template and a missing login are clear, and no login makes no Agent37 call", async () => {
  const f = await setup({ missingTemplate: true })
  await expect(startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)).rejects.toThrow(
    /template gilir-box was not found/,
  )
  expect(f.agent.createRequests).toEqual([])

  const g = await setup()
  g.context.setAgent37(false)
  let calls = 0
  const apiProxy = new Proxy(agent37(SECRET, g.agent.base), {
    get(target, prop) {
      return (...args: any[]) => {
        calls++
        return (target as any)[prop](...args)
      }
    },
  })
  const localSession = await startWorker(g.context.ctx, "ses_o", g.worker, {
    ...g.boxOptions,
    agent37Api: apiProxy as any,
    key: SECRET,
  })
  expect(localSession).toBe("ses_local_1")
  expect(calls).toBe(0)
  expect(g.agent.requests).toEqual([])
  expect(g.context.created).toHaveLength(1)

  const sweep = await sweepBoxes(g.context.ctx, { ...g.boxOptions, agent37Api: apiProxy as any, key: SECRET })
  expect(sweep.deleted).toEqual([])
  expect(calls).toBe(0)
})

test("the sweeper deletes unknown boxes of this installation and done+collected boxes, keeps uncollected work, and leaves other installations alone", async () => {
  const f = await setup()
  const installation = "installation-test"
  await f.store.set("agent37/installation", installation)
  const create = async (id: string, metadata: Record<string, string>) => {
    f.agent.instances.set(id, {
      id,
      status: "running",
      name: id,
      metadata,
      mount_path: "/root",
      resources: { cpu: 4, memory: 8, disk: 20 },
    })
  }
  await create("unknown1", { gilir: "box", installation, task: "GILIR-9" })
  await create("other1", { gilir: "box", installation: "someone-else", task: "GILIR-9" })
  await create("vmold", { gilir: "box", installation, task: "GILIR-8" })
  await f.store.set("agent37/box/vmold", {
    instance: "vmold",
    task: "GILIR-8",
    orchestrator: "ses_o",
    session: "",
    title: "interrupted provision",
    worktree: f.worktree,
    branch: "gilir-1",
    home: f.home,
    checkout: f.main,
    password: "old",
    phase: "provisioning",
    createdAt: 1,
    told: [],
  })
  await f.store.set("subscription/ses_o", { url: f.gilir.url, prompt: "pass", run: "r1", repos: [], projects: [], tasks: [], since: 0 })

  const unknownSweep = await sweepBoxes(f.context.ctx, f.boxOptions)
  expect(unknownSweep.deleted).toEqual(["unknown1", "vmold"])
  expect(await f.store.get("agent37/box/vmold")).toBeUndefined()
  expect(f.agent.instances.has("unknown1")).toBe(false)
  expect(f.agent.instances.has("other1")).toBe(true)

  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  // The started box commits work, but it is not collected yet.
  await writeFile(join(f.boxWorktree, "work.txt"), "work\n")
  await git(f.boxWorktree, ["add", "work.txt"])
  await git(f.boxWorktree, ["commit", "-m", "work"])
  f.gilir.statuses.set("GILIR-1", "done")
  const kept = await sweepBoxes(f.context.ctx, f.boxOptions)
  expect(kept.kept.map((item) => item.instance)).toEqual(["vm1"])
  expect(kept.kept[0].reason).toContain("uncollected")
  expect(kept.reported).toEqual(["vm1"])
  expect(f.agent.instances.has("vm1")).toBe(true)

  // Once collected, the same done task lets the sweeper delete the box, and the report is not repeated.
  await f.backend(session).collect()
  const collected = await sweepBoxes(f.context.ctx, f.boxOptions)
  expect(collected.deleted).toEqual(["vm1"])
  expect(f.agent.instances.has("vm1")).toBe(false)
  expect(await listBoxRecords(f.context.ctx)).toEqual([])
  const again = await sweepBoxes(f.context.ctx, { ...f.boxOptions, watchMs: 10 })
  expect(again.deleted).toEqual([])
})

test("box facts wake the orchestrator through the subscription and are not repeated after a restart", async () => {
  const f = await setup()
  await subscribe(f.context.ctx, "ses_o", {
    url: f.gilir.url,
    prompt: "pass",
    repos: [],
    projects: [],
    tasks: [],
  } as any)
  const stopSub = await serveSubscriptions(f.context.ctx)
  cleanups.push(stopSub)
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.finish(session, "succeeded", { text: "done" })
  await until(
    () => f.context.prompts.some((prompt) => prompt.text.includes("worker ses_box_1 is idle")),
    8000,
  )
  const count = f.context.prompts.length

  // A restart with the same storage does not report the same fact again.
  const next = fakeContext(f.store, { checkout: f.main })
  cleanups.push(() => closeBoxes(next.ctx))
  const stopNext = serveBoxes(next.ctx, f.boxOptions)
  cleanups.push(stopNext)
  await Bun.sleep(200)
  expect(next.prompts.length).toBe(0)
  expect([...f.store.values.keys()].filter((key) => key.startsWith("news/"))).toEqual([])
  expect(f.context.prompts.length).toBe(count)
}, 15_000)


test("a restart while a box finishes wakes the orchestrator once", async () => {
  const f = await setup()
  await subscribe(f.context.ctx, "ses_o", {
    url: f.gilir.url,
    prompt: "pass",
    repos: [],
    projects: [],
    tasks: [],
  } as any)
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  // Stop the first orchestrator process before the box finishes.
  await closeBoxes(f.context.ctx)
  f.box.finish(session, "succeeded", { text: "done elsewhere" })

  const next = fakeContext(f.store, { checkout: f.main })
  cleanups.push(() => closeBoxes(next.ctx))
  const stopSub = await serveSubscriptions(next.ctx)
  cleanups.push(stopSub)
  const stopBoxes = serveBoxes(next.ctx, { ...f.boxOptions, sweepMs: 1_000_000, scanMs: 10, watchMs: 10 })
  cleanups.push(stopBoxes)
  await until(
    () => next.prompts.some((prompt) => prompt.text.includes("worker ses_box_1 is idle")),
    8000,
  )
  await Bun.sleep(150)
  expect(next.prompts.filter((prompt) => prompt.text.includes("worker ses_box_1 is idle"))).toHaveLength(1)
}, 15_000)

test("sweeping on plugin start deletes an unknown VM without a login and makes no Agent37 call", async () => {
  const f = await setup()
  f.context.setAgent37(false)
  const api = {
    instances: async () => {
      throw new Error("should not be called")
    },
  }
  const stop = serveBoxes(f.context.ctx, { ...f.boxOptions, agent37Api: api as any, key: SECRET, scanMs: 10 })
  await Bun.sleep(100)
  await stop()
  expect(f.agent.requests).toEqual([])
})

test("only repository-ignored .env files without secrets are copied, and they stay ignored on the box", async () => {
  const r = await repo()
  await writeFile(join(r.main, ".gitignore"), ".env\n.env.local\n.env.key\n")
  await git(r.main, ["add", ".gitignore"])
  await git(r.main, ["commit", "-m", "ignore env"])
  await writeFile(join(r.main, ".env"), "SECRET=one\n")
  await writeFile(join(r.main, ".env.key"), "OPENAI_REFRESH=sk_test_box_secret\n")
  await mkdir(join(r.main, "nested"), { recursive: true })
  await writeFile(join(r.main, "nested/.env.local"), "OTHER=two\n")
  await writeFile(join(r.main, ".env.info"), "INFO=three\n")
  await writeFile(join(r.main, ".git/info/exclude"), ".env.info\n")
  await git(r.worktree, ["reset", "--hard", "main"])
  const commands: Array<{ command: string; input?: Buffer }> = []
  const archivePath = join(r.root, "env.tar.gz")
  await copyEnvFiles({
    checkout: r.main,
    worktree: r.worktree,
    checkoutOnBox: r.main,
    worktreeOnBox: join(r.root, "box-main"),
    secrets: [SECRET],
    remote: async (command, _timeout, input) => {
      commands.push({ command, input })
      if (input) await writeFile(archivePath, input)
      return ""
    },
  })
  expect(commands.filter((item) => item.input).length).toBe(2)
  const list = (await execFileAsync("tar", ["-tzf", archivePath], { encoding: "utf8" })).stdout
  expect(list).toContain(".env\n")
  expect(list).toContain("nested/.env.local\n")
  expect(list).not.toContain(".env.info")
  expect(list).not.toContain(".env.key")
  expect(commands.some((item) => item.command.includes(".git/info/exclude") && item.command.includes("/.env"))).toBe(true)
  await mkdir(join(r.root, "extract"), { recursive: true })
  await execFileAsync("tar", ["-xzf", archivePath, "-C", join(r.root, "extract")])
  expect(await Bun.file(join(r.root, "extract/nested/.env.local")).text()).toBe("OTHER=two\n")
  expect(await localGit(r.main, ["status", "--porcelain"])).not.toContain(".env")
})

test("an SSE event wakes a box watcher before its poll interval", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, {
    ...f.boxOptions,
    watchMs: 5000,
    credentialCheckMs: 3_600_000,
  })
  await until(() => f.box.streamCount() > 0)
  f.box.finish(session, "succeeded", { text: "event driven" })
  f.box.emit("session.execution.succeeded")
  await until(async () => {
    const record = (await listBoxRecords(f.context.ctx))[0]
    return !!record?.told.some((key) => key.startsWith(session) && key.endsWith(String(f.box.sessions.get(session).time.idle)))
  }, 1500)
})

test("repository settings env files win over copied files, and setup failure output is redacted in the brief", async () => {
  const secret = "TOP_SECRET_SETTING_VALUE_123"
  const copiedSecret = "COPIED_ENV_SECRET_456"
  const f = await setup({
    settings: {
      setup: ". ./.env; echo value-$SECRET; cat .env.other; echo setup-failed-tail >&2; exit 4",
      env_files: [{ path: ".env", content: `SECRET=${secret} # production\n` }],
    },
  })
  await writeFile(join(f.main, ".gitignore"), ".env*\n")
  await git(f.main, ["add", ".gitignore"])
  await git(f.main, ["commit", "-m", "ignore env"])
  await writeFile(join(f.main, ".env"), "FROM_CHECKOUT=old\n")
  await writeFile(join(f.main, ".env.other"), `COPIED=${copiedSecret}\n`)
  await git(f.worktree, ["reset", "--hard", "main"])

  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(session).toBe("ses_box_1")
  expect(await Bun.file(join(f.boxWorktree, ".env")).text()).toBe(`SECRET=${secret} # production\n`)
  const prompt = f.box.prompts[0].text
  expect(prompt).toContain("Repository setup command failed (exit 4)")
  expect(prompt).toContain("setup-failed-tail")
  expect(prompt).toContain("[redacted]")
  expect(prompt).not.toContain(secret)
  expect(prompt).not.toContain(copiedSecret)
  expect(f.commands.join("\n")).not.toContain(secret)
  expect(f.commands.join("\n")).not.toContain(copiedSecret)
  const stored = JSON.stringify([...f.store.values])
  expect(stored).not.toContain(secret)
  expect(stored).not.toContain(copiedSecret)
  await closeBoxes(f.context.ctx)
})

test("settings env files containing box credentials are not sent to the box", async () => {
  const f = await setup({
    settings: { env_files: [{ path: ".env", content: `AGENT37_KEY=${SECRET}\n` }] },
  })
  await writeFile(join(f.main, ".gitignore"), ".env\n")
  await git(f.main, ["add", ".gitignore"])
  await git(f.main, ["commit", "-m", "ignore env"])
  await git(f.worktree, ["reset", "--hard", "main"])
  await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(await Bun.file(join(f.boxWorktree, ".env")).exists()).toBe(false)
  expect(f.commands.join("\n")).not.toContain(SECRET)
  await closeBoxes(f.context.ctx)
})

test("a box setup command that exceeds its time limit still starts the worker with a timeout brief", async () => {
  const f = await setup({
    settings: { setup: "echo before-timeout; while :; do :; done" },
    setupTimeoutMs: 100,
  })
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(session).toBe("ses_box_1")
  const prompt = f.box.prompts[0].text
  expect(prompt).toContain("timed out")
  expect(prompt).toContain("before-timeout")
  await closeBoxes(f.context.ctx)
}, 10_000)

test("a worker session error that reports out of memory suggests raising the repository memory setting", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.finish(session, "failed", { error: { type: "ProviderError", message: "JavaScript heap out of memory" } })
  const status = await f.backend(session).status()
  expect(status.error).toContain("out of memory")
  expect(status.error).toContain("memory setting")
  await closeBoxes(f.context.ctx)
})

test("each repository minimum alone picks the box shape, including minimums below the defaults", async () => {
  const cases: Array<[Record<string, unknown>, { cpu: number; memory: number; disk: number }]> = [
    [{ cpu: 2 }, { cpu: 2, memory: 8, disk: 20 }],
    [{ memory: 16 }, { cpu: 4, memory: 16, disk: 20 }],
    [{ disk: 61 }, { cpu: 4, memory: 8, disk: 61 }],
    [{ cpu: 2, memory: 4, disk: 10 }, { cpu: 2, memory: 4, disk: 10 }],
  ]
  for (const [settings, expected] of cases) {
    const f = await setup({ settings })
    const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
    expect(session).toBe("ses_box_1")
    expect(f.agent.createBodies[0].resources).toEqual(expected)
    await closeBoxes(f.context.ctx)
  }
}, 30_000)

test("a repository minimum above the largest shape fails with the limit named and creates no box", async () => {
  const f = await setup({ settings: { cpu: 9 } })
  const error = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions).catch((error) => error)
  expect(error.message).toMatch(/largest shape has 8 CPU, 64 GB memory and 100 GB disk/)
  expect(f.agent.createRequests).toEqual([])
})

test("a settings env path that Git does not ignore fails the box start naming the path", async () => {
  const f = await setup({
    settings: { env_files: [{ path: ".env", content: "SECRET=should-not-leak\n" }] },
  })
  const error = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions).catch((error) => error)
  expect(error.message).toContain(".env")
  expect(error.message).toMatch(/not ignored/)
  expect(error.message).not.toContain("should-not-leak")
  expect(f.agent.createRequests).toEqual([])
})

test("an older gilir uses default box settings and mentions it in the brief", async () => {
  const old: GilirRunner = async (args) => {
    if (args[0] === "show") return { code: 0, stdout: JSON.stringify({ task: { repo_id: 7 } }), stderr: "" }
    return { code: 2, stdout: "", stderr: 'unknown command "repo settings"' }
  }
  const f = await setup({ gilir: old })
  await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  expect(f.agent.createBodies[0].resources).toEqual({ cpu: 4, memory: 8, disk: 20 })
  expect(f.box.prompts[0].text).toContain("older gilir")
})


test("collect copies the worker session and nested subagents with final metadata", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  const child = f.box.addChild(session, "ses_child_1")
  const grandchild = f.box.addChild(child, "ses_grand_1")
  f.box.sessions.get(session).title = "GILIR-1 Test box task"
  f.box.sessions.get(session).metadata = {
    gilirRun: { orchestrator: "ses_o", task: "GILIR-1" },
    extra: { kept: true },
  }
  f.box.messages.get(session)!.push({
    id: "msg_root_1",
    type: "assistant",
    time: { created: 101 },
    content: [{ type: "text", text: "root answer" }],
  })
  f.box.messages.get(child)!.push({
    id: "msg_child_1",
    type: "assistant",
    time: { created: 102 },
    content: [{ type: "text", text: "child answer" }],
  })
  f.gilir.setTask("GILIR-1", "done", {
    activity: [
      { type: "task.status_changed", timestamp: 50, data: { new: "in-progress", reason: "claimed" } },
      { type: "task.status_changed", timestamp: 200, data: { new: "in-progress", reason: "claimed" } },
    ],
    comments: [
      { id: 1, message: "gilir:run: retry 1/2", created_at: 100 },
      { id: 2, message: "gilir:run: retry 1/2", created_at: 210 },
      { id: 3, message: "gilir:run: retry 2/2", created_at: 220 },
      { id: 4, message: "ordinary comment", created_at: 230 },
    ],
  })

  await f.backend(session).collect()

  expect(f.orch.imports.map((item) => item.info.id)).toEqual([session, child, grandchild])
  expect(f.orch.imports.map((item) => item.info.parentID)).toEqual([undefined, session, child])
  for (const item of f.orch.imports) {
    expect(item.location).toEqual({ directory: f.worktree })
  }
  const root = f.orch.imports[0].info
  expect(root.title).toBe("GILIR-1 Test box task")
  expect(root.metadata.extra).toEqual({ kept: true })
  expect(root.metadata.gilirRun).toMatchObject({
    orchestrator: "ses_o",
    task: "GILIR-1",
    outcome: "landed",
    retries: 2,
  })
  expect(f.orch.messages.get(session)?.map((message: any) => message.id)).toEqual(["msg_root_1"])
  expect(f.orch.messages.get(child)?.map((message: any) => message.id)).toEqual(["msg_child_1"])
  expect(f.orch.sessions.has(grandchild)).toBe(true)
})

test("a second copy replaces the old local copy after the box session moved on", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  const firstChild = f.box.addChild(session, "ses_first_child")
  f.box.messages.get(session)!.push({
    id: "msg_first",
    type: "assistant",
    time: { created: 110 },
    content: [{ type: "text", text: "first" }],
  })
  await f.backend(session).collect()
  expect(f.orch.sessions.has(session)).toBe(true)
  expect(f.orch.sessions.has(firstChild)).toBe(true)

  f.box.sessions.get(session).time.updated = 500
  f.box.messages.get(session)!.push({
    id: "msg_second",
    type: "assistant",
    time: { created: 510 },
    content: [{ type: "text", text: "second" }],
  })
  f.box.sessions.delete(firstChild)
  f.box.messages.delete(firstChild)
  const secondChild = f.box.addChild(session, "ses_second_child")
  f.gilir.setTask("GILIR-1", "done")

  await f.backend(session).collect()

  expect(f.orch.deletes).toEqual([session])
  expect(f.orch.sessions.has(firstChild)).toBe(false)
  expect(f.orch.sessions.has(secondChild)).toBe(true)
  expect(f.orch.messages.get(session)?.map((message: any) => message.id)).toEqual(["msg_first", "msg_second"])
  expect(f.orch.imports.filter((item) => item.info.id === session)).toHaveLength(2)
})

test("a failed worker's transcript is copied with its error and blocked outcome", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.box.finish(session, "failed", {
    text: "Trying",
    error: { type: "ProviderError", message: "provider exploded" },
  })
  f.gilir.setTask("GILIR-1", "blocked", { comments: [] })

  const status = await f.backend(session).status()
  expect(status.state).toBe("failed")
  expect(f.orch.sessions.get(session)?.metadata.gilirRun).toMatchObject({
    task: "GILIR-1",
    outcome: "blocked",
    retries: 0,
  })
  expect(f.orch.messages.get(session)?.some((message: any) => message.error?.message === "provider exploded")).toBe(true)
})

test("a copy survives missing output files and copies the output files that remain", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  const present = "shell/a1b2c3/sh_Out1.out"
  const missing = "tool-output/tool_Missing1"
  const source = join(f.home, ".local/share/opencode", present)
  await mkdir(join(f.home, ".local/share/opencode/shell/a1b2c3"), { recursive: true })
  await writeFile(source, "the rest of the output\n")
  f.box.messages.get(session)!.push({
    id: "msg_output",
    type: "tool",
    time: { created: 120 },
    content: [
      {
        type: "text",
        text: `Output saved to ~/.local/share/opencode/${present} and /tmp/x/opencode/${missing}`,
      },
    ],
  })
  f.gilir.setTask("GILIR-1", "done")

  await f.backend(session).collect()

  const destination = join(f.root, "data", "opencode", present)
  expect(await Bun.file(destination).text()).toBe("the rest of the output\n")
  expect(existsSync(join(f.root, "data", "opencode", missing))).toBe(false)
  expect(f.orch.sessions.has(session)).toBe(true)
})

test("close refuses to delete a box when the transcript copy failed and succeeds after a new copy", async () => {
  const f = await setup()
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  await writeFile(join(f.boxWorktree, "work.txt"), "work\n")
  await git(f.boxWorktree, ["add", "work.txt"])
  await git(f.boxWorktree, ["commit", "-m", "work"])
  f.gilir.setTask("GILIR-1", "done")
  f.orch.setFailImports(true)

  await f.backend(session).collect()
  await git(f.main, ["merge", "--no-ff", "gilir-1", "-m", "land"])
  await expect(f.backend(session).close()).rejects.toThrow(/transcript copy failed/)
  expect(f.agent.deleted).toEqual([])
  expect((await listBoxRecords(f.context.ctx)).length).toBe(1)

  f.orch.setFailImports(false)
  await f.backend(session).collect()
  await f.backend(session).close()
  expect(f.agent.deleted).toEqual(["vm1"])
  expect(f.orch.sessions.has(session)).toBe(true)
})

test("a copied box session belongs to the same project as a session that ran in the local worktree", async () => {
  const f = await setup()
  const local = f.orch.createLocal("ses_local_here", f.worktree)
  const other = f.orch.createLocal("ses_other_here", f.main)
  expect(other.projectID).toBe(local.projectID)
  const session = await startBoxWorker(f.context.ctx, "ses_o", f.worker, f.boxOptions)
  f.gilir.setTask("GILIR-1", "done")

  await f.backend(session).collect()

  const copied = f.orch.sessions.get(session)
  expect(copied.location.directory).toBe(f.worktree)
  expect(copied.projectID).toBe(local.projectID)
})
