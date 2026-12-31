import { spawn } from "node:child_process"
import { createHash, randomUUID } from "node:crypto"
import { readFile, stat } from "node:fs/promises"
import { basename, join, resolve } from "node:path"
import {
  assertClean,
  currentBranch,
  defaultGit,
  integrationBranchName,
  launchPrompt,
  type CommandOutput,
  type GitRunner,
  type IntegrationInfo,
  type StartLaunchInput,
  type StartLaunchResult,
} from "./launch.ts"

export type SshRunner = (command: string, input?: string) => Promise<CommandOutput>

export interface RemoteStorage {
  get(key: string): Promise<unknown>
  set(key: string, value: unknown): Promise<void>
}

export interface RemoteOptions {
  ssh?: SshRunner
  git?: GitRunner
  storage?: RemoteStorage
  env?: NodeJS.ProcessEnv
  now?: () => number
}

export interface RemoteRepository {
  id: number
  path: string
  roots: string[]
}

export interface RemoteSyncInput {
  checkout: string
  tasks?: readonly string[]
  repository?: string | number
  createPath?: string
  expectedCommit?: string
}

export interface RemoteSyncResult {
  kind: "remote"
  host: string
  repository: { id: number; path: string }
  branch: string
  commit: string
  refs: string[]
  warnings: string[]
  created: boolean
}

export interface AmbiguousRemoteResult {
  kind: "ambiguous"
  host: string
  candidates: { id: number; path: string; firstCommits: string[] }[]
  message: string
}

export interface UnknownRemoteResult {
  kind: "unknown"
  host: string
  suggestedPath: string
  firstCommits: string[]
  message: string
}

export type PrepareRemoteResult = { kind: "local" } | RemoteSyncResult | AmbiguousRemoteResult | UnknownRemoteResult

export interface RemoteLaunchInput extends StartLaunchInput {
  repository?: string | number
  createPath?: string
  expectedCommit?: string
}

export interface RemoteLaunchResult extends StartLaunchResult {
  warnings: string[]
  remote: {
    host: string
    repository: { id: number; path: string }
    commit: string
    refs: string[]
    follow: string
    fetch: string
  }
}

interface Snapshot {
  root: string
  branch: string
  commit: string
  roots: string[]
  warnings: string[]
}

const fallbackStorage: RemoteStorage = (() => {
  const values = new Map<string, unknown>()
  return {
    get: async (key) => values.get(key),
    set: async (key, value) => {
      values.set(key, JSON.parse(JSON.stringify(value)))
    },
  }
})()

const TASK_ID = /^GILIR-[0-9]+$/

const isText = (value: unknown): value is string => typeof value === "string" && value.trim() !== ""
const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value)

/** Read the single optional `remote` plugin option: an SSH host alias. */
export function remoteHost(options: unknown): string | undefined {
  if (!isRecord(options)) return undefined
  const value = options.remote
  if (value === undefined || value === null) return undefined
  if (typeof value !== "string") throw new Error("Invalid remote option: use an SSH host from your SSH config")
  const host = value.trim()
  if (!host || host.startsWith("-") || !/^[A-Za-z0-9_.@:-]+$/.test(host)) {
    throw new Error("Invalid remote option: use an SSH host from your SSH config")
  }
  return host
}

/** Run a command on the configured SSH host. The user's SSH config supplies all connection settings. */
export function defaultSsh(host: string, env: NodeJS.ProcessEnv = process.env): SshRunner {
  return (command, input) =>
    new Promise((resolvePromise, reject) => {
      const child = spawn("ssh", ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", host, command], {
        env,
        stdio: ["pipe", "pipe", "pipe"],
      })
      let stdout = ""
      let stderr = ""
      let settled = false
      const finish = (error?: Error) => {
        if (settled) return
        settled = true
        clearTimeout(timer)
        if (error) reject(error)
        else resolvePromise({ stdout, stderr })
      }
      const timer = setTimeout(() => {
        child.kill("SIGKILL")
        finish(new Error(`ssh ${host} timed out`))
      }, 120_000)
      child.on("error", (error) => finish(new Error(`ssh ${host} failed: ${error.message}`)))
      child.stdout?.on("data", (chunk: Buffer) => {
        stdout += chunk.toString("utf8")
        if (stdout.length > 8 * 1024 * 1024) {
          child.kill("SIGKILL")
          finish(new Error(`ssh ${host} returned too much output`))
        }
      })
      child.stderr?.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8")
      })
      child.on("close", (code) => {
        if (code === 0) return finish()
        const detail = (stderr.trim() || stdout.trim()).slice(-1500)
        finish(new Error(`ssh ${host} failed${code === null ? "" : ` (${code})`}: ${detail}`))
      })
      // An early remote exit can close stdin.
      child.stdin?.on("error", () => {})
      child.stdin?.end(input ?? "")
    })
}

