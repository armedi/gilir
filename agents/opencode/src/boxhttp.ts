import type { FormAnswer, PendingPermission, PendingQuestion, PermissionDecision } from "./backend.ts"
import type { SessionExport } from "./transcript.ts"

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

export class BoxHttpError extends Error {
  constructor(
    readonly status: number,
    readonly method: string,
    readonly path: string,
    message: string,
  ) {
    super(`Box OpenCode ${method} ${path} failed (${status}): ${message}`)
    this.name = "BoxHttpError"
  }
}

export interface BoxClientOptions {
  fetch?: typeof fetch
  timeoutMs?: number
}

/** The box's OpenCode HTTP API, authenticated with the random per-box password. */
export function boxClient(port: number, password: string, options: BoxClientOptions = {}) {
  const base = `http://127.0.0.1:${port}`
  const doFetch = options.fetch ?? fetch
  const timeoutMs = options.timeoutMs ?? 20_000
  const auth = `Basic ${Buffer.from(`opencode:${password}`).toString("base64")}`
  const redact = (value: string) => value.replaceAll(password, "[redacted]")

  async function raw(
    method: string,
    path: string,
    body?: unknown,
    signal?: AbortSignal,
    accept = "application/json",
    requestTimeoutMs = timeoutMs,
  ): Promise<Response> {
    const signalOptions = signal
      ? { signal }
      : { signal: AbortSignal.timeout(requestTimeoutMs) }
    let response: Response
    try {
      response = await doFetch(`${base}${path}`, {
        method,
        headers: {
          Authorization: auth,
          Accept: accept,
          ...(body === undefined ? {} : { "Content-Type": "application/json" }),
        },
        redirect: "error",
        body: body === undefined ? undefined : JSON.stringify(body),
        ...signalOptions,
      })
    } catch (error) {
      if ((error as { name?: string }).name === "AbortError") throw error
      throw new Error(`Box OpenCode ${method} ${path} failed: ${redact(String((error as Error)?.message ?? error))}`)
    }
    return response
  }

  async function requestRaw(
    method: string,
    path: string,
    body?: unknown,
    requestTimeoutMs = timeoutMs,
  ): Promise<unknown> {
    const response = await raw(method, path, body, undefined, "application/json", requestTimeoutMs)
    const text = await response.text()
    let parsed: unknown
    if (text.trim()) {
      try {
        parsed = JSON.parse(text)
      } catch {
        if (!response.ok) throw new BoxHttpError(response.status, method, path, redact(text).trim().slice(0, 300))
        throw new Error(`Box OpenCode ${method} ${path} returned invalid JSON`)
      }
    }
    if (!response.ok) {
      const error = isRecord(parsed) ? parsed.error : undefined
      const detail =
        isRecord(error) && typeof error.message === "string"
          ? error.message
          : isRecord(parsed) && typeof parsed.message === "string"
            ? parsed.message
            : isRecord(error) && typeof error.type === "string"
              ? error.type
              : text.trim() || response.statusText
      throw new BoxHttpError(response.status, method, path, redact(String(detail)).slice(0, 300))
    }
    return parsed
  }

  async function request(
    method: string,
    path: string,
    body?: unknown,
    requestTimeoutMs = timeoutMs,
  ): Promise<unknown> {
    const parsed = await requestRaw(method, path, body, requestTimeoutMs)
    if (isRecord(parsed) && "data" in parsed) return parsed.data
    return parsed
  }

  const locationQuery = (worktree: string) => `location[directory]=${encodeURIComponent(worktree)}`

  async function session(sessionID: string): Promise<any | undefined> {
    try {
      return await request("GET", `/api/session/${encodeURIComponent(sessionID)}`)
    } catch (error) {
      if (error instanceof BoxHttpError && error.status === 404) return undefined
      throw error
    }
  }

  return {
    port,
    location: async (worktree: string) =>
      request("GET", `/api/location?${locationQuery(worktree)}`),
    session,
    active: async (): Promise<Set<string>> => {
      const value = await request("GET", "/api/session/active")
      if (isRecord(value)) return new Set(Object.keys(value))
      return new Set()
    },
    sessionsIn: async (worktree: string): Promise<string[]> => {
      const value = await request("GET", `/api/session?directory=${encodeURIComponent(worktree)}&limit=1000`)
      const data = isRecord(value) ? value.data : value
      if (!Array.isArray(data)) return []
      return data
        .map((item) => (isRecord(item) && typeof item.id === "string" ? item.id : undefined))
        .filter((id): id is string => !!id)
    },
    sessionsByParent: async (parentID: string): Promise<string[]> => {
      const ids: string[] = []
      let cursor: string | undefined
      do {
        const query =
          `parentID=${encodeURIComponent(parentID)}&limit=100` +
          (cursor === undefined ? "" : `&cursor=${encodeURIComponent(cursor)}`)
        const value = await requestRaw("GET", `/api/session?${query}`)
        const data = isRecord(value) && Array.isArray(value.data) ? value.data : Array.isArray(value) ? value : undefined
        if (!Array.isArray(data)) throw new Error("Box OpenCode session list did not return a list")
        for (const item of data) {
          if (isRecord(item) && typeof item.id === "string" && !ids.includes(item.id)) ids.push(item.id)
        }
        cursor =
          isRecord(value) && isRecord(value.cursor) && typeof value.cursor.next === "string" && value.cursor.next
            ? value.cursor.next
            : undefined
      } while (cursor !== undefined)
      return ids
    },
    exportSession: async (sessionID: string): Promise<SessionExport> => {
      const value = await request(
        "GET",
        `/api/experimental/session/${encodeURIComponent(sessionID)}/export`,
        undefined,
        120_000,
      )
      if (!isRecord(value) || !isRecord(value.info) || !Array.isArray(value.messages)) {
        throw new Error(`Box OpenCode export of session ${sessionID} had an unexpected shape`)
      }
      return { info: value.info as Record<string, any>, messages: value.messages }
    },
    forms: async (worktree: string): Promise<PendingQuestion[]> => {
      const value = await request("GET", `/api/form?${locationQuery(worktree)}`)
      if (!Array.isArray(value)) throw new Error("Box OpenCode form list did not return a list")
      return value.map(questionFrom)
    },
    permissions: async (worktree: string): Promise<PendingPermission[]> => {
      const value = await request("GET", `/api/permission/request?${locationQuery(worktree)}`)
      if (!Array.isArray(value)) throw new Error("Box OpenCode permission list did not return a list")
      return value.map(permissionFrom)
    },
    messages: async (sessionID: string): Promise<any[]> => {
      const value = await request(
        "GET",
        `/api/session/${encodeURIComponent(sessionID)}/message?limit=5&order=desc`,
      )
      const data = isRecord(value) ? value.data : value
      if (!Array.isArray(data)) throw new Error("Box OpenCode message list did not return a list")
      return data
    },
    createSession: async (body: Record<string, unknown>): Promise<any> => {
      const value = await request("POST", "/api/session", body)
      if (!isRecord(value) || typeof value.id !== "string") throw new Error("Box OpenCode session create had no ID")
      return value
    },
    prompt: async (sessionID: string, text: string): Promise<void> => {
      await request("POST", `/api/session/${encodeURIComponent(sessionID)}/prompt`, { text })
    },
    interrupt: async (sessionID: string): Promise<void> => {
      await request("POST", `/api/session/${encodeURIComponent(sessionID)}/interrupt`, {})
    },
    formReply: async (sessionID: string, formID: string, answer: FormAnswer): Promise<void> => {
      await request(
        "POST",
        `/api/session/${encodeURIComponent(sessionID)}/form/${encodeURIComponent(formID)}/reply`,
        { answer },
      )
    },
    formCancel: async (sessionID: string, formID: string, message?: string): Promise<void> => {
      const query = message === undefined ? "" : `?message=${encodeURIComponent(message)}`
      await request(
        "DELETE",
        `/api/session/${encodeURIComponent(sessionID)}/form/${encodeURIComponent(formID)}${query}`,
      )
    },
    permissionReply: async (
      sessionID: string,
      requestID: string,
      decision: PermissionDecision,
      message?: string,
    ): Promise<void> => {
      await request(
        "POST",
        `/api/session/${encodeURIComponent(sessionID)}/permission/${encodeURIComponent(requestID)}/reply`,
        { decision, ...(message === undefined ? {} : { message }) },
      )
    },
    createCredential: async (body: Record<string, unknown>): Promise<void> => {
      await request("POST", "/api/credential", body)
    },
    /** Follow the server-sent event stream until `signal` aborts or the stream ends. */
    events: async (
      types: ReadonlySet<string>,
      signal: AbortSignal,
      onEvent: (type: string, data: unknown) => void,
    ): Promise<void> => {
      const response = await raw("GET", "/api/event", undefined, signal, "text/event-stream")
      if (!response.ok || !response.body) {
        throw new BoxHttpError(response.status, "GET", "/api/event", response.statusText || "no stream")
      }
      const reader = response.body.getReader()
      const decoder = new TextDecoder()
      let buffer = ""
      try {
        while (!signal.aborted) {
          const { value, done } = await reader.read()
          if (done) return
          buffer += decoder.decode(value, { stream: true })
          const frames = buffer.split("\n\n")
          buffer = frames.pop() ?? ""
          for (const frame of frames) {
            let type = ""
            let data: unknown
            for (const line of frame.split("\n")) {
              if (line.startsWith("event:")) type = line.slice(6).trim()
              else if (line.startsWith("data:")) {
                const rawData = line.slice(5).trim()
                try {
                  data = JSON.parse(rawData)
                } catch {
                  data = rawData
                }
              }
            }
            if (!type && isRecord(data) && typeof data.type === "string") type = data.type
            if (type && (types.size === 0 || types.has(type))) onEvent(type, data)
          }
        }
      } finally {
        reader.cancel().catch(() => {})
      }
    },
  }
}

export type BoxClient = ReturnType<typeof boxClient>

function isText(value: unknown): value is string {
  return typeof value === "string" && value.trim() !== ""
}

function questionFrom(item: unknown): PendingQuestion {
  if (!isRecord(item) || !isText(item.id) || !isText(item.sessionID)) {
    throw new Error("Box OpenCode form list returned an unexpected form")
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
    throw new Error("Box OpenCode permission list returned an unexpected request")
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
