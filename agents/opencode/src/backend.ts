import type { Plugin } from "@opencode/plugin"
import { boxClose, boxCollect, boxMessage, boxStatus, findBoxBySession, type BoxOptions } from "./boxes.ts"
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

export interface CollectOptions {
  /** For a box worker: a local commit to push to the box so the worker merges or rebases onto it. */
  target?: string
}

export interface CloseOptions {
  /** The local branch the work landed on, so a squash merge there counts as merged. */
  target?: string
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
  collect(options?: CollectOptions): Promise<CollectedWorker>
  close(options?: CloseOptions): Promise<void>
}

export type WorkerBackendOptions = LocalWorkerOptions & BoxOptions

/** The single place that chooses how a worker session is reached. */
export function workerBackend(
  ctx: Plugin.Context,
  session: string,
  options: WorkerBackendOptions = {},
): WorkerBackend {
  const local = localWorkerBackend(ctx, session, options)
  return {
    async status() {
      const record = await findBoxBySession(ctx, session)
      return record ? boxStatus(ctx, record, options) : local.status()
    },
    async message(action) {
      const record = await findBoxBySession(ctx, session)
      return record ? boxMessage(ctx, record, action, options) : local.message(action)
    },
    async collect(input) {
      const record = await findBoxBySession(ctx, session)
      if (record) return boxCollect(ctx, record, input, options)
      if (input?.target !== undefined) throw new Error("Pushing target commits is only supported for box workers")
      return local.collect()
    },
    async close(input) {
      const record = await findBoxBySession(ctx, session)
      return record ? boxClose(ctx, record, input, options) : local.close(input)
    },
  }
}
