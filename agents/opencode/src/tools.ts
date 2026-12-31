import { isAbsolute } from "node:path"
import type { Plugin } from "@opencode/plugin"
import { workerBackend, type FormAnswer, type PermissionDecision, type WorkerAction } from "./backend.ts"
import { finishLaunch, land as landBranch, startLaunch, type FinishBlocked, type FinishMode } from "./launch.ts"
import { prepareRemote, remoteHost, startRemoteLaunch, type RemoteStorage } from "./remote.ts"
import { subscribe, unsubscribe, type Subscription } from "./subscription.ts"
import { buildTemplate } from "./template.ts"
import { startWorker, type Worker } from "./worker.ts"

const TASK_ID = { type: "string", pattern: "^GILIR-[0-9]+$" } as const
const OPTIONS = { namespace: "gilir", codemode: true } as const
const SESSION = { type: "string", minLength: 1, description: "The worker's session ID" } as const
const WORKTREE = { type: "string", pattern: "^/", description: "Absolute path of the checkout" } as const
const FINISH_MODE = { type: "string", enum: ["keep", "land", "pr"], description: "What to do when all launch tasks finish" } as const

// OpenCode shows the input schemas to the agent but does not enforce them.
function check(valid: boolean, message: string): void {
  if (!valid) throw new Error(message)
}
const isText = (value: unknown) => typeof value === "string" && value.trim() !== ""
const isTaskId = (value: unknown) => typeof value === "string" && /^GILIR-[0-9]+$/.test(value)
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
const isRepoSelector = (value: unknown) =>
  isText(value) || (typeof value === "number" && Number.isInteger(value) && value > 0)

function remoteStorage(ctx: Plugin.Context): RemoteStorage | undefined {
  const storage = ctx.storage
  if (!storage) return undefined
  return {
    get: async (key) => storage.get(key),
    set: async (key, value) => {
      await storage.set(key, value as any)
    },
  }
}

