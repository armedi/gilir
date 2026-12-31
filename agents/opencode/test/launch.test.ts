import { afterEach, expect, test } from "bun:test"
import { execFile } from "node:child_process"
import { createHash } from "node:crypto"
import { mkdir, mkdtemp, readFile, realpath, rm, stat, utimes, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { promisify } from "node:util"
import {
  finishLaunch,
  hostOfRemote,
  integrationBranchName,
  land,
  openIntegration,
  startLaunch,
  type LaunchOptions,
} from "../src/launch.ts"

const execFileAsync = promisify(execFile)
const cleanups: (() => unknown)[] = []
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

async function git(cwd: string, args: readonly string[]): Promise<string> {
  const result = await execFileAsync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
  })
  return String(result.stdout)
}

async function repo() {
  const root = await mkdtemp(join(tmpdir(), "gilir-launch-"))
  cleanups.push(() => rm(root, { recursive: true, force: true }))
  const main = join(root, "main")
  await mkdir(main)
  await git(main, ["init", "-b", "main"])
  await git(main, ["config", "user.email", "test@example.com"])
  await git(main, ["config", "user.name", "Test User"])
  await writeFile(join(main, "README.md"), "initial\n")
  await git(main, ["add", "README.md"])
  await git(main, ["commit", "-m", "initial"])
  return { root, main }
}

/** A fake OpenCode that creates detached worktrees with git, like OpenCode does. */
function fakeOpenCode(root: string) {
  let count = 0
  const calls: string[][] = []
  const worktrees = join(root, "worktrees")
  const api = async (args: string[]) => {
    calls.push(args)
    if (args[0] === "location.get") {
      return { project: { id: "proj_1" } }
    }
    if (args[0] === "worktree.create") {
      const input = JSON.parse(args[args.length - 1]) as { from: string; name: string }
      const directory = join(worktrees, `${input.name}-${++count}`)
      await mkdir(worktrees, { recursive: true })
      await git(input.from, ["worktree", "add", "--detach", directory, "HEAD"])
      return { directory }
    }
    if (args[0] === "worktree.remove") return undefined
    throw new Error(`unexpected opencode api call: ${args[0]}`)
  }
  return { api, calls }
}

async function commitFile(cwd: string, file: string, content: string, message: string): Promise<string> {
  await writeFile(join(cwd, file), content)
  await git(cwd, ["add", file])
  await git(cwd, ["commit", "-m", message])
  return (await git(cwd, ["rev-parse", "HEAD"])).trim()
}

async function workerBranch(main: string, branch: string, from: string, file: string, content: string) {
  const path = join(main, "..", `worker-${branch.replace(/[^a-zA-Z0-9]/g, "-")}`)
  await git(main, ["worktree", "add", "-b", branch, path, from])
  await commitFile(path, file, content, `work on ${branch}`)
  return path
}

async function lockPathFor(worktree: string, key: string): Promise<string> {
  const raw = (await git(worktree, ["rev-parse", "--git-common-dir"])).trim()
  const common = raw.startsWith("/") ? raw : resolve(worktree, raw)
  const name = createHash("sha256").update(key).digest("hex").slice(0, 24)
  return join(common, "gilir", "locks", `${name}.lock`)
}

test("integrationBranchName makes gilir/<slug> and hostOfRemote reads common remotes", () => {
  expect(integrationBranchName("Payments & Billing")).toBe("gilir/payments-billing")
  expect(integrationBranchName("gilir/foo")).toBe("gilir/foo")
  expect(hostOfRemote("git@github.com:owner/repo.git")).toBe("github.com")
  expect(hostOfRemote("https://gitlab.com/owner/repo.git")).toBe("gitlab.com")
  expect(hostOfRemote("ssh://git@github.com:22/owner/repo.git")).toBe("github.com")
  expect(hostOfRemote("not a url")).toBeUndefined()
})

test("a launch creates a new integration branch and worktree at the current commit", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const before = (await git(main, ["rev-parse", "HEAD"])).trim()
  const info = await openIntegration({ checkout: main, name: "Payments", title: "Payments" }, { api })
  expect(info).toMatchObject({
    branch: "gilir/payments",
    baseBranch: "main",
    baseWorktree: resolve(main),
    created: true,
  })
  expect(info.worktree).not.toBe(main)
  expect((await git(info.worktree, ["symbolic-ref", "--short", "HEAD"])).trim()).toBe("gilir/payments")
  expect((await git(info.worktree, ["rev-parse", "HEAD"])).trim()).toBe(before)
  expect((await stat(info.worktree)).isDirectory()).toBe(true)
  // The launching checkout is left untouched.
  expect((await git(main, ["symbolic-ref", "--short", "HEAD"])).trim()).toBe("main")
  expect((await git(main, ["rev-parse", "HEAD"])).trim()).toBe(before)
  expect((await git(main, ["status", "--porcelain"])).trim()).toBe("")
})

