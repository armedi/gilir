import type { Plugin } from "@opencode/plugin"

/** Claude Code keeps its own login, so boxes need a token made for other machines. */
export const CLAUDE_BOX_INTEGRATION = "gilir-claude-agent"

export async function addAgent37(ctx: Plugin.Context): Promise<void> {
  await ctx.integration.transform((editor) => {
    editor.update("agent37", (integration) => {
      integration.name = "Agent37"
    })
    editor.method.update({
      integrationID: "agent37",
      method: { type: "key", label: "Agent37 API key" },
    })
    editor.update(CLAUDE_BOX_INTEGRATION, (integration) => {
      integration.name = "Claude Agent for Agent37 boxes"
    })
    editor.method.update({
      integrationID: CLAUDE_BOX_INTEGRATION,
      method: { type: "key", label: "Token from `claude setup-token`" },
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

/** The Claude Code token for boxes, when the user has stored one. */
export async function claudeBoxToken(ctx: Plugin.Context): Promise<string | undefined> {
  const connection = await ctx.integration.connection.active(CLAUDE_BOX_INTEGRATION)
  const credential = connection && await ctx.integration.connection.resolve(connection)
  return credential?.type === "key" ? credential.key.trim() || undefined : undefined
}
