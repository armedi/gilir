import { isAbsolute } from "node:path"
import type { Plugin } from "@opencode/plugin"
import { workerBackend, type FormAnswer, type PermissionDecision, type WorkerAction } from "./backend.ts"
import { subscribe, unsubscribe, type Subscription } from "./subscription.ts"
import { buildTemplate } from "./template.ts"
import { startWorker, type Worker } from "./worker.ts"

const TASK_ID = { type: "string", pattern: "^GILIR-[0-9]+$" } as const
const OPTIONS = { namespace: "gilir", codemode: true } as const
const SESSION = { type: "string", minLength: 1, description: "The worker's session ID" } as const

// OpenCode shows the input schemas to the agent but does not enforce them.
function check(valid: boolean, message: string): void {
  if (!valid) throw new Error(message)
}
const isText = (value: unknown) => typeof value === "string" && value.trim() !== ""
const isTaskID = (value: unknown) => typeof value === "string" && /^GILIR-[0-9]+$/.test(value)
const isListOf = (value: unknown, valid: (item: unknown) => boolean) => Array.isArray(value) && value.every(valid)
const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)
const isFormValue = (value: unknown) =>
  isText(value) ||
  (typeof value === "number" && Number.isFinite(value)) ||
  typeof value === "boolean" ||
  (Array.isArray(value) && value.every(isText))
const isAnswer = (value: unknown): value is { form: string; values: FormAnswer } =>
  isRecord(value) &&
  isText(value.form) &&
  isRecord(value.values) &&
  Object.values(value.values).every(isFormValue)
const isPermission = (value: unknown): value is { request: string; decision: PermissionDecision; message?: string } =>
  isRecord(value) &&
  isText(value.request) &&
  (value.decision === "once" || value.decision === "always" || value.decision === "reject") &&
  (value.message === undefined || typeof value.message === "string")