test("a launch starts from the last commit and leaves uncommitted changes alone", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const head = (await git(main, ["rev-parse", "HEAD"])).trim()
  await writeFile(join(main, "dirty.txt"), "not committed\n")
  const info = await openIntegration({ checkout: main, name: "dirty" }, { api })
  expect((await git(info.worktree, ["rev-parse", "HEAD"])).trim()).toBe(head)
  expect((await git(info.worktree, ["status", "--porcelain"])).trim()).toBe("")
  expect(await readFile(join(main, "dirty.txt"), "utf8")).toBe("not committed\n")
})

test("--branch joins an existing integration branch and its worktree", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const first = await openIntegration({ checkout: main, name: "payments" }, { api })
  const ahead = await commitFile(first.worktree, "work.txt", "task\n", "task work")
  const joined = await openIntegration({ checkout: main, branch: "payments" }, { api })
  expect(joined).toEqual({
    branch: "gilir/payments",
    worktree: await realpath(first.worktree),
    baseBranch: "main",
    baseWorktree: resolve(main),
    created: false,
  })
  const full = await openIntegration({ checkout: main, branch: "gilir/payments" }, { api })
  expect(full).toEqual(joined)
  expect((await git(joined.worktree, ["rev-parse", "HEAD"])).trim()).toBe(ahead)
  await expect(openIntegration({ checkout: main, branch: "missing" }, { api })).rejects.toThrow(/No integration branch/)
})

test("--branch refuses the current branch and a different source branch", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  await expect(openIntegration({ checkout: main, branch: "main" }, { api })).rejects.toThrow(/No integration branch/)
  const integration = await openIntegration({ checkout: main, name: "payments" }, { api })
  await git(main, ["branch", "release"])
  await git(main, ["switch", "release"])
  await expect(openIntegration({ checkout: main, branch: integration.branch }, { api })).rejects.toThrow(
    /started from main, not release/,
  )
})

test("two drains land worker branches into one shared integration branch one at a time", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "shared" }, { api })
  const head = (await git(integration.worktree, ["rev-parse", "HEAD"])).trim()
  await workerBranch(main, "worker-a", head, "a.txt", "a\n")
  await workerBranch(main, "worker-b", head, "b.txt", "b\n")
  const [a, b] = await Promise.all([
    land({ worktree: integration.worktree, branch: "worker-a", title: "Add a" }),
    land({ worktree: integration.worktree, branch: "worker-b", title: "Add b" }),
  ])
  expect(a.already).toBe(false)
  expect(b.already).toBe(false)
  expect(a.head).not.toBe(b.head)
  const finalHead = (await git(integration.worktree, ["rev-parse", "HEAD"])).trim()
  expect([a.head, b.head]).toContain(finalHead)
  expect((await git(integration.worktree, ["merge-base", "--is-ancestor", a.merged, finalHead])).trim()).toBe("")
  expect((await git(integration.worktree, ["merge-base", "--is-ancestor", b.merged, finalHead])).trim()).toBe("")
  expect((await git(integration.worktree, ["merge-base", "--is-ancestor", a.head, finalHead])).trim()).toBe("")
  expect((await git(integration.worktree, ["merge-base", "--is-ancestor", b.head, finalHead])).trim()).toBe("")
  expect(await readFile(join(integration.worktree, "a.txt"), "utf8")).toBe("a\n")
  expect(await readFile(join(integration.worktree, "b.txt"), "utf8")).toBe("b\n")
  expect((await git(integration.worktree, ["status", "--porcelain"])).trim()).toBe("")
  const again = await land({ worktree: integration.worktree, branch: "worker-a", title: "Add a" })
  expect(again.already).toBe(true)
  expect(again.head).toBe(finalHead)
})

