import { afterEach, expect, test } from "bun:test"
import { execFile } from "node:child_process"
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { promisify } from "node:util"
import {
  DEFAULT_SETUP_TIMEOUT_MS,
  OLD_GILIR_NOTICE,
  briefWithSetupFailure,
  readRepoSettings,
  redactEnvContents,
  shapeMinimums,
  type GilirRunner,
} from "../src/repo-settings.ts"
import { startWorker } from "../src/worker.ts"

const execFileAsync = promisify(execFile)
const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

async function git(cwd: string, args: string[]): Promise<string> {
  const result = await execFileAsync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
  })
  return String(result.stdout)
}

async function repo() {
  const root = await mkdtemp(join(tmpdir(), "gilir-settings-test-"))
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
  return { root, main, worktree }
}

function fakeContext() {
  const created: any[] = []
  const prompts: any[] = []
  const removed: any[] = []
  const ctx: any = {
    storage: {
      get: async () => undefined,
      set: async () => {},
      remove: async () => {},
      scan: async () => ({ entries: [] }),
    },
    session: {
      create: async (body: any) => {
        created.push(body)
        return { id: `ses_local_${created.length}` }
      },
      prompt: async (body: any) => {
        prompts.push(body)
        return { id: "msg" }
      },
      remove: async (body: any) => {
        removed.push(body)
      },
    },
  }
  return { ctx, created, prompts, removed }
}

function settingsRunner(settings: Record<string, unknown> = {}) {
  const calls: string[][] = []
  const run: GilirRunner = async (args) => {
    calls.push([...args])
    if (args[0] === "show") return { code: 0, stdout: JSON.stringify({ task: { repo_id: 7 } }), stderr: "" }
    if (args[0] === "repo" && args[1] === "settings") {
      return { code: 0, stdout: JSON.stringify({ repo_id: 7, env_files: [], ...settings }), stderr: "" }
    }
    return { code: 1, stdout: "", stderr: "unexpected" }
  }
  return { run, calls }
}

test("shape minimums use defaults for empty fields and allow values below them", () => {
  expect(shapeMinimums({ setup: "", envFiles: [] })).toEqual({ cpu: 4, memory: 8, disk: 20 })
  expect(shapeMinimums({ setup: "", envFiles: [], cpu: 2 })).toEqual({ cpu: 2, memory: 8, disk: 20 })
  expect(shapeMinimums({ setup: "", envFiles: [], memory: 4 })).toEqual({ cpu: 4, memory: 4, disk: 20 })
  expect(shapeMinimums({ setup: "", envFiles: [], disk: 10 })).toEqual({ cpu: 4, memory: 8, disk: 10 })
})

test("repository settings parse task repo, setup, minimums and env files", async () => {
  const runner = settingsRunner({
    setup: "make dev",
    cpu: 2,
    memory: 4.5,
    disk: 30,
    env_files: [{ path: ".env", content: "A=1\n" }],
  })
  expect(await readRepoSettings("GILIR-1", { gilir: runner.run })).toEqual({
    kind: "ok",
    settings: {
      setup: "make dev",
      cpu: 2,
      memory: 4.5,
      disk: 30,
      envFiles: [{ path: ".env", content: "A=1\n" }],
    },
  })
  expect(runner.calls).toEqual([
    ["show", "GILIR-1", "--json"],
    ["repo", "settings", "7", "--json"],
  ])
})

test("env contents are redacted from setup output and errors", () => {
  const files = [{ path: ".env", content: "API_KEY=super_secret_value # production\nPORT=3000\nSHORT=x\n" }]
  const redacted = redactEnvContents(
    "API_KEY=super_secret_value # production\nsuper_secret_value\nPORT=3000\nvalue=x\n",
    files,
  )
  expect(redacted).not.toContain("super_secret_value")
  expect(redacted).not.toContain("PORT=3000")
  expect(redacted).not.toContain("value=x")
  expect(redacted).toContain("[redacted]")
  const brief = briefWithSetupFailure(
    "Do the task.",
    { ok: false, code: 2, output: `leak API_KEY=super_secret_value\nlast line\n` },
    files,
    DEFAULT_SETUP_TIMEOUT_MS,
  )
  expect(brief).toContain("Repository setup command failed (exit 2)")
  expect(brief).toContain("last line")
  expect(brief).not.toContain("super_secret_value")
})

test("a local worker gets settings env files and runs the setup command in its worktree", async () => {
  const { main, worktree } = await repo()
  await writeFile(join(main, ".gitignore"), ".env\n")
  await git(main, ["add", ".gitignore"])
  await git(main, ["commit", "-m", "ignore env"])
  await git(worktree, ["reset", "--hard", "main"])
  const runner = settingsRunner({
    setup: "printf setup-ran > setup-marker",
    env_files: [{ path: ".env", content: "FROM_SETTINGS=yes\n" }],
  })
  const { ctx, prompts } = fakeContext()
  await startWorker(ctx, "ses_o", { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true }, {
    gilir: runner.run,
  })
  expect(await readFile(join(worktree, ".env"), "utf8")).toBe("FROM_SETTINGS=yes\n")
  expect(await readFile(join(worktree, "setup-marker"), "utf8")).toBe("setup-ran")
  expect(prompts[0].text).toBe("Do it.")
})

