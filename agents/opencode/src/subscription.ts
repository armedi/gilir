import { randomUUID } from "node:crypto"
import { setTimeout as sleep } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import { followFeed, relevance, type Scope } from "./feed.ts"

/** What an orchestrator asked for, stored under `subscription/<session-id>`. */
export interface Subscription extends Scope {
  readonly url: string
  readonly prompt: string
}

/** How far a subscriber has been served, stored under `state/<session-id>`. */
interface State {
  /** The Gilir that `cursor` belongs to. */
  url: string
  cursor?: number
  /** Reasons for the next wake, kept until it is delivered. */
  pending: string[]
  /** Task by worker session. A deleted session can no longer be asked for its metadata. */
  workers: Record<string, string>
}

/** An orchestrator that is being served. */
interface Subscriber {
  readonly subscription: string
  readonly wake: (reason: string) => void
  readonly remember: (worker: string, task: string) => void
  readonly forget: (worker: string) => string | undefined
  readonly stop: () => Promise<void>
}

const SUBSCRIPTION = "subscription/"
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
 * of them serves the subscriptions at a time.
 */
const SHARED = Symbol.for("opencode-gilir.subscriptions")
const shared: { turn: Promise<unknown>; poke: () => void } = ((globalThis as any)[SHARED] ??= {
  turn: Promise.resolve(),
  poke: () => {},
})

/** Subscribe an orchestrator, replacing its earlier subscription. */
export async function subscribe(ctx: Plugin.Context, sessionID: string, subscription: Subscription): Promise<void> {
  await ctx.storage.set(SUBSCRIPTION + sessionID, JSON.parse(JSON.stringify(subscription)))
  shared.poke()
}

/** End a subscription, and with it the wakes that are still held. */
export async function unsubscribe(ctx: Plugin.Context, sessionID: string): Promise<void> {
  await ctx.storage.remove(SUBSCRIPTION + sessionID)
  shared.poke()
}

/** Serve every subscription once it is this copy's turn. Returns the cleanup. */
export function serveSubscriptions(ctx: Plugin.Context): () => Promise<void> {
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
  const subscribers = new Map<string, Subscriber>()
  const owner = randomUUID()

  const drop = async (sessionID: string) => {
    const subscriber = subscribers.get(sessionID)
    subscribers.delete(sessionID)
    await subscriber?.stop()
  }

  let poked = Promise.withResolvers<void>()
  shared.poke = () => poked.resolve()

  const events = (async () => {
    for await (const event of sessionEvents(ctx, signal)) {
      if (subscribers.size) await onEvent(ctx, subscribers, event).catch(() => {})
    }
  })()
    .catch(() => {})
    // Without events there is nothing to lead; start over.
    .finally(() => failed.abort())

  try {
    while (!signal.aborted) {
      poked = Promise.withResolvers<void>()
      const subscriptions = await scan<Subscription>(ctx, SUBSCRIPTION)
      const lease = subscriptions.size ? await takeLease(ctx, owner) : "none"
      for (const [sessionID, subscriber] of subscribers) {
        const subscription = subscriptions.get(sessionID)
        if (lease === "none" || JSON.stringify(subscription) !== subscriber.subscription) await drop(sessionID)
        if (!subscription) await ctx.storage.remove(STATE + sessionID)
      }
      if (lease !== "none") {
        for (const [sessionID, subscription] of subscriptions) {
          if (subscribers.has(sessionID)) continue
          const subscriber = await serve(ctx, sessionID, subscription)
          subscribers.set(sessionID, subscriber)
          if (lease === "recovered") subscriber.wake("OpenCode did not shut down cleanly; events may have been missed")
        }
      }
      if (!subscriptions.size) await releaseLease(ctx, owner)
      // Another OpenCode process on the same data can change subscriptions too, hence the beat.
      await unlessAborted(
        subscriptions.size ? Promise.race([poked.promise, pause(BEAT_MS, signal)]) : poked.promise,
        signal,
      )
    }
  } finally {
    failed.abort()
    await Promise.all([...subscribers.keys()].map(drop))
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

const sessionEvents = (ctx: Plugin.Context, signal: AbortSignal) => ctx.event.subscribe({ types: [...EVENTS], signal })
type SessionEvent = ReturnType<typeof sessionEvents> extends AsyncIterable<infer Event> ? Event : never

async function onEvent(ctx: Plugin.Context, subscribers: Map<string, Subscriber>, event: SessionEvent): Promise<void> {
  const sessionID = event.type === "form.created" ? event.data.form.sessionID : event.data.sessionID
  if (event.type === "session.deleted") {
    if (subscribers.has(sessionID)) return unsubscribe(ctx, sessionID)
    for (const subscriber of subscribers.values()) {
      const task = subscriber.forget(sessionID)
      if (task) subscriber.wake(`${task}: worker ${sessionID} was deleted`)
    }
    return
  }

  const session = event.type === "session.created" ? event.data : await ctx.session.get({ sessionID })
  const tag = session.metadata?.gilirRun as { orchestrator?: unknown; task?: unknown } | undefined
  const subscriber = subscribers.get(String(tag?.orchestrator))
  if (!subscriber) return
  // Subagents inherit the tag. Their questions count, but only the worker itself can finish.
  const task = String(tag?.task)
  const isWorker = !session.parentID
  if (isWorker) subscriber.remember(sessionID, task)

  switch (event.type) {
    case "form.created":
      return subscriber.wake(`${task}: session ${sessionID} asks a question`)
    case "permission.asked":
      return subscriber.wake(`${task}: session ${sessionID} asks for permission`)
    case "session.execution.succeeded":
      if (isWorker) subscriber.wake(`${task}: worker ${sessionID} is idle`)
      return
    case "session.execution.failed":
      if (isWorker) subscriber.wake(`${task}: worker ${sessionID} failed`)
      return
    case "session.execution.interrupted":
      // A superseded execution goes straight on with new input.
      if (isWorker && event.data.reason !== "superseded") subscriber.wake(`${task}: worker ${sessionID} was interrupted`)
      return
  }
}

async function serve(ctx: Plugin.Context, sessionID: string, subscription: Subscription): Promise<Subscriber> {
  const stop = new AbortController()
  const { signal } = stop
  const { url } = subscription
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
        await ctx.session.prompt({ sessionID, text: wakePrompt(subscription.prompt, reasons), delivery: "queue" })
        state.pending = state.pending.slice(sending)
        save()
      } catch (error) {
        if ((error as { _tag?: string })._tag === "SessionNotFoundError") return unsubscribe(ctx, sessionID)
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
      const reason = await relevance(url, subscription, event, signal)
      if (reason && !signal.aborted) wake(reason)
    },
  })

  return {
    subscription: JSON.stringify(subscription),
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