test("land rechecks the target branch and source commit under the lock", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "changing" }, { api })
  const oldTarget = integration.branch
  const head = (await git(integration.worktree, ["rev-parse", "HEAD"])).trim()
  await workerBranch(main, "worker-change", head, "work.txt", "work\n")
  const path = await lockPathFor(integration.worktree, oldTarget)
  await mkdir(join(path, ".."), { recursive: true })
  await writeFile(path, JSON.stringify({ token: "held", key: oldTarget, pid: 1, at: Date.now() }))
  let moved = false
  const result = await land(
    { worktree: integration.worktree, branch: "worker-change", title: "Change guard" },
    {
      lockPollMs: 1,
      lockTimeoutMs: 5000,
      sleep: async (ms) => {
        if (!moved) {
          moved = true
          await git(integration.worktree, ["switch", "-c", "other"])
          await rm(path, { force: true })
          return
        }
        await Bun.sleep(ms)
      },
    },
  )
  expect(result.target).toBe("other")
  expect(result.already).toBe(false)
  expect(await readFile(join(integration.worktree, "work.txt"), "utf8")).toBe("work\n")
  await expect(git(integration.worktree, ["show", `${oldTarget}:work.txt`])).rejects.toThrow()
})

test("concurrent waiters recover a stale landing lock without merging twice at once", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "stale" }, { api })
  const head = (await git(integration.worktree, ["rev-parse", "HEAD"])).trim()
  await workerBranch(main, "stale-a", head, "a.txt", "a\n")
  await workerBranch(main, "stale-b", head, "b.txt", "b\n")
  const path = await lockPathFor(integration.worktree, integration.branch)
  await mkdir(join(path, ".."), { recursive: true })
  await writeFile(path, JSON.stringify({ token: "dead", key: integration.branch, pid: 1, at: 0 }))
  const old = new Date(Date.now() - 20 * 60 * 1000)
  await utimes(path, old, old)
  const options: LaunchOptions = { lockPollMs: 1 }
  const [a, b] = await Promise.all([
    land({ worktree: integration.worktree, branch: "stale-a", title: "Add a" }, options),
    land({ worktree: integration.worktree, branch: "stale-b", title: "Add b" }, options),
  ])
  expect(a.already).toBe(false)
  expect(b.already).toBe(false)
  const finalHead = (await git(integration.worktree, ["rev-parse", "HEAD"])).trim()
  expect([a.head, b.head]).toContain(finalHead)
  expect(await readFile(join(integration.worktree, "a.txt"), "utf8")).toBe("a\n")
  expect(await readFile(join(integration.worktree, "b.txt"), "utf8")).toBe("b\n")
})

test("finish keep keeps the integration branch without touching the source branch", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "keep" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  const mainHead = (await git(main, ["rev-parse", "HEAD"])).trim()
  const result = await finishLaunch({ worktree: integration.worktree, branch: integration.branch, mode: "keep" })
  expect(result).toMatchObject({ outcome: "kept", mode: "keep", branch: "gilir/keep", baseBranch: "main" })
  expect((await git(main, ["rev-parse", "HEAD"])).trim()).toBe(mainHead)
  expect((await git(main, ["show-ref", "--verify", "refs/heads/gilir/keep"])).trim()).not.toBe("")
})

test("finish land merges the integration branch in the source branch's worktree", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "land" }, { api })
  const feature = await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  const result = await finishLaunch({ worktree: integration.worktree, branch: integration.branch, mode: "land" })
  expect(result).toMatchObject({ outcome: "landed", mode: "land", branch: "gilir/land", baseBranch: "main", commit: (await git(main, ["rev-parse", "HEAD"])).trim() })
  expect((await git(main, ["merge-base", "--is-ancestor", feature, "HEAD"])).trim()).toBe("")
  expect(await readFile(join(main, "feature.txt"), "utf8")).toBe("feature\n")
  expect((await git(main, ["symbolic-ref", "--short", "HEAD"])).trim()).toBe("main")
  const again = await finishLaunch({ worktree: integration.worktree, branch: integration.branch, mode: "land" })
  expect(again.outcome).toBe("landed")
  expect(again.message).toContain("already merged")
})

test("finish land keeps the branch when the target worktree is dirty", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "dirty-target" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  const mainHead = (await git(main, ["rev-parse", "HEAD"])).trim()
  await writeFile(join(main, "uncommitted.txt"), "keep me\n")
  const result = await finishLaunch({ worktree: integration.worktree, branch: integration.branch, mode: "land" })
  expect(result.outcome).toBe("kept")
  expect(result.message).toMatch(/uncommitted changes/)
  expect(result.message).toContain(main)
  expect((await git(main, ["rev-parse", "HEAD"])).trim()).toBe(mainHead)
  expect((await git(main, ["show-ref", "--verify", "refs/heads/gilir/dirty-target"])).trim()).not.toBe("")
  expect(await readFile(join(main, "uncommitted.txt"), "utf8")).toBe("keep me\n")
})