function heredocMarker(): string {
  return `GILIR_REMOTE_${randomUUID().replaceAll("-", "").toUpperCase()}`
}

async function runRemoteScript(
  host: string,
  payload: unknown,
  body: string,
  options: RemoteOptions,
): Promise<string> {
  const marker = heredocMarker()
  const script = `set -eu
export PATH="$HOME/.local/bin:$HOME/.opencode/bin:$PATH"
payload=$(cat <<'${marker}'
${JSON.stringify(payload)}
${marker}
)
${body}
`
  const run = options.ssh ?? defaultSsh(host, options.env)
  const output = await run("sh -s", script)
  return output.stdout
}

function parseJsonOutput<T>(stdout: string, action: string): T {
  const text = stdout.trim()
  if (!text) throw new Error(`${action} returned no output`)
  try {
    return JSON.parse(text) as T
  } catch {
    throw new Error(`${action} returned invalid JSON: ${text.slice(0, 400)}`)
  }
}

async function firstCommits(git: GitRunner, root: string): Promise<string[]> {
  const shallow = await git(root, ["rev-parse", "--is-shallow-repository"]).then(
    (value) => value.trim(),
    () => "false",
  )
  if (shallow === "true") {
    throw new Error("Cannot match a shallow clone by its first commit; unshallow it first")
  }
  const roots = (await git(root, ["rev-list", "--max-parents=0", "HEAD"]))
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
  const unique = [...new Set(roots)].sort()
  if (!unique.length) throw new Error(`${root} has no commits to match`)
  return unique
}

async function repoWarnings(git: GitRunner, root: string): Promise<string[]> {
  const warnings: string[] = []
  const files = (await git(root, ["ls-files", "-z"])).split("\0").filter(Boolean)
  const stage = await git(root, ["ls-files", "--stage", "-z"]).catch(() => "")
  if (stage.split("\0").some((entry) => entry.startsWith("160000 ")) || files.includes(".gitmodules")) {
    warnings.push("This repository uses Git submodules; submodule contents are not transferred to the server.")
  }
  let lfs = files.includes(".lfsconfig")
  for (const file of files) {
    if (basename(file) !== ".gitattributes") continue
    const attributes = await readFile(join(root, file), "utf8").catch(() => "")
    if (/filter\s*=\s*lfs/.test(attributes)) lfs = true
  }
  if (lfs) warnings.push("This repository uses Git LFS; LFS objects are not transferred to the server.")
  return warnings
}

async function snapshot(checkout: string, expectedCommit: string | undefined, git: GitRunner): Promise<Snapshot> {
  const resolved = resolve(checkout)
  const info = await stat(resolved).catch(() => undefined)
  if (!info?.isDirectory()) throw new Error(`Checkout ${resolved} does not exist`)
  const root = (await git(resolved, ["rev-parse", "--show-toplevel"])).trim()
  await assertClean(git, root, "Refusing to publish from a remote checkout")
  const branch = await currentBranch(git, root)
  const commit = (await git(root, ["rev-parse", "--verify", "HEAD"])).trim()
  if (expectedCommit !== undefined && commit !== expectedCommit) {
    throw new Error(
      `The checkout moved since preparing this work: expected commit ${expectedCommit}, but HEAD is ${commit}. Ask the user before continuing.`,
    )
  }
  return {
    root,
    branch,
    commit,
    roots: await firstCommits(git, root),
    warnings: await repoWarnings(git, root),
  }
}

async function commonDir(git: GitRunner, root: string): Promise<string> {
  const raw = (await git(root, ["rev-parse", "--git-common-dir"])).trim()
  return resolve(root, raw)
}

function cacheKey(host: string, common: string): string {
  const digest = createHash("sha256").update(`${host}\0${common}`).digest("hex").slice(0, 32)
  return `remote/repo/${digest}`
}

