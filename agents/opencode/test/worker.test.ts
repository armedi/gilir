import { afterEach, expect, test } from "bun:test"
import { execFile } from "node:child_process"
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { promisify } from "node:util"
import { localWorkerBackend } from "../src/local.ts"
import { addTools } from "../src/tools.ts"

const execFileAsync = promisify(execFile)
const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

type Source<T> = T | (() => T)
const value = <T>(source: Source<T>): T =>
  typeof source === "function" ? (source as () => T)() : source

const WORKTREE = "/worktree/gilir-1"

function sessionInfo(overrides: Record<string, unknown> = {}) {
  return {
    id: "ses_w",
    projectID: "proj_1",
    location: { directory: WORKTREE },
    metadata: { gilirRun: { orchestrator: "ses_o", task: "GILIR-1" } },
    time: { created: 1, updated: 2, busy: 1, idle: 2 },
    outcome: "succeeded",
    ...overrides,
  }
}

function fakeContext(options: { info?: any; missing?: boolean; sessions?: any[] } = {}) {
  const calls = {
    get: [] as any[],
    list: [] as any[],
    prompt: [] as any[],
    interrupt: [] as any[],
    formReply: [] as any[],
    formCancel: [] as any[],
    remove: [] as any[],
  }
  const ctx: any = {
    session: {
      get: async (input: any) => {
        calls.get.push(input)
        if (options.missing) {
          const error: any = new Error(`Session not found: ${input.sessionID}`)
          error._tag = "SessionNotFoundError"
          throw error
        }
        const info = options.info
        return typeof info === "function" ? info() : info
      },
      list: async (input: any) => {
        calls.list.push(input)
        return { data: options.sessions ?? [], cursor: {} }
      },
      prompt: async (input: any) => {
        calls.prompt.push(input)
        return { id: "msg_1" }
      },
      interrupt: async (input: any) => {
        calls.interrupt.push(input)
        return { interrupted: true }
      },
      form: {
        reply: async (input: any) => {
          calls.formReply.push(input)
        },
        cancel: async (input: any) => {
          calls.formCancel.push(input)
        },
      },
    },
    worktree: {
      remove: async (input: any) => {
        calls.remove.push(input)
      },
    },
  }
  return { ctx, calls }
}

function fakeApi(input: {
  active?: Source<string[]>
  forms?: Source<any[]>
  permissions?: Source<any[]>
  messages?: Source<any[]>
} = {}) {
  const calls: string[][] = []
  const api = async (args: string[]) => {
    calls.push(args)
    switch (args[0]) {
      case "session.active": {
        const ids = value(input.active ?? [])
        return { data: Object.fromEntries(ids.map((id) => [id, { type: "running" }])) }
      }
      case "form.list":
        return { location: { directory: WORKTREE }, data: value(input.forms ?? []) }
      case "permission.request.list":
        return { location: { directory: WORKTREE }, data: value(input.permissions ?? []) }
      case "session.message.list":
        return { data: value(input.messages ?? []) }
      case "session.permission.reply":
        return undefined
      default:
        throw new Error(`unexpected opencode api call: ${args[0]}`)
    }
  }
  return { api, calls }
}

function backend(
  ctx: any,
  api: (args: string[]) => Promise<unknown>,
  sleep: (ms: number) => Promise<void> = async () => {},
) {
  return localWorkerBackend(ctx, "ses_w", { api, sleep, stoppedRecheckMs: 0 })
}

test("worker_status reports missing when the session does not exist", async () => {
  const { ctx } = fakeContext({ missing: true })
  const { api, calls } = fakeApi()
  const status = await backend(ctx, api).status()
  expect(status).toEqual({
    session: "ses_w",
    state: "missing",
    worktree: null,
    questions: [],
    permissions: [],
    lastAssistantText: null,
    error: null,
  })
  expect(calls).toEqual([])
})

