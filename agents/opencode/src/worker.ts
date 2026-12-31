import { stat } from "node:fs/promises"
import { setTimeout as sleep } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"
import { defaultGit, type GitRunner } from "./launch.ts"

export interface Worker {
  readonly task: string
  readonly title: string
  readonly worktree: string
  readonly brief: string
  /** `provider/model` or `provider/model#variant`. */
  readonly model?: string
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

/** Start a top-level session in the worktree and return its ID. Nothing is left behind on failure. */
export async function startWorker(ctx: Plugin.Context, orchestrator: string, worker: Worker): Promise<string> {
  const { task, title, worktree, brief, model } = worker
  const directory = await stat(worktree).catch(() => undefined)
  if (!directory?.isDirectory()) throw new Error(`Worktree ${worktree} does not exist`)
  await checkTaskBase(task, worktree)

  const { id: sessionID } = await ctx.session.create({
    title: `${task} ${title}`,
    location: { directory: worktree },
    // Events of tagged sessions wake the orchestrator.
    metadata: { gilirRun: { orchestrator, task } },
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
