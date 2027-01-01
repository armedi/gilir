import { afterEach, expect, test } from "bun:test"
import { execFile } from "node:child_process"
import { createHash } from "node:crypto"
import { mkdir, mkdtemp, readFile, rm, utimes, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { promisify } from "node:util"
import { land, type LandOptions } from "../src/land.ts"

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
  const root = await mkdtemp(join(tmpdir(), "gilir-land-"))
  cleanups.push(() => rm(root, { recursive: true, force: true }))
  const main = join(root, "main")
  await mkdir(main)
  await git(main, ["init", "-b", "main"])
  await git(main, ["config", "user.email", "test@example.com"])
  await git(main, ["config", "user.name", "Test User"])
  await writeFile(join(main, "README.md"), "initial\n")
  await git(main, ["add", "README.md"])
  await git(main, ["commit", "-m", "initial"])
  return main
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

test("two runs land worker branches into one shared branch one at a time", async () => {
  const main = await repo()
  const head = (await git(main, ["rev-parse", "HEAD"])).trim()
  await workerBranch(main, "worker-a", head, "a.txt", "a\n")
  await workerBranch(main, "worker-b", head, "b.txt", "b\n")
  const [a, b] = await Promise.all([
    land({ worktree: main, target: "main", branch: "worker-a", title: "Add a" }),
    land({ worktree: main, target: "main", branch: "worker-b", title: "Add b" }),
  ])
  expect(a.already).toBe(false)
  expect(b.already).toBe(false)
  expect(a.head).not.toBe(b.head)
  const finalHead = (await git(main, ["rev-parse", "HEAD"])).trim()
  expect([a.head, b.head]).toContain(finalHead)
  expect((await git(main, ["merge-base", "--is-ancestor", a.merged, finalHead])).trim()).toBe("")
  expect((await git(main, ["merge-base", "--is-ancestor", b.merged, finalHead])).trim()).toBe("")
  expect((await git(main, ["merge-base", "--is-ancestor", a.head, finalHead])).trim()).toBe("")
  expect((await git(main, ["merge-base", "--is-ancestor", b.head, finalHead])).trim()).toBe("")
  expect(await readFile(join(main, "a.txt"), "utf8")).toBe("a\n")
  expect(await readFile(join(main, "b.txt"), "utf8")).toBe("b\n")
  expect((await git(main, ["status", "--porcelain"])).trim()).toBe("")
  const again = await land({ worktree: main, target: "main", branch: "worker-a", title: "Add a" })
  expect(again.already).toBe(true)
  expect(again.head).toBe(finalHead)
})

test("land refuses when the checkout leaves the target branch while it waits for the lock", async () => {
  const main = await repo()
  const oldTarget = "main"
  const head = (await git(main, ["rev-parse", "HEAD"])).trim()
  await workerBranch(main, "worker-change", head, "work.txt", "work\n")
  const path = await lockPathFor(main, oldTarget)
  await mkdir(join(path, ".."), { recursive: true })
  await writeFile(path, JSON.stringify({ token: "held", key: oldTarget, pid: 1, at: Date.now() }))
  let moved = false
  const landing = land(
    { worktree: main, target: oldTarget, branch: "worker-change", title: "Change guard" },
    {
      lockPollMs: 1,
      lockTimeoutMs: 5000,
      sleep: async (ms) => {
        if (!moved) {
          moved = true
          await git(main, ["switch", "-c", "other"])
          await rm(path, { force: true })
          return
        }
        await Bun.sleep(ms)
      },
    },
  )
  await expect(landing).rejects.toThrow(/is on other, not main/)
  expect(moved).toBe(true)
  expect((await git(main, ["rev-parse", "main", "other"])).trim()).toBe(`${head}\n${head}`)
})

test("concurrent waiters recover a stale landing lock without merging twice at once", async () => {
  const main = await repo()
  const head = (await git(main, ["rev-parse", "HEAD"])).trim()
  await workerBranch(main, "stale-a", head, "a.txt", "a\n")
  await workerBranch(main, "stale-b", head, "b.txt", "b\n")
  const path = await lockPathFor(main, "main")
  await mkdir(join(path, ".."), { recursive: true })
  await writeFile(path, JSON.stringify({ token: "dead", key: "main", pid: 1, at: 0 }))
  const old = new Date(Date.now() - 20 * 60 * 1000)
  await utimes(path, old, old)
  const options: LandOptions = { lockPollMs: 1 }
  const [a, b] = await Promise.all([
    land({ worktree: main, target: "main", branch: "stale-a", title: "Add a" }, options),
    land({ worktree: main, target: "main", branch: "stale-b", title: "Add b" }, options),
  ])
  expect(a.already).toBe(false)
  expect(b.already).toBe(false)
  const finalHead = (await git(main, ["rev-parse", "HEAD"])).trim()
  expect([a.head, b.head]).toContain(finalHead)
  expect(await readFile(join(main, "a.txt"), "utf8")).toBe("a\n")
  expect(await readFile(join(main, "b.txt"), "utf8")).toBe("b\n")
})
