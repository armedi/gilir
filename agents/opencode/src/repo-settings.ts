import { execFile, spawn } from "node:child_process"
import { randomUUID } from "node:crypto"
import { lstat, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { dirname, isAbsolute, join, relative, resolve } from "node:path"
import { promisify } from "node:util"
import { shellQuote } from "./box-git.ts"
import { DEFAULT_MINIMUMS, type ShapeMinimums } from "./shapes.ts"
import type { Remote } from "./ssh.ts"

const execFileAsync = promisify(execFile) as (
  command: string,
  args: readonly string[],
  options?: Record<string, unknown>,
) => Promise<{ stdout: string; stderr: string }>
const execFileBuffer = promisify(execFile) as (
  command: string,
  args: readonly string[],
  options?: Record<string, unknown>,
) => Promise<{ stdout: Buffer; stderr: Buffer }>

export const DEFAULT_SETUP_TIMEOUT_MS = 10 * 60 * 1000
const OUTPUT_TAIL_LIMIT = 512 * 1024
const BRIEF_OUTPUT_LIMIT = 2000

export interface RepoEnvFile {
  readonly path: string
  readonly content: string
}

export interface RepoSettings {
  readonly setup: string
  readonly cpu?: number
  readonly memory?: number
  readonly disk?: number
  readonly envFiles: readonly RepoEnvFile[]
}

export const EMPTY_REPO_SETTINGS: RepoSettings = { setup: "", envFiles: [] }

export interface GilirCommandResult {
  readonly code: number
  readonly stdout: string
  readonly stderr: string
}

export type GilirRunner = (args: readonly string[]) => Promise<GilirCommandResult>

export interface RepoSettingsOptions {
  /** Runs one `gilir` CLI invocation; tests replace the binary with a stub. */
  readonly gilir?: GilirRunner
  /** Time limit for the repository setup command, in milliseconds. */
  readonly setupTimeoutMs?: number
}

export type WorkerSettingsOptions = RepoSettingsOptions

export interface SetupResult {
  readonly ok: boolean
  readonly output: string
  readonly code?: number
  readonly timedOut?: boolean
}

export const OLD_GILIR_NOTICE =
  "Repository settings were skipped because this gilir has no working `repo settings` command " +
  "(an older gilir, or the command failed); defaults were used."

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)
const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""
const positiveNumber = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined

const defaultGilir: GilirRunner = async (args) => {
  try {
    const { stdout, stderr } = await execFileAsync("gilir", [...args], {
      encoding: "utf8",
      timeout: 30_000,
      maxBuffer: 8 * 1024 * 1024,
      env: { ...process.env },
    })
    return { code: 0, stdout: String(stdout), stderr: String(stderr) }
  } catch (error) {
    const failure = error as { code?: unknown; stdout?: string | Buffer; stderr?: string | Buffer; message?: string }
    return {
      code: typeof failure.code === "number" ? failure.code : 1,
      stdout: String(failure.stdout ?? ""),
      stderr: String(failure.stderr ?? failure.message ?? ""),
    }
  }
}

function parseJson(text: string): unknown {
  try {
    return JSON.parse(text)
  } catch {
    return undefined
  }
}

function settingsFromJson(value: Record<string, unknown>): RepoSettings {
  const envFiles: RepoEnvFile[] = []
  if (Array.isArray(value.env_files)) {
    for (const item of value.env_files) {
      if (!isRecord(item) || typeof item.path !== "string" || typeof item.content !== "string") continue
      envFiles.push({ path: item.path, content: item.content })
    }
  }
  const setup = typeof value.setup === "string" ? value.setup.trim() : ""
  const cpu = positiveNumber(value.cpu)
  const memory = positiveNumber(value.memory)
  const disk = positiveNumber(value.disk)
  return {
    setup,
    ...(cpu === undefined ? {} : { cpu }),
    ...(memory === undefined ? {} : { memory }),
    ...(disk === undefined ? {} : { disk }),
    envFiles,
  }
}

export type ReadRepoSettings =
  | { readonly kind: "ok"; readonly settings: RepoSettings }
  | { readonly kind: "old" }

function looksLikeMissingCommand(result: GilirCommandResult): boolean {
  const text = `${result.stderr}\n${result.stdout}`
  return (
    /unknown command|unknown subcommand|no such command|unrecognized command|invalid command/i.test(text) ||
    /ENOENT|command not found/i.test(result.stderr)
  )
}

