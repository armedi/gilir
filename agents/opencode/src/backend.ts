import type { Plugin } from "@opencode/plugin"
import { localWorkerBackend, type LocalWorkerOptions } from "./local.ts"

export type WorkerState = "running" | "asking" | "finished" | "failed" | "interrupted" | "stopped" | "missing"

export interface PendingQuestion {
  id: string
  sessionID: string
  title?: string
  fields: readonly unknown[]
  metadata?: Record<string, unknown>
  [key: string]: unknown
}

export interface PendingPermission {
  id: string
  sessionID: string
  action: string
  resources: readonly string[]
  message?: string
  metadata?: Record<string, unknown>
  save?: readonly string[]
  source?: unknown
  [key: string]: unknown
}

export interface WorkerStatus {
  session: string
  state: WorkerState
  worktree: string | null
  questions: PendingQuestion[]
  permissions: PendingPermission[]
  lastAssistantText: string | null
  error: string | null
}

export interface CollectedWorker {
  worktree: string
  head: string
  clean: boolean
}

export type FormAnswer = Record<string, string | number | boolean | string[]>
export type PermissionDecision = "once" | "always" | "reject"

export type WorkerAction =
  | { type: "prompt"; text: string }
  | { type: "answer"; form: string; answer: FormAnswer }
  | { type: "permission"; request: string; decision: PermissionDecision; message?: string }
  | { type: "cancel"; form: string; message?: string }
  | { type: "interrupt" }

/** The operations the gilir:run tools perform on one worker session. */
export interface WorkerBackend {
  status(): Promise<WorkerStatus>
  message(action: WorkerAction): Promise<void>
  collect(): Promise<CollectedWorker>
  close(): Promise<void>
}

/** The single place that chooses how a worker session is reached. Remote workers will join here. */
export function workerBackend(
  ctx: Plugin.Context,
  session: string,
  options?: LocalWorkerOptions,
): WorkerBackend {
  return localWorkerBackend(ctx, session, options)
}
