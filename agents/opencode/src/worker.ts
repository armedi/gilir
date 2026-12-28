import { stat } from "node:fs/promises"
import { setTimeout as sleep } from "node:timers/promises"
import type { Plugin } from "@opencode/plugin"

export interface Worker {
  readonly task: string
  readonly title: string
  readonly worktree: string
  readonly brief: string
  /** `provider/model` or `provider/model#variant`. */
  readonly model?: string
}

/** Start a top-level session in the worktree and return its ID. Nothing is left behind on failure. */
export async function startWorker(ctx: Plugin.Context, orchestrator: string, worker: Worker): Promise<string> {
  const { task, title, worktree, brief, model } = worker
  const directory = await stat(worktree).catch(() => undefined)
  if (!directory?.isDirectory()) throw new Error(`Worktree ${worktree} does not exist`)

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
