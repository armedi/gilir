import { createHash, randomUUID } from "node:crypto"
import { mkdir, open, readFile, rename, rm, stat } from "node:fs/promises"
import { isAbsolute, join, resolve } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { defaultGit as git } from "./git.ts"
import { isText, messageOf } from "./values.ts"

export interface LandOptions {
  sleep?: (ms: number) => Promise<void>
  lockTimeoutMs?: number
  lockPollMs?: number
  lockStaleMs?: number
}

export interface LandInput {
  /** The active checkout that receives the merge. */
  worktree: string
  /** The branch to land on; landing is refused when the checkout is on another one. */
  target: string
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

/** Merge a worker branch into the target branch checked out in the worktree, one merge at a time per target branch. */
export async function land(input: LandInput, options: LandOptions = {}): Promise<LandResult> {
  const worktree = resolve(input.worktree)
  if (!isText(input.branch)) throw new Error("branch is required")
  if (!isText(input.target)) throw new Error("target is required")
  const source = input.branch.trim()
  const title = isText(input.title) ? input.title.trim() : `Merge ${source}`

  const target = input.target.trim()
  if (source === target) throw new Error(`Cannot land ${source} into itself`)
  await assertOnBranch(worktree, target)
  const release = await acquireLock(worktree, target, options)
  try {
    // The checkout could have been switched while this call waited for the lock.
    await assertOnBranch(worktree, target)
    // Re-read the source under the lock too, so a moving branch is not merged half new.
    const merged = (await git(worktree, ["rev-parse", "--verify", `${source}^{commit}`])).trim()
    await assertClean(worktree, "Refusing to land")
    const before = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
    if (await isAncestor(worktree, merged, before)) {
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

/**
 * Whether the worktree's HEAD is reachable from another local branch. With `target`, a squash merge counts too:
 * merging HEAD into that branch would change nothing.
 */
export async function isLanded(worktree: string, target?: string): Promise<boolean> {
  const head = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
  const own = await git(worktree, ["symbolic-ref", "--quiet", "HEAD"]).then(
    (ref) => ref.trim(),
    () => undefined,
  )
  const refs = (await git(worktree, ["for-each-ref", "--format=%(refname)", "refs/heads"])).split(/\r?\n/)
  for (const ref of refs.map((ref) => ref.trim())) {
    if (ref && ref !== own && (await isAncestor(worktree, head, ref))) return true
  }
  if (target === undefined) return false
  const ref = `refs/heads/${target.trim()}`
  // Merging a branch into itself never changes anything, so it proves nothing.
  if (ref === own) return false
  const tree = (await git(worktree, ["rev-parse", "--verify", `${ref}^{tree}`])).trim()
  try {
    return (await git(worktree, ["merge-tree", "--write-tree", ref, head])).trim() === tree
  } catch (error) {
    if (isExitOne(error)) return false // conflicts
    throw error
  }
}

export function summarizeFiles(files: readonly string[]): string {
  const shown = files.slice(0, 5).join(", ")
  return files.length > 5 ? `${shown}, and ${files.length - 5} more` : shown || "working tree"
}

async function currentBranch(cwd: string): Promise<string> {
  try {
    return (await git(cwd, ["symbolic-ref", "--quiet", "--short", "HEAD"])).trim()
  } catch {
    throw new Error(`${cwd} is not on a branch`)
  }
}

async function assertOnBranch(cwd: string, target: string): Promise<void> {
  const current = await currentBranch(cwd)
  if (current !== target) throw new Error(`Refusing to land: ${cwd} is on ${current}, not ${target}`)
}

async function dirtyFiles(cwd: string): Promise<string[]> {
  const changes = await git(cwd, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
  return changes
    .split("\0")
    .filter(Boolean)
    .map((line) => line.slice(3).trim())
    .filter(Boolean)
}

async function assertClean(cwd: string, action: string): Promise<void> {
  const dirty = await dirtyFiles(cwd)
  if (dirty.length) {
    throw new Error(`${action}: ${cwd} has uncommitted changes (${summarizeFiles(dirty)})`)
  }
}

async function isAncestor(cwd: string, ancestor: string, descendant: string): Promise<boolean> {
  try {
    await git(cwd, ["merge-base", "--is-ancestor", ancestor, descendant])
    return true
  } catch (error) {
    if (isExitOne(error)) return false
    throw error
  }
}

function isExitOne(error: unknown): boolean {
  const code = (error as { code?: unknown }).code
  return code === 1 || code === "1"
}

async function commonDir(cwd: string): Promise<string> {
  const raw = (await git(cwd, ["rev-parse", "--git-common-dir"])).trim()
  return isAbsolute(raw) ? raw : resolve(cwd, raw)
}

async function acquireLock(
  cwd: string,
  key: string,
  options: LandOptions,
): Promise<() => Promise<void>> {
  const pause = options.sleep ?? ((ms: number) => sleep(ms))
  const timeout = options.lockTimeoutMs ?? LOCK_TIMEOUT_MS
  const poll = options.lockPollMs ?? LOCK_POLL_MS
  const stale = options.lockStaleMs ?? LOCK_STALE_MS
  const directory = join(await commonDir(cwd), "gilir", "locks")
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
