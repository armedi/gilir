import { execFile } from "node:child_process"
import { lstat, mkdtemp, readFile, rm } from "node:fs/promises"
import { tmpdir } from "node:os"
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path"
import { promisify } from "node:util"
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

export interface GitOptions {
  env?: NodeJS.ProcessEnv
  timeoutMs?: number
  redact?: string[]
}

function redactAll(text: string, secrets: string[] = []): string {
  let result = text
  for (const secret of secrets) if (secret) result = result.replaceAll(secret, "[redacted]")
  return result
}

export async function localGit(cwd: string, args: readonly string[], options: GitOptions = {}): Promise<string> {
  try {
    const { stdout } = await execFileAsync("git", ["-C", cwd, ...args], {
      encoding: "utf8",
      timeout: options.timeoutMs ?? 120_000,
      maxBuffer: 64 * 1024 * 1024,
      env: { ...process.env, ...(options.env ?? {}), GIT_TERMINAL_PROMPT: "0" },
    })
    return stdout
  } catch (error) {
    const failure = error as { stderr?: string | Buffer; stdout?: string | Buffer; message?: string }
    const detail = String(failure.stderr || failure.stdout || failure.message || error).trim()
    throw new Error(
      `git ${args[0] ?? ""} failed in ${cwd}: ${redactAll(detail, options.redact).slice(-1500)}`,
    )
  }
}

export const shellQuote = (value: string) => `'${value.replaceAll("'", "'\\''")}'`

export async function remoteOutput(remote: Remote, command: string, timeoutMs = 60_000): Promise<string> {
  return String((await remote(command, timeoutMs)) ?? "")
}

export async function gitBranch(worktree: string): Promise<string> {
  // Unlike symbolic-ref, this succeeds with empty output on a detached HEAD.
  const branch = (await localGit(worktree, ["branch", "--show-current"])).trim()
  if (!branch) throw new Error(`Worktree ${worktree} is on a detached HEAD; a box worker needs a branch`)
  return branch
}

export async function gitHead(cwd: string): Promise<string> {
  return (await localGit(cwd, ["rev-parse", "--verify", "HEAD"])).trim()
}

export async function gitCommonDir(worktree: string): Promise<string> {
  try {
    return resolve(
      worktree,
      (await localGit(worktree, ["rev-parse", "--path-format=absolute", "--git-common-dir"])).trim(),
    )
  } catch {
    return resolve(worktree, (await localGit(worktree, ["rev-parse", "--git-common-dir"])).trim())
  }
}