test("worker_status reports asking with questions and permissions from subagents in the worktree", async () => {
  const { ctx } = fakeContext({ info: sessionInfo({ outcome: undefined }), sessions: [{ id: "ses_w" }] })
  const { api } = fakeApi({
    active: ["ses_w"],
    forms: [{ id: "form_1", sessionID: "ses_sub", title: "Pick one", fields: [{ key: "choice", type: "string" }] }],
    permissions: [
      { id: "perm_1", sessionID: "ses_w", action: "bash", resources: ["rm -rf build"], message: "Run this?" },
    ],
    messages: [{ type: "assistant", time: { created: 10 }, content: [{ type: "text", text: "Which option?" }] }],
  })
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("asking")
  expect(status.worktree).toBe(WORKTREE)
  expect(status.questions).toEqual([
    { id: "form_1", sessionID: "ses_sub", title: "Pick one", fields: [{ key: "choice", type: "string" }] },
  ])
  expect(status.permissions).toEqual([
    {
      id: "perm_1",
      sessionID: "ses_w",
      action: "bash",
      resources: ["rm -rf build"],
      message: "Run this?",
    },
  ])
  expect(status.lastAssistantText).toBe("Which option?")
})

test("worker_status reports running when another session in the worktree is active", async () => {
  const { ctx } = fakeContext({
    info: sessionInfo({ outcome: undefined, time: { created: 1, updated: 3, busy: 20, idle: 10 } }),
    sessions: [{ id: "ses_sub" }],
  })
  const { api } = fakeApi({ active: ["ses_sub"] })
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("running")
})

test("worker_status reports finished with the last assistant text", async () => {
  const { ctx } = fakeContext({ info: sessionInfo({ outcome: "succeeded" }) })
  const { api } = fakeApi({
    active: [],
    messages: [
      { type: "user", time: { created: 20 }, text: "continue" },
      {
        type: "assistant",
        time: { created: 30 },
        content: [
          { type: "reasoning", text: "thinking" },
          { type: "text", text: "Implemented and tested." },
        ],
      },
    ],
  })
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("finished")
  expect(status.lastAssistantText).toBe("Implemented and tested.")
  expect(status.error).toBeNull()
})

test("worker_status reports failed with the assistant error", async () => {
  const { ctx } = fakeContext({ info: sessionInfo({ outcome: "failed" }) })
  const { api } = fakeApi({
    active: [],
    messages: [
      {
        type: "assistant",
        time: { created: 30 },
        content: [{ type: "text", text: "Trying" }],
        error: { type: "ProviderError", message: "provider exploded" },
      },
    ],
  })
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("failed")
  expect(status.error).toBe("ProviderError: provider exploded")
  expect(status.lastAssistantText).toBe("Trying")
})

test("worker_status reports interrupted from the session outcome", async () => {
  const { ctx } = fakeContext({ info: sessionInfo({ outcome: "interrupted" }) })
  const { api } = fakeApi()
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("interrupted")
})

test("worker_status reports failed for a terminal assistant error without an outcome", async () => {
  const { ctx } = fakeContext({
    info: sessionInfo({ outcome: undefined, time: { created: 1, updated: 2, busy: 1, idle: 2 } }),
  })
  const { api } = fakeApi({
    messages: [{ type: "assistant", time: { created: 2 }, error: { message: "crashed" } }],
  })
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("failed")
  expect(status.error).toBe("crashed")
})

test("worker_status reports stopped only after two checks agree", async () => {
  const { ctx, calls } = fakeContext({
    info: sessionInfo({ outcome: undefined, time: { created: 1, updated: 3, busy: 20, idle: 10 } }),
  })
  const { api, calls: apiCalls } = fakeApi({ active: [] })
  const status = await backend(ctx, api).status()
  expect(status.state).toBe("stopped")
  expect(calls.get).toHaveLength(2)
  expect(apiCalls.filter((call) => call[0] === "session.active")).toHaveLength(2)
})

test("worker_status does not report stopped when the second check sees it running", async () => {
  const { ctx } = fakeContext({
    info: sessionInfo({ outcome: undefined, time: { created: 1, updated: 3, busy: 20, idle: 10 } }),
  })
  let resumed = false
  const { api } = fakeApi({ active: () => (resumed ? ["ses_w"] : []) })
  const status = await backend(ctx, api, async () => {
    resumed = true
  }).status()
  expect(status.state).toBe("running")
})

