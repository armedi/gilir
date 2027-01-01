import { createHash, randomUUID } from "node:crypto"
import { mkdir, open, readFile, rename, rm, stat } from "node:fs/promises"
import { isAbsolute, join, resolve } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { defaultGit, type GitRunner } from "./git.ts"

export interface LandOptions {
  git?: GitRunner
  sleep?: (ms: number) => Promise<void>
  lockTimeoutMs?: number
  lockPollMs?: number
  lockStaleMs?: number
}

export interface LandInput {
  /** The active checkout whose current branch receives the merge. */
  worktree: string
  /** Branch or commit to merge into it. */
  branch: string
  title?: string
}

export interface LandResult {
  worktree: string
  target: string
  branch: string
  head: string
  merged: string
  already: boolean
  message: string
}

const LOCK_TIMEOUT_MS = 5 * 60 * 1000
const LOCK_POLL_MS = 25
const LOCK_STALE_MS = 10 * 60 * 1000

const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""

/** Merge a worker branch into the worktree's current branch, one merge at a time per target branch. */
export async function land(input: LandInput, options: LandOptions = {}): Promise<LandResult> {
  const git = options.git ?? defaultGit
  const worktree = resolve(input.worktree)
  if (!isText(input.branch)) throw new Error("branch is required")
  const source = input.branch.trim()
  const title = isText(input.title) ? input.title.trim() : `Merge ${source}`

  for (;;) {
    const target = await currentBranch(git, worktree)
    if (source === target) throw new Error(`Cannot land ${source} into itself`)
    const release = await acquireLock(git, worktree, target, options)
    try {
      // Another merge could have switched the checkout while this call waited for the lock.
      if ((await currentBranch(git, worktree)) !== target) continue
      // Re-read the source under the lock too, so a moving branch is not merged half new.
      const merged = (await git(worktree, ["rev-parse", "--verify", `${source}^{commit}`])).trim()
      await assertClean(git, worktree, "Refusing to land")
      const before = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
      if (await isAncestor(git, worktree, merged, before)) {
        return {
          worktree,
          target,
          branch: source,
          head: before,
          merged,
          already: true,
          message: `Already landed ${source} in ${target}.`,
        }
      }
      try {
        await git(worktree, ["merge", "--no-ff", merged, "-m", title])
      } catch (error) {
        await git(worktree, ["merge", "--abort"]).catch(() => {})
        throw new Error(`Could not land ${source} into ${target} in ${worktree}: ${messageOf(error)}`)
      }
      const head = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
      return {
        worktree,
        target,
        branch: source,
        head,
        merged,
        already: false,
        message: `Landed ${source} into ${target} at ${head.slice(0, 12)}.`,
      }
    } finally {
      await release()
    }
  }
}

function summarizeFiles(files: readonly string[]): string {
  const shown = files.slice(0, 5).join(", ")
  return files.length > 5 ? `${shown}, and ${files.length - 5} more` : shown || "working tree"
}

async function currentBranch(git: GitRunner, cwd: string): Promise<string> {
  try {
    return (await git(cwd, ["symbolic-ref", "--quiet", "--short", "HEAD"])).trim()
  } catch {
    throw new Error(`${cwd} is not on a branch`)
  }
}

async function dirtyFiles(git: GitRunner, cwd: string): Promise<string[]> {
  const changes = await git(cwd, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
  return changes
    .split("\0")
    .filter(Boolean)
    .map((line) => line.slice(3).trim())
    .filter(Boolean)
}

async function assertClean(git: GitRunner, cwd: string, action: string): Promise<void> {
  const dirty = await dirtyFiles(git, cwd)
  if (dirty.length) {
    throw new Error(`${action}: ${cwd} has uncommitted changes (${summarizeFiles(dirty)})`)
  }
}

async function isAncestor(git: GitRunner, cwd: string, ancestor: string, descendant: string): Promise<boolean> {
  try {
    await git(cwd, ["merge-base", "--is-ancestor", ancestor, descendant])
    return true
  } catch (error) {
    const code = (error as { code?: unknown }).code
    if (code === 1 || code === "1") return false
    throw error
  }
}

async function commonDir(git: GitRunner, cwd: string): Promise<string> {
  const raw = (await git(cwd, ["rev-parse", "--git-common-dir"])).trim()
  return isAbsolute(raw) ? raw : resolve(cwd, raw)
}

async function acquireLock(
  git: GitRunner,
  cwd: string,
  key: string,
  options: LandOptions,
): Promise<() => Promise<void>> {
  const pause = options.sleep ?? ((ms: number) => sleep(ms))
  const timeout = options.lockTimeoutMs ?? LOCK_TIMEOUT_MS
  const poll = options.lockPollMs ?? LOCK_POLL_MS
  const stale = options.lockStaleMs ?? LOCK_STALE_MS
  const directory = join(await commonDir(git, cwd), "gilir", "locks")
  await mkdir(directory, { recursive: true })
  const lockPath = join(directory, `${createHash("sha256").update(key).digest("hex").slice(0, 24)}.lock`)
  const token = randomUUID()
  const started = Date.now()
  for (;;) {
    try {
      const handle = await open(lockPath, "wx")
      try {
        await handle.writeFile(JSON.stringify({ token, key, pid: process.pid, at: Date.now() }))
      } finally {
        await handle.close()
      }
      return async () => {
        const current = await readFile(lockPath, "utf8").catch(() => undefined)
        if (current === undefined) return
        try {
          if ((JSON.parse(current) as { token?: unknown }).token !== token) return
        } catch {
          return
        }
        await rm(lockPath, { force: true })
      }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error
      const observed = await readFile(lockPath, "utf8").catch(() => undefined)
      const info = await stat(lockPath).catch(() => undefined)
      if (observed !== undefined && info && Date.now() - info.mtimeMs > stale) {
        // Move the stale lock aside first: only one waiter can rename it, and two
        // waiters cannot each delete the replacement the other just created.
        const quarantine = `${lockPath}.${randomUUID()}.stale`
        try {
          await rename(lockPath, quarantine)
        } catch (renameError) {
          if ((renameError as NodeJS.ErrnoException).code !== "ENOENT") throw renameError
        }
        if (await stat(quarantine).catch(() => undefined)) {
          const moved = await readFile(quarantine, "utf8").catch(() => undefined)
          if (moved === observed) {
            await rm(quarantine, { force: true })
            continue
          }
          // A fresh lock was replaced after the stale check: put it back where possible.
          if (!(await stat(lockPath).catch(() => undefined))) {
            await rename(quarantine, lockPath).catch(() => {})
          } else {
            await rm(quarantine, { force: true })
          }
        }
      }
      if (Date.now() - started > timeout) {
        throw new Error(`Timed out waiting for the landing lock on ${key}`)
      }
      await pause(poll)
    }
  }
}

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error)
}