export async function gitStatus(cwd: string): Promise<{ clean: boolean; files: string[] }> {
  const raw = await localGit(cwd, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
  const entries = raw.split("\0").filter(Boolean)
  const files = entries
    .map((line) => line.slice(3).trim())
    .filter(Boolean)
  return { clean: entries.length === 0, files }
}

export async function boxGitStatus(remote: Remote, worktree: string): Promise<{ head: string; clean: boolean; files: string[] }> {
  const quoted = shellQuote(worktree)
  const head = (await remoteOutput(remote, `git -C ${quoted} rev-parse --verify HEAD`, 30_000)).trim()
  const raw = await remoteOutput(
    remote,
    `git -C ${quoted} status --porcelain=v1 -z --untracked-files=all`,
    30_000,
  )
  const entries = raw.split("\0").filter(Boolean)
  const files = entries
    .map((line) => line.slice(3).trim())
    .filter(Boolean)
  return { head, clean: entries.length === 0, files }
}

export interface SshGitOptions {
  readonly key: string
  readonly sshCommand: string
  readonly host: string
  readonly env?: NodeJS.ProcessEnv
}

function gitSshEnv(options: SshGitOptions): NodeJS.ProcessEnv {
  return {
    ...process.env,
    ...(options.env ?? {}),
    GIT_SSH_COMMAND: options.sshCommand,
    AGENT37_API_KEY: options.key,
    GIT_TERMINAL_PROMPT: "0",
  }
}

function boxUrl(host: string, path: string): string {
  return `ssh://root@${host}${path}`
}

async function thinClone(commonDir: string, branch?: string): Promise<{ root: string; thin: string }> {
  const root = await mkdtemp(join(tmpdir(), "gilir-git-"))
  const thin = join(root, "thin.git")
  const args = ["clone", "-q", "--bare", "--depth", "50"]
  if (branch) args.push("--branch", branch)
  else args.push("--no-single-branch")
  args.push(`file://${commonDir}`, thin)
  try {
    await localGit(root, args, { timeoutMs: 120_000 })
    return { root, thin }
  } catch (error) {
    await rm(root, { recursive: true, force: true }).catch(() => {})
    throw error
  }
}

export interface PrepareBoxRepoInput extends SshGitOptions {
  readonly commonDir: string
  readonly worktree: string
  readonly branch: string
  readonly commit: string
  readonly remote: Remote
  readonly userName: string
  readonly userEmail: string
}

/** Create the box's worktree repository from recent history only and put it on the branch. */
export async function prepareBoxRepo(input: PrepareBoxRepoInput): Promise<void> {
  const { commonDir, worktree, branch, commit, remote, host, worktree: boxWorktree } = input
  const { root, thin } = await thinClone(commonDir, branch)
  try {
    const quoted = shellQuote(boxWorktree)
    const parent = shellQuote(dirname(worktree))
    await remote(`mkdir -p ${parent} && git init -q -b box ${quoted} && git -C ${quoted} config receive.shallowUpdate true`, 60_000)
    await localGit(
      thin,
      ["push", "-q", boxUrl(host, worktree), `${commit}:refs/heads/${branch}`],
      { env: gitSshEnv(input), redact: [input.key], timeoutMs: 180_000 },
    )
    await remote(
      `git -C ${quoted} config user.name ${shellQuote(input.userName)} && ` +
        `git -C ${quoted} config user.email ${shellQuote(input.userEmail)} && ` +
        `git -C ${quoted} checkout -q ${shellQuote(branch)}`,
      60_000,
    )
  } finally {
    await rm(root, { recursive: true, force: true }).catch(() => {})
  }
}

export interface PushTargetInput extends SshGitOptions {
  readonly commonDir: string
  readonly worktree: string
  readonly target: string
}

/** Push a commit from the orchestrating repository to the box as a separate ref. */
export async function pushTargetToBox(input: PushTargetInput): Promise<{ commit: string; ref: string }> {
  const commit = (await localGit(input.worktree, ["rev-parse", "--verify", `${input.target}^{commit}`])).trim()
  const ref = `refs/heads/gilir-target-${commit.slice(0, 12)}`
  const { root, thin } = await thinClone(input.commonDir, undefined)
  try {
    await localGit(
      thin,
      ["push", "-q", boxUrl(input.host, input.worktree), `${commit}:${ref}`],
      { env: gitSshEnv(input), redact: [input.key], timeoutMs: 180_000 },
    )
    return { commit, ref }
  } finally {
    await rm(root, { recursive: true, force: true }).catch(() => {})
  }
}

export interface CollectBoxInput extends SshGitOptions {
  readonly worktree: string
  readonly boxWorktree: string
  readonly branch: string
  readonly remote: Remote
}

/** Refuse to move a local worktree that is on another branch or holds uncommitted changes. */
export async function assertCollectable(worktree: string, branch: string): Promise<void> {
  const current = await gitBranch(worktree)
  if (current !== branch) {
    throw new Error(`Refusing to collect into ${worktree}: it is on ${current}, not ${branch}`)
  }
  const { clean, files } = await gitStatus(worktree)
  if (!clean) {
    const shown = files.slice(0, 5).join(", ") + (files.length > 5 ? `, and ${files.length - 5} more` : "")
    throw new Error(`Refusing to collect into ${worktree}: it has uncommitted changes (${shown})`)
  }
}

/** Fetch the box branch into the full repository and move the clean local worktree to it. */
export async function collectBoxRepo(input: CollectBoxInput): Promise<{ head: string; clean: boolean; files: string[] }> {
  const status = await boxGitStatus(input.remote, input.boxWorktree)
  await localGit(
    input.worktree,
    ["fetch", "-q", boxUrl(input.host, input.boxWorktree), input.branch],
    { env: gitSshEnv(input), redact: [input.key], timeoutMs: 180_000 },
  )
  const fetched = (await localGit(input.worktree, ["rev-parse", "FETCH_HEAD"])).trim()
  await assertCollectable(input.worktree, input.branch)
  // The box may have rebased, so moving the local branch is not always a fast-forward.
  await localGit(input.worktree, ["reset", "--hard", fetched], { timeoutMs: 60_000 })
  return { head: fetched, clean: status.clean, files: status.files }
}

export async function isAncestor(cwd: string, ancestor: string, descendant: string): Promise<boolean> {
  try {
    await execFileAsync("git", ["-C", cwd, "merge-base", "--is-ancestor", ancestor, descendant], {
      encoding: "utf8",
      timeout: 30_000,
    })
    return true
  } catch (error) {
    if ((error as { code?: unknown }).code === 1 || (error as { code?: unknown }).code === "1") return false
    const failure = error as { stderr?: string | Buffer; message?: string }
    throw new Error(`git merge-base failed in ${cwd}: ${String(failure.stderr || failure.message || error).trim()}`)
  }
}

async function ignoredByRepositoryGitignore(cwd: string, path: string): Promise<boolean> {
  try {
    const output = await localGit(cwd, ["check-ignore", "-v", "--no-index", "--", path])
    const source = output.split("\t")[0]?.split(":")[0]
    if (!source || basename(source) !== ".gitignore") return false
    const absolute = resolve(cwd, source)
    const inside = relative(cwd, absolute)
    return inside !== "" && !inside.startsWith("..") && !isAbsolute(inside)
  } catch {
    return false
  }
}

export async function changedFilesFromInput(worktree: string, checkout?: string): Promise<string[]> {
  const cwd = checkout ?? worktree
  const raw = await localGit(cwd, ["ls-files", "-z", "--others", "--ignored", "--exclude-standard"])
  const paths: string[] = []
  for (const path of raw.split("\0").filter(Boolean)) {
    if (!/^\.env/.test(basename(path))) continue
    const info = await lstat(join(cwd, path)).catch(() => undefined)
    if (!info?.isFile()) continue
    // Files ignored only by .git/info/exclude or global rules would become
    // committable in the freshly initialized box repository.
    if (!(await ignoredByRepositoryGitignore(cwd, path))) continue
    paths.push(path)
  }
  return paths
}

export interface CopyEnvInput {
  readonly remote: Remote
  readonly checkout: string
  readonly worktree: string
  readonly checkoutOnBox?: string
  readonly worktreeOnBox?: string
  /** Values that must never be sent to a box, such as the Agent37 key and OpenAI refresh token. */
  readonly secrets?: readonly string[]
}

/**
 * Copy git-ignored `.env*` files from the active checkout to the box. They go
 * both to the worker's worktree (where the commands run) and the active
 * checkout path, which keeps the same absolute location as on this machine.
 */
export async function copyEnvFiles(input: CopyEnvInput): Promise<number> {
  const source = input.checkout
  const discovered = await changedFilesFromInput(input.worktree, source)
  const files: string[] = []
  const secrets = (input.secrets ?? []).filter(Boolean)
  for (const file of discovered) {
    if (secrets.length) {
      const contents = await readFile(join(source, file), "utf8").catch(() => "")
      if (secrets.some((secret) => contents.includes(secret))) continue
    }
    files.push(file)
  }
  if (!files.length) return 0
  const flags = process.platform === "darwin" ? ["--no-xattrs"] : []
  const { stdout: archive } = await execFileBuffer(
    "tar",
    [...flags, "-czf", "-", "-C", source, ...files],
    {
      encoding: "buffer",
      timeout: 60_000,
      maxBuffer: 64 * 1024 * 1024,
      env: { PATH: process.env.PATH, COPYFILE_DISABLE: "1" },
    },
  )
  const destinations = new Set<string>()
  destinations.add(input.checkoutOnBox ?? source)
  destinations.add(input.worktreeOnBox ?? input.worktree)
  for (const destination of destinations) {
    const quoted = shellQuote(destination)
    const parents = [...new Set(files.map((file) => dirname(join(destination, file))))]
    await input.remote(`mkdir -p ${parents.map(shellQuote).join(" ")} && tar -xzf - -C ${quoted}`, 120_000, archive)
  }
  const worktree = input.worktreeOnBox ?? input.worktree
  const exclude = `${worktree}/.git/info/exclude`
  const patterns = files.map((file) => `/${file.replaceAll("\\", "/")}`)
  await input.remote(
    `mkdir -p ${shellQuote(dirname(exclude))} && printf '%s\n' ${patterns.map(shellQuote).join(" ")} >> ${shellQuote(exclude)}`,
    30_000,
  )
  return files.length
}