function storedRepo(value: unknown): RemoteRepository | undefined {
  if (!isRecord(value) || typeof value.path !== "string" || value.path === "") return undefined
  const id = typeof value.id === "number" ? value.id : Number(value.id)
  if (!Number.isInteger(id) || id <= 0) return undefined
  const roots = Array.isArray(value.roots) ? value.roots.filter(isText) : []
  return { id, path: value.path, roots }
}

async function remember(storage: RemoteStorage, host: string, common: string, repo: RemoteRepository): Promise<void> {
  await storage.set(cacheKey(host, common), {
    id: repo.id,
    path: repo.path,
    roots: repo.roots,
  })
}

async function listRemoteRepos(host: string, options: RemoteOptions): Promise<RemoteRepository[]> {
  const body = `
command -v gilir >/dev/null 2>&1 || { echo "gilir is not on the server PATH" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq is not on the server PATH" >&2; exit 1; }
list=$(gilir repo list --json)
rows=$(printf '%s' "$list" | jq -r '.[] | [(.id|tostring), .path] | @tsv')
printf '%s\\n' "$rows" | while IFS="$(printf '\\t')" read -r id path; do
  [ -n "$id" ] || continue
  [ -n "$path" ] || continue
  roots=$(git -C "$path" rev-list --max-parents=0 HEAD 2>/dev/null | sort | tr '\\n' ' ' || true)
  printf '%s\\t%s\\t%s\\n' "$id" "$path" "$roots"
done
`
  const output = await runRemoteScript(host, {}, body, options)
  const repos: RemoteRepository[] = []
  for (const line of output.split(/\r?\n/)) {
    if (!line.trim()) continue
    const [idText, path, rootsText = ""] = line.split("\t")
    const id = Number(idText)
    if (!Number.isInteger(id) || !isText(path)) continue
    repos.push({ id, path, roots: rootsText.split(/\s+/).filter(Boolean) })
  }
  return repos
}

function sshUrl(host: string, path: string): string {
  const encoded = path.split("/").map(encodeURIComponent).join("/")
  return `ssh://${host}${encoded.startsWith("/") ? encoded : `/${encoded}`}`
}

const shellQuote = (value: string) => `'${value.replaceAll("'", "'\\''")}'`

interface CreatedDir {
  path: string
}

async function createRemoteDir(host: string, path: string, branch: string, options: RemoteOptions): Promise<string> {
  const body = `
path=$(printf '%s' "$payload" | jq -r '.path')
branch=$(printf '%s' "$payload" | jq -r '.baseBranch')
case "$path" in
  "~/"*) path="$HOME/\${path#"~/"}" ;;
esac
case "$path" in
  /*) ;;
  *) echo "Server repository path must be absolute: $path" >&2; exit 1 ;;
esac
if [ -e "$path" ]; then
  echo "Server path already exists: $path" >&2
  exit 1
fi
mkdir -p "$(dirname "$path")"
if ! git init -q -b "$branch" "$path" 2>/dev/null; then
  git init -q "$path"
  git -C "$path" symbolic-ref HEAD "refs/heads/$branch"
fi
real=$(cd "$path" && pwd -P)
jq -n --arg path "$real" '{path:$path}'
`
  const output = await runRemoteScript(host, { path, baseBranch: branch }, body, options)
  const created = parseJsonOutput<CreatedDir>(output, `ssh ${host} creating repository`)
  if (!isText(created.path)) throw new Error(`ssh ${host} did not return the created repository path`)
  return created.path
}

async function finalizeNewRepo(
  host: string,
  repoPath: string,
  branch: string,
  commit: string,
  options: RemoteOptions,
): Promise<{ id: number; path: string }> {
  const body = `
repo=$(printf '%s' "$payload" | jq -r '.repo')
branch=$(printf '%s' "$payload" | jq -r '.baseBranch')
commit=$(printf '%s' "$payload" | jq -r '.commit')
git -C "$repo" cat-file -e "$commit^{commit}"
if ! git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
  git -C "$repo" update-ref "refs/heads/$branch" "$commit"
fi
if [ "$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null || true)" = "$branch" ]; then
  git -C "$repo" reset --hard "$commit" >/dev/null
fi
git -C "$repo" update-ref -d refs/gilir/bootstrap/base 2>/dev/null || true
added=$(gilir repo add "$repo" --json)
printf '%s' "$added" | jq -e '.id and .path' >/dev/null
printf '%s' "$added" | jq -c '{id:.id, path:.path}'
`
  const output = await runRemoteScript(host, { repo: repoPath, baseBranch: branch, commit }, body, options)
  const added = parseJsonOutput<{ id: number | string; path: string }>(output, `ssh ${host} registering repository`)
  const id = Number(added.id)
  if (!Number.isInteger(id) || !isText(added.path)) {
    throw new Error(`gilir repo add on ${host} did not return a repository`)
  }
  return { id, path: added.path }
}

