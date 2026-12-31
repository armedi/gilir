import { randomUUID } from "node:crypto"
import { setTimeout as sleep } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import { followFeed, relevance, type Scope } from "./feed.ts"

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

/** What an orchestrator asked for, stored under `subscription/<session-id>`. */
export interface Subscription extends Scope {
  /** Stays the same until the orchestrator unsubscribes. What was stored for another drain is void. */
  readonly drain: string
  readonly url: string
  /** When this drain began to follow `url`, in epoch milliseconds. */
  readonly since: number
  readonly prompt: string
}

/** How far a subscriber has been served, stored under `state/<session-id>`. */
interface State {
  drain: string
  /** The Gilir that `cursor` belongs to. */
  url: string
  cursor?: number
  /** Reasons for the next wake, kept until it is delivered. */
  pending: string[]
  /** Task by worker session. A deleted session can no longer be asked for its metadata. */
  workers: Record<string, string>
  /** Stable IDs of remote facts already applied, so a crash-safe resend is not reported twice. */
  delivered?: string[]
}

/** What a session event means to an orchestrator. */
interface News {
  readonly id?: string
  readonly worker?: string
  readonly task?: string
  readonly reason?: string
  /** A deleted session, which may have been a worker. */
  readonly deleted?: string
}

/** An orchestrator that is being served. */
interface Subscriber {
  readonly drain: string
  readonly subscription: string
  readonly wake: (reason: string) => void
  readonly remember: (worker: string, task: string) => void
  readonly forget: (worker: string) => string | undefined
  readonly seen: (id: string) => boolean
  readonly stop: () => Promise<void>
}

const SUBSCRIPTION = "subscription/"
const STATE = "state/"
/** News seen by a process without the lease, stored under `news/<session-id>/<time>`. */
const NEWS = "news/"
let reported = 0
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
export async function subscribe(
  ctx: Plugin.Context,
  sessionID: string,
  request: Omit<Subscription, "drain" | "since">,
): Promise<void> {
  const earlier = (await ctx.storage.get(SUBSCRIPTION + sessionID)) as unknown as Subscription | undefined
  const subscription: Subscription = {
    ...request,
    drain: earlier?.drain ?? randomUUID(),
    since: earlier?.url === request.url ? earlier.since : Date.now(),
  }
  await ctx.storage.set(SUBSCRIPTION + sessionID, JSON.parse(JSON.stringify(subscription)))
  shared.poke()
}