function cliFailure(action: string, result: GilirCommandResult): Error {
  const detail = (result.stderr || "").trim().slice(-500)
  return new Error(`${action} failed (exit ${result.code})${detail ? `: ${detail}` : ""}`)
}

/** Read a task's repository settings; only an unavailable command falls back to defaults. */
export async function readRepoSettings(
  task: string,
  options: RepoSettingsOptions = {},
): Promise<ReadRepoSettings> {
  const run = options.gilir ?? defaultGilir
  const shown = await run(["show", task, "--json"])
  if (shown.code !== 0) {
    if (looksLikeMissingCommand(shown)) return { kind: "old" }
    throw cliFailure(`Could not read repository settings for task ${task}: gilir show`, shown)
  }
  const detail = parseJson(shown.stdout)
  if (!isRecord(detail)) throw new Error(`gilir show returned invalid JSON for task ${task}`)
  const taskValue = isRecord(detail.task) ? detail.task : detail
  const rawId = taskValue.repo_id
  const repoId =
    typeof rawId === "number" && Number.isInteger(rawId) && rawId > 0
      ? String(rawId)
      : typeof rawId === "string" && /^\d+$/.test(rawId) && rawId !== "0"
        ? rawId
        : undefined
  if (!repoId) throw new Error(`gilir show did not return a repository ID for task ${task}`)

  const raw = await run(["repo", "settings", repoId, "--json"])
  if (raw.code !== 0) {
    if (looksLikeMissingCommand(raw)) return { kind: "old" }
    throw cliFailure(`Could not read repository settings for repository ${repoId}: gilir repo settings`, raw)
  }
  const parsed = parseJson(raw.stdout)
  if (!isRecord(parsed)) {
    // Never include the raw output: a settings read carries env file contents.
    throw new Error(`gilir repo settings returned invalid JSON for repository ${repoId}`)
  }
  return { kind: "ok", settings: settingsFromJson(parsed) }
}

/** Empty fields fall back to the defaults; explicit minimums may be below them. */
export function shapeMinimums(settings: RepoSettings): ShapeMinimums {
  return {
    cpu: settings.cpu ?? DEFAULT_MINIMUMS.cpu,
    memory: settings.memory ?? DEFAULT_MINIMUMS.memory,
    disk: settings.disk ?? DEFAULT_MINIMUMS.disk,
  }
}

const noticed = new WeakMap<object, Set<string>>()
function firstNotice(ctx: object, key: string): boolean {
  let seen = noticed.get(ctx)
  if (!seen) {
    seen = new Set()
    noticed.set(ctx, seen)
  }
  if (seen.has(key)) return false
  seen.add(key)
  return true
}

/** Read settings for a worker start and mention an unusable older gilir once per plugin context. */
export async function loadWorkerSettings(
  ctx: object,
  task: string,
  options: RepoSettingsOptions = {},
): Promise<{ settings: RepoSettings; notice?: string }> {
  const result = await readRepoSettings(task, options)
  if (result.kind === "ok") return { settings: result.settings }
  return {
    settings: EMPTY_REPO_SETTINGS,
    ...(firstNotice(ctx, "repo-settings-unavailable") ? { notice: OLD_GILIR_NOTICE } : {}),
  }
}

export function withNotice(brief: string, notice: string | undefined): string {
  if (!notice) return brief
  return `${brief.trimEnd()}\n\nNote: ${notice}`
}

/** Validate and normalize one repository-relative env path. */
export function safeEnvPath(path: string): string {
  const trimmed = path.trim()
  if (
    !trimmed ||
    trimmed.startsWith("/") ||
    trimmed.includes("\\") ||
    trimmed.includes("\0") ||
    /^[A-Za-z]:/.test(trimmed)
  ) {
    throw new Error(`Repository settings env file path ${JSON.stringify(path)} is invalid`)
  }
  const parts: string[] = []
  for (const part of trimmed.split("/")) {
    if (!part || part === ".") continue
    if (part === "..") {
      if (!parts.length) throw new Error(`Repository settings env file path ${JSON.stringify(path)} leaves the repository`)
      parts.pop()
    } else {
      parts.push(part)
    }
  }
  if (!parts.length) throw new Error(`Repository settings env file path ${JSON.stringify(path)} is invalid`)
  return parts.join("/")
}

