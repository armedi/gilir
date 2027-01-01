import { createHash, randomUUID } from "node:crypto"
import type { Plugin } from "@opencode/plugin"
import type { BoxClient } from "./box-http.ts"
import { CLAUDE_BOX_INTEGRATION, claudeBoxToken } from "./login.ts"

const AGENT37 = "agent37"
const CLAUDE = "claude-agent"
const HELD = "held-by-gilir"
/** OpenCode renews an OAuth login once it is within 5 minutes of expiring. */
const RENEWED_BEFORE_MS = 4 * 60_000

type Credential = NonNullable<Awaited<ReturnType<Plugin.Context["integration"]["connection"]["resolve"]>>>

interface BoxLogin {
  /** Where OpenCode stores the login. */
  readonly integrationID: string
  /** The integrations that sign in with it: several can share one identity. */
  readonly usedBy: readonly string[]
  /** What the box stores. Never holds a refresh token that only works once. */
  readonly value: Record<string, unknown>
  readonly hash: string
  /** When the login stops working, if known. */
  readonly expires?: number
}

export interface BoxLogins {
  readonly logins: readonly BoxLogin[]
  /** Active logins that cannot work on a box, and why. */
  readonly skipped: ReadonlyArray<{ readonly id: string; readonly name: string; readonly reason: string }>
  /** Integrations nobody has signed in to. Some work without a login. */
  readonly signedOut: ReadonlyArray<{ readonly id: string; readonly name: string }>
  /** Values that must never reach a box. */
  readonly withheld: readonly string[]
  /** Environment for the box's OpenCode server. */
  readonly env: Readonly<Record<string, string>>
}

/**
 * Copilot sends its refresh field as the token, and some logins store one token in both fields.
 * Every other refresh token stays here: it can work only once, and using a copy would sign the user out.
 */
function keepsRefresh(integrationID: string, value: { access: string; refresh: string }): boolean {
  return integrationID === "github-copilot" || value.refresh === value.access
}

type Integration = Awaited<ReturnType<Plugin.Context["integration"]["list"]>>["data"][number]

/**
 * OpenCode stores a shared sign-in under its identity, not under the integrations that use it.
 * The connection has only the identity's display name; the sign-in method has its ID.
 */
function storedUnder({ id, methods, connections }: Integration): string {
  const connection = connections[0]
  if (connection?.type !== "credential" || !connection.experimental?.identity) return id
  const method = methods.find((item) => item.type === "oauth" && item.id.startsWith("identity:"))
  return method?.type === "oauth" ? method.id : id
}

function boxLogin(
  integrationID: string,
  usedBy: string,
  value: Record<string, unknown>,
  expires?: number,
): BoxLogin {
  return {
    integrationID,
    usedBy: [usedBy],
    value,
    hash: createHash("sha256").update(JSON.stringify(value)).digest("hex"),
    ...(expires ? { expires } : {}),
  }
}

/** Every active OpenCode login except Agent37's own, in the form a box can use. */
export async function collectLogins(ctx: Plugin.Context): Promise<BoxLogins> {
  const { data } = await ctx.integration.list()
  const logins: BoxLogin[] = []
  const signedOut: Array<{ id: string; name: string }> = []
  const skipped: Array<{ id: string; name: string; reason: string }> = []
  const withheld: string[] = []
  const env: Record<string, string> = {}
  for (const integration of data) {
    const { id, name } = integration
    const connection = integration.connections[0]
    if (id === AGENT37 || id === CLAUDE_BOX_INTEGRATION) continue
    if (!connection) {
      signedOut.push({ id, name })
      continue
    }
    const target = storedUnder(integration)
    const shared = logins.findIndex(({ integrationID }) => integrationID === target)
    if (shared >= 0) {
      logins[shared] = { ...logins[shared]!, usedBy: [...logins[shared]!.usedBy, id] }
      continue
    }
    const skip = (reason: string) => skipped.push({ id, name, reason })
    let credential: Credential | undefined
    try {
      credential = await ctx.integration.connection.resolve(connection)
    } catch {
      // The cause can quote the login server's reply, so it is not repeated here.
      skip("its login could not be renewed; sign in again")
      continue
    }
    if (credential?.type === "key" && credential.key) {
      logins.push(boxLogin(target, id, { ...credential }))
    } else if (credential?.type === "oauth" && credential.access) {
      const keep = keepsRefresh(id, credential)
      if (!keep && credential.refresh) withheld.push(credential.refresh)
      logins.push(
        boxLogin(
          target,
          id,
          // expires: 0 means no known lifetime, so the box never tries to renew the login.
          { ...credential, refresh: keep ? credential.refresh : HELD, expires: 0, metadata: credential.metadata ?? {} },
          credential.expires,
        ),
      )
    } else if (credential?.type === "external" && id === CLAUDE) {
      const token = await claudeBoxToken(ctx)
      if (token) {
        env.CLAUDE_CODE_OAUTH_TOKEN = token
        logins.push(boxLogin(target, id, { ...credential }))
      } else {
        skip("run `claude setup-token`, then `opencode auth login`, select Claude Agent for Agent37 boxes and paste the token")
      }
    } else if (credential?.type === "external") {
      skip("its login is kept outside OpenCode on the user's machine")
    } else {
      skip("its login no longer works; sign in again")
    }
  }
  return { logins, skipped, signedOut, withheld, env }
}

/** Push the logins whose hash is not in `known`; returns the integrations that use them. */
export async function pushLogins(
  client: BoxClient,
  logins: readonly BoxLogin[],
  known: Readonly<Record<string, string>> = {},
): Promise<string[]> {
  const changed = logins.filter(({ integrationID, hash }) => known[integrationID] !== hash)
  await Promise.all(
    changed.map(({ integrationID, value }) =>
      client.createCredential({
        id: `cred_${randomUUID()}`,
        integrationID,
        label: "gilir",
        activate: true,
        value,
      }),
    ),
  )
  return changed.flatMap(({ usedBy }) => usedBy)
}

export const loginHashes = (logins: readonly BoxLogin[]): Record<string, string> =>
  Object.fromEntries(logins.map((login) => [login.integrationID, login.hash]))

/** When the first of these logins will have been renewed here, if any expires. */
export function nextRenewal(logins: readonly BoxLogin[]): number | undefined {
  const times = logins.flatMap(({ expires }) => (expires ? [expires - RENEWED_BEFORE_MS] : []))
  return times.length ? Math.min(...times) : undefined
}

export function skippedNotice({ skipped }: BoxLogins): string | undefined {
  if (!skipped.length) return undefined
  return `These logins are not available on this machine: ${skipped.map(({ name, reason }) => `${name} (${reason})`).join("; ")}.`
}
