import { readFile } from "node:fs/promises"
import { fileURLToPath } from "node:url"
import { Plugin, Skill } from "@opencode/plugin"
import { withActor } from "./actor.ts"
import { addAgent37 } from "./login.ts"
import { addTools } from "./tools.ts"
import { serveBoxes } from "./boxes.ts"
import { serveSubscriptions } from "./subscription.ts"

// The IDs are set here because an ID taken from a SKILL.md path cannot hold a colon.
const SKILLS = [
  {
    id: "gilir",
    file: "gilir.md",
    description: "Use when the request mentions gilir or a GILIR-<n> task ID.",
    autoinvoke: true,
  },
  {
    id: "gilir:write",
    file: "write.md",
    description: "Turn an idea or this conversation into Gilir tasks.",
    autoinvoke: false,
  },
  {
    id: "gilir:run",
    file: "run.md",
    description: "Work through ready Gilir tasks, from claim to merge; pass instructions or 'stop'.",
    autoinvoke: false,
  },
  {
    id: "gilir:template",
    file: "template.md",
    description: "Build or refresh the Agent37 VM template for Gilir.",
    autoinvoke: false,
  },
  {
    id: "gilir:launch",
    file: "launch.md",
    description: "Turn an idea into tasks and start them on an integration branch; flags --land, --pr, --branch <name>.",
    autoinvoke: false,
  },
]

export default Plugin.define({
  id: "gilir",
  async setup(ctx) {
    const skills = await Promise.all(
      SKILLS.map(async ({ id, file, description, autoinvoke }): Promise<Skill.Info> => {
        const path = fileURLToPath(new URL(`../skills/${file}`, import.meta.url))
        return {
          id: Skill.ID.make(id),
          name: Skill.Name.make(id),
          description,
          autoinvoke,
          path: Skill.Info.fields.path.make(path),
          content: await readFile(path, "utf8"),
        }
      }),
    )
    await ctx.skill.transform((editor) => skills.forEach((skill) => editor.add(skill)))

    await ctx.shell.hook("create.before", (event) => {
      event.command = withActor(event.command, event.shell)
    })

    await addAgent37(ctx)
    await addTools(ctx)
    const stopSubscriptions = await serveSubscriptions(ctx)
    const stopBoxes = serveBoxes(ctx)
    return async () => {
      await stopBoxes()
      await stopSubscriptions()
    }
  },
})