function normalizedFiles(files: readonly RepoEnvFile[]): Array<{ file: RepoEnvFile; path: string }> {
  return files.map((file) => ({ file, path: safeEnvPath(file.path) }))
}

/** Remove env file contents and individual env lines/values from text that may reach a brief or error. */
export function redactEnvContents(text: string, files: readonly RepoEnvFile[]): string {
  if (!text) return text
  const secrets = new Set<string>()
  const add = (value: string) => {
    if (value) secrets.add(value)
  }
  for (const file of files) {
    add(file.content)
    for (const line of file.content.split(/\r?\n/)) {
      add(line)
      add(line.trim())
      add(line.trimEnd())
      const match = /^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*\s*=\s*(.*)$/.exec(line)
      if (!match) continue
      const raw = match[1].trim()
      add(raw)
      let value = raw
      if (raw.startsWith('"') || raw.startsWith("'")) {
        const quote = raw[0]
        const end = raw.indexOf(quote, 1)
        if (end > 0) value = raw.slice(1, end)
      } else {
        value = raw.replace(/\s+#.*$/, "").trim()
      }
      add(value)
      for (const part of value.split(/\s+/)) add(part)
    }
  }
  let result = text
  for (const secret of [...secrets].filter(Boolean).sort((left, right) => right.length - left.length)) {
    result = result.replaceAll(secret, "[redacted]")
  }
  return result
}

async function isGitIgnored(cwd: string, path: string): Promise<boolean> {
  try {
    await execFileAsync("git", ["-C", cwd, "check-ignore", "-q", "--", path], {
      encoding: "utf8",
      timeout: 30_000,
      env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    })
    return true
  } catch (error) {
    const failure = error as { code?: unknown; stderr?: string | Buffer; message?: string }
    if (failure.code === 1 || failure.code === "1") return false
    throw new Error(
      `Could not check Git ignore rules in ${cwd}: ${String(failure.stderr || failure.message || error).trim().slice(-500)}`,
    )
  }
}

function isInside(root: string, target: string): boolean {
  const rel = relative(resolve(root), resolve(target))
  return rel !== "" && !rel.startsWith("..") && !isAbsolute(rel)
}

function notIgnoredMessage(path: string, where: string): string {
  return (
    `Repository settings env file ${path} is not ignored by Git in ${where}; ` +
    `add it to .gitignore before starting a worker.`
  )
}

/** Validate that every settings env file path is Git-ignored in a local worktree. */
export async function assertEnvPathsIgnoredLocal(
  worktree: string,
  files: readonly RepoEnvFile[],
): Promise<void> {
  for (const { path } of normalizedFiles(files)) {
    if (!(await isGitIgnored(worktree, path))) throw new Error(notIgnoredMessage(path, worktree))
  }
}

async function assertNoSymlinkPath(root: string, path: string): Promise<void> {
  const parts = path.split("/")
  let current = resolve(root)
  for (let index = 0; index < parts.length; index++) {
    current = join(current, parts[index])
    const info = await lstat(current).catch((error: NodeJS.ErrnoException) => {
      if (error.code === "ENOENT") return undefined
      throw error
    })
    if (!info) return
    if (info.isSymbolicLink()) {
      throw new Error(
        `Repository settings env file path ${path} is a symlink; remove it before starting a worker.`,
      )
    }
    if (index < parts.length - 1 && !info.isDirectory()) {
      throw new Error(`Repository settings env file path ${path} has a non-directory parent.`)
    }
    if (index === parts.length - 1 && !info.isFile()) {
      throw new Error(`Repository settings env file path ${path} is not a regular file.`)
    }
  }
}

/** Write settings env files into a local worktree after checking every path is Git-ignored. */
export async function applyLocalEnvFiles(worktree: string, files: readonly RepoEnvFile[]): Promise<number> {
  const normalized = normalizedFiles(files)
  for (const { path } of normalized) {
    if (!(await isGitIgnored(worktree, path))) throw new Error(notIgnoredMessage(path, worktree))
    await assertNoSymlinkPath(worktree, path)
  }
  for (const { file, path } of normalized) {
    const target = resolve(worktree, path)
    if (!isInside(worktree, target)) {
      throw new Error(`Repository settings env file path ${JSON.stringify(path)} leaves the worktree`)
    }
    await mkdir(dirname(target), { recursive: true })
    await writeFile(target, file.content)
  }
  return normalized.length
}

export interface BoxEnvInput {
  readonly remote: Remote
  readonly worktree: string
  /** Also write to the active checkout path on the box, as copied `.env*` files do. */
  readonly checkout?: string
  readonly files: readonly RepoEnvFile[]
}

/** Write settings env files on a box after checking every path is Git-ignored there. */
export async function applyBoxEnvFiles(input: BoxEnvInput): Promise<number> {
  const normalized = normalizedFiles(input.files)
  if (!normalized.length) return 0
  for (const { path } of normalized) {
    const target = join(input.worktree, path)
    const output = String(
      await input.remote(
        `if [ -L ${shellQuote(target)} ]; then echo symlink; ` +
          `elif git -C ${shellQuote(input.worktree)} check-ignore -q -- ${shellQuote(path)}; then echo ignored; ` +
          `else echo not-ignored; fi`,
        30_000,
      ),
    ).trim()
    if (output === "symlink") {
      throw new Error(`Repository settings env file path ${path} is a symlink in the worker worktree; remove it before starting a worker.`)
    }
    if (output !== "ignored") throw new Error(notIgnoredMessage(path, "the worker worktree"))
  }
  const staging = await mkdtemp(join(tmpdir(), "gilir-settings-"))
  try {
    for (const { file, path } of normalized) {
      const target = join(staging, path)
      await mkdir(dirname(target), { recursive: true })
      await writeFile(target, file.content)
    }
    const flags = process.platform === "darwin" ? ["--no-xattrs"] : []
    const { stdout: archive } = await execFileBuffer(
      "tar",
      [...flags, "-czf", "-", "-C", staging, ...normalized.map((item) => item.path)],
      {
        encoding: "buffer",
        timeout: 60_000,
        maxBuffer: 64 * 1024 * 1024,
        env: { PATH: process.env.PATH, COPYFILE_DISABLE: "1" },
      },
    )
    const destinations = [...new Set([input.worktree, ...(input.checkout ? [input.checkout] : [])])]
    for (const destination of destinations) {
      const parents = [...new Set(normalized.map(({ path }) => dirname(join(destination, path))))]
      try {
        await input.remote(
          `mkdir -p ${parents.map(shellQuote).join(" ")} && tar -xzf - -C ${shellQuote(destination)}`,
          120_000,
          archive,
        )
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error)
        throw new Error(
          redactEnvContents(`Could not write repository env files in ${destination}: ${detail}`, input.files),
        )
      }
    }
  } finally {
    await rm(staging, { recursive: true, force: true }).catch(() => {})
  }
  return normalized.length
}

