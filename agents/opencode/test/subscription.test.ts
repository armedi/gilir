import { afterEach, expect, test } from "bun:test"
import { followFeed, relevance, type GilirEvent } from "../src/feed.ts"
import { serveSubscriptions, subscribe, unsubscribe } from "../src/subscription.ts"

const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

async function until(done: () => boolean, ms = 4500) {
  for (const end = Date.now() + ms; !done(); await Bun.sleep(10)) {
    if (Date.now() > end) throw new Error("timed out")
  }
}

/** A Gilir whose feed sends `events` at once and then stays open. */
function gilir(events: object[]) {
  const server = Bun.serve({
    port: 0,
    idleTimeout: 0,
    fetch: () =>
      new Response(
        new ReadableStream({
          start: (stream) =>
            stream.enqueue(
              new TextEncoder().encode(": hi\n\n" + events.map((e) => `data: ${JSON.stringify(e)}\n\n`).join("")),
            ),
        }),
      ),
  })
  cleanups.push(() => server.stop(true))
  return `http://127.0.0.1:${server.port}`
}

/** An OpenCode with in-memory storage, and a way to emit session events. */
function opencode(metadataBySession: Record<string, any> = {}) {
  const store = new Map<string, any>()
  const prompts: string[] = []
  const queue: object[] = []
  let arrived = Promise.withResolvers<void>()
  const ctx: any = {
    storage: {
      get: async (key: string) => store.get(key),
      set: async (key: string, value: unknown) => void store.set(key, value),
      remove: async (key: string) => void store.delete(key),
      scan: async ({ prefix }: { prefix: string }) => ({
        entries: [...store]
          .filter(([key]) => key.startsWith(prefix))
          .sort(([a], [b]) => (a < b ? -1 : 1))
          .map(([key, value]) => ({ key, value })),
      }),
    },
    session: {
      get: async ({ sessionID }: { sessionID: string }) => ({
        metadata: metadataBySession[sessionID]?.metadata ?? {
          gilirDrain: { orchestrator: "ses_o", task: "GILIR-1" },
        },
      }),
      wait: async () => {},
      prompt: async ({ text }: { text: string }) => void prompts.push(text),
    },
    event: {
      subscribe: async function* ({ signal }: { signal: AbortSignal }) {
        const aborted = new Promise<void>((resolve) => signal.addEventListener("abort", () => resolve()))
        while (!signal.aborted) {
          while (queue.length) yield queue.shift()
          arrived = Promise.withResolvers<void>()
          await Promise.race([arrived.promise, aborted])
        }
      },
    },
  }
  const emit = (type: string, sessionID: string, extra: Record<string, unknown> = {}) => {
    queue.push({ type, data: { sessionID, ...extra } })
    arrived.resolve()
  }
  const news = () => [...store.keys()].filter((key) => key.startsWith("news/"))
  return { ctx, store, prompts, emit, news }
}

const request = (url: string) => ({ url, prompt: "pass", repos: [], projects: [], tasks: [] })

test("a fresh feed skips the history but not an event that arrives with it", async () => {
  const url = gilir([
    { id: 1, timestamp: 100, actor: "user", type: "task.created", data: {} },
    { id: 2, timestamp: 200, actor: "user", type: "task.created", data: {} },
  ])
  const stop = new AbortController()
  const events: number[] = []
  const cursors: number[] = []
  const feed = followFeed({
    url,
    cursor: undefined,
    since: 200,
    signal: stop.signal,
    onEvent: async (event) => void events.push(event.id),
    onCursor: (cursor) => cursors.push(cursor),
  })
  await until(() => cursors.length > 0)
  stop.abort()
  await feed
  expect(events).toEqual([2])
  expect(cursors).toEqual([2])
})

test("a deleted task matters only in its scope", async () => {
  const deleted = (data: object): GilirEvent => ({ id: 1, timestamp: 1, actor: "user", type: "task.deleted", data })
  const scope = { repos: [1], projects: [], tasks: [] }
  const matters = (data: object) => relevance("http://unused", scope, deleted(data), new AbortController().signal)
  expect(await matters({ task_id: "GILIR-1", project_id: 1, repo_id: 1 })).toContain("GILIR-1")
  expect(await matters({ task_id: "GILIR-1", project_id: 1, repo_id: 2 })).toBeUndefined()
})

test("unsubscribing drops held wakes although nobody serves the subscription", async () => {
  const { ctx, store } = opencode()
  await subscribe(ctx, "ses_o", request("http://unused"))
  const { drain } = store.get("subscription/ses_o")
  store.set("state/ses_o", { drain, pending: ["old"] })
  store.set("news/ses_o/1", { drain, reason: "old" })
  await unsubscribe(ctx, "ses_o")
  expect(store.size).toBe(0)
  await subscribe(ctx, "ses_o", request("http://unused"))
  expect(store.get("subscription/ses_o").drain).not.toBe(drain)
})

test("worker events seen without the lease reach the orchestrator through storage", async () => {
  const { ctx, store, prompts, emit, news } = opencode()
  const url = gilir([])
  store.set("lease", { owner: "another process", at: Date.now() })
  await subscribe(ctx, "ses_o", request(url))
  cleanups.push(serveSubscriptions(ctx))
  emit("session.execution.succeeded", "ses_w")
  emit("session.deleted", "ses_w")
  await until(() => news().length === 2)
  expect(prompts).toEqual([])

  // The lease becomes free, and subscribing again makes the plugin look at once.
  store.delete("lease")
  await subscribe(ctx, "ses_o", request(url))
  await until(() => prompts.length > 0)
  expect(prompts[0]).toContain("GILIR-1: worker ses_w is idle")
  expect(prompts[0]).toContain("GILIR-1: worker ses_w was deleted")
  expect(news()).toEqual([])
}, 10_000)


test("copied transcripts and their replacement deletions do not wake the orchestrator", async () => {
  const { ctx, store, prompts, emit } = opencode({
    ses_copy: { metadata: { gilirDrain: { orchestrator: "ses_o", task: "GILIR-1", outcome: "landed", retries: 1 } } },
  })
  const url = gilir([])
  await subscribe(ctx, "ses_o", request(url))
  cleanups.push(serveSubscriptions(ctx))
  store.set("transcript/ses_copy", { task: "GILIR-1", at: 1 })
  // Importing a copy and replacing it must not look like a live worker starting or being deleted.
  emit("session.created", "ses_copy", {
    metadata: { gilirDrain: { orchestrator: "ses_o", task: "GILIR-1", outcome: "landed", retries: 1 } },
  })
  emit("session.execution.succeeded", "ses_copy")
  emit("session.deleted", "ses_copy")
  await Bun.sleep(150)
  expect(prompts).toEqual([])
  // A genuine worker still wakes it.
  emit("session.execution.succeeded", "ses_live")
  await until(() => prompts.some((prompt) => prompt.includes("GILIR-1: worker ses_live is idle")))
})