/** Add the tools for the Gilir skills. */
export async function addTools(ctx: Plugin.Context): Promise<void> {
  const remote = remoteHost(ctx.options)
  await ctx.tool.transform((editor) => {
    editor.namespace({
      name: "gilir",
      description: "Workers, launches, wake-ups and Agent37 templates for Gilir skills",
    })
    editor.add({
      name: "build_template",
      description: "Only when the user asks for it: build or refresh the configured Agent37 VM template. Incurs cloud charges.",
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
        "For the gilir:drain skill only. Start a worker as an independent session in an existing worktree and return its " +
        "session ID. It runs in an Agent37 box when logged in, unless `local` is true. This session is woken when the " +
        "worker stops or asks something, if it is subscribed.",
      input: {
        type: "object",
        properties: {
          task: TASK_ID,
          title: { type: "string", minLength: 1, description: "The task's title" },
          worktree: { type: "string", pattern: "^/", description: "Absolute path of the worktree" },
          brief: { type: "string", pattern: "\\S", description: "The prompt; all the worker gets to know" },
          branch: {
            type: "string",
            minLength: 1,
            description:
              "Name for the worktree's new branch: short, says what the task does, follows the repository's branch naming. " +
              "Required for a new worktree, which has no branch yet; ignored when it is already on one",
          },
          model: { type: "string", description: "provider/model#variant; omit for OpenCode's default model" },
          checkout: { type: "string", pattern: "^/", description: "The active checkout whose ignored .env files go to a box" },
          projectID: { type: "string", minLength: 1, description: "OpenCode project ID of the worktree" },
          local: { type: "boolean", description: "Run this worker locally even when logged in to Agent37" },
        },
        required: ["task", "title", "worktree", "brief"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input, context) => {
        const worker = input as Worker
        check(isTaskId(worker.task), "task must be a GILIR-<n> ID")
        check(isText(worker.title), "title is required")
        check(isText(worker.worktree) && isAbsolute(worker.worktree), "worktree must be an absolute path")
        check(isText(worker.brief), "brief is required")
        check(worker.branch === undefined || isText(worker.branch), "branch must be non-empty text")
        check(worker.model === undefined || isText(worker.model), "model must be provider/model#variant")
        check(
          worker.checkout === undefined || (isText(worker.checkout) && isAbsolute(worker.checkout)),
          "checkout must be an absolute path",
        )
        check(worker.local === undefined || typeof worker.local === "boolean", "local must be a boolean")
        check(worker.projectID === undefined || isText(worker.projectID), "projectID must be non-empty text")
        return { content: await startWorker(ctx, context.sessionID, worker) }
      },
    })
    editor.add({
      name: "worker_status",
      description:
        "For the gilir:drain skill only. Inspect one worker session and return JSON with its state (running, asking, " +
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
        "For the gilir:drain skill only. Send exactly one thing to a worker session: a `prompt`, an `answer` to a " +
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
        "For the gilir:drain skill only. Make one worker's result available in the local worktree (already there for a " +
        "local worker) and return JSON with its worktree, HEAD and whether the worktree is clean. For a box worker, " +
        "`target` pushes a local commit to the box and prompts the worker to merge or rebase onto it and test there.",
      input: {
        type: "object",
        properties: {
          session: SESSION,
          target: { type: "string", minLength: 1, description: "For a box worker: local commit to push and integrate" },
        },
        required: ["session"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const { session, target } = input as { session?: unknown; target?: unknown }
        check(isText(session), "session is required")
        check(target === undefined || isText(target), "target must be a commit")
        return {
          content: JSON.stringify(
            await workerBackend(ctx, session as string).collect(target === undefined ? undefined : { target: target as string }),
            null,
            2,
          ),
        }
      },
    })
    editor.add({
      name: "close_worker",
      description:
        "For the gilir:drain skill only. Remove one worker's worktree without force, and delete a box once its last " +
        "commit has been collected. Refuses with a clear reason when it has uncommitted or uncollected/unmerged work.",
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
      name: "prepare_remote",
      description:
        "For the gilir:write and gilir:launch skills. With a remote configured, resolve the server repository for the " +
        "checkout by its first commit and, once task IDs are given, push the checkout commit to " +
        "refs/gilir/<task>/base on the server. Returns JSON with kind local, remote, ambiguous or unknown; retry with " +
        "repository or createPath after asking the user. Without a remote it only returns kind local.",
      input: {
        type: "object",
        properties: {
          checkout: WORKTREE,
          repository: {
            anyOf: [{ type: "string", minLength: 1 }, { type: "integer", minimum: 1 }],
            description: "Server repository ID or path when the match is ambiguous",
          },
          createPath: {
            type: "string",
            minLength: 1,
            description: "Absolute server path to create the repository at, after the user agrees",
          },
          tasks: {
            type: "array",
            items: TASK_ID,
            description: "Task IDs whose base commit should be published",
          },
          expectedCommit: {
            type: "string",
            minLength: 1,
            description: "The commit captured before the tasks were written",
          },
        },
        required: ["checkout"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const prep = input as Record<string, unknown>
        check(isText(prep.checkout) && isAbsolute(prep.checkout as string), "checkout must be an absolute path")
        check(prep.repository === undefined || isRepoSelector(prep.repository), "repository must be an ID or path")
        check(prep.createPath === undefined || isText(prep.createPath), "createPath must be non-empty text")
        check(
          prep.tasks === undefined || isListOf(prep.tasks, isTaskId),
          "tasks must be a list of GILIR-<n> IDs",
        )
        check(prep.expectedCommit === undefined || isText(prep.expectedCommit), "expectedCommit must be non-empty text")
        if (!remote) return { content: JSON.stringify({ kind: "local" }, null, 2) }
        const storage = remoteStorage(ctx)
        const result = await prepareRemote(
          {
            checkout: prep.checkout as string,
            ...(prep.repository === undefined ? {} : { repository: prep.repository as string | number }),
            ...(prep.createPath === undefined ? {} : { createPath: prep.createPath as string }),
            ...(prep.tasks === undefined ? {} : { tasks: prep.tasks as string[] }),
            ...(prep.expectedCommit === undefined ? {} : { expectedCommit: prep.expectedCommit as string }),
          },
          remote,
          storage ? { storage } : {},
        )
        return { content: JSON.stringify(result, null, 2) }
      },
    })
    editor.add({
      name: "start_launch",
      description:
        "For the gilir:launch skill only. Create a new integration branch `gilir/<short-name>` and its worktree from the " +
        "checkout's last commit, or join an existing integration branch with `branch`, then start a separate top-level session " +
        "that follows gilir:drain for exactly these task IDs. With a remote plugin option, the branch and drain session are " +
        "on the server over SSH. Returns its session ID and the branch details as JSON.",
      input: {
        type: "object",
        properties: {
          checkout: WORKTREE,
          name: { type: "string", minLength: 1, description: "Short name for a new integration branch" },
          branch: { type: "string", minLength: 1, description: "Existing integration branch to join instead" },
          tasks: { type: "array", items: TASK_ID, minItems: 1, description: "The new task IDs to drain" },
          mode: FINISH_MODE,
          title: { type: "string", minLength: 1, description: "Launch title, used for the pull request" },
          instructions: { type: "string", description: "The user's standing instructions" },
          repository: {
            anyOf: [{ type: "string", minLength: 1 }, { type: "integer", minimum: 1 }],
            description: "Server repository ID or path when remote matching is ambiguous",
          },
          createPath: {
            type: "string",
            minLength: 1,
            description: "Absolute server path to create the repository at, after the user agrees",
          },
          expectedCommit: {
            type: "string",
            minLength: 1,
            description: "The commit captured when the tasks were prepared",
          },
        },
        required: ["checkout", "tasks", "mode"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input, context) => {
        const launch = input as Record<string, unknown>
        check(isText(launch.checkout) && isAbsolute(launch.checkout as string), "checkout must be an absolute path")
        check(
          launch.name === undefined || isText(launch.name),
          "name must be non-empty text",
        )
        check(launch.branch === undefined || isText(launch.branch), "branch must be non-empty text")
        check(isText(launch.name) || isText(launch.branch), "name or branch is required")
        check(
          isListOf(launch.tasks, isTaskId) && (launch.tasks as unknown[]).length > 0,
          "tasks must be a non-empty list of GILIR-<n> IDs",
        )
        check(
          launch.mode === "keep" || launch.mode === "land" || launch.mode === "pr",
          "mode must be keep, land or pr",
        )
        check(launch.title === undefined || isText(launch.title), "title must be non-empty text")
        check(
          launch.instructions === undefined || typeof launch.instructions === "string",
          "instructions must be text",
        )
        check(launch.repository === undefined || isRepoSelector(launch.repository), "repository must be an ID or path")
        check(launch.createPath === undefined || isText(launch.createPath), "createPath must be non-empty text")
        check(launch.expectedCommit === undefined || isText(launch.expectedCommit), "expectedCommit must be non-empty text")
        const local = {
          checkout: launch.checkout as string,
          ...(launch.name === undefined ? {} : { name: launch.name as string }),
          ...(launch.branch === undefined ? {} : { branch: launch.branch as string }),
          tasks: launch.tasks as string[],
          mode: launch.mode as FinishMode,
          ...(launch.title === undefined ? {} : { title: launch.title as string }),
          ...(launch.instructions === undefined ? {} : { instructions: launch.instructions as string }),
        }
        if (!remote) {
          const result = await startLaunch(ctx, local)
          return { content: JSON.stringify(result, null, 2), metadata: { sessionID: result.sessionID } }
        }
        const storage = remoteStorage(ctx)
        const result = await startRemoteLaunch(
          {
            ...local,
            ...(launch.repository === undefined ? {} : { repository: launch.repository as string | number }),
            ...(launch.createPath === undefined ? {} : { createPath: launch.createPath as string }),
            ...(launch.expectedCommit === undefined ? {} : { expectedCommit: launch.expectedCommit as string }),
          },
          remote,
          storage ? { storage } : {},
        )
        return { content: JSON.stringify(result, null, 2), metadata: { sessionID: result.sessionID } }
      },
    })
    editor.add({
      name: "land",
      description:
        "For the gilir:drain skill only. Merge a worker's branch into the worktree's current branch, serialised by a lock " +
        "per target branch so two drains sharing an integration branch land one at a time. Returns the new HEAD as JSON.",
      input: {
        type: "object",
        properties: {
          worktree: WORKTREE,
          branch: { type: "string", minLength: 1, description: "Worker branch to merge" },
          title: { type: "string", minLength: 1, description: "Merge commit subject" },
        },
        required: ["worktree", "branch"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const merge = input as Record<string, unknown>
        check(isText(merge.worktree) && isAbsolute(merge.worktree as string), "worktree must be an absolute path")
        check(isText(merge.branch), "branch is required")
        check(merge.title === undefined || isText(merge.title), "title must be non-empty text")
        const result = await landBranch({
          worktree: merge.worktree as string,
          branch: merge.branch as string,
          ...(merge.title === undefined ? {} : { title: merge.title as string }),
        })
        return { content: JSON.stringify(result, null, 2) }
      },
    })
    editor.add({
      name: "finish_launch",
      description:
        "For a gilir:drain session started by gilir:launch, when every launch task is done or blocked. Keep the integration " +
        "branch (keep), merge it into its source branch (land), or push it and open one pull request (pr); blocked tasks " +
        "always keep it. Returns what happened as JSON.",
      input: {
        type: "object",
        properties: {
          worktree: WORKTREE,
          branch: { type: "string", minLength: 1, description: "Integration branch" },
          mode: FINISH_MODE,
          blocked: {
            type: "array",
            items: { type: "string" },
            description: "Blocked tasks as \"<id>: <what it needs>\"",
          },
          title: { type: "string", minLength: 1, description: "Pull request title; defaults to the launch title" },
          body: { type: "string", description: "Pull request body; defaults to the launch tasks" },
        },
        required: ["worktree", "branch", "mode"],
        additionalProperties: false,
      },
      options: OPTIONS,
      execute: async (input) => {
        const finish = input as Record<string, unknown>
        check(isText(finish.worktree) && isAbsolute(finish.worktree as string), "worktree must be an absolute path")
        check(isText(finish.branch), "branch is required")
        check(
          finish.mode === "keep" || finish.mode === "land" || finish.mode === "pr",
          "mode must be keep, land or pr",
        )
        check(
          finish.blocked === undefined || isListOf(finish.blocked, isText),
          "blocked must be a list of strings",
        )
        check(finish.title === undefined || isText(finish.title), "title must be non-empty text")
        check(finish.body === undefined || typeof finish.body === "string", "body must be text")
        const result = await finishLaunch({
          worktree: finish.worktree as string,
          branch: finish.branch as string,
          mode: finish.mode as FinishMode,
          ...(finish.blocked === undefined ? {} : { blocked: finish.blocked as FinishBlocked[] }),
          ...(finish.title === undefined ? {} : { title: finish.title as string }),
          ...(finish.body === undefined ? {} : { body: finish.body as string }),
        })
        return { content: JSON.stringify(result, null, 2) }
      },
    })
    editor.add({
      name: "subscribe",
      description:
        "For the gilir:drain skill only. Wake this session with `prompt` and the reasons when one of its workers goes idle, " +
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
        check(isListOf(tasks, isTaskId), "tasks must be a list of GILIR-<n> IDs")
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
      description: "For the gilir:drain skill only. End the subscription, and drop wakes that are still held.",
      input: { type: "object", properties: {}, additionalProperties: false },
      options: OPTIONS,
      execute: async (_input, context) => {
        await unsubscribe(ctx, context.sessionID)
        return { content: "Unsubscribed." }
      },
    })
  })
}
