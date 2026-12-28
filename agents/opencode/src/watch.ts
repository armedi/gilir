import { randomUUID } from "node:crypto"
import { setTimeout as sleep } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import { followFeed, relevance, type Scope } from "./feed.ts"

/** What an orchestrator asked for, stored under `watch/<session-id>`. */
interface Registration extends Scope {
  readonly url: string
  readonly prompt: string
}

/** What the watcher knows about an orchestrator, stored under `state/<session-id>`. */
interface State {
  /** The Gilir that `cursor` belongs to. */
  url: string
  cursor?: number
  /** Reasons for the next wake, kept until it is delivered. */
  pending: string[]
  /** Task by worker session. A deleted session can no longer be asked for its metadata. */
  workers: Record<string, string>
}

interface Watcher {
  readonly registration: string
  readonly wake: (reason: string) => void
  readonly remember: (worker: string, task: string) => void
  readonly forget: (worker: string) => string | undefined
  readonly stop: () => Promise<void>
}

const WATCH = "watch/"
const STATE = "state/"
const LEASE = "lease"
const BEAT_MS = 20_000
const LEASE_MS = 60_000
const SETTLE_MS = 3000
const RETRY_MS = 30_000
const MAX_REASONS = 20

const EVENTS = [
  "session.created",
  "session.deleted",
  "session.execution.succeeded",
  "session.execution.failed",
  "session.execution.interrupted",
  "form.created",
  "permission.asked",
] as const

/**
 * OpenCode loads the plugin, module included, once per location, and every copy
 * receives every event. The copies take turns through the global object, so one
 * of them watches at a time.
 */
const shared: { turn: Promise<unknown>; poke: () => void } = ((globalThis as any)[Symbol.for("opencode-gilir.watch")] ??= {
  turn: Promise.resolve(),
  poke: () => {},
})

/** Add the tools an orchestrator registers with. */
export async function addWatchTools(ctx: Plugin.Context): Promise<void> {
  await ctx.tool.transform((editor) => {
    editor.namespace({ name: "gilir", description: "Event watcher for gilir:run orchestrators" })
    editor.add({
      name: "watch",
      description:
        "For the gilir:run skill only. Wake this session with `prompt` when one of its workers stops or asks something, " +
        "or when a task in scope changes in Gilir. Replaces this session's earlier registration.",
      input: {
        type: "object",
        properties: {
          url: { type: "string", description: "Gilir's origin, for example http://127.0.0.1:44547" },
          prompt: { type: "string", minLength: 1, description: "The pass prompt" },
          repos: { type: "array", items: { type: "integer" }, description: "Repository IDs; omit for all" },
          projects: { type: "array", items: { type: "integer" }, description: "Project IDs; omit for all" },
          tasks: {
            type: "array",
            items: { type: "string", pattern: "^GILIR-[0-9]+$" },
            description: "Task IDs; omit for all",
          },
        },
        required: ["url", "prompt"],
        additionalProperties: false,
      },
      options: { namespace: "gilir", codemode: true },
      execute: async (input, context) => {
        const { url, prompt, repos = [], projects = [], tasks = [] } = input as Partial<Scope> & Registration
        const origin = url.replace(/\/+$/, "")
        if (!/^https?:$/.test(URL.parse(origin)?.protocol ?? "")) throw new Error(`Not an http(s) URL: ${url}`)
        await ctx.storage.set(WATCH + context.sessionID, { url: origin, prompt, repos, projects, tasks })
        shared.poke()
        const reachable = await fetch(`${origin}/api/v1/health`, { signal: AbortSignal.timeout(3000) }).then(
          (response) => response.ok,
          () => false,
        )
        return {
          content: reachable
            ? `Watching ${origin}.`
            : `Watching workers. Gilir does not answer at ${origin}; the watcher keeps trying.`,
        }
      },
    })
    editor.add({
      name: "unwatch",
      description: "For the gilir:run skill only. Remove this session's gilir watch registration.",
      input: { type: "object", properties: {}, additionalProperties: false },
      options: { namespace: "gilir", codemode: true },
      execute: async (_input, context) => {
        await ctx.storage.remove(WATCH + context.sessionID)
        shared.poke()
        return { content: "Stopped watching." }
      },
    })
  })
}

/** Watch for every registered orchestrator once it is this copy's turn. Returns the cleanup. */
export function startWatching(ctx: Plugin.Context): () => Promise<void> {
  const stop = new AbortController()
  const previous = shared.turn
  const mine = (async () => {
    await unlessAborted(previous, stop.signal)
    while (!stop.signal.aborted) {
      await lead(ctx, stop.signal).catch(() => {})
      await pause(RETRY_MS, stop.signal)
    }
  })().catch(() => {})
  shared.turn = mine.then(() => previous)
  return async () => {
    stop.abort()
    await mine
  }
}

