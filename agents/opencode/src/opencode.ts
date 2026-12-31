import { execFile } from "node:child_process"
import { promisify } from "node:util"

const execFileAsync = promisify(execFile) as (
  command: string,
  args: readonly string[],
  options?: Record<string, unknown>,
) => Promise<{ stdout: string; stderr: string }>

const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""

/** Run one `opencode api` command and parse its JSON result (undefined for empty output). */
export async function openCodeApi(args: string[]): Promise<unknown> {
  let stdout = ""
  try {
    const result = await execFileAsync("opencode", ["api", ...args], {
      encoding: "utf8",
      timeout: 15_000,
      maxBuffer: 8 * 1024 * 1024,
    })
    stdout = result.stdout
  } catch (error) {
    throw openCodeApiError(args, error)
  }
  const text = stdout.trim()
  if (!text) return undefined
  try {
    return JSON.parse(text)
  } catch {
    throw new Error(`opencode api ${args[0]} returned invalid JSON`)
  }
}

function openCodeApiError(args: string[], error: unknown): Error {
  const failure = error as { stdout?: string | Buffer; stderr?: string | Buffer; message?: string }
  const output = String(failure.stdout ?? "").trim()
  if (output) {
    try {
      const parsed = JSON.parse(output) as { message?: unknown }
      if (isText(parsed.message)) return new Error(`opencode api ${args[0]} failed: ${parsed.message}`)
    } catch {
      // Fall through to stderr and the process error.
    }
  }
  const stderr = String(failure.stderr ?? "").trim()
  return new Error(`opencode api ${args[0]} failed: ${stderr || failure.message || String(error)}`)
}

export function unwrapData(value: unknown): unknown {
  if (typeof value === "object" && value !== null && "data" in value) {
    return (value as { data: unknown }).data
  }
  return value
}
