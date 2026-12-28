import { setTimeout as sleep } from "node:timers/promises"

/** The part of Gilir an orchestrator works on. An empty list does not restrict. */
export interface Scope {
  readonly repos: readonly number[]
  readonly projects: readonly number[]
  readonly tasks: readonly string[]
}

export interface GilirEvent {
  readonly id: number
  /** Epoch milliseconds. */
  readonly timestamp: number
  readonly actor: string
  readonly type: string
  readonly data: Record<string, any>
}

interface Task {
  readonly id: string
  readonly repo_id: number
  readonly project_id: number
}

const RELEVANT = /^(task\.(created|updated|deleted|status_changed|commented|comment_\w+)|dependency\.\w+)$/
const MAX_RETRY_MS = 60_000
// Gilir sends a keepalive every 15 seconds, so a longer silence is a dead connection.
const SILENCE_MS = 50_000
// Gilir sends the history without pausing, so a pause this long is its end. Ending
// it too early only makes old events look new, which costs one needless pass.
const HISTORY_GAP_MS = 1000

/**
 * Follow Gilir's event feed until `signal` aborts, reconnecting after `cursor`.
 *
 * Without a cursor it reads the history once, only to learn where the feed ends:
 * the server does not say where a fresh stream starts, and a connection lost
 * before its first event could not be resumed. Events from `since` on are not
 * history, even when they arrive with it.
 */
export async function followFeed(input: {
  readonly url: string
  readonly cursor: number | undefined
  readonly since: number
  readonly signal: AbortSignal
  readonly onEvent: (event: GilirEvent) => Promise<void>
  readonly onCursor: (cursor: number) => void
}): Promise<void> {
  const { url, signal } = input
  let cursor = input.cursor
  let retry = 1000
  while (!signal.aborted) {
    const connection = new AbortController()
    const abort = () => connection.abort()
    signal.addEventListener("abort", abort, { once: true })
    let silence = setTimeout(abort, SILENCE_MS)
    let history: ReturnType<typeof setTimeout> | undefined
    try {
      const response = await fetch(`${url}/api/v1/events`, {
        headers: { accept: "text/event-stream", "last-event-id": String(cursor ?? 0) },
        signal: connection.signal,
      })
      if (!response.ok || !response.body) throw new Error(`Gilir answered ${response.status}`)
      const decoder = new TextDecoder()
      let buffer = ""
      let seen = cursor ?? 0
      for await (const chunk of response.body) {
        clearTimeout(silence)
        silence = setTimeout(abort, SILENCE_MS)
        retry = 1000
        if (cursor === undefined) {
          clearTimeout(history)
          history = setTimeout(() => input.onCursor((cursor = seen)), HISTORY_GAP_MS)
        }
        buffer += decoder.decode(chunk, { stream: true })
        const frames = buffer.split("\n\n")
        buffer = frames.pop()!
        for (const frame of frames) {
          const data = frame.split("\n").find((line) => line.startsWith("data: "))
          if (!data) continue
          const event = JSON.parse(data.slice(6)) as GilirEvent
          seen = event.id
          if (cursor === undefined && event.timestamp < input.since) continue
          // Handling an event can take a while, and must not count as silence or as the end of the history.
          clearTimeout(silence)
          clearTimeout(history)
          await input.onEvent(event)
          if (signal.aborted) return
          input.onCursor((cursor = seen))
          silence = setTimeout(abort, SILENCE_MS)
        }
      }
    } catch {
      // Unreachable, restarted or cut off: all are retried.
    } finally {
      clearTimeout(silence)
      clearTimeout(history)
      signal.removeEventListener("abort", abort)
      connection.abort()
    }
    await sleep(retry, undefined, { signal }).catch(() => {})
    retry = Math.min(retry * 2, MAX_RETRY_MS)
  }
}

/** Say what happened if it can matter to an orchestrator of `scope`, or return undefined. */
export async function relevance(
  url: string,
  scope: Scope,
  event: GilirEvent,
  signal: AbortSignal,
): Promise<string | undefined> {
  if (!RELEVANT.test(event.type)) return
  const { data } = event
  const id: string = data.task?.id ?? data.comment?.task_id ?? data.task_id
  const change = event.type === "task.status_changed" ? `${data.old} -> ${data.new}` : event.type
  const summary = `${id}: ${change} by ${event.actor.replace(/\s+/g, " ").slice(0, 80)}`

  // A deleted task cannot be looked up, but its event says where it was. It blocked nothing: Gilir refuses to delete a blocker.
  const task: Task | undefined =
    event.type === "task.deleted"
      ? data.repo_id === undefined
        ? undefined
        : { id, repo_id: data.repo_id, project_id: data.project_id }
      : (data.task ?? (await rpc(url, "task.show", { id }, signal))?.task)
  if (!task || inScope(scope, task)) return summary
  if (data.old?.repo_id !== undefined && inScope(scope, { ...task, repo_id: data.old.repo_id })) return summary
  // Finishing a task elsewhere can make one in scope ready.
  if (data.new === "done" && (await hasReady(url, scope, signal))) return summary
}

function inScope(scope: Scope, task: Task): boolean {
  return (
    (!scope.repos.length || scope.repos.includes(task.repo_id)) &&
    (!scope.projects.length || scope.projects.includes(task.project_id)) &&
    (!scope.tasks.length || scope.tasks.includes(task.id))
  )
}

async function hasReady(url: string, scope: Scope, signal: AbortSignal): Promise<boolean> {
  const result = await rpc(url, "task.list", { ready: true, limit: 0 }, signal)
  // When Gilir does not answer, a needless pass is better than a missed one.
  return !result || result.tasks.some((task: Task) => inScope(scope, task))
}

async function rpc(url: string, command: string, args: object, signal: AbortSignal): Promise<any> {
  try {
    const response = await fetch(`${url}/api/v1/rpc`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ command, args }),
      signal: AbortSignal.any([signal, AbortSignal.timeout(10_000)]),
    })
    return ((await response.json()) as any).result
  } catch {
    return undefined
  }
}