test("a blocked launch keeps the branch for both land and pr and reports what is needed", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "blocked" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  const mainHead = (await git(main, ["rev-parse", "HEAD"])).trim()
  let toolCalled = false
  const options: LaunchOptions = {
    program: async () => {
      toolCalled = true
      return { stdout: "", stderr: "" }
    },
  }
  for (const mode of ["land", "pr"] as const) {
    const result = await finishLaunch(
      {
        worktree: integration.worktree,
        branch: integration.branch,
        mode,
        blocked: ["GILIR-2: the API key is missing"],
      },
      options,
    )
    expect(result.outcome).toBe("blocked")
    expect(result.message).toContain("GILIR-2: the API key is missing")
    expect(result.message).toContain("gilir/blocked")
  }
  expect(toolCalled).toBe(false)
  expect((await git(main, ["rev-parse", "HEAD"])).trim()).toBe(mainHead)
  expect((await git(main, ["show-ref", "--verify", "refs/heads/gilir/blocked"])).trim()).not.toBe("")
})

test("finish pr pushes the branch and opens one pull request with the host tool", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "pr", title: "Add payments" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  const bare = join(root, "remote.git")
  await execFileAsync("git", ["init", "--bare", bare], { encoding: "utf8" })
  await git(main, ["remote", "add", "origin", "git@github.com:owner/repo.git"])

  const pushes: string[][] = []
  const gitRunner = async (cwd: string, args: readonly string[]) => {
    if (args[0] === "push") {
      pushes.push([...args])
      return git(cwd, ["push", bare, args[args.length - 1]])
    }
    return git(cwd, args)
  }
  const programs: { command: string; args: string[]; cwd: string }[] = []
  const result = await finishLaunch(
    {
      worktree: integration.worktree,
      branch: integration.branch,
      mode: "pr",
      body: "One pull request",
    },
    {
      git: gitRunner,
      program: async (command, args, cwd) => {
        programs.push({ command, args: [...args], cwd })
        return { stdout: "https://github.com/owner/repo/pull/42\n", stderr: "" }
      },
    },
  )
  expect(result.outcome).toBe("pull-request")
  expect(result.pullRequestUrl).toBe("https://github.com/owner/repo/pull/42")
  expect(pushes).toHaveLength(1)
  expect(pushes[0]).toContain("origin")
  expect(pushes[0]).toContain("gilir/pr")
  expect(programs).toHaveLength(1)
  expect(programs[0].command).toBe("gh")
  expect(programs[0].args).toEqual([
    "pr",
    "create",
    "--base",
    "main",
    "--head",
    "gilir/pr",
    "--title",
    "Add payments",
    "--body",
    "One pull request",
  ])
  const refs = await git(bare, ["show-ref", "--verify", "refs/heads/gilir/pr"])
  expect(refs.trim()).not.toBe("")
  // A second launch adds a commit; finishing again publishes it to the same pull request.
  const later = await commitFile(integration.worktree, "later.txt", "later\n", "later")
  const repeated =await finishLaunch(
    { worktree: integration.worktree, branch: integration.branch, mode: "pr", body: "One pull request" },
    {
      git: gitRunner,
      program: async (command, args, cwd) => {
        programs.push({ command, args: [...args], cwd })
        return { stdout: "https://github.com/owner/repo/pull/42\n", stderr: "" }
      },
    },
  )
  expect(repeated.outcome).toBe("pull-request")
  expect(repeated.pullRequestUrl).toBe("https://github.com/owner/repo/pull/42")
  expect((await git(bare, ["rev-parse", "refs/heads/gilir/pr"])).trim()).toBe(later)
  expect(programs).toHaveLength(1)
})

test("two concurrent pr finishes open one pull request", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "pr-race", title: "Race" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  await git(main, ["remote", "add", "origin", "git@github.com:owner/repo.git"])
  let creates = 0
  let resolveFirst: (() => void) | undefined
  const firstStarted = new Promise<void>((resolve) => {
    resolveFirst = resolve
  })
  const options: LaunchOptions = {
    lockPollMs: 1,
    git: async (cwd, args) => {
      if (args[0] === "push") return ""
      return git(cwd, args)
    },
    program: async () => {
      creates++
      resolveFirst?.()
      await Bun.sleep(30)
      return { stdout: "https://github.com/owner/repo/pull/9\n", stderr: "" }
    },
  }
  const input = { worktree: integration.worktree, branch: integration.branch, mode: "pr" as const }
  const first = finishLaunch(input, options)
  await firstStarted
  const second = finishLaunch(input, options)
  const [a, b] = await Promise.all([first, second])
  expect(a.outcome).toBe("pull-request")
  expect(b.outcome).toBe("pull-request")
  expect(a.pullRequestUrl).toBe("https://github.com/owner/repo/pull/9")
  expect(b.pullRequestUrl).toBe("https://github.com/owner/repo/pull/9")
  expect(creates).toBe(1)
})