async function createRemoteRepo(
  host: string,
  targetPath: string,
  snap: Snapshot,
  git: GitRunner,
  options: RemoteOptions,
): Promise<RemoteRepository> {
  const repoPath = await createRemoteDir(host, targetPath, snap.branch, options)
  await git(snap.root, ["push", "--no-verify", sshUrl(host, repoPath), `${snap.commit}:refs/gilir/bootstrap/base`])
  const added = await finalizeNewRepo(host, repoPath, snap.branch, snap.commit, options)
  return { id: added.id, path: added.path, roots: snap.roots }
}

async function publishTaskBases(
  host: string,
  root: string,
  repoPath: string,
  commit: string,
  tasks: readonly string[],
  git: GitRunner,
  options: RemoteOptions,
): Promise<string[]> {
  const body = `
repo=$(printf '%s' "$payload" | jq -r '.repo')
commit=$(printf '%s' "$payload" | jq -r '.commit')
tasks=$(printf '%s' "$payload" | jq -r '.tasks[]')
printf '%s\\n' "$tasks" | while IFS= read -r task; do
  [ -n "$task" ] || continue
  ref="refs/gilir/$task/base"
  if git -C "$repo" show-ref --verify --quiet "$ref"; then
    current=$(git -C "$repo" rev-parse "$ref")
    if [ "$current" = "$commit" ]; then
      printf '%s\\tsame\\n' "$task"
    else
      printf '%s\\tconflict\\t%s\\n' "$task" "$current"
    fi
  else
    printf '%s\\tmissing\\n' "$task"
  fi
done
`
  const output = await runRemoteScript(host, { repo: repoPath, commit, tasks }, body, options)
  const updating: { task: string; previous: string }[] = []
  const missing: string[] = []
  for (const line of output.split(/\r?\n/)) {
    if (!line.trim()) continue
    const [task, state, sha] = line.split("\t")
    if (!isText(task)) continue
    if (state === "conflict" && isText(sha)) updating.push({ task, previous: sha })
    else if (state === "missing") missing.push(task)
  }
  if (missing.length || updating.length) {
    const args = [
      "push",
      "--no-verify",
      "--atomic",
      ...missing.map((task) => `--force-with-lease=refs/gilir/${task}/base:`),
      ...updating.map((item) => `--force-with-lease=refs/gilir/${item.task}/base:${item.previous}`),
      sshUrl(host, repoPath),
      ...missing.map((task) => `${commit}:refs/gilir/${task}/base`),
      ...updating.map((item) => `${commit}:refs/gilir/${item.task}/base`),
    ]
    await git(root, args)
  }
  return tasks.map((task) => `refs/gilir/${task}/base`)
}

async function ensureBaseBranch(
  host: string,
  repoPath: string,
  branch: string,
  commit: string,
  options: RemoteOptions,
): Promise<void> {
  const body = `
repo=$(printf '%s' "$payload" | jq -r '.repo')
branch=$(printf '%s' "$payload" | jq -r '.baseBranch')
commit=$(printf '%s' "$payload" | jq -r '.commit')
if ! git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
  git -C "$repo" update-ref "refs/heads/$branch" "$commit"
fi
`
  await runRemoteScript(host, { repo: repoPath, baseBranch: branch, commit }, body, options)
}

function validateTasks(tasks: readonly string[] | undefined): string[] {
  if (!tasks) return []
  for (const task of tasks) {
    if (!TASK_ID.test(task)) throw new Error(`Not a GILIR task ID: ${String(task)}`)
  }
  return [...new Set(tasks)]
}

/**
 * Resolve the server repository for a laptop checkout and optionally publish
 * the checkout's commit for each task. Without a configured host the caller
 * returns `{ kind: "local" }` itself.
 */