/** End a subscription, and with it the wakes that are still held. */
export async function unsubscribe(ctx: Plugin.Context, sessionID: string): Promise<void> {
  await ctx.storage.remove(SUBSCRIPTION + sessionID)
  // Nobody may be serving it. A process that is can still save its state, but a later drain ignores that.
  await ctx.storage.remove(STATE + sessionID)
  const news = `${NEWS}${sessionID}/`
  for (const key of (await scan(ctx, news)).keys()) await ctx.storage.remove(news + key)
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
      await onEvent(ctx, subscribers, event).catch(() => {})
    }
  })()
    .catch(() => {})
    // Without events there is nothing to lead; start over.
    .finally(() => failed.abort())

  try {
    while (!signal.aborted) {
      poked = Promise.withResolvers<void>()
      // Read before the subscriptions: news without a subscription of its drain is then stale, not early.
      const news = await scan<News & { drain: string }>(ctx, NEWS)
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
        for (const [key, item] of news) {
          const subscriber = subscribers.get(key.slice(0, key.indexOf("/")))
          if (subscriber?.drain === item.drain) apply(subscriber, item)
          await ctx.storage.remove(NEWS + key)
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

async function isCopiedTranscript(ctx: Plugin.Context, sessionID: string): Promise<boolean> {
  try {
    if (await ctx.storage.get(`transcript/${sessionID}`)) return true
    let after: string | undefined
    do {
      const page = await ctx.storage.scan({ prefix: "agent37/box/", after })
      for (const entry of page?.entries ?? []) {
        if (isRecord(entry.value) && entry.value.session === sessionID) return true
      }
      after = page?.next
    } while (after)
  } catch {
    // Storage being unavailable must not make a deletion look like a live worker.
    return true
  }
  return false
}

async function onEvent(ctx: Plugin.Context, subscribers: Map<string, Subscriber>, event: SessionEvent): Promise<void> {
  const sessionID = event.type === "form.created" ? event.data.form.sessionID : event.data.sessionID
  if (event.type === "session.deleted") {
    // Replacing an old local transcript deletes it too; that is not a worker being deleted.
    if (await isCopiedTranscript(ctx, sessionID)) return
    const subscriptions = await scan<Subscription>(ctx, SUBSCRIPTION)
    if (subscriptions.has(sessionID)) return unsubscribe(ctx, sessionID)
    for (const orchestrator of subscriptions.keys()) await report(ctx, subscribers, orchestrator, { deleted: sessionID })
    return
  }

  const session = event.type === "session.created" ? event.data : await ctx.session.get({ sessionID })
  const tag = session.metadata?.gilirDrain as
    | { orchestrator?: unknown; task?: unknown; outcome?: unknown; transcript?: unknown }
    | undefined
  // A copied transcript carries the task's ending; it is history, not a live worker.
  if (!tag || typeof tag.outcome === "string" || tag.transcript === true) return
  // Subagents inherit the tag. Their questions count, but only the worker itself can finish.
  const task = String(tag.task)
  const isWorker = !session.parentID
  const reason = reasonFor(event, sessionID, isWorker)
  await report(ctx, subscribers, String(tag.orchestrator), {
    ...(isWorker ? { worker: sessionID, task } : {}),
    ...(reason ? { reason: `${task}: ${reason}` } : {}),
  })
}

function reasonFor(event: SessionEvent, sessionID: string, isWorker: boolean): string | undefined {
  switch (event.type) {
    case "form.created":
      return `session ${sessionID} asks a question`
    case "permission.asked":
      return `session ${sessionID} asks for permission`
    case "session.execution.succeeded":
      return isWorker ? `worker ${sessionID} is idle` : undefined
    case "session.execution.failed":
      return isWorker ? `worker ${sessionID} failed` : undefined
    case "session.execution.interrupted":
      // A superseded execution goes straight on with new input.
      return isWorker && event.data.reason !== "superseded" ? `worker ${sessionID} was interrupted` : undefined
  }
}

/**
 * Tell a subscription about a remote worker without an OpenCode session event.
 * It goes through storage so it works across plugin locations and survives a
 * restart; the next lead pass applies it just like a session event.
 */
export async function reportWorkerNews(ctx: Plugin.Context, orchestrator: string, news: News): Promise<void> {
  if (!news.worker && !news.deleted && !news.reason) return
  const subscription = (await ctx.storage.get(SUBSCRIPTION + orchestrator)) as unknown as Subscription | undefined
  if (!subscription) return
  const key = `${NEWS}${orchestrator}/${Date.now()}-${String(reported++).padStart(9, "0")}-${randomUUID()}`
  await ctx.storage.set(key, { drain: subscription.drain, ...news })
  shared.poke()
}

/** Hand news to the subscriber, or leave it in storage for the process that holds the lease. */
async function report(
  ctx: Plugin.Context,
  subscribers: Map<string, Subscriber>,
  orchestrator: string,
  news: News,
): Promise<void> {
  if (!news.worker && !news.deleted && !news.reason) return
  const subscriber = subscribers.get(orchestrator)
  if (subscriber) return apply(subscriber, news)
  const subscription = (await ctx.storage.get(SUBSCRIPTION + orchestrator)) as unknown as Subscription | undefined
  if (!subscription) return
  // Keys sort by time, so that news is applied in the order it happened.
  const key = `${NEWS}${orchestrator}/${Date.now()}-${String(reported++).padStart(9, "0")}-${randomUUID()}`
  await ctx.storage.set(key, { drain: subscription.drain, ...news })
}

function apply(subscriber: Subscriber, news: News): void {
  if (news.id && subscriber.seen(news.id)) return
  if (news.worker && news.task) subscriber.remember(news.worker, news.task)
  if (news.reason) subscriber.wake(news.reason)
  if (!news.deleted) return
  const task = subscriber.forget(news.deleted)
  if (task) subscriber.wake(`${task}: worker ${news.deleted} was deleted`)
}

async function serve(ctx: Plugin.Context, sessionID: string, subscription: Subscription): Promise<Subscriber> {
  const stop = new AbortController()
  const { signal } = stop
  const { url, drain } = subscription
  const saved = (await ctx.storage.get(STATE + sessionID)) as unknown as State | undefined
  const stored = saved?.drain === drain ? saved : undefined
  const state: State = {
    drain,
    url,
    cursor: stored?.url === url ? stored.cursor : undefined,
    pending: stored?.pending ?? [],
    workers: stored?.workers ?? {},
    delivered: stored?.delivered ?? [],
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
    since: subscription.since,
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
    drain,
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
    seen: (id) => {
      const delivered = state.delivered ??= []
      if (delivered.includes(id)) return true
      delivered.push(id)
      if (delivered.length > 500) delivered.splice(0, delivered.length - 500)
      save()
      return false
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