/** Add the tools for the Gilir skills. */
export async function addTools(ctx: Plugin.Context): Promise<void> {
  await ctx.tool.transform((editor) => {
    editor.namespace({ name: "gilir", description: "Workers, wake-ups and Agent37 templates for Gilir skills" })
    editor.add({
      name: "build_template",
      description: "For gilir:template only. Build or refresh the configured Agent37 VM template. Incurs cloud charges.",
      input: { type: "object", properties: {}, additionalProperties: false },
      options: OPTIONS,
      execute: async (input, context) => {
        check(isRecord(input) && !Object.keys(input).length, "build_template takes no options")
        return { content: await buildTemplate(ctx, { signal: context.signal }) }
      },
    })
    editor.add({
      name: "start_worker",
      description:
        "For the gilir:run skill only. Start a worker as an independent session in an existing worktree and return its " +
        "session ID. This session is woken when the worker stops or asks something, if it is subscribed.",
      input: {
        type: "object",
        properties: {
          task: TASK_ID,
          title: { type: "string", minLength: 1, description: "The task's title" },
          worktree: { type: "string", pattern: "^/", description: "Absolute path of the worktree" },
          brief: { type: "string", pattern: "\\S", description: "The prompt; all the worker gets to know" },
          model: { type: "string", description: "provider/model#variant; omit for OpenCode's default model" },
        },
        required: ["task", "title", "worktree", "brief"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input, context) => {
        const worker = input as Worker
        check(isTaskID(worker.task), "task must be a GILIR-<n> ID")
        check(isText(worker.title), "title is required")
        check(isText(worker.worktree) && isAbsolute(worker.worktree), "worktree must be an absolute path")
        check(isText(worker.brief), "brief is required")
        check(worker.model === undefined || isText(worker.model), "model must be provider/model#variant")
        return { content: await startWorker(ctx, context.sessionID, worker) }
      },
    })
    editor.add({
      name: "worker_status",
      description:
        "For the gilir:run skill only. Inspect one worker session and return JSON with its state (running, asking, " +
        "finished, failed, interrupted, stopped, missing), pending questions and permissions from it and its subagents " +
        "in the worktree, its last assistant text, any error and its worktree.",
      input: {
        type: "object",
        properties: { session: SESSION },
        required: ["session"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const { session } = input as { session?: unknown }
        check(isText(session), "session is required")
        return { content: JSON.stringify(await workerBackend(ctx, session as string).status(), null, 2) }
      },
    })
    editor.add({
      name: "message_worker",
      description:
        "For the gilir:run skill only. Send exactly one thing to a worker session: a `prompt`, an `answer` to a " +
        "pending question ({ form, values }), a `permission` decision ({ request, decision, message? }), a `cancel` " +
        "of a pending question (its ID), or `interrupt: true`.",
      input: {
        type: "object",
        properties: {
          session: SESSION,
          prompt: { type: "string", minLength: 1, description: "A prompt for the worker" },
          answer: {
            type: "object",
            properties: {
              form: { type: "string", minLength: 1, description: "Pending question ID" },
              values: {
                type: "object",
                additionalProperties: {
                  anyOf: [
                    { type: "string" },
                    { type: "number" },
                    { type: "boolean" },
                    { type: "array", items: { type: "string" } },
                  ],
                },
              },
            },
            required: ["form", "values"],
            additionalProperties: false,
          },
          permission: {
            type: "object",
            properties: {
              request: { type: "string", minLength: 1, description: "Pending permission ID" },
              decision: { type: "string", enum: ["once", "always", "reject"] },
              message: { type: "string" },
            },
            required: ["request", "decision"],
            additionalProperties: false,
          },
          cancel: { type: "string", minLength: 1, description: "Pending question ID to cancel" },
          interrupt: { type: "boolean", description: "Interrupt the worker's current run" },
        },
        required: ["session"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const message = input as Record<string, unknown>
        const session = message.session
        check(isText(session), "session is required")
        const chosen = ["prompt", "answer", "permission", "cancel", "interrupt"].filter(
          (key) => message[key] !== undefined,
        )
        check(
          chosen.length === 1,
          "provide exactly one of prompt, answer, permission, cancel or interrupt",
        )
        let action: WorkerAction
        switch (chosen[0]) {
          case "prompt":
            check(isText(message.prompt), "prompt must be non-empty text")
            action = { type: "prompt", text: message.prompt as string }
            break
          case "answer":
            check(isAnswer(message.answer), "answer must be { form, values } with form and field values")
            action = {
              type: "answer",
              form: (message.answer as { form: string }).form,
              answer: (message.answer as { values: FormAnswer }).values,
            }
            break
          case "permission":
            check(
              isPermission(message.permission),
              "permission must be { request, decision: once|always|reject, message? }",
            )
            action = {
              type: "permission",
              request: (message.permission as { request: string }).request,
              decision: (message.permission as { decision: PermissionDecision }).decision,
              ...((message.permission as { message?: string }).message === undefined
                ? {}
                : { message: (message.permission as { message: string }).message }),
            }
            break
          case "cancel":
            check(isText(message.cancel), "cancel must be a pending question ID")
            action = { type: "cancel", form: message.cancel as string }
            break
          default:
            check(message.interrupt === true, "interrupt must be true")
            action = { type: "interrupt" }
        }
        await workerBackend(ctx, session as string).message(action)
        const content: Record<WorkerAction["type"], string> = {
          prompt: `Prompt sent to worker ${session}.`,
          answer: `Answered question ${action.type === "answer" ? action.form : ""} for worker ${session}.`,
          permission: `Answered permission ${action.type === "permission" ? action.request : ""} for worker ${session}.`,
          cancel: `Cancelled question ${action.type === "cancel" ? action.form : ""} for worker ${session}.`,
          interrupt: `Interrupted worker ${session}.`,
        }
        return { content: content[action.type] }
      },
    })
    editor.add({
      name: "collect_worker",
      description:
        "For the gilir:run skill only. Make one worker's result available in the local worktree (already there for a " +
        "local worker) and return JSON with its worktree, HEAD and whether the worktree is clean.",
      input: {
        type: "object",
        properties: { session: SESSION },
        required: ["session"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const { session } = input as { session?: unknown }
        check(isText(session), "session is required")
        return { content: JSON.stringify(await workerBackend(ctx, session as string).collect(), null, 2) }
      },
    })
    editor.add({
      name: "close_worker",
      description:
        "For the gilir:run skill only. Remove one worker's worktree without force. Refuses with a clear reason " +
        "when it has uncommitted or unmerged work.",
      input: {
        type: "object",
        properties: { session: SESSION },
        required: ["session"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const { session } = input as { session?: unknown }
        check(isText(session), "session is required")
        await workerBackend(ctx, session as string).close()
        return { content: `Closed worker ${session}.` }
      },
    })
    editor.add({
      name: "subscribe",
      description:
        "For the gilir:run skill only. Wake this session with `prompt` and the reasons when one of its workers goes idle, " +
        "fails, is interrupted, is deleted or asks something, or when someone else changes a task in scope in Gilir. What " +
        "happens while this session is busy becomes one wake afterwards. Survives restarts; calling it again replaces the " +
        "earlier subscription.",
      input: {
        type: "object",
        properties: {
          url: { type: "string", description: "Gilir's origin, for example http://127.0.0.1:44547" },
          prompt: { type: "string", minLength: 1, description: "The pass prompt" },
          repos: { type: "array", items: { type: "integer" }, description: "Repository IDs; omit for all" },
          projects: { type: "array", items: { type: "integer" }, description: "Project IDs; omit for all" },
          tasks: { type: "array", items: TASK_ID, description: "Task IDs; omit for all" },
        },
        required: ["url", "prompt"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input, context) => {
        const { url, prompt, repos = [], projects = [], tasks = [] } = input as Partial<Subscription> & {
          url: string
          prompt: string
        }
        const origin = String(url).replace(/\/+$/, "")
        check(/^https?:$/.test(URL.parse(origin)?.protocol ?? ""), `Not an http(s) URL: ${url}`)
        check(isText(prompt), "prompt is required")
        check(isListOf(repos, Number.isInteger), "repos must be a list of integer IDs")
        check(isListOf(projects, Number.isInteger), "projects must be a list of integer IDs")
        check(isListOf(tasks, isTaskID), "tasks must be a list of GILIR-<n> IDs")
        await subscribe(ctx, context.sessionID, { url: origin, prompt, repos, projects, tasks })
        const reachable = await fetch(`${origin}/api/v1/health`, { signal: AbortSignal.timeout(3000) }).then(
          (response) => response.ok,
          () => false,
        )
        return {
          content: reachable
            ? `Subscribed to workers and to Gilir at ${origin}.`
            : `Subscribed to workers. Gilir does not answer at ${origin} yet; the plugin keeps trying.`,
        }
      },
    })
    editor.add({
      name: "unsubscribe",
      description: "For the gilir:run skill only. End the subscription, and drop wakes that are still held.",
      input: { type: "object", properties: {}, additionalProperties: false },
      options: OPTIONS,
      execute: async (_input, context) => {
        await unsubscribe(ctx, context.sessionID)
        return { content: "Unsubscribed." }
      },
    })
  })
}