function appendTail(current: string, chunk: string): string {
  const next = current + chunk
  return next.length > OUTPUT_TAIL_LIMIT ? next.slice(-OUTPUT_TAIL_LIMIT) : next
}

/** Run a repository setup command in a local worktree with a time limit. */
export async function runLocalSetup(
  worktree: string,
  command: string,
  timeoutMs = DEFAULT_SETUP_TIMEOUT_MS,
): Promise<SetupResult> {
  return await new Promise<SetupResult>((resolvePromise) => {
    let output = ""
    let timedOut = false
    let settled = false
    let timer: ReturnType<typeof setTimeout> | undefined
    const finish = (result: SetupResult) => {
      if (settled) return
      settled = true
      if (timer) clearTimeout(timer)
      resolvePromise(result)
    }
    let child: ReturnType<typeof spawn>
    try {
      child = spawn("sh", ["-c", command], {
        cwd: worktree,
        env: process.env,
        stdio: ["ignore", "pipe", "pipe"],
        detached: process.platform !== "win32",
      })
    } catch (error) {
      finish({ ok: false, output: error instanceof Error ? error.message : String(error) })
      return
    }
    child.stdout?.on("data", (chunk) => {
      output = appendTail(output, String(chunk))
    })
    child.stderr?.on("data", (chunk) => {
      output = appendTail(output, String(chunk))
    })
    child.on("error", (error) => {
      finish({ ok: false, output: appendTail(output, error.message) })
    })
    child.on("close", (code) => {
      finish({
        ok: !timedOut && code === 0,
        output,
        ...(typeof code === "number" ? { code } : {}),
        ...(timedOut ? { timedOut: true } : {}),
      })
    })
    timer = setTimeout(() => {
      timedOut = true
      try {
        if (child.pid && process.platform !== "win32") process.kill(-child.pid, "SIGKILL")
        else child.kill("SIGKILL")
      } catch {
        try {
          child.kill("SIGKILL")
        } catch {
          // Already gone.
        }
      }
    }, Math.max(1, timeoutMs))
  })
}