export async function prepareRemote(
  input: RemoteSyncInput,
  host: string,
  options: RemoteOptions = {},
): Promise<Exclude<PrepareRemoteResult, { kind: "local" }>> {
  const git = options.git ?? defaultGit
  const storage = options.storage ?? fallbackStorage
  const tasks = validateTasks(input.tasks)
  const snap = await snapshot(input.checkout, input.expectedCommit, git)
  const common = await commonDir(git, snap.root)
  const key = cacheKey(host, common)
  const explicit = input.repository === undefined ? undefined : String(input.repository).trim()
  let repo: RemoteRepository | undefined
  let created = false

  const cached = storedRepo(await storage.get(key))
  if (cached && (explicit === undefined || String(cached.id) === explicit || cached.path === explicit)) {
    repo = cached
  }
  if (!repo) {
    const repos = await listRemoteRepos(host, options)
    if (explicit !== undefined) {
      repo = repos.find((item) => String(item.id) === explicit || item.path === explicit)
      if (!repo) throw new Error(`No repository ${explicit} is registered in Gilir on ${host}`)
    } else {
      const matches = repos.filter((item) => snap.roots.some((root) => item.roots.includes(root)))
      if (matches.length > 1) {
        const list = matches.map((item) => `repo ${item.id} at ${item.path}`).join("; ")
        return {
          kind: "ambiguous",
          host,
          candidates: matches.map((item) => ({ id: item.id, path: item.path, firstCommits: item.roots })),
          message: `More than one repository on ${host} has first commit ${snap.roots.join(", ")}: ${list}. Ask the user which repository to use, then retry with its repository ID or path.`,
        }
      }
      if (matches.length === 0) {
        const suggestedPath = `~/gilir/repos/${basename(snap.root)}`
        if (input.createPath === undefined) {
          return {
            kind: "unknown",
            host,
            suggestedPath,
            firstCommits: snap.roots,
            message: `Repository ${snap.root} (first commit ${snap.roots[0]}) is not known to Gilir on ${host}. Ask the user whether to create it there, then retry with createPath (suggested: ${suggestedPath}).`,
          }
        }
        if (!isText(input.createPath)) throw new Error("createPath must be a non-empty server path")
        repo = await createRemoteRepo(host, input.createPath.trim(), snap, git, options)
        created = true
        await remember(storage, host, common, repo)
      } else {
        repo = matches[0]
        await remember(storage, host, common, repo)
      }
    }
    if (repo && explicit !== undefined) await remember(storage, host, common, repo)
  }

  const refs = tasks.length ? await publishTaskBases(host, snap.root, repo.path, snap.commit, tasks, git, options) : []
  if (tasks.length) await ensureBaseBranch(host, repo.path, snap.branch, snap.commit, options)
  return {
    kind: "remote",
    host,
    repository: { id: repo.id, path: repo.path },
    branch: snap.branch,
    commit: snap.commit,
    refs,
    warnings: snap.warnings,
    created,
  }
}

interface IntegrationPayload {
  repo: string
  baseBranch: string
  baseCommit: string
  requestedBranch: string
  preferredBranch: string
  title: string
  tasks: string[]
  createdAt: number
}

