import { isAbsolute } from "node:path"
import type { Plugin } from "@opencode/plugin"
import { subscribe, unsubscribe, type Subscription } from "./subscription.ts"
import { startWorker, type Worker } from "./worker.ts"

const TASK_ID = { type: "string", pattern: "^GILIR-[0-9]+$" } as const
const OPTIONS = { namespace: "gilir", codemode: true } as const

// OpenCode shows the input schemas to the agent but does not enforce them.
function check(valid: boolean, message: string): void {
  if (!valid) throw new Error(message)
}
const isText = (value: unknown) => typeof value === "string" && value.trim() !== ""
const isTaskID = (value: unknown) => typeof value === "string" && /^GILIR-[0-9]+$/.test(value)
const isListOf = (value: unknown, valid: (item: unknown) => boolean) => Array.isArray(value) && value.every(valid)

/** Add the tools the gilir:run skill works with. They act for the session that calls them. */
export async function addTools(ctx: Plugin.Context): Promise<void> {
  await ctx.tool.transform((editor) => {
    editor.namespace({ name: "gilir", description: "Workers and wake-ups for the gilir:run skill" })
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
