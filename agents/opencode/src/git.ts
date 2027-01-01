import { execFile } from "node:child_process"
import { promisify } from "node:util"

export type GitRunner = (cwd: string, args: readonly string[]) => Promise<string>

const execFileAsync = promisify(execFile) as (
  command: string,
  args: readonly string[],
  options?: Record<string, unknown>,
) => Promise<{ stdout: string; stderr: string }>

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