async function createRemoteIntegration(
  host: string,
  payload: IntegrationPayload,
  options: RemoteOptions,
): Promise<IntegrationInfo & { branch: string; worktree: string; baseBranch: string; baseWorktree: string; created: boolean }> {
  const body = `
repo=$(printf '%s' "$payload" | jq -r '.repo')
base_branch=$(printf '%s' "$payload" | jq -r '.baseBranch')
base_commit=$(printf '%s' "$payload" | jq -r '.baseCommit')
requested=$(printf '%s' "$payload" | jq -r '.requestedBranch')
preferred=$(printf '%s' "$payload" | jq -r '.preferredBranch')
title=$(printf '%s' "$payload" | jq -r '.title')
created_at=$(printf '%s' "$payload" | jq -r '.createdAt')
tasks_json=$(printf '%s' "$payload" | jq -c '.tasks // []')

if ! git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
  echo "Not a Git repository on the server: $repo" >&2
  exit 1
fi
repo_root=$(git -C "$repo" rev-parse --show-toplevel)
common_dir=$(git -C "$repo" rev-parse --git-common-dir)
case "$common_dir" in
  /*) ;;
  *) common_dir="$repo_root/$common_dir" ;;
esac
branch_exists() { git -C "$repo" show-ref --verify --quiet "refs/heads/$1"; }
worktree_for_branch() {
  git -C "$repo" worktree list --porcelain | awk -v b="refs/heads/$1" '
    /^worktree / { path=substr($0,10) }
    /^branch / { if (substr($0,8)==b) { print path; exit } }
  '
}
unique_worktree_path() {
  slug="$1"
  parent=$(dirname "$repo_root")
  base=$(basename "$repo_root")
  path="$parent/$base-gilir-$slug"
  n=2
  while [ -e "$path" ]; do
    path="$parent/$base-gilir-$slug-$n"
    n=$((n+1))
  done
  printf '%s' "$path"
}

if ! branch_exists "$base_branch"; then
  git -C "$repo" update-ref "refs/heads/$base_branch" "$base_commit"
fi

if [ -n "$requested" ]; then
  case "$requested" in
    gilir/*) branch="$requested" ;;
    *) branch="gilir/$requested" ;;
  esac
  if ! branch_exists "$branch"; then
    echo "No integration branch $branch" >&2
    exit 1
  fi
  if [ "$branch" = "$base_branch" ]; then
    echo "Cannot join $branch: that is the branch the launch started from" >&2
    exit 1
  fi
  created=false
else
  branch="$preferred"
  n=2
  while branch_exists "$branch"; do
    branch="$preferred-$n"
    n=$((n+1))
  done
  created=true
fi

encoded_branch=$(printf '%s' "$branch" | jq -sRr @uri)
record_dir="$common_dir/gilir/launch"
record_file="$record_dir/$encoded_branch.json"
if [ "$created" = false ] && [ -f "$record_file" ]; then
  recorded_base=$(jq -r '.baseBranch // ""' "$record_file")
  if [ -n "$recorded_base" ] && [ "$recorded_base" != "$base_branch" ]; then
    echo "Integration branch $branch started from $recorded_base, not $base_branch; launch from $recorded_base or use a new branch" >&2
    exit 1
  fi
fi

slug=$(printf '%s' "$branch" | sed 's|^gilir/||; s|[^a-zA-Z0-9._-]|-|g')
[ -n "$slug" ] || slug=integration
if [ "$created" = true ]; then
  path=$(unique_worktree_path "$slug")
  git -C "$repo" worktree add -b "$branch" "$path" "$base_commit" >/dev/null
  worktree=$(cd "$path" && pwd -P)
else
  worktree=$(worktree_for_branch "$branch")
  if [ -z "$worktree" ]; then
    path=$(unique_worktree_path "$slug")
    git -C "$repo" worktree add "$path" "$branch" >/dev/null
    worktree=$(cd "$path" && pwd -P)
  else
    worktree=$(cd "$worktree" && pwd -P)
  fi
  if [ -n "$(git -C "$worktree" status --porcelain)" ]; then
    echo "Refusing to join $branch: $worktree has uncommitted changes" >&2
    exit 1
  fi
fi

mkdir -p "$record_dir"
if [ "$created" = true ] || [ ! -f "$record_file" ]; then
  jq -n --arg branch "$branch" --arg baseBranch "$base_branch" --arg baseWorktree "$repo_root" \\
    --arg title "$title" --argjson tasks "$tasks_json" --argjson createdAt "$created_at" '
    {branch:$branch, baseBranch:$baseBranch, baseWorktree:$baseWorktree}
    + (if $title != "" then {title:$title} else {} end)
    + (if ($tasks|length) > 0 then {tasks:$tasks} else {} end)
    + {remoteLaunch:true, createdAt:$createdAt}
  ' > "$record_file.tmp"
  mv "$record_file.tmp" "$record_file"
else
  jq --argjson tasks "$tasks_json" '
    if ($tasks|length) > 0 then
      .tasks = (reduce $tasks[] as $t (.tasks // []; if index($t) then . else . + [$t] end))
    else . end
  ' "$record_file" > "$record_file.tmp"
  mv "$record_file.tmp" "$record_file"
fi

jq -n --arg branch "$branch" --arg worktree "$worktree" --arg baseBranch "$base_branch" \\
  --arg baseWorktree "$repo_root" --argjson created "$created" \\
  '{branch:$branch, worktree:$worktree, baseBranch:$baseBranch, baseWorktree:$baseWorktree, created:$created}'
`
  const output = await runRemoteScript(host, payload, body, options)
  const info = parseJsonOutput<IntegrationInfo>(output, `ssh ${host} creating the integration branch`)
  if (!isText(info.branch) || !isText(info.worktree) || !isText(info.baseBranch) || !isText(info.baseWorktree)) {
    throw new Error(`ssh ${host} returned incomplete integration branch details`)
  }
  return info as IntegrationInfo
}