/** Run a repository setup command in a box worktree with a time limit, capturing both streams. */
export async function runRemoteSetup(
  remote: Remote,
  worktree: string,
  command: string,
  timeoutMs = DEFAULT_SETUP_TIMEOUT_MS,
): Promise<SetupResult> {
  const marker = `GILIR_SETUP_${randomUUID().replaceAll("-", "")}`
  const timeoutSeconds = Math.max(1, Math.ceil(timeoutMs / 1000))
  // Enforce the limit on the box, keep its output bounded, and always print the
  // exit marker so a timeout or failure still reaches the brief.
  const script = [
    `tmp=$(mktemp) || exit 1`,
    `cd ${shellQuote(worktree)} || { rm -f "$tmp"; printf '\\n${marker}%s\\n' 1; exit 0; }`,
    `if command -v timeout >/dev/null 2>&1; then`,
    `  timeout -k 5s ${timeoutSeconds}s sh -c ${shellQuote(command)} >"$tmp" 2>&1`,
    `  code=$?`,
    `else`,
    `  sh -c ${shellQuote(command)} >"$tmp" 2>&1 &`,
    `  pid=$!`,
    `  ( sleep ${timeoutSeconds} & sp=$!; trap 'kill $sp 2>/dev/null; exit 0' TERM; wait $sp; ` +
      `if kill -0 $pid 2>/dev/null; then echo 1 >"$tmp.timedout"; kill -TERM $pid 2>/dev/null; sleep 1; kill -KILL $pid 2>/dev/null; fi ) &`,
    `  watchdog=$!`,
    `  wait $pid`,
    `  code=$?`,
    `  kill -TERM $watchdog 2>/dev/null`,
    `  wait $watchdog 2>/dev/null`,
    `  if [ -f "$tmp.timedout" ]; then code=124; fi`,
    `fi`,
    `if [ "$code" -ne 0 ]; then tail -c ${OUTPUT_TAIL_LIMIT} "$tmp"; fi`,
    `rm -f "$tmp" "$tmp.timedout"`,
    `printf '\\n${marker}%s\\n' "$code"`,
  ].join("\n")
  try {
    const raw = String((await remote(script, timeoutMs + 10_000)) ?? "")
    const index = raw.lastIndexOf(marker)
    if (index < 0) return { ok: false, output: raw }
    const codeText = raw.slice(index + marker.length).split(/\r?\n/, 1)[0]?.trim() ?? ""
    const code = /^\d+$/.test(codeText) ? Number(codeText) : undefined
    const timedOut = code === 124 || code === 137
    const output = raw.slice(0, index).replace(/\r?\n$/, "")
    return {
      ok: code === 0 && !timedOut,
      output,
      ...(code === undefined ? {} : { code }),
      ...(timedOut ? { timedOut: true } : {}),
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    return { ok: false, output: message, ...(/timed out|timeout/i.test(message) ? { timedOut: true } : {}) }
  }
}

function formatDuration(ms: number): string {
  return ms >= 1000 ? `${Math.round(ms / 1000)}s` : `${ms}ms`
}

/** Start the worker anyway, but put the end of a failed setup's output in its brief. */
export function briefWithSetupFailure(
  brief: string,
  result: SetupResult,
  files: readonly RepoEnvFile[],
  timeoutMs = DEFAULT_SETUP_TIMEOUT_MS,
): string {
  if (result.ok) return brief
  const clean = redactEnvContents(result.output, files).trimEnd()
  const tail = clean.length > BRIEF_OUTPUT_LIMIT ? clean.slice(-BRIEF_OUTPUT_LIMIT) : clean
  const reason = result.timedOut
    ? `Repository setup command timed out after ${formatDuration(timeoutMs)}`
    : `Repository setup command failed${result.code === undefined ? "" : ` (exit ${result.code})`}`
  const memoryHint = /out of memory|\boom\b|oom[-_ ]?kill|enomem|cannot allocate memory/i.test(clean)
    ? "\nThe box ran out of memory; raise the repository's memory setting with `gilir repo settings <repo-id> --memory <gb>`."
    : ""
  return `${brief.trimEnd()}\n\n${reason}. The end of its output:\n${tail || "(no output)"}${memoryHint}`
}