test("message_worker sends a prompt", async () => {
  const { ctx, calls } = fakeContext({ info: sessionInfo() })
  const { api } = fakeApi()
  await backend(ctx, api).message({ type: "prompt", text: "Please fix the tests." })
  expect(calls.prompt).toEqual([{ sessionID: "ses_w", text: "Please fix the tests." }])
})

test("message_worker answers a form owned by a subagent", async () => {
  const { ctx, calls } = fakeContext({ info: sessionInfo() })
  const { api } = fakeApi({
    forms: [{ id: "form_2", sessionID: "ses_sub", title: "Options", fields: [] }],
  })
  const answer = { choice: "yes", tags: ["a", "b"], count: 2, ok: true }
  await backend(ctx, api).message({ type: "answer", form: "form_2", answer })
  expect(calls.formReply).toEqual([{ sessionID: "ses_sub", formID: "form_2", answer }])
})

test("message_worker decides a permission request owned by a subagent through opencode api", async () => {
  const { ctx } = fakeContext({ info: sessionInfo() })
  const { api, calls } = fakeApi({
    permissions: [
      { id: "perm_2", sessionID: "ses_sub", action: "bash", resources: ["npm test"] },
    ],
  })
  await backend(ctx, api).message({
    type: "permission",
    request: "perm_2",
    decision: "always",
    message: "allowed",
  })
  const reply = calls.find((call) => call[0] === "session.permission.reply")
  expect(reply).toBeDefined()
  expect(reply).toContain(`sessionID=ses_sub`)
  expect(reply).toContain(`requestID=perm_2`)
  const body = JSON.parse(reply![reply!.indexOf("-d") + 1])
  expect(body).toEqual({ decision: "always", message: "allowed" })
})

test("message_worker cancels a pending form owned by a subagent", async () => {
  const { ctx, calls } = fakeContext({ info: sessionInfo() })
  const { api } = fakeApi({
    forms: [{ id: "form_3", sessionID: "ses_sub", title: "Options", fields: [] }],
  })
  await backend(ctx, api).message({ type: "cancel", form: "form_3" })
  expect(calls.formCancel).toEqual([{ sessionID: "ses_sub", formID: "form_3" }])
})

test("message_worker interrupts the worker", async () => {
  const { ctx, calls } = fakeContext({ info: sessionInfo() })
  const { api } = fakeApi()
  await backend(ctx, api).message({ type: "interrupt" })
  expect(calls.interrupt).toEqual([{ sessionID: "ses_w" }])
})

test("message_worker rejects unknown pending form and permission IDs", async () => {
  const { ctx } = fakeContext({ info: sessionInfo() })
  const { api } = fakeApi()
  await expect(backend(ctx, api).message({ type: "answer", form: "nope", answer: {} })).rejects.toThrow(
    /No pending question nope/,
  )
  await expect(
    backend(ctx, api).message({ type: "permission", request: "nope", decision: "once" }),
  ).rejects.toThrow(/No pending permission nope/)
})

test("tools are registered and message_worker requires exactly one action", async () => {
  const tools = new Map<string, any>()
  const ctx: any = {
    tool: {
      transform: async (callback: (editor: any) => void) => {
        callback({
          namespace: () => {},
          add: (tool: any) => tools.set(tool.name, tool),
        })
      },
    },
  }
  await addTools(ctx)
  for (const name of ["start_worker", "worker_status", "message_worker", "collect_worker", "close_worker", "land"]) {
    expect(tools.has(name)).toBe(true)
  }
  const message = tools.get("message_worker")
  const execute = (input: object) => message.execute(input, { sessionID: "ses_o" })
  await expect(execute({ session: "ses_w" })).rejects.toThrow(/exactly one/)
  await expect(execute({ session: "ses_w", prompt: "hi", interrupt: true })).rejects.toThrow(/exactly one/)
  await expect(execute({ session: "ses_w", cancel: "f1", answer: { form: "f1", values: {} } })).rejects.toThrow(
    /exactly one/,
  )
})

