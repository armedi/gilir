import type { Plugin } from "@opencode/plugin"

export async function addAgent37(ctx: Plugin.Context): Promise<void> {
  await ctx.integration.transform((editor) => {
    editor.update("agent37", (integration) => {
      integration.name = "Agent37"
    })
    editor.method.update({
      integrationID: "agent37",
      method: { type: "key", label: "Agent37 API key" },
    })
  })
}

/** Resolve on use so a login, logout or workspace change takes effect immediately. */
export async function agent37Key(ctx: Plugin.Context): Promise<string> {
  const connection = await ctx.integration.connection.active("agent37")
  const credential = connection && await ctx.integration.connection.resolve(connection)
  if (credential?.type !== "key" || !credential.key.trim()) {
    throw new Error("Agent37: log in with opencode auth login and select Agent37.")
  }
  return credential.key
}