async function lead(ctx: Plugin.Context, outer: AbortSignal): Promise<void> {
  const failed = new AbortController()
  const signal = AbortSignal.any([outer, failed.signal])
  const watchers = new Map<string, Watcher>()
  const owner = randomUUID()

  const drop = async (sessionID: string) => {
    const watcher = watchers.get(sessionID)
    watchers.delete(sessionID)
    await watcher?.stop()
  }

  let poked = Promise.withResolvers<void>()
  shared.poke = () => poked.resolve()

  const events = (async () => {
    for await (const event of subscribe(ctx, signal)) {
      if (watchers.size) await onEvent(ctx, watchers, event).catch(() => {})
    }
  })()
    .catch(() => {})
    // Without events there is nothing to lead; start over.
    .finally(() => failed.abort())

  try {
    while (!signal.aborted) {
      poked = Promise.withResolvers<void>()
      const registrations = await scan<Registration>(ctx, WATCH)
      const lease = registrations.size ? await takeLease(ctx, owner) : "none"
      for (const [sessionID, watcher] of watchers) {
        const registration = registrations.get(sessionID)
        if (lease === "none" || JSON.stringify(registration) !== watcher.registration) await drop(sessionID)
        if (!registration) await ctx.storage.remove(STATE + sessionID)
      }
      if (lease !== "none") {
        for (const [sessionID, registration] of registrations) {
          if (watchers.has(sessionID)) continue
          const watcher = await watch(ctx, sessionID, registration)
          watchers.set(sessionID, watcher)
          if (lease === "recovered") watcher.wake("OpenCode did not shut down cleanly; events may have been missed")
        }
      }
      if (!registrations.size) await releaseLease(ctx, owner)
      // Another OpenCode process on the same data can change registrations too, hence the beat.
      await unlessAborted(
        registrations.size ? Promise.race([poked.promise, pause(BEAT_MS, signal)]) : poked.promise,
        signal,
      )
    }
  } finally {
    failed.abort()
    await Promise.all([...watchers.keys()].map(drop))
    await events
    await releaseLease(ctx, owner)
  }
}

/**
 * Keep a second OpenCode process on the same data, such as `opencode --standalone`,
 * from running the same orchestrator. A lease that expired was left by a crash.
 */
async function takeLease(ctx: Plugin.Context, owner: string): Promise<"none" | "held" | "recovered"> {
  const lease = (await ctx.storage.get(LEASE)) as { owner: string; at: number } | undefined
  if (lease && lease.owner !== owner && Date.now() - lease.at < LEASE_MS) return "none"
  await ctx.storage.set(LEASE, { owner, at: Date.now() })
  return lease && lease.owner !== owner ? "recovered" : "held"
}

async function releaseLease(ctx: Plugin.Context, owner: string): Promise<void> {
  const lease = (await ctx.storage.get(LEASE)) as { owner: string } | undefined
  if (lease?.owner === owner) await ctx.storage.remove(LEASE)
}

const subscribe = (ctx: Plugin.Context, signal: AbortSignal) => ctx.event.subscribe({ types: [...EVENTS], signal })
type WatchedEvent = ReturnType<typeof subscribe> extends AsyncIterable<infer Event> ? Event : never

async function onEvent(ctx: Plugin.Context, watchers: Map<string, Watcher>, event: WatchedEvent): Promise<void> {
  const sessionID = event.type === "form.created" ? event.data.form.sessionID : event.data.sessionID
  if (event.type === "session.deleted") {
    if (watchers.has(sessionID)) {
      await ctx.storage.remove(WATCH + sessionID)
      return shared.poke()
    }
    for (const watcher of watchers.values()) {
      const task = watcher.forget(sessionID)
      if (task) watcher.wake(`${task}: worker ${sessionID} was deleted`)
    }
    return
  }

  const session = event.type === "session.created" ? event.data : await ctx.session.get({ sessionID })
  const tag = session.metadata?.gilirRun as { orchestrator?: unknown; task?: unknown } | undefined
  const watcher = watchers.get(String(tag?.orchestrator))
  if (!watcher) return
  // Subagents inherit the tag. Their questions count, but only the worker itself can finish.
  const task = String(tag?.task)
  const isWorker = !session.parentID
  if (isWorker) watcher.remember(sessionID, task)

  switch (event.type) {
    case "form.created":
      return watcher.wake(`${task}: session ${sessionID} asks a question`)
    case "permission.asked":
      return watcher.wake(`${task}: session ${sessionID} asks for permission`)
    case "session.execution.succeeded":
      if (isWorker) watcher.wake(`${task}: worker ${sessionID} is idle`)
      return
    case "session.execution.failed":
      if (isWorker) watcher.wake(`${task}: worker ${sessionID} failed`)
      return
    case "session.execution.interrupted":
      // A superseded execution goes straight on with new input.
      if (isWorker && event.data.reason !== "superseded") watcher.wake(`${task}: worker ${sessionID} was interrupted`)
      return
  }
}

