import { execFile } from "node:child_process"
import { createHash, randomUUID } from "node:crypto"
import { mkdir, open, readFile, rename, rm, stat, writeFile } from "node:fs/promises"
import { basename, dirname, isAbsolute, join, resolve } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { promisify } from "node:util"
import type { Plugin } from "@opencode/plugin"
import { openCodeApi, unwrapData } from "./opencode.ts"

export type FinishMode = "keep" | "land" | "pr"
export type FinishBlocked = string | { id: string; message?: string }

export interface CommandOutput {
  stdout: string
  stderr: string
}

export type GitRunner = (cwd: string, args: readonly string[]) => Promise<string>
export type ProgramRunner = (command: string, args: readonly string[], cwd: string) => Promise<CommandOutput>

export interface LaunchOptions {
  /** Runs one `opencode api` invocation and returns its parsed JSON. */
  api?: (args: string[]) => Promise<unknown>
  git?: GitRunner
  program?: ProgramRunner
  sleep?: (ms: number) => Promise<void>
  lockTimeoutMs?: number
  lockPollMs?: number
  lockStaleMs?: number
}

export interface IntegrationInput {
  /** The launch session's checkout. It must be on a branch; uncommitted changes stay behind. */
  checkout: string
  /** Short name for a new integration branch; ignored when `branch` is given. */
  name?: string
  /** Join this existing integration branch instead of creating a new one. */
  branch?: string
  title?: string
  tasks?: readonly string[]
}

export interface IntegrationInfo {
  branch: string
  worktree: string
  baseBranch: string
  baseWorktree: string
  created: boolean
}

export interface StartLaunchInput extends IntegrationInput {
  tasks: readonly string[]
  mode: FinishMode
  instructions?: string
}