async function startRemoteSession(
  host: string,
  input: { title: string; directory: string; prompt: string },
  options: RemoteOptions,
): Promise<string> {
  const body = `
title=$(printf '%s' "$payload" | jq -r '.title')
directory=$(printf '%s' "$payload" | jq -r '.directory')
prompt=$(printf '%s' "$payload" | jq -r '.prompt')
command -v opencode >/dev/null 2>&1 || { echo "opencode is not on the server PATH" >&2; exit 1; }
session_body=$(jq -n --arg title "$title" --arg dir "$directory" '{title:$title, location:{directory:$dir}}')
created=$(opencode api session.create -d "$session_body")
session_id=$(printf '%s' "$created" | jq -r '(.data // .) | (.id // .sessionID // empty)')
if [ -z "$session_id" ]; then
  echo "opencode api session.create returned no session ID: $created" >&2
  exit 1
fi
prompt_body=$(jq -n --arg text "$prompt" '{text:$text}')
if ! opencode api session.prompt --param "sessionID=$session_id" -d "$prompt_body" >/dev/null; then
  opencode api session.remove --param "sessionID=$session_id" >/dev/null 2>&1 || true
  exit 1
fi
jq -n --arg sessionID "$session_id" '{sessionID:$sessionID}'
`
  const output = await runRemoteScript(host, input, body, options)
  const result = parseJsonOutput<{ sessionID: string }>(output, `ssh ${host} starting the run session`)
  if (!isText(result.sessionID)) throw new Error(`ssh ${host} did not return a session ID`)
  return result.sessionID
}

/** Start a launch on the server's OpenCode from the laptop checkout. */
export async function startRemoteLaunch(
  input: RemoteLaunchInput,
  host: string,
  options: RemoteOptions = {},
): Promise<RemoteLaunchResult> {
  if (!input.tasks.length) throw new Error("A launch needs at least one task")
  if (input.mode !== "keep" && input.mode !== "land" && input.mode !== "pr") {
    throw new Error(`Unknown finish mode ${String(input.mode)}; use keep, land or pr`)
  }
  if (input.branch === undefined && !isText(input.name)) {
    throw new Error("name is required for a new integration branch")
  }
  if (input.branch !== undefined && !isText(input.branch)) throw new Error("branch must be a non-empty branch name")
  const tasks = [...new Set(input.tasks)]
  const prepared = await prepareRemote(
    {
      checkout: input.checkout,
      tasks,
      ...(input.repository === undefined ? {} : { repository: input.repository }),
      ...(input.createPath === undefined ? {} : { createPath: input.createPath }),
      ...(input.expectedCommit === undefined ? {} : { expectedCommit: input.expectedCommit }),
    },
    host,
    options,
  )
  if (prepared.kind !== "remote") throw new Error(prepared.message)

  const createdAt = (options.now ?? Date.now)()
  const info = await createRemoteIntegration(
    host,
    {
      repo: prepared.repository.path,
      baseBranch: prepared.branch,
      baseCommit: prepared.commit,
      requestedBranch: input.branch?.trim() ?? "",
      preferredBranch: input.branch === undefined ? integrationBranchName(input.name as string) : "",
      title: input.title?.trim() ?? "",
      tasks,
      createdAt,
    },
    options,
  )
  const prompt = launchPrompt(info, tasks, input.mode, {
    ...(input.title === undefined ? {} : { title: input.title }),
    ...(input.instructions === undefined ? {} : { instructions: input.instructions }),
  })
  const sessionID = await startRemoteSession(
    host,
    { title: `gilir:launch ${info.branch}`, directory: info.worktree, prompt },
    options,
  )
  const remoteCommand = `opencode --session ${shellQuote(sessionID)} ${shellQuote(info.worktree)}`
  return {
    sessionID,
    ...info,
    warnings: prepared.warnings,
    remote: {
      host,
      repository: prepared.repository,
      commit: prepared.commit,
      refs: prepared.refs,
      follow: `ssh -t ${shellQuote(host)} ${shellQuote(remoteCommand)}`,
      fetch: `git fetch ${shellQuote(sshUrl(host, prepared.repository.path))} ${shellQuote(info.baseBranch)}`,
    },
  }
}