async function watch(ctx: Plugin.Context, sessionID: string, registration: Registration): Promise<Watcher> {
  const stop = new AbortController()
  const { signal } = stop
  const { url } = registration
  const stored = (await ctx.storage.get(STATE + sessionID)) as unknown as State | undefined
  const state: State = {
    url,
    cursor: stored?.url === url ? stored.cursor : undefined,
    pending: stored?.pending ?? [],
    workers: stored?.workers ?? {},
  }

  let saving = Promise.resolve()
  let queued = false
  const save = () => {
    if (queued) return
    queued = true
    saving = saving
      .then(() => {
        queued = false
        return ctx.storage.set(STATE + sessionID, JSON.parse(JSON.stringify(state)))
      })
      .catch(() => {})
  }

  let delivering: Promise<void> | undefined
  // How many of the first pending reasons are being sent. A repeat of one of those is news again.
  let sending = 0
  const deliver = async () => {
    while (state.pending.length && !signal.aborted) {
      // Collect a burst, then let a running pass finish: its follow-up covers everything up to then.
      await pause(SETTLE_MS, signal)
      try {
        await unlessAborted(ctx.session.wait({ sessionID }), signal)
        if (signal.aborted) return
        const reasons = [...state.pending]
        sending = reasons.length
        await ctx.session.prompt({ sessionID, text: wakePrompt(registration.prompt, reasons), delivery: "queue" })
        state.pending = state.pending.slice(sending)
        save()
      } catch (error) {
        if ((error as { _tag?: string })._tag === "SessionNotFoundError") {
          await ctx.storage.remove(WATCH + sessionID)
          return shared.poke()
        }
        await pause(RETRY_MS, signal)
      } finally {
        sending = 0
      }
    }
  }
  const start = () => {
    delivering ??= deliver()
      .catch(() => {})
      .finally(() => {
        delivering = undefined
        if (state.pending.length && !signal.aborted) start()
      })
  }
  const wake = (reason: string) => {
    if (!state.pending.includes(reason, sending)) state.pending.push(reason)
    save()
    start()
  }

  if (state.pending.length) start()
  const feed = followFeed({
    url,
    cursor: state.cursor,
    signal,
    onCursor: (cursor) => {
      state.cursor = cursor
      save()
    },
    onEvent: async (event) => {
      // The orchestrator's own writes must not wake it.
      if (event.actor === `agent:${sessionID}`) return
      const reason = await relevance(url, registration, event, signal)
      if (reason && !signal.aborted) wake(reason)
    },
  })

  return {
    registration: JSON.stringify(registration),
    wake,
    remember: (worker, task) => {
      if (state.workers[worker] === task) return
      state.workers[worker] = task
      save()
    },
    forget: (worker) => {
      const task = state.workers[worker]
      if (task === undefined) return
      delete state.workers[worker]
      save()
      return task
    },
    stop: async () => {
      stop.abort()
      await Promise.all([feed, delivering])
      await saving
    },
  }
}

function wakePrompt(prompt: string, reasons: readonly string[]): string {
  const shown = reasons.slice(0, MAX_REASONS).map((reason) => `- ${reason}`)
  if (reasons.length > MAX_REASONS) shown.push(`- and ${reasons.length - MAX_REASONS} more`)
  return `${prompt}\n\nWoken by:\n${shown.join("\n")}`
}

async function scan<Value>(ctx: Plugin.Context, prefix: string): Promise<Map<string, Value>> {
  const found = new Map<string, Value>()
  let after: string | undefined
  do {
    const page = await ctx.storage.scan({ prefix, after })
    for (const { key, value } of page.entries) found.set(key.slice(prefix.length), value as Value)
    after = page.next
  } while (after)
  return found
}

const pause = (ms: number, signal: AbortSignal) => sleep(ms, undefined, { signal }).catch(() => {})

/** Wait for `work`, but no longer than until `signal` aborts. */
async function unlessAborted(work: Promise<unknown>, signal: AbortSignal): Promise<void> {
  if (signal.aborted) return
  const aborted = Promise.withResolvers<void>()
  const abort = () => aborted.resolve()
  signal.addEventListener("abort", abort, { once: true })
  try {
    await Promise.race([work, aborted.promise])
  } finally {
    signal.removeEventListener("abort", abort)
  }
}
