import { readFile } from "node:fs/promises"
import { homedir } from "node:os"
import { join } from "node:path"

export type TranscriptOutcome = "landed" | "blocked" | "given-up"

export interface SessionExport {
  info: Record<string, any>
  messages: unknown[]
}

export interface SessionSource {
  exportSession(sessionID: string): Promise<SessionExport>
  sessionsByParent(parentID: string): Promise<string[]>
}

export interface OrchestratorClient {
  importSession(body: {
    info: Record<string, any>
    messages: unknown[]
    location: { directory: string }
  }): Promise<void>
  removeSession(sessionID: string): Promise<void>
}

export interface LocalOrchestratorOptions {
  baseURL?: string
  password?: string
  fetch?: typeof fetch
  env?: NodeJS.ProcessEnv
}

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error)
}

/** Locate the OpenCode server this plugin runs in or talks to through the background service. */
export async function localOrchestratorClient(options: LocalOrchestratorOptions = {}): Promise<OrchestratorClient> {
  let baseURL = options.baseURL
  let password = options.password
  if (!baseURL) {
    const env = options.env ?? process.env
    const home = env.HOME || homedir()
    const serviceFile = join(
      env.XDG_STATE_HOME || join(home, ".local/state"),
      "opencode",
      "service.json",
    )
    let raw: unknown
    try {
      raw = JSON.parse(await readFile(serviceFile, "utf8"))
    } catch (error) {
      throw new Error(`Cannot reach the orchestrating OpenCode at ${serviceFile}: ${messageOf(error)}`)
    }
    if (!isRecord(raw) || typeof raw.url !== "string" || !raw.url.trim()) {
      throw new Error(`Cannot reach the orchestrating OpenCode: ${serviceFile} has no server URL`)
    }
    baseURL = raw.url.trim().replace(/\/+$/, "")
    if (password === undefined && typeof raw.password === "string") password = raw.password
  } else {
    baseURL = baseURL.replace(/\/+$/, "")
  }

  const doFetch = options.fetch ?? fetch
  const auth = password ? `Basic ${Buffer.from(`opencode:${password}`).toString("base64")}` : undefined
  const redact = (text: string) => (password ? text.replaceAll(password, "[redacted]") : text)

  async function request(method: string, path: string, body?: unknown): Promise<unknown> {
    let response: Response
    try {
      response = await doFetch(`${baseURL}${path}`, {
        method,
        headers: {
          Accept: "application/json",
          ...(auth ? { Authorization: auth } : {}),
          ...(body === undefined ? {} : { "Content-Type": "application/json" }),
        },
        redirect: "error",
        body: body === undefined ? undefined : JSON.stringify(body),
        signal: AbortSignal.timeout(120_000),
      })
    } catch (error) {
      if ((error as { name?: string }).name === "AbortError") throw error
      throw new Error(`OpenCode ${method} ${path} failed: ${redact(messageOf(error))}`)
    }
    const text = await response.text()
    let parsed: unknown
    if (text.trim()) {
      try {
        parsed = JSON.parse(text)
      } catch {
        if (!response.ok) throw new Error(`OpenCode ${method} ${path} failed (${response.status}): ${redact(text.trim().slice(0, 300))}`)
        throw new Error(`OpenCode ${method} ${path} returned invalid JSON`)
      }
    }
    if (!response.ok) {
      const error = isRecord(parsed) ? parsed.error : undefined
      const detail =
        isRecord(error) && typeof error.message === "string"
          ? error.message
          : isRecord(parsed) && typeof parsed.message === "string"
            ? parsed.message
            : text.trim() || response.statusText
      const wrapped = new Error(
        `OpenCode ${method} ${path} failed (${response.status}): ${redact(String(detail)).slice(0, 300)}`,
      ) as Error & { status?: number }
      wrapped.status = response.status
      throw wrapped
    }
    return parsed
  }

  return {
    async importSession(body) {
      await request("POST", "/api/experimental/session/import", body)
    },
    async removeSession(sessionID) {
      try {
        await request("DELETE", `/api/session/${encodeURIComponent(sessionID)}`)
      } catch (error) {
        if ((error as { status?: number }).status === 404) return
        throw error
      }
    },
  }
}

/** Export a root session and all descendants, parents before children. */
export async function exportSessionTree(
  source: SessionSource,
  root: string,
): Promise<SessionExport[]> {
  const exported: SessionExport[] = []
  const seen = new Set<string>()
  async function visit(sessionID: string): Promise<void> {
    if (seen.has(sessionID)) return
    seen.add(sessionID)
    const item = await source.exportSession(sessionID)
    if (!isRecord(item.info) || typeof item.info.id !== "string" || !Array.isArray(item.messages)) {
      throw new Error(`Export of session ${sessionID} had an unexpected shape`)
    }
    exported.push(item)
    const children = await source.sessionsByParent(sessionID)
    for (const child of children) await visit(child)
  }
  await visit(root)
  return exported
}

/** Relative data files under the OpenCode data directory that a transcript refers to. */
export function outputReferences(exports: readonly SessionExport[]): string[] {
  const pattern = /\/opencode\/((?:shell\/[0-9a-f]+\/sh_[A-Za-z0-9]+\.out|tool-output\/tool_[A-Za-z0-9]+))/g
  const text = JSON.stringify(exports)
  const found = new Set<string>()
  for (const match of text.matchAll(pattern)) found.add(match[1])
  return [...found]
}

/** Add the Gilir identity and final task facts to every exported session. */
export function annotateExports(
  exports: readonly SessionExport[],
  details: { orchestrator: string; task: string; outcome: TranscriptOutcome; retries: number },
): void {
  for (const item of exports) {
    const info = item.info
    const metadata = isRecord(info.metadata) ? { ...info.metadata } : {}
    const existing = isRecord(metadata.gilirDrain) ? metadata.gilirDrain : {}
    metadata.gilirDrain = {
      ...existing,
      orchestrator: typeof existing.orchestrator === "string" ? existing.orchestrator : details.orchestrator,
      task: typeof existing.task === "string" ? existing.task : details.task,
      outcome: details.outcome,
      retries: details.retries,
    }
    info.metadata = metadata
  }
}