export interface StartLaunchResult extends IntegrationInfo {
  sessionID: string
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

export interface FinishInput {
  worktree: string
  branch: string
  mode: FinishMode
  blocked?: readonly FinishBlocked[]
  title?: string
  body?: string
}

export type FinishOutcome = "kept" | "blocked" | "landed" | "pull-request"

export interface FinishResult {
  outcome: FinishOutcome
  mode: FinishMode
  branch: string
  worktree: string
  baseBranch: string
  message: string
  commit?: string
  pullRequestUrl?: string
}

interface LaunchRecord {
  branch: string
  baseBranch: string
  baseWorktree: string
  title?: string
  tasks?: string[]
  pullRequestUrl?: string
  /** Set when a laptop started this launch on a server over SSH. */
  remoteLaunch?: boolean
  createdAt: number
}

interface WorktreeEntry {
  path: string
  head?: string
  branch?: string
}

const execFileAsync = promisify(execFile) as (
  command: string,
  args: readonly string[],
  options?: Record<string, unknown>,
) => Promise<{ stdout: string; stderr: string }>

const LOCK_TIMEOUT_MS = 5 * 60 * 1000
const LOCK_POLL_MS = 25
const LOCK_STALE_MS = 10 * 60 * 1000

const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""
const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

export async function defaultGit(cwd: string, args: readonly string[]): Promise<string> {
  try {
    const result = await execFileAsync("git", ["-C", cwd, ...args], {
      encoding: "utf8",
      timeout: 120_000,
      maxBuffer: 8 * 1024 * 1024,
      env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    })
    return String(result.stdout)
  } catch (error) {
    const failure = error as { stderr?: string | Buffer; stdout?: string | Buffer; message?: string; code?: unknown }
    const detail = String(failure.stderr ?? "").trim() || String(failure.stdout ?? "").trim() || failure.message || String(error)
    const wrapped = new Error(`git ${args[0]} failed in ${cwd}: ${detail}`) as Error & { code?: unknown }
    wrapped.code = failure.code
    throw wrapped
  }
}

const defaultProgram: ProgramRunner = async (command, args, cwd) => {
  try {
    const result = await execFileAsync(command, [...args], {
      cwd,
      encoding: "utf8",
      timeout: 120_000,
      maxBuffer: 8 * 1024 * 1024,
      env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    })
    return { stdout: String(result.stdout), stderr: String(result.stderr) }
  } catch (error) {
    const failure = error as { stderr?: string | Buffer; stdout?: string | Buffer; message?: string; code?: unknown }
    const detail = String(failure.stderr ?? "").trim() || failure.message || String(error)
    const wrapped = new Error(`${command} failed: ${detail}`) as Error & { code?: unknown }
    wrapped.code = failure.code
    throw wrapped
  }
}

/** Turn a short name into the integration branch `gilir/<slug>`. */
export function integrationBranchName(name: string): string {
  const cleaned = name.trim().replace(/^gilir\//i, "")
  const slug = cleaned
    .normalize("NFKD")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 48)
    .replace(/-+$/g, "")
  if (!slug) throw new Error(`Cannot make an integration branch name from ${JSON.stringify(name)}`)
  return `gilir/${slug}`
}

/** The host of an https, ssh or scp-style git remote, without `user@` or port. */
export function hostOfRemote(url: string): string | undefined {
  const trimmed = url.trim()
  const scp = /^[^@/\s]+@([^:/\s]+):/.exec(trimmed)
  if (scp) return scp[1].toLowerCase()
  try {
    return new URL(trimmed).hostname.toLowerCase() || undefined
  } catch {
    return undefined
  }
}

/** Prepare a new integration branch and worktree, or join an existing integration branch. */
export async function openIntegration(input: IntegrationInput, options: LaunchOptions = {}): Promise<IntegrationInfo> {
  const git = options.git ?? defaultGit
  const api = options.api ?? openCodeApi
  const checkout = resolve(input.checkout)
  const directory = await stat(checkout).catch(() => undefined)
  if (!directory?.isDirectory()) throw new Error(`Checkout ${checkout} does not exist`)

  const baseBranch = await currentBranch(git, checkout)

  if (input.branch !== undefined) {
    if (!isText(input.branch)) throw new Error("branch must be a non-empty branch name")
    return joinIntegration(git, api, checkout, input.branch.trim(), baseBranch, input)
  }

  if (!isText(input.name)) throw new Error("name is required for a new integration branch")
  const preferred = integrationBranchName(input.name)
  let branch = preferred
  for (let suffix = 2; await branchExists(git, checkout, branch); suffix++) branch = `${preferred}-${suffix}`
  const head = (await git(checkout, ["rev-parse", "--verify", "HEAD"])).trim()
  const worktree = await createWorktree(api, checkout, `gilir-${preferred.slice("gilir/".length)}`)
  try {
    await git(worktree, ["switch", "-c", branch, head])
  } catch (error) {
    await removeWorktree(api, checkout, worktree).catch(() => {})
    throw error
  }

  const info: IntegrationInfo = { branch, worktree, baseBranch, baseWorktree: checkout, created: true }
  await saveRecord(git, worktree, {
    branch,
    baseBranch,
    baseWorktree: checkout,
    ...(isText(input.title) ? { title: input.title } : {}),
    ...(input.tasks?.length ? { tasks: [...input.tasks] } : {}),
    createdAt: Date.now(),
  })
  return info
}

async function joinIntegration(
  git: GitRunner,
  api: (args: string[]) => Promise<unknown>,
  checkout: string,
  requested: string,
  fallbackBase: string,
  input: IntegrationInput,
): Promise<IntegrationInfo> {
  let branch: string | undefined
  if (requested.startsWith("gilir/")) {
    if (await branchExists(git, checkout, requested)) branch = requested
  } else {
    const prefixed = `gilir/${requested}`
    if (await branchExists(git, checkout, prefixed)) branch = prefixed
  }
  if (!branch) throw new Error(`No integration branch gilir/${requested.replace(/^gilir\//, "")}`)
  if (branch === fallbackBase) {
    throw new Error(`Cannot join ${branch}: that is the branch the launch started from`)
  }

  const known = await loadRecord(git, checkout, branch)
  if (known && known.baseBranch !== fallbackBase) {
    throw new Error(
      `Integration branch ${branch} started from ${known.baseBranch}, not ${fallbackBase}; launch from ${known.baseBranch} or use a new branch`,
    )
  }

  const entries = await worktrees(git, checkout)
  let worktree = entries.find((entry) => entry.branch === branch)?.path
  if (!worktree) {
    const short = branch.replace(/^gilir\//, "").replace(/[^a-zA-Z0-9._-]+/g, "-") || "integration"
    worktree = await createWorktree(api, checkout, `gilir-${short}`)
    try {
      await git(worktree, ["switch", branch])
    } catch (error) {
      await removeWorktree(api, checkout, worktree).catch(() => {})
      throw error
    }
  }
  await assertClean(git, worktree, `Refusing to join ${branch}`)

  const record = await loadRecord(git, worktree, branch)
  const info: IntegrationInfo = {
    branch,
    worktree,
    baseBranch: record?.baseBranch ?? fallbackBase,
    baseWorktree: record?.baseWorktree ?? checkout,
    created: false,
  }
  if (!record) {
    await saveRecord(git, worktree, {
      branch,
      baseBranch: info.baseBranch,
      baseWorktree: info.baseWorktree,
      ...(isText(input.title) ? { title: input.title } : {}),
      ...(input.tasks?.length ? { tasks: [...input.tasks] } : {}),
      createdAt: Date.now(),
    })
  } else if (input.tasks?.length) {
    // The newer launch shares the branch; keep the first launch's base branch and title.
    await saveRecord(git, worktree, {
      ...record,
      tasks: [...new Set([...(record.tasks ?? []), ...input.tasks])],
    })
  }
  return info
}

async function createWorktree(
  api: (args: string[]) => Promise<unknown>,
  checkout: string,
  name: string,
): Promise<string> {
  const locationRaw = await api(["location.get", "--param", `location[directory]=${checkout}`])
  const location = unwrapData(locationRaw)
  const projectID =
    isRecord(location) && isRecord(location.project) && isText(location.project.id)
      ? location.project.id
      : isRecord(location) && isText(location.projectID)
        ? location.projectID
        : undefined
  if (!projectID) throw new Error("opencode api location.get did not return a project ID")
  const createdRaw = await api([
    "worktree.create",
    "-d",
    JSON.stringify({ projectID, from: checkout, name }),
  ])
  const created = unwrapData(createdRaw)
  const directory = isRecord(created) && isText(created.directory) ? created.directory : undefined
  if (!directory || !isAbsolute(directory)) {
    throw new Error("opencode api worktree.create did not return an absolute directory")
  }
  const statDir = await stat(directory).catch(() => undefined)
  if (!statDir?.isDirectory()) throw new Error(`Worktree ${directory} does not exist`)
  return directory
}

async function removeWorktree(
  api: (args: string[]) => Promise<unknown>,
  checkout: string,
  worktree: string,
): Promise<void> {
  const locationRaw = await api(["location.get", "--param", `location[directory]=${checkout}`])
  const location = unwrapData(locationRaw)
  const projectID =
    isRecord(location) && isRecord(location.project) && isText(location.project.id)
      ? location.project.id
      : isRecord(location) && isText(location.projectID)
        ? location.projectID
        : undefined
  if (projectID) await api(["worktree.remove", "-d", JSON.stringify({ projectID, directory: worktree, force: false })])
}

/** Start a separate top-level session that follows `gilir:drain` for exactly `input.tasks`. */
export async function startLaunch(
  ctx: Plugin.Context,
  input: StartLaunchInput,
  options: LaunchOptions = {},
): Promise<StartLaunchResult> {
  if (!input.tasks.length) throw new Error("A launch needs at least one task")
  if (input.mode !== "keep" && input.mode !== "land" && input.mode !== "pr") {
    throw new Error(`Unknown finish mode ${String(input.mode)}; use keep, land or pr`)
  }
  const info = await openIntegration(input, options)
  const text = launchPrompt(info, input.tasks, input.mode, {
    ...(input.title === undefined ? {} : { title: input.title }),
    ...(input.instructions === undefined ? {} : { instructions: input.instructions }),
  })
  const { id: sessionID } = await ctx.session.create({
    title: `gilir:launch ${info.branch}`,
    location: { directory: info.worktree },
  })
  try {
    await ctx.session.prompt({ sessionID, text })
  } catch (error) {
    await ctx.session.remove({ sessionID }).catch(() => {})
    throw error
  }
  return { sessionID, ...info }
}

export function launchPrompt(
  info: IntegrationInfo,
  tasks: readonly string[],
  mode: FinishMode,
  options: { title?: string; instructions?: string } = {},
): string {
  const list = tasks.join(", ")
  const lines = [
    `Load the \`gilir:drain\` skill with the skill tool unless its instructions are in your context, then work through only these tasks: ${list}.`,
    "",
    `Active checkout: ${info.worktree} (integration branch ${info.branch}).`,
    `Scope: only these task IDs: ${list}. Use them as the \`tasks\` filter for tools.gilir.subscribe and do not claim other tasks.`,
    "Land each worker into the integration branch with `tools.gilir.land` so drains sharing the branch land one at a time.",
    "The owning launch session may still be moving these tasks to `todo`; keep waiting while any of them is backlog or todo, unless it waits on a blocked task, and do not tear down early.",
    `Finish mode: ${mode}. The launch started from branch ${info.baseBranch} in ${info.baseWorktree}.`,
    "When every task above is done, blocked or waiting on a blocked task, Teardown calls `tools.gilir.finish_launch` with `worktree`, `branch`, `mode` and `blocked` (each blocked or waiting task as `\"<id>: <what it needs>\"`); report its result.",
  ]
  if (isText(options.title)) lines.push(`Launch title: ${options.title}`)
  if (isText(options.instructions)) lines.push(`Standing instructions: ${options.instructions.trim()}`)
  return lines.join("\n")
}

/** Merge a worker branch into the worktree's current branch, one merge at a time per target branch. */
export async function land(input: LandInput, options: LaunchOptions = {}): Promise<LandResult> {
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

/** Finish a launch: keep the branch, merge it into its source branch, or open one pull request. */
export async function finishLaunch(input: FinishInput, options: LaunchOptions = {}): Promise<FinishResult> {
  const git = options.git ?? defaultGit
  const worktree = resolve(input.worktree)
  if (!isText(input.branch)) throw new Error("branch is required")
  if (input.mode !== "keep" && input.mode !== "land" && input.mode !== "pr") {
    throw new Error(`Unknown finish mode ${String(input.mode)}; use keep, land or pr`)
  }
  const branch = input.branch.trim()
  const current = await currentBranch(git, worktree)
  if (current !== branch) throw new Error(`Worktree ${worktree} is on ${current}, not ${branch}`)
  const record = await loadRecord(git, worktree, branch)
  if (!record) throw new Error(`No launch record for branch ${branch} in ${worktree}`)
  const baseBranch = record.baseBranch
  const base = { mode: input.mode, branch, worktree, baseBranch }
  const blocked = (input.blocked ?? []).map(blockedText).filter((text): text is string => text !== undefined)
  if (blocked.length) {
    return {
      outcome: "blocked",
      ...base,
      message: `Kept integration branch ${branch}; blocked: ${blocked.join("; ")}.`,
    }
  }
  if (input.mode === "keep") {
    return { outcome: "kept", ...base, message: `Kept integration branch ${branch} in ${worktree}.` }
  }
  if (input.mode === "land") return finishLand(git, input, record, options)
  const release = await acquireLock(git, worktree, branch, options)
  try {
    const latest = (await loadRecord(git, worktree, branch)) ?? record
    return await finishPullRequest(git, input, latest, options)
  } finally {
    await release()
  }
}

async function finishLand(
  git: GitRunner,
  input: FinishInput,
  record: LaunchRecord,
  options: LaunchOptions,
): Promise<FinishResult> {
  const worktree = resolve(input.worktree)
  const base = { mode: "land" as const, branch: record.branch, worktree, baseBranch: record.baseBranch }
  const kept = (message: string): FinishResult => ({ outcome: "kept", ...base, message })
  const release = await acquireLock(git, worktree, record.baseBranch, options)
  try {
    const entries = await worktrees(git, worktree)
    let target = entries.find((entry) => entry.branch === record.baseBranch)
    if (!target) {
      if (!record.remoteLaunch) {
        return kept(`Kept integration branch ${record.branch}: ${record.baseBranch} is not checked out in any worktree.`)
      }
      if (!(await branchExists(git, worktree, record.baseBranch))) {
        return kept(`Kept integration branch ${record.branch}: branch ${record.baseBranch} does not exist.`)
      }
      const main = entries[0]?.path ?? worktree
      const path = await allocateWorktreePath(main, record.baseBranch)
      try {
        await git(main, ["worktree", "add", path, record.baseBranch])
        target = { path, branch: record.baseBranch }
      } catch (error) {
        return kept(
          `Kept integration branch ${record.branch}: could not create a worktree for ${record.baseBranch}: ${messageOf(error)}`,
        )
      }
    }
    const targetBranch = await currentBranch(git, target.path).catch(() => undefined)
    if (targetBranch !== record.baseBranch) {
      return kept(`Kept integration branch ${record.branch}: ${target.path} is not on ${record.baseBranch}.`)
    }
    const dirty = await dirtyFiles(git, target.path)
    if (dirty.length) {
      return kept(
        `Kept integration branch ${record.branch}: target worktree ${target.path} for ${record.baseBranch} has uncommitted changes (${summarizeFiles(dirty)}).`,
      )
    }
    const branchCommit = (await git(worktree, ["rev-parse", "--verify", `${record.branch}^{commit}`])).trim()
    const targetHead = (await git(target.path, ["rev-parse", "--verify", "HEAD"])).trim()
    if (await isAncestor(git, worktree, branchCommit, targetHead)) {
      return {
        outcome: "landed",
        ...base,
        commit: targetHead,
        message: `Integration branch ${record.branch} is already merged into ${record.baseBranch} at ${targetHead.slice(0, 12)}.`,
      }
    }
    try {
      await git(target.path, ["merge", "--no-ff", record.branch, "-m", `Merge ${record.branch}`])
    } catch (error) {
      await git(target.path, ["merge", "--abort"]).catch(() => {})
      return kept(
        `Kept integration branch ${record.branch}: could not merge into ${record.baseBranch} in ${target.path}: ${messageOf(error)}`,
      )
    }
    const commit = (await git(target.path, ["rev-parse", "--verify", "HEAD"])).trim()
    return {
      outcome: "landed",
      ...base,
      commit,
      message: `Landed ${record.branch} into ${record.baseBranch} at ${commit.slice(0, 12)} in ${target.path}.`,
    }
  } finally {
    await release()
  }
}

async function allocateWorktreePath(main: string, branch: string): Promise<string> {
  const slug = branch.replace(/[^a-zA-Z0-9._-]+/g, "-").replace(/^-+|-+$/g, "") || "worktree"
  const base = basename(main).replace(/\.git$/, "") || "repo"
  const parent = dirname(main)
  for (let suffix = 1; ; suffix++) {
    const candidate = join(parent, `${base}-gilir-${slug}${suffix === 1 ? "" : `-${suffix}`}`)
    if (!(await stat(candidate).catch(() => undefined))) return candidate
  }
}

async function finishPullRequest(
  git: GitRunner,
  input: FinishInput,
  record: LaunchRecord,
  options: LaunchOptions,
): Promise<FinishResult> {
  const program = options.program ?? defaultProgram
  const worktree = resolve(input.worktree)
  const base = { mode: "pr" as const, branch: record.branch, worktree, baseBranch: record.baseBranch }
  const kept = (message: string): FinishResult => ({ outcome: "kept", ...base, message })

  const remotes = (await git(worktree, ["remote"]))
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line !== "")
  if (!remotes.length) {
    return kept(`Kept integration branch ${record.branch}: the repository has no remote to push it to.`)
  }
  const configured = await git(worktree, ["config", "--get", `branch.${record.baseBranch}.remote`])
    .then((value) => value.trim())
    .catch(() => "")
  const remote =
    configured !== "" && configured !== "." && remotes.includes(configured)
      ? configured
      : remotes.includes("origin")
        ? "origin"
        : remotes[0]
  const remoteURL = await git(worktree, ["remote", "get-url", remote])
    .then((value) => value.trim())
    .catch(() => "")
  const host = hostOfRemote(remoteURL)
  const tool = host ? prToolForHost(host) : undefined
  if (!tool) {
    return kept(
      `Kept integration branch ${record.branch}: no known pull request tool for remote ${remote}${host ? ` (${host})` : ""}.`,
    )
  }

  try {
    await git(worktree, ["push", "-u", remote, record.branch])
  } catch (error) {
    return kept(`Kept integration branch ${record.branch}: push to ${remote} failed: ${messageOf(error)}`)
  }
  // A later launch can join a branch whose pull request is already open; the push above updated it.
  if (isText(record.pullRequestUrl)) {
    return {
      outcome: "pull-request",
      ...base,
      pullRequestUrl: record.pullRequestUrl,
      message: `Pushed ${record.branch} to ${remote}; its ${tool.kind} is already open against ${record.baseBranch}: ${record.pullRequestUrl}`,
    }
  }

  const title = isText(input.title) ? input.title.trim() : isText(record.title) ? record.title.trim() : record.branch
  const body =
    input.body !== undefined
      ? input.body
      : record.tasks?.length
        ? `Tasks: ${record.tasks.join(", ")}`
        : ""
  try {
    const output = await program(tool.command, tool.args(record.branch, record.baseBranch, title, body), worktree)
    const pullRequestUrl = firstURL(`${output.stdout}\n${output.stderr}`)
    if (pullRequestUrl) await saveRecord(git, worktree, { ...record, pullRequestUrl })
    return {
      outcome: "pull-request",
      ...base,
      ...(pullRequestUrl ? { pullRequestUrl } : {}),
      message: `Pushed ${record.branch} to ${remote} and opened a ${tool.kind} against ${record.baseBranch}.${pullRequestUrl ? ` ${pullRequestUrl}` : ""}`,
    }
  } catch (error) {
    return kept(
      `Kept integration branch ${record.branch}: ${tool.command} could not open a ${tool.kind} against ${record.baseBranch}: ${messageOf(error)}`,
    )
  }
}

function prToolForHost(host: string): {
  command: string
  kind: string
  args: (branch: string, baseBranch: string, title: string, body: string) => string[]
} | undefined {
  const name = host.toLowerCase()
  if (name === "github.com" || name.includes("github")) {
    return {
      command: "gh",
      kind: "pull request",
      args: (branch, baseBranch, title, body) => [
        "pr",
        "create",
        "--base",
        baseBranch,
        "--head",
        branch,
        "--title",
        title,
        "--body",
        body,
      ],
    }
  }
  if (name === "gitlab.com" || name.includes("gitlab")) {
    return {
      command: "glab",
      kind: "merge request",
      args: (branch, baseBranch, title, body) => [
        "mr",
        "create",
        "--source-branch",
        branch,
        "--target-branch",
        baseBranch,
        "--title",
        title,
        "--description",
        body,
        "--yes",
      ],
    }
  }
  return undefined
}

function blockedText(item: FinishBlocked): string | undefined {
  if (typeof item === "string") return isText(item) ? item.trim() : undefined
  if (!isRecord(item) || !isText(item.id)) return undefined
  return isText(item.message) ? `${item.id.trim()}: ${item.message.trim()}` : item.id.trim()
}

function firstURL(text: string): string | undefined {
  const match = /(https?:\/\/\S+)/.exec(text)
  return match?.[1]?.replace(/[.,);]+$/, "")
}

function summarizeFiles(files: readonly string[]): string {
  const shown = files.slice(0, 5).join(", ")
  return files.length > 5 ? `${shown}, and ${files.length - 5} more` : shown || "working tree"
}

export async function currentBranch(git: GitRunner, cwd: string): Promise<string> {
  try {
    return (await git(cwd, ["symbolic-ref", "--quiet", "--short", "HEAD"])).trim()
  } catch {
    throw new Error(`${cwd} is not on a branch`)
  }
}

async function branchExists(git: GitRunner, cwd: string, branch: string): Promise<boolean> {
  try {
    await git(cwd, ["show-ref", "--verify", "--quiet", `refs/heads/${branch}`])
    return true
  } catch {
    return false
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

async function worktrees(git: GitRunner, cwd: string): Promise<WorktreeEntry[]> {
  const output = await git(cwd, ["worktree", "list", "--porcelain"])
  const entries: WorktreeEntry[] = []
  let current: WorktreeEntry | undefined
  for (const line of output.split(/\r?\n/)) {
    if (line === "") {
      if (current) entries.push(current)
      current = undefined
      continue
    }
    if (line.startsWith("worktree ")) {
      if (current) entries.push(current)
      current = { path: line.slice("worktree ".length).trim() }
    } else if (current && line.startsWith("branch ")) {
      current.branch = line.slice("branch ".length).trim().replace(/^refs\/heads\//, "")
    } else if (current && line.startsWith("HEAD ")) {
      current.head = line.slice("HEAD ".length).trim()
    }
  }
  if (current) entries.push(current)
  return entries
}

async function commonDir(git: GitRunner, cwd: string): Promise<string> {
  const raw = (await git(cwd, ["rev-parse", "--git-common-dir"])).trim()
  return isAbsolute(raw) ? raw : resolve(cwd, raw)
}

function recordPath(common: string, branch: string): string {
  return join(common, "gilir", "launch", `${encodeURIComponent(branch)}.json`)
}

async function loadRecord(git: GitRunner, cwd: string, branch: string): Promise<LaunchRecord | undefined> {
  try {
    const text = await readFile(recordPath(await commonDir(git, cwd), branch), "utf8")
    const parsed: unknown = JSON.parse(text)
    if (!isRecord(parsed) || !isText(parsed.branch) || !isText(parsed.baseBranch) || !isText(parsed.baseWorktree)) {
      return undefined
    }
    return {
      branch: parsed.branch,
      baseBranch: parsed.baseBranch,
      baseWorktree: parsed.baseWorktree,
      ...(isText(parsed.title) ? { title: parsed.title } : {}),
      ...(Array.isArray(parsed.tasks) ? { tasks: parsed.tasks.filter(isText) } : {}),
      ...(isText(parsed.pullRequestUrl) ? { pullRequestUrl: parsed.pullRequestUrl } : {}),
      ...(parsed.remoteLaunch === true ? { remoteLaunch: true } : {}),
      createdAt: typeof parsed.createdAt === "number" ? parsed.createdAt : 0,
    }
  } catch {
    return undefined
  }
}

async function saveRecord(git: GitRunner, cwd: string, record: LaunchRecord): Promise<void> {
  const path = recordPath(await commonDir(git, cwd), record.branch)
  await mkdir(join(path, ".."), { recursive: true })
  await writeFile(path, JSON.stringify(record, null, 2))
}

async function acquireLock(
  git: GitRunner,
  cwd: string,
  key: string,
  options: LaunchOptions,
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