test("a local setup failure still starts the worker, redacts env contents and puts the output end in the brief", async () => {
  const secret = "LOCAL_SECRET_VALUE_456"
  const { main, worktree } = await repo()
  await writeFile(join(main, ".gitignore"), ".env\n")
  await git(main, ["add", ".gitignore"])
  await git(main, ["commit", "-m", "ignore env"])
  await git(worktree, ["reset", "--hard", "main"])
  const runner = settingsRunner({
    setup: "cat .env; echo local-setup-tail >&2; exit 5",
    env_files: [{ path: ".env", content: `SECRET=${secret}\n` }],
  })
  const { ctx, prompts, created } = fakeContext()
  await startWorker(ctx, "ses_o", { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true }, {
    gilir: runner.run,
  })
  expect(created).toHaveLength(1)
  expect(prompts[0].text).toContain("Repository setup command failed (exit 5)")
  expect(prompts[0].text).toContain("local-setup-tail")
  expect(prompts[0].text).toContain("[redacted]")
  expect(prompts[0].text).not.toContain(secret)
})

test("a settings env path that Git does not ignore fails the local start naming the path", async () => {
  const { worktree } = await repo()
  const runner = settingsRunner({ env_files: [{ path: ".env", content: "SECRET=nope\n" }] })
  const { ctx, created } = fakeContext()
  const error = await startWorker(
    ctx,
    "ses_o",
    { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true },
    { gilir: runner.run },
  ).catch((error) => error)
  expect(error.message).toContain(".env")
  expect(error.message).toMatch(/not ignored/)
  expect(error.message).not.toContain("nope")
  expect(created).toEqual([])
  await expect(Bun.file(join(worktree, ".env")).exists()).resolves.toBe(false)
})

test("a settings lookup failure other than an older gilir fails the start", async () => {
  const { worktree } = await repo()
  const failing: GilirRunner = async () => ({ code: 1, stdout: "", stderr: "connection refused" })
  const { ctx, created } = fakeContext()
  const error = await startWorker(
    ctx,
    "ses_o",
    { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true },
    { gilir: failing },
  ).catch((error) => error)
  expect(error.message).toContain("connection refused")
  expect(created).toEqual([])
})

test("a settings env path that is a symlink fails the local start without overwriting its target", async () => {
  const { main, worktree } = await repo()
  await writeFile(join(main, ".gitignore"), ".env\n")
  await writeFile(join(main, "tracked.txt"), "safe\n")
  await git(main, ["add", ".gitignore", "tracked.txt"])
  await git(main, ["commit", "-m", "ignore env"])
  await git(worktree, ["reset", "--hard", "main"])
  const { symlink } = await import("node:fs/promises")
  await symlink(join(worktree, "tracked.txt"), join(worktree, ".env"))
  const runner = settingsRunner({ env_files: [{ path: ".env", content: "SECRET=leak\n" }] })
  const { ctx, created } = fakeContext()
  const error = await startWorker(
    ctx,
    "ses_o",
    { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true },
    { gilir: runner.run },
  ).catch((error) => error)
  expect(error.message).toContain(".env")
  expect(error.message).toMatch(/symlink/)
  expect(await readFile(join(worktree, "tracked.txt"), "utf8")).toBe("safe\n")
  expect(created).toEqual([])
})

test("a setup command that exceeds its time limit fails without blocking the worker", async () => {
  const { worktree } = await repo()
  const runner = settingsRunner({ setup: "sleep 5" })
  const { ctx, prompts, created } = fakeContext()
  await startWorker(ctx, "ses_o", { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true }, {
    gilir: runner.run,
    setupTimeoutMs: 80,
  })
  expect(created).toHaveLength(1)
  expect(prompts[0].text).toContain("timed out")
})

test("an older gilir uses defaults and mentions it once per plugin context", async () => {
  const { worktree } = await repo()
  const old: GilirRunner = async (args) => {
    if (args[0] === "show") return { code: 0, stdout: JSON.stringify({ task: { repo_id: 7 } }), stderr: "" }
    return { code: 2, stdout: "", stderr: 'unknown command "repo settings"' }
  }
  const { ctx, prompts } = fakeContext()
  const worker = { task: "GILIR-1", title: "Task", worktree, brief: "Do it.", local: true }
  await startWorker(ctx, "ses_o", worker, { gilir: old })
  await startWorker(ctx, "ses_o", worker, { gilir: old })
  expect(prompts[0].text).toContain(OLD_GILIR_NOTICE)
  expect(prompts[1].text).not.toContain(OLD_GILIR_NOTICE)
  expect(prompts[1].text).toBe("Do it.")
})
