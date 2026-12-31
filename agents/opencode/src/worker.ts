import { stat } from "node:fs/promises"
import { resolve } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import { startBoxWorker, type BoxOptions } from "./boxes.ts"
import { defaultGit, type GitRunner } from "./launch.ts"
import {
  DEFAULT_SETUP_TIMEOUT_MS,
  applyLocalEnvFiles,
  briefWithSetupFailure,
  loadWorkerSettings,
  runLocalSetup,
  withNotice,
  type WorkerSettingsOptions,
} from "./repo-settings.ts"

export interface Worker {
  readonly task: string
  readonly title: string
  readonly worktree: string
  readonly brief: string
  /** Name for the branch to create when the worktree is on a detached HEAD. */
  readonly branch?: string
  /** `provider/model` or `provider/model#variant`. */
  readonly model?: string
  /** The active checkout whose ignored .env files are copied to the box. */
  readonly checkout?: string
  /** OpenCode project ID of the worktree, when known. */
  readonly projectID?: string
  /** Keep this worker local even when logged in to Agent37. */
  readonly local?: boolean
}

/** Refuse a worker whose branch lacks the commit the task was written against. */
export async function checkTaskBase(task: string, worktree: string, git: GitRunner = defaultGit): Promise<void> {
  const ref = `refs/gilir/${task}/base`
  try {
    await git(worktree, ["show-ref", "--verify", "--quiet", ref])
  } catch (error) {
    const code = (error as { code?: unknown }).code
    if (code === 1 || code === "1") return
    throw error
  }
  const base = (await git(worktree, ["rev-parse", "--verify", `${ref}^{commit}`])).trim()
  const head = (await git(worktree, ["rev-parse", "--verify", "HEAD"])).trim()
  if (await isAncestor(git, worktree, base, head)) return
  const branch = await git(worktree, ["symbolic-ref", "--quiet", "--short", "HEAD"]).then(
    (value) => value.trim(),
    () => "HEAD",
  )
  throw new Error(
    `Task ${task}: branch ${branch} does not contain the task's recorded commit ${base}. Block the task with this reason.`,
  )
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

/** OpenCode creates worktrees on a detached HEAD, but work is collected and landed by branch. */
async function ensureBranch(worktree: string, branch: string | undefined, git: GitRunner = defaultGit): Promise<void> {
  if ((await git(worktree, ["branch", "--show-current"])).trim()) return
  // A reused worktree can be detached because a rebase stopped halfway; its branch returns when that ends.
  for (const state of ["rebase-merge", "rebase-apply"]) {
    const path = (await git(worktree, ["rev-parse", "--git-path", state])).trim()
    if (await stat(resolve(worktree, path)).catch(() => undefined)) return
  }
  if (!branch) throw new Error(`Worktree ${worktree} has no branch yet; pass \`branch\` with a name based on the task`)
  await git(worktree, ["switch", "-c", branch])
}

/** Start a worker in an Agent37 box when logged in, otherwise locally. */
export async function startWorker(
  ctx: Plugin.Context,
  orchestrator: string,
  worker: Worker,
  options: BoxOptions = {},
): Promise<string> {
  const directory = await stat(worker.worktree).catch(() => undefined)
  if (!directory?.isDirectory()) throw new Error(`Worktree ${worker.worktree} does not exist`)
  await checkTaskBase(worker.task, worker.worktree)
  await ensureBranch(worker.worktree, worker.branch)
  if (!worker.local) {
    const connection = await ctx.integration?.connection?.active?.("agent37")
    if (connection) return startBoxWorker(ctx, orchestrator, worker, options)
  }
  return startLocalWorker(ctx, orchestrator, worker, options)
}

/** Start a top-level local session in the worktree and return its ID. */
export async function startLocalWorker(
  ctx: Plugin.Context,
  orchestrator: string,
  worker: Worker,
  options: WorkerSettingsOptions = {},
): Promise<string> {
  const { task, title, worktree, model } = worker
  const { settings, notice } = await loadWorkerSettings(ctx, task, options)
  await applyLocalEnvFiles(worktree, settings.envFiles)
  const timeoutMs = options.setupTimeoutMs ?? DEFAULT_SETUP_TIMEOUT_MS
  const setup = settings.setup ? await runLocalSetup(worktree, settings.setup, timeoutMs) : undefined
  let brief = withNotice(worker.brief, notice)
  if (setup) brief = briefWithSetupFailure(brief, setup, settings.envFiles, timeoutMs)
  const { id: sessionID } = await ctx.session.create({
    title: `${task} ${title}`,
    location: { directory: worktree },
    // Events of tagged sessions wake the orchestrator.
    metadata: { gilirDrain: { orchestrator, task } },
    // Without a model the session stores none, and OpenCode resolves its default when the prompt runs.
    ...(model === undefined ? {} : { model: await resolveModel(ctx, worktree, model) }),
  })
  try {
    await ctx.session.prompt({ sessionID, text: brief })
  } catch (error) {
    await ctx.session.remove({ sessionID }).catch(() => {})
    throw error
  }
  return sessionID
}

/** Check the model first: a wrong one otherwise fails only after the session has started. */
async function resolveModel(ctx: Plugin.Context, directory: string, reference: string) {
  const [, providerID, id, variant] = /^([^/#]+)\/([^#]+)(?:#(.+))?$/.exec(reference) ?? []
  if (!providerID || !id) throw new Error(`Not a provider/model#variant reference: ${reference}`)
  // A location that was just loaded, as a new worktree is, can answer before its providers are ready.
  for (let tries = 5; tries > 0; tries--) {
    const { data } = await ctx.model.list({ location: { directory } })
    const model = data.find((model) => model.providerID === providerID && model.id === id)
    if (model) {
      const variants = (model.variants ?? []).map((variant) => variant.id as string)
      if (variant && !variants.includes(variant))
        throw new Error(`${providerID}/${id} has no variant ${variant}; it has: ${variants.join(", ") || "none"}`)
      return { providerID, id, ...(variant ? { variant } : {}) }
    }
    if (tries > 1) await sleep(1000)
  }
  throw new Error(`Model ${providerID}/${id} is not in the catalog`)
}