async function git(cwd: string, args: string[]): Promise<string> {
  const result = await execFileAsync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
  })
  return String(result.stdout)
}

async function repoWithWorktree() {
  const root = await mkdtemp(join(tmpdir(), "gilir-worker-git-"))
  cleanups.push(() => rm(root, { recursive: true, force: true }))
  const main = join(root, "main")
  const worktree = join(root, "worktree")
  await mkdir(main)
  await git(main, ["init", "-b", "main"])
  await git(main, ["config", "user.email", "test@example.com"])
  await git(main, ["config", "user.name", "Test User"])
  await writeFile(join(main, "README.md"), "initial\n")
  await git(main, ["add", "README.md"])
  await git(main, ["commit", "-m", "initial"])
  await git(main, ["worktree", "add", "-b", "gilir-1", worktree])
  const info = sessionInfo({
    location: { directory: worktree },
    outcome: undefined,
    time: { created: 1, updated: 2, busy: 1, idle: 2 },
  })
  return { root, main, worktree, info }
}

test("collect_worker returns HEAD and whether the worktree is clean", async () => {
  const { worktree, info } = await repoWithWorktree()
  const { ctx } = fakeContext({ info })
  const { api } = fakeApi()
  const worker = backend(ctx, api)
  const head = (await git(worktree, ["rev-parse", "HEAD"])).trim()
  expect(await worker.collect()).toEqual({ worktree, head, clean: true })
  await writeFile(join(worktree, "new.txt"), "work\n")
  expect(await worker.collect()).toEqual({ worktree, head, clean: false })
})

test("close_worker refuses uncommitted work without removing the worktree", async () => {
  const { worktree, info } = await repoWithWorktree()
  const { ctx, calls } = fakeContext({ info })
  const { api } = fakeApi()
  await writeFile(join(worktree, "dirty.txt"), "dirty\n")
  await expect(backend(ctx, api).close()).rejects.toThrow(/uncommitted/)
  expect(calls.remove).toEqual([])
})

test("close_worker refuses unmerged work without removing the worktree", async () => {
  const { worktree, info } = await repoWithWorktree()
  const { ctx, calls } = fakeContext({ info })
  const { api } = fakeApi()
  await writeFile(join(worktree, "feature.txt"), "feature\n")
  await git(worktree, ["add", "feature.txt"])
  await git(worktree, ["commit", "-m", "feature"])
  await expect(backend(ctx, api).close()).rejects.toThrow(/unmerged/)
  expect(calls.remove).toEqual([])
})

test("close_worker removes a clean, merged worktree without force", async () => {
  const { main, worktree, info } = await repoWithWorktree()
  const { ctx, calls } = fakeContext({ info })
  const { api } = fakeApi()
  await writeFile(join(worktree, "feature.txt"), "feature\n")
  await git(worktree, ["add", "feature.txt"])
  await git(worktree, ["commit", "-m", "feature"])
  await git(main, ["merge", "--no-ff", "gilir-1", "-m", "merge gilir-1"])
  await backend(ctx, api).close()
  expect(calls.remove).toEqual([{ projectID: "proj_1", directory: worktree, force: false }])
})

test("close_worker accepts a squash merge only on the named target", async () => {
  const { main, worktree, info } = await repoWithWorktree()
  const { ctx, calls } = fakeContext({ info })
  const { api } = fakeApi()
  await writeFile(join(worktree, "feature.txt"), "feature\n")
  await git(worktree, ["add", "feature.txt"])
  await git(worktree, ["commit", "-m", "feature"])
  await expect(backend(ctx, api).close({ target: "main" })).rejects.toThrow(/unmerged/)
  await git(main, ["merge", "--squash", "gilir-1"])
  await git(main, ["commit", "-m", "squash gilir-1"])
  await expect(backend(ctx, api).close()).rejects.toThrow(/unmerged/)
  await expect(backend(ctx, api).close({ target: "gilir-1" })).rejects.toThrow(/unmerged/)
  expect(calls.remove).toEqual([])
  await backend(ctx, api).close({ target: "main" })
  expect(calls.remove).toEqual([{ projectID: "proj_1", directory: worktree, force: false }])
})
