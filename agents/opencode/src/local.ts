import { execFile } from "node:child_process"
import { promisify } from "node:util"
import { setTimeout as delay } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import type {
  CollectedWorker,
  FormAnswer,
  PendingPermission,
  PendingQuestion,
  WorkerAction,
  WorkerBackend,
  WorkerState,
  WorkerStatus,
} from "./backend.ts"

export interface LocalWorkerOptions {
  /** Runs one `opencode api` invocation and returns its parsed JSON (or undefined for empty output). */
  api?: (args: string[]) => Promise<unknown>
  sleep?: (ms: number) => Promise<void>
  /** How long to wait before confirming that an inactive, unfinished session stopped. */
  stoppedRecheckMs?: number
}

type SessionInfo = Awaited<ReturnType<Plugin.Context["session"]["get"]>>
const STOPPED_RECHECK_MS = 2000

const execFileAsync = promisify(execFile) as (
  command: string,
  args: readonly string[],
  options?: Record<string, unknown>,
) => Promise<{ stdout: string; stderr: string }>

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)
const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""

export function localWorkerBackend(
  ctx: Plugin.Context,
  session: string,
  options: LocalWorkerOptions = {},
): WorkerBackend {
  const api = options.api ?? openCodeApi
  const sleep = options.sleep ?? ((ms: number) => delay(ms))
  const stoppedRecheckMs = options.stoppedRecheckMs ?? STOPPED_RECHECK_MS

  const getSession = async (): Promise<SessionInfo | undefined> => {
    try {
      return await ctx.session.get({ sessionID: session })
    } catch (error) {
      if (isSessionNotFound(error)) return undefined
      throw error
    }
  }

  const requireWorktree = async (): Promise<{ info: SessionInfo; worktree: string }> => {
    const info = await getSession()
    if (!info) throw new Error(`Worker session ${session} was not found`)
    const worktree = info.location?.directory
    if (!isText(worktree)) throw new Error(`Worker session ${session} has no worktree`)
    return { info, worktree }
  }

  const questionsIn = async (worktree: string): Promise<PendingQuestion[]> => {
    const raw = unwrapData(
      await api(["form.list", "--param", `location[directory]=${worktree}`]),
    )
    if (!Array.isArray(raw)) throw new Error("opencode api form.list did not return a list")
    return raw.map((item) => questionFrom(item))
  }

  const permissionsIn = async (worktree: string): Promise<PendingPermission[]> => {
    const raw = unwrapData(
      await api(["permission.request.list", "--param", `location[directory]=${worktree}`]),
    )
    if (!Array.isArray(raw)) throw new Error("opencode api permission.request.list did not return a list")
    return raw.map((item) => permissionFrom(item))
  }

  /** One observation of the worker. `stopped` is a candidate until confirmed by a second look. */
  const snapshot = async (): Promise<{
    status: WorkerStatus
    stopped: boolean
    busy?: number
    idle?: number
  }> => {
    const info = await getSession()
    if (!info) {
      return {
        status: {
          session,
          state: "missing",
          worktree: null,
          questions: [],
          permissions: [],
          lastAssistantText: null,
          error: null,
        },
        stopped: false,
      }
    }

    const worktree = isText(info.location?.directory) ? info.location.directory : null
    const [active, questions, permissions, messages] = await Promise.all([
      activeSessions(api),
      worktree ? questionsIn(worktree) : Promise.resolve([]),
      worktree ? permissionsIn(worktree) : Promise.resolve([]),
      messagesOf(api, session),
    ])

    const status: WorkerStatus = {
      session,
      state: "finished",
      worktree,
      questions,
      permissions,
      lastAssistantText: messages.text ?? null,
      error: messages.error ?? null,
    }

    if (questions.length > 0 || permissions.length > 0) {
      return { status: { ...status, state: "asking" }, stopped: false }
    }

    const activeInWorktree =
      active.has(session) ||
      (worktree ? await activeSessionInWorktree(ctx, worktree, active, session) : false)
    if (activeInWorktree) {
      return { status: { ...status, state: "running" }, stopped: false }
    }

    const terminal = terminalState(info.outcome)
    if (terminal) {
      return { status: { ...status, state: terminal }, stopped: false }
    }

    const busy = typeof info.time?.busy === "number" ? info.time.busy : undefined
    const idle = typeof info.time?.idle === "number" ? info.time.idle : undefined
    const errorAt = messages.errorAt
    // An error from an earlier execution must not label a newer run failed.
    const currentError =
      messages.error !== undefined &&
      (busy === undefined || errorAt === undefined || errorAt >= busy)
    if (currentError) {
      return { status: { ...status, state: "failed" }, stopped: false }
    }

    const stopped = busy !== undefined && (idle === undefined || busy > idle)
    if (stopped) {
      return { status: { ...status, state: "stopped" }, stopped: true, busy, idle }
    }

    return { status, stopped: false }
  }

  return {
    async status(): Promise<WorkerStatus> {
      const first = await snapshot()
      if (!first.stopped) return first.status
      await sleep(stoppedRecheckMs)
      const second = await snapshot()
      if (!second.stopped) return second.status
      // A new busy timestamp means the server resumed or something else progressed.
      if (second.busy !== first.busy) return { ...second.status, state: "running" }
      if (second.idle !== first.idle) return { ...second.status, state: "finished" }
      return second.status
    },

    async message(action: WorkerAction): Promise<void> {
      switch (action.type) {
        case "prompt":
          await ctx.session.prompt({ sessionID: session, text: action.text })
          return
        case "interrupt":
          await ctx.session.interrupt({ sessionID: session })
          return
        case "answer": {
          const { worktree } = await requireWorktree()
          const question = (await questionsIn(worktree)).find((item) => item.id === action.form)
          if (!question) throw new Error(`No pending question ${action.form} in ${worktree}`)
          await ctx.session.form.reply({
            sessionID: question.sessionID,
            formID: action.form,
            answer: action.answer as FormAnswer,
          })
          return
        }
        case "cancel": {
          const { worktree } = await requireWorktree()
          const question = (await questionsIn(worktree)).find((item) => item.id === action.form)
          if (!question) throw new Error(`No pending question ${action.form} in ${worktree}`)
          await ctx.session.form.cancel({
            sessionID: question.sessionID,
            formID: action.form,
            ...(action.message === undefined ? {} : { message: action.message }),
          })
          return
        }
        case "permission": {
          const { worktree } = await requireWorktree()
          const permission = (await permissionsIn(worktree)).find((item) => item.id === action.request)
          if (!permission) throw new Error(`No pending permission ${action.request} in ${worktree}`)
          await api([
            "session.permission.reply",
            "--param",
            `sessionID=${permission.sessionID}`,
            "--param",
            `requestID=${action.request}`,
            "-d",
            JSON.stringify({
              decision: action.decision,
              ...(action.message === undefined ? {} : { message: action.message }),
            }),
          ])
          return
        }
      }
    },

    async collect(): Promise<CollectedWorker> {
      const { worktree } = await requireWorktree()
      const head = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
      const changes = await git(worktree, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
      return { worktree, head, clean: changes.length === 0 }
    },

    async close(): Promise<void> {
      const { info, worktree } = await requireWorktree()
      const changes = await git(worktree, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
      if (changes.length > 0) {
        const files = changes
          .split("\0")
          .filter(Boolean)
          .map((line) => line.slice(3).trim())
          .filter(Boolean)
        const shown = files.slice(0, 5).join(", ") + (files.length > 5 ? `, and ${files.length - 5} more` : "")
        throw new Error(`Refusing to close ${worktree}: it has uncommitted changes (${shown || "working tree"})`)
      }

      const head = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
      const branch = await git(worktree, ["symbolic-ref", "--quiet", "--short", "HEAD"]).then(
        (value) => value.trim(),
        () => undefined,
      )
      const refs = (await git(worktree, ["for-each-ref", "--format=%(refname)", "refs/heads"]))
        .split(/\r?\n/)
        .map((ref) => ref.trim())
        .filter((ref) => ref !== "" && ref !== (branch ? `refs/heads/${branch}` : undefined))

      let merged = false
      for (const ref of refs) {
        if (await isAncestor(worktree, head, ref)) {
          merged = true
          break
        }
      }
      if (!merged) {
        throw new Error(
          `Refusing to close ${worktree}: it has unmerged work on ${branch ?? "detached HEAD"} at ${head.slice(0, 12)}`,
        )
      }

      await ctx.worktree.remove({ projectID: info.projectID, directory: worktree, force: false })
    },
  }
}

async function openCodeApi(args: string[]): Promise<unknown> {
  let stdout = ""
  try {
    const result = await execFileAsync("opencode", ["api", ...args], {
      encoding: "utf8",
      timeout: 15_000,
      maxBuffer: 8 * 1024 * 1024,
    })
    stdout = result.stdout
  } catch (error) {
    throw openCodeApiError(args, error)
  }
  const text = stdout.trim()
  if (!text) return undefined
  try {
    return JSON.parse(text)
  } catch {
    throw new Error(`opencode api ${args[0]} returned invalid JSON`)
  }
}

function openCodeApiError(args: string[], error: unknown): Error {
  const failure = error as { stdout?: string | Buffer; stderr?: string | Buffer; message?: string }
  const output = String(failure.stdout ?? "").trim()
  if (output) {
    try {
      const parsed = JSON.parse(output) as { message?: unknown }
      if (isText(parsed.message)) return new Error(`opencode api ${args[0]} failed: ${parsed.message}`)
    } catch {
      // Fall through to stderr and the process error.
    }
  }
  const stderr = String(failure.stderr ?? "").trim()
  return new Error(`opencode api ${args[0]} failed: ${stderr || failure.message || String(error)}`)
}

function unwrapData(value: unknown): unknown {
  if (isRecord(value) && "data" in value) return value.data
  return value
}

function isSessionNotFound(error: unknown): boolean {
  return isRecord(error) && error._tag === "SessionNotFoundError"
}

function terminalState(outcome: SessionInfo["outcome"]): WorkerState | undefined {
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

async function activeSessions(api: (args: string[]) => Promise<unknown>): Promise<Set<string>> {
  const raw = unwrapData(await api(["session.active"]))
  if (Array.isArray(raw)) {
    return new Set(
      raw
        .map((item) => (typeof item === "string" ? item : isRecord(item) ? item.id ?? item.sessionID : undefined))
        .filter(isText),
    )
  }
  if (isRecord(raw)) return new Set(Object.keys(raw))
  return new Set()
}

async function messagesOf(
  api: (args: string[]) => Promise<unknown>,
  session: string,
): Promise<{ text?: string; error?: string; errorAt?: number }> {
  const raw = unwrapData(
    await api([
      "session.message.list",
      "--param",
      `sessionID=${session}`,
      "--param",
      "limit=5",
      "--param",
      "order=desc",
    ]),
  )
  if (!Array.isArray(raw)) throw new Error("opencode api session.message.list did not return a list")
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

function questionFrom(item: unknown): PendingQuestion {
  if (!isRecord(item) || !isText(item.id) || !isText(item.sessionID)) {
    throw new Error("opencode api form.list returned an unexpected form")
  }
  return {
    ...item,
    id: item.id,
    sessionID: item.sessionID,
    ...(typeof item.title === "string" ? { title: item.title } : {}),
    fields: Array.isArray(item.fields) ? item.fields : [],
  }
}

function permissionFrom(item: unknown): PendingPermission {
  if (!isRecord(item) || !isText(item.id) || !isText(item.sessionID) || !isText(item.action)) {
    throw new Error("opencode api permission.request.list returned an unexpected request")
  }
  return {
    ...item,
    id: item.id,
    sessionID: item.sessionID,
    action: item.action,
    resources: Array.isArray(item.resources) ? item.resources.map(String) : [],
    ...(typeof item.message === "string" ? { message: item.message } : {}),
  }
}

async function activeSessionInWorktree(
  ctx: Plugin.Context,
  worktree: string,
  active: Set<string>,
  self: string,
): Promise<boolean> {
  if (active.size === 0) return false
  try {
    let cursor: string | undefined
    do {
      const page = await ctx.session.list({
        directory: worktree,
        limit: 1000,
        ...(cursor === undefined ? {} : { cursor }),
      })
      const sessions = Array.isArray(page) ? page : Array.isArray(page?.data) ? page.data : []
      if (sessions.some((item) => isRecord(item) && isText(item.id) && item.id !== self && active.has(item.id))) {
        return true
      }
      cursor = isRecord(page?.cursor) && isText(page.cursor.next) ? page.cursor.next : undefined
    } while (cursor !== undefined)
    return false
  } catch {
    for (const id of active) {
      if (id === self) continue
      try {
        const other = await ctx.session.get({ sessionID: id })
        if (other.location?.directory === worktree) return true
      } catch {
        // A session that vanished is not active in this worktree.
      }
    }
    return false
  }
}

async function gitRaw(cwd: string, args: string[]): Promise<string> {
  const result = await execFileAsync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    timeout: 15_000,
    maxBuffer: 8 * 1024 * 1024,
  })
  return result.stdout
}

async function git(cwd: string, args: string[]): Promise<string> {
  try {
    return await gitRaw(cwd, args)
  } catch (error) {
    const failure = error as { stderr?: string | Buffer; message?: string }
    const detail = String(failure.stderr ?? "").trim() || failure.message || String(error)
    throw new Error(`git ${args[0]} failed in ${cwd}: ${detail}`)
  }
}

async function isAncestor(cwd: string, ancestor: string, descendant: string): Promise<boolean> {
  try {
    await gitRaw(cwd, ["merge-base", "--is-ancestor", ancestor, descendant])
    return true
  } catch (error) {
    const code = (error as { code?: unknown }).code
    if (code === 1 || code === "1") return false
    const failure = error as { stderr?: string | Buffer; message?: string }
    const detail = String(failure.stderr ?? "").trim() || failure.message || String(error)
    throw new Error(`git merge-base failed in ${cwd}: ${detail}`)
  }
}