test("finish pr uses glab for a GitLab remote", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "gitlab" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  await git(main, ["remote", "add", "origin", "git@gitlab.com:owner/repo.git"])
  const commands: string[] = []
  const result = await finishLaunch(
    { worktree: integration.worktree, branch: integration.branch, mode: "pr" },
    {
      git: async (cwd, args) => {
        if (args[0] === "push") return ""
        return git(cwd, args)
      },
      program: async (command, args) => {
        commands.push(command)
        expect(args[0]).toBe("mr")
        expect(args).toContain("--target-branch")
        return { stdout: "https://gitlab.com/owner/repo/-/merge_requests/7\n", stderr: "" }
      },
    },
  )
  expect(result.outcome).toBe("pull-request")
  expect(result.pullRequestUrl).toBe("https://gitlab.com/owner/repo/-/merge_requests/7")
  expect(commands).toEqual(["glab"])
})

test("finish pr keeps the branch when the repository has no remote", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "no-remote" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  let toolCalled = false
  const result = await finishLaunch(
    { worktree: integration.worktree, branch: integration.branch, mode: "pr" },
    {
      program: async () => {
        toolCalled = true
        return { stdout: "", stderr: "" }
      },
    },
  )
  expect(result.outcome).toBe("kept")
  expect(result.message).toMatch(/no remote/)
  expect(toolCalled).toBe(false)
  expect((await git(main, ["show-ref", "--verify", "refs/heads/gilir/no-remote"])).trim()).not.toBe("")
})

test("finish pr keeps the branch when no pull request tool is known for the remote", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const integration = await openIntegration({ checkout: main, name: "unknown-host" }, { api })
  await commitFile(integration.worktree, "feature.txt", "feature\n", "feature")
  await git(main, ["remote", "add", "origin", "https://user:secret-token@example.com/owner/repo.git"])
  let pushed = false
  let toolCalled = false
  const result = await finishLaunch(
    { worktree: integration.worktree, branch: integration.branch, mode: "pr" },
    {
      git: async (cwd, args) => {
        if (args[0] === "push") {
          pushed = true
          return ""
        }
        return git(cwd, args)
      },
      program: async () => {
        toolCalled = true
        return { stdout: "", stderr: "" }
      },
    },
  )
  expect(result.outcome).toBe("kept")
  expect(result.message).toMatch(/no known pull request tool/)
  expect(result.message).toContain("origin")
  expect(result.message).toContain("example.com")
  expect(result.message).not.toContain("secret-token")
  expect(result.message).not.toContain("https://")
  expect(pushed).toBe(false)
  expect(toolCalled).toBe(false)
})

test("start_launch starts a separate top-level drain session in the integration worktree", async () => {
  const { root, main } = await repo()
  const { api } = fakeOpenCode(root)
  const created: any[] = []
  const prompts: any[] = []
  const ctx: any = {
    session: {
      create: async (input: any) => {
        created.push(input)
        return { id: "ses_run" }
      },
      prompt: async (input: any) => {
        prompts.push(input)
        return { id: "msg_1" }
      },
      remove: async () => {},
    },
  }
  const result = await startLaunch(
    ctx,
    {
      checkout: main,
      name: "payments",
      tasks: ["GILIR-1", "GILIR-2"],
      mode: "land",
      title: "Add payments",
      instructions: "keep diffs small",
    },
    { api },
  )
  expect(result.sessionID).toBe("ses_run")
  expect(result.branch).toBe("gilir/payments")
  expect(created[0].location).toEqual({ directory: result.worktree })
  expect(created[0].title).toContain("gilir/payments")
  expect(prompts[0].sessionID).toBe("ses_run")
  const text = prompts[0].text as string
  expect(text).toContain("`gilir:drain` skill")
  expect(text).toContain("GILIR-1, GILIR-2")
  expect(text).toContain("Finish mode: land")
  expect(text).toContain(result.worktree)
  expect(text).toContain("tools.gilir.finish_launch")
  expect(text).toContain("keep diffs small")
  // The launch session is free; only the drain session was prompted.
  expect(prompts).toHaveLength(1)
})
