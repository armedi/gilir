import { basename } from "node:path"

const POSIX_SHELLS = new Set(["sh", "bash", "zsh", "dash", "ash", "ksh"])

/**
 * Make `gilir` writes in an agent's shell command carry the agent's session.
 *
 * OpenCode sets OPENCODE_SESSION_ID only after the shell hook has run, so the
 * hook cannot read it and the command has to expand it. A command the user types
 * has no session ID and keeps the default actor.
 */
export function withActor(command: string, shell: string): string {
  if (!/\bgilir\b/.test(command) || !POSIX_SHELLS.has(basename(shell))) return command
  return `[ -z "$OPENCODE_SESSION_ID" ] || export GILIR_ACTOR="agent:$OPENCODE_SESSION_ID"; ${command}`
}
