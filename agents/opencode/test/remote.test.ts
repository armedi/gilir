import { afterEach, expect, test } from "bun:test"
import { execFile } from "node:child_process"
import { chmod, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { basename, join } from "node:path"
import { promisify } from "node:util"
import { withActor } from "../src/actor.ts"
import { finishLaunch } from "../src/launch.ts"
import { prepareRemote, startRemoteLaunch, type RemoteStorage } from "../src/remote.ts"
import { addTools } from "../src/tools.ts"
import { startWorker } from "../src/worker.ts"

const execFileAsync = promisify(execFile)
const cleanups: (() => unknown)[] = []
const originalPath = process.env.PATH
const originalUrl = process.env.GILIR_URL

afterEach(async () => {
  process.env.PATH = originalPath
  if (originalUrl === undefined) delete process.env.GILIR_URL
  else process.env.GILIR_URL = originalUrl
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup()
})

const shellQuote = (value: string) => `'${value.replaceAll("'", "'\\''")}'`

async function git(cwd: string, args: readonly string[]): Promise<string> {
  const result = await execFileAsync("git", ["-C", cwd, ...args], {
    encoding: "utf8",
    env: { ...process.env, GIT_TERMINAL_PROMPT: "0" },
    maxBuffer: 8 * 1024 * 1024,
  })
  return String(result.stdout)
}

async function makeRepo(path: string, message = "initial", branch = "main"): Promise<string> {
  await mkdir(path, { recursive: true })
  await git(path, ["init", "-q", "-b", branch])
  await configure(path)
  await writeFile(join(path, "README.md"), `${message}\n`)
  await git(path, ["add", "README.md"])
  await git(path, ["commit", "-q", "-m", message])
  return (await git(path, ["rev-parse", "HEAD"])).trim()
}

async function configure(path: string): Promise<void> {
  await git(path, ["config", "user.email", "test@example.com"])
  await git(path, ["config", "user.name", "Test User"])
}

async function commitFile(cwd: string, file: string, content: string, message: string): Promise<string> {
  await writeFile(join(cwd, file), content)
  await git(cwd, ["add", file])
  await git(cwd, ["commit", "-q", "-m", message])
  return (await git(cwd, ["rev-parse", "HEAD"])).trim()
}

async function cloneRepo(from: string, to: string): Promise<void> {
  await execFileAsync("git", ["clone", "-q", "--no-hardlinks", from, to], { encoding: "utf8" })
  await configure(to)
}

function memoryStorage(): RemoteStorage & { values: Map<string, unknown> } {
  const values = new Map<string, unknown>()
  return {
    values,
    get: async (key) => values.get(key),
    set: async (key, value) => {
      values.set(key, JSON.parse(JSON.stringify(value)))
    },
  }
}

async function fixture() {
  const root = await realpath(await mkdtemp(join(tmpdir(), "gilir-remote-")))
  cleanups.push(() => rm(root, { recursive: true, force: true }))
  const bin = join(root, "bin")
  const serverHome = join(root, "home")
  const serverRepos = join(root, "server-repos")
  const state = join(root, "state")
  await Promise.all([mkdir(bin), mkdir(serverHome), mkdir(serverRepos), mkdir(state)])
  const reposJson = join(state, "repos.json")
  const gilirLog = join(state, "gilir.log")
  const opencodeLog = join(state, "opencode.log")
  await writeFile(reposJson, "[]")
  await writeFile(gilirLog, "")
  await writeFile(opencodeLog, "")
  await writeFile(join(serverHome, ".gitconfig"), "[user]\n\tname = Server User\n\temail = server@example.com\n")

  const realSsh = Bun.which("ssh") ?? "/usr/bin/ssh"
  await writeFile(
    join(bin, "ssh"),
    `#!/bin/sh
if [ "$1" = "-G" ]; then
  exec ${shellQuote(realSsh)} "$@"
fi
while [ $# -gt 0 ]; do
  case "$1" in
    -o|-p|-i|-l|-F|-J) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
host="$1"
shift
if [ "$host" != "test-server" ]; then
  echo "unexpected ssh host: $host" >&2
  exit 255
fi
export HOME=${shellQuote(serverHome)}
export PATH=${shellQuote(bin)}:"$PATH"
exec sh -c "$*"
`,
    { mode: 0o755 },
  )
  await writeFile(
    join(bin, "gilir"),
    `#!/bin/sh
printf '%s\\t%s\\n' "\${GILIR_URL-}" "$*" >> ${shellQuote(gilirLog)}
state=${shellQuote(reposJson)}
case "$1 $2" in
  "repo list")
    cat "$state"
    ;;
  "repo settings")
    printf '{"repo_id":%s,"env_files":[]}\n' "$3"
    ;;
  "repo add")
    path="$3"
    tmp="$state.tmp"
    id=$(jq '([.[].id] | max // 0) + 1' "$state")
    jq --argjson id "$id" --arg path "$path" '. + [{"id":$id,"path":$path,"project_ids":[1]}]' "$state" > "$tmp"
    mv "$tmp" "$state"
    jq --argjson id "$id" '.[] | select(.id == $id)' "$state"
    ;;
  "show "*)
    printf '{"task":{"repo_id":1}}\n'
    ;;
  *)
    echo "fake gilir: $*" >&2
    exit 1
    ;;
esac
`,
    { mode: 0o755 },
  )
  await writeFile(
    join(bin, "opencode"),
    `#!/bin/sh
printf '%s\\n' "$*" >> ${shellQuote(opencodeLog)}
op="api $2"
shift 2
param=""
body=""
while [ $# -gt 0 ]; do
  case "$1" in
    --param) param="$2"; shift 2 ;;
    -d|--data) body="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "$op" in
  "api session.create")
    n_file=${shellQuote(state)}/session-count
    n=$(cat "$n_file" 2>/dev/null || echo 0)
    n=$((n+1))
    printf '%s' "$n" > "$n_file"
    printf '%s' "$body" > "${state}/create-$n.json"
    printf '{"data":{"id":"ses_remote_%s"}}' "$n"
    ;;
  "api session.prompt")
    n=$(cat "${state}/session-count")
    case "$param" in sessionID=*) ;; *) echo "missing sessionID param" >&2; exit 1 ;; esac
    printf '%s' "$body" > "${state}/prompt-$n.json"
    printf '%s' "$param" > "${state}/prompt-$n.param"
    printf '{"data":{"id":"msg_%s"}}' "$n"
    ;;
  "api session.remove")
    case "$param" in sessionID=*) ;; *) echo "missing sessionID param" >&2; exit 1 ;; esac
    printf '%s' "$param" > "${state}/remove.param"
    printf '{"data":{}}'
    ;;
  *)
    echo "fake opencode: $op" >&2
    exit 1
    ;;
esac
`,
    { mode: 0o755 },
  )
  await chmod(join(bin, "ssh"), 0o755)
  process.env.PATH = `${bin}:${originalPath ?? ""}`

  return {
    root,
    bin,
    serverHome,
    serverRepos,
    state,
    reposJson,
    gilirLog,
    async register(path: string, id?: number): Promise<number> {
      const repos = JSON.parse(await readFile(reposJson, "utf8")) as { id: number; path: string; project_ids: number[] }[]
      const next = id ?? Math.max(0, ...repos.map((item) => item.id)) + 1
      repos.push({ id: next, path: await realpath(path), project_ids: [1] })
      await writeFile(reposJson, JSON.stringify(repos))
      return next
    },
    async gilirCalls(): Promise<{ env: string; args: string }[]> {
      return (await readFile(gilirLog, "utf8"))
        .split("\n")
        .filter(Boolean)
        .map((line) => {
          const index = line.indexOf("\t")
          return { env: line.slice(0, index), args: line.slice(index + 1) }
        })
    },
  }
}

test("without remote, prepare_remote is a local no-op", async () => {
  const tools = new Map<string, any>()
  const ctx: any = {
    options: {},
    tool: {
      transform: async (callback: (editor: any) => void) => {
        callback({ namespace: () => {}, add: (tool: any) => tools.set(tool.name, tool) })
      },
    },
  }
  await addTools(ctx)
  expect(tools.has("prepare_remote")).toBe(true)
  const result = await tools.get("prepare_remote").execute({ checkout: "/does/not/exist" }, { sessionID: "ses_o" })
  expect(JSON.parse(result.content)).toEqual({ kind: "local" })
})

test("matches by first commit among many repositories and remembers the match", async () => {
  const f = await fixture()
  const laptop = join(f.root, "laptop", "app")
  await makeRepo(laptop)
  const matching = join(f.serverRepos, "matching")
  await cloneRepo(laptop, matching)
  for (let index = 0; index < 4; index++) {
    const other = join(f.serverRepos, `other-${index}`)
    await makeRepo(other, `other ${index}`)
    await f.register(other)
  }
  const matchingId = await f.register(matching, 40)
  const head = await commitFile(laptop, "work.txt", "work\n", "unpushed work")
  const storage = memoryStorage()

  const first = await prepareRemote({ checkout: laptop, tasks: ["GILIR-1"] }, "test-server", { storage })
  expect(first).toMatchObject({
    kind: "remote",
    host: "test-server",
    branch: "main",
    commit: head,
    created: false,
    repository: { id: matchingId, path: await realpath(matching) },
  })
  const second = await prepareRemote({ checkout: laptop, tasks: ["GILIR-2"] }, "test-server", { storage })
  expect(second).toMatchObject({
    kind: "remote",
    repository: { id: matchingId, path: await realpath(matching) },
    created: false,
  })
  expect((await git(matching, ["rev-parse", "refs/gilir/GILIR-1/base"])).trim()).toBe(head)
  expect((await git(matching, ["rev-parse", "refs/gilir/GILIR-2/base"])).trim()).toBe(head)
  const listCalls = (await f.gilirCalls()).filter((call) => call.args === "repo list --json")
  expect(listCalls).toHaveLength(1)

  // Rewriting a task against a newer commit updates only that task's base ref.
  const newer = await commitFile(laptop, "more.txt", "more\n", "more work")
  const rewritten = await prepareRemote({ checkout: laptop, tasks: ["GILIR-1"] }, "test-server", { storage })
  expect(rewritten).toMatchObject({ kind: "remote", commit: newer })
  expect((await git(matching, ["rev-parse", "refs/gilir/GILIR-1/base"])).trim()).toBe(newer)
  expect((await git(matching, ["rev-parse", "refs/gilir/GILIR-2/base"])).trim()).toBe(head)
  const listCallsAfterRewrite = (await f.gilirCalls()).filter((call) => call.args === "repo list --json")
  expect(listCallsAfterRewrite).toHaveLength(1)
})

test("an ambiguous match asks and an explicit repository choice is honoured", async () => {
  const f = await fixture()
  const laptop = join(f.root, "laptop", "shared")
  await makeRepo(laptop)
  const first = join(f.serverRepos, "first")
  const second = join(f.serverRepos, "second")
  await cloneRepo(laptop, first)
  await cloneRepo(laptop, second)
  const firstId = await f.register(first, 7)
  const secondId = await f.register(second, 8)
  const storage = memoryStorage()

  const result = await prepareRemote({ checkout: laptop, tasks: ["GILIR-1"] }, "test-server", { storage })
  expect(result.kind).toBe("ambiguous")
  if (result.kind === "ambiguous") {
    expect(result.candidates.map((item) => item.id).sort()).toEqual([firstId, secondId])
    expect(result.message).toContain(await realpath(first))
    expect(result.message).toContain(await realpath(second))
  }
  await expect(git(first, ["show-ref", "--verify", "refs/gilir/GILIR-1/base"])).rejects.toThrow()
  await expect(git(second, ["show-ref", "--verify", "refs/gilir/GILIR-1/base"])).rejects.toThrow()

  const chosen = await prepareRemote({ checkout: laptop, repository: secondId, tasks: ["GILIR-1"] }, "test-server", {
    storage,
  })
  expect(chosen).toMatchObject({
    kind: "remote",
    repository: { id: secondId, path: await realpath(second) },
    refs: ["refs/gilir/GILIR-1/base"],
  })
  const head = (await git(laptop, ["rev-parse", "HEAD"])).trim()
  expect((await git(second, ["rev-parse", "refs/gilir/GILIR-1/base"])).trim()).toBe(head)
  await expect(git(first, ["show-ref", "--verify", "refs/gilir/GILIR-1/base"])).rejects.toThrow()
})

test("an unknown repository is created by pushing and registered with gilir repo add", async () => {
  const f = await fixture()
  const unrelated = join(f.serverRepos, "unrelated")
  await makeRepo(unrelated, "unrelated")
  await f.register(unrelated)
  const laptop = join(f.root, "laptop", "new-project")
  await makeRepo(laptop)
  const head = await commitFile(laptop, "work.txt", "work\n", "new work")
  const storage = memoryStorage()

  const unknown = await prepareRemote({ checkout: laptop, tasks: ["GILIR-1"] }, "test-server", { storage })
  expect(unknown.kind).toBe("unknown")
  if (unknown.kind !== "unknown") return
  expect(unknown.suggestedPath).toBe(`~/gilir/repos/${basename(laptop)}`)

  const created = await prepareRemote(
    { checkout: laptop, createPath: unknown.suggestedPath, tasks: ["GILIR-1"] },
    "test-server",
    { storage },
  )
  expect(created.kind).toBe("remote")
  if (created.kind !== "remote") return
  const repoPath = await realpath(join(f.serverHome, "gilir", "repos", basename(laptop)))
  expect(created).toMatchObject({
    created: true,
    repository: { path: repoPath },
    commit: head,
    refs: ["refs/gilir/GILIR-1/base"],
    warnings: [],
  })
  expect((await git(repoPath, ["rev-parse", "refs/gilir/GILIR-1/base"])).trim()).toBe(head)
  expect((await git(repoPath, ["rev-parse", "refs/heads/main"])).trim()).toBe(head)
  expect(await readFile(join(repoPath, "work.txt"), "utf8")).toBe("work\n")
  expect((await git(repoPath, ["status", "--porcelain"])).trim()).toBe("")
  const calls = await f.gilirCalls()
  expect(calls.some((call) => call.args === `repo add ${repoPath} --json`)).toBe(true)
  const registered = JSON.parse(await readFile(f.reposJson, "utf8")) as { path: string }[]
  expect(registered.map((item) => item.path)).toContain(repoPath)
})

test("a remote launch publishes the last commit and leaves uncommitted changes alone", async () => {
  const f = await fixture()
  const laptop = join(f.root, "laptop", "dirty")
  await makeRepo(laptop)
  const server = join(f.serverRepos, "dirty")
  await cloneRepo(laptop, server)
  await f.register(server)
  const head = (await git(laptop, ["rev-parse", "HEAD"])).trim()
  await writeFile(join(laptop, "uncommitted.txt"), "not committed\n")

  const result = await startRemoteLaunch(
    { checkout: laptop, name: "dirty", tasks: ["GILIR-1"], mode: "keep" },
    "test-server",
    { storage: memoryStorage() },
  )
  expect((await git(server, ["rev-parse", "refs/gilir/GILIR-1/base"])).trim()).toBe(head)
  expect((await git(result.worktree, ["rev-parse", "HEAD"])).trim()).toBe(head)
  expect(await readFile(join(laptop, "uncommitted.txt"), "utf8")).toBe("not committed\n")
})

test("an unpushed commit arrives and launch starts the drain session on the server", async () => {
  const f = await fixture()
  const laptop = join(f.root, "laptop", "payments")
  await makeRepo(laptop)
  const server = join(f.serverRepos, "payments")
  await cloneRepo(laptop, server)
  const serverId = await f.register(server, 12)
  const head = await commitFile(laptop, "payments.txt", "payments\n", "unpushed payments")
  const storage = memoryStorage()

  const result = await startRemoteLaunch(
    {
      checkout: laptop,
      name: "payments",
      tasks: ["GILIR-1", "GILIR-2"],
      mode: "land",
      title: "Add payments",
      instructions: "keep diffs small",
    },
    "test-server",
    { storage },
  )
  expect(result).toMatchObject({
    branch: "gilir/payments",
    baseBranch: "main",
    sessionID: "ses_remote_1",
    remote: {
      host: "test-server",
      commit: head,
      repository: { id: serverId, path: await realpath(server) },
      refs: ["refs/gilir/GILIR-1/base", "refs/gilir/GILIR-2/base"],
    },
  })
  expect(result.remote.follow).toContain("test-server")
  expect(result.remote.follow).toContain("ses_remote_1")
  expect((await git(server, ["rev-parse", "refs/gilir/GILIR-1/base"])).trim()).toBe(head)
  expect((await git(server, ["rev-parse", "refs/gilir/GILIR-2/base"])).trim()).toBe(head)
  expect((await git(server, ["rev-parse", "refs/heads/gilir/payments"])).trim()).toBe(head)
  expect((await git(result.worktree, ["rev-parse", "HEAD"])).trim()).toBe(head)

  const created = JSON.parse(await readFile(join(f.state, "create-1.json"), "utf8"))
  expect(created.title).toBe("gilir:launch gilir/payments")
  expect(created.location.directory).toBe(result.worktree)
  const prompt = JSON.parse(await readFile(join(f.state, "prompt-1.json"), "utf8"))
  expect(await readFile(join(f.state, "prompt-1.param"), "utf8")).toBe("sessionID=ses_remote_1")
  expect(prompt.text).toContain("GILIR-1, GILIR-2")
  expect(prompt.text).toContain("Finish mode: land")
  expect(prompt.text).toContain("keep diffs small")
  expect(prompt.text).toContain(result.worktree)
})

test("GILIR_URL reaches the CLI unchanged", async () => {
  const f = await fixture()
  const laptop = join(f.root, "laptop", "url")
  await makeRepo(laptop)
  const server = join(f.serverRepos, "url")
  await cloneRepo(laptop, server)
  await f.register(server)
  const expected = "http://127.0.0.1:45678"
  process.env.GILIR_URL = expected
  await prepareRemote({ checkout: laptop }, "test-server", { storage: memoryStorage() })
  const calls = await f.gilirCalls()
  expect(calls.length).toBeGreaterThan(0)
  for (const call of calls) expect(call.env).toBe(expected)

  await writeFile(f.gilirLog, "")
  await execFileAsync("/bin/sh", ["-c", withActor("gilir repo list --json", "/bin/sh")], {
    encoding: "utf8",
    env: { ...process.env, GILIR_URL: expected },
  })
  const localCalls = await f.gilirCalls()
  expect(localCalls).toHaveLength(1)
  expect(localCalls[0].env).toBe(expected)
})

test("the run's branch must contain the task's recorded commit", async () => {
  const f = await fixture()
  const repo = join(f.root, "task-base")
  await makeRepo(repo)
  const stale = join(f.root, "stale-worker")
  await git(repo, ["worktree", "add", "-b", "stale-worker", stale])
  const baseCommit = await commitFile(repo, "newer.txt", "newer\n", "newer work")
  await git(repo, ["update-ref", "refs/gilir/GILIR-1/base", baseCommit])

  let created = 0
  const ctx: any = {
    session: {
      create: async () => {
        created++
        return { id: "ses_w" }
      },
      prompt: async () => ({ id: "msg_1" }),
      remove: async () => {},
    },
  }
  await expect(
    startWorker(ctx, "ses_o", { task: "GILIR-1", title: "Task", worktree: stale, brief: "do it" }),
  ).rejects.toThrow(/does not contain the task's recorded commit/)
  expect(created).toBe(0)

  const current = join(f.root, "current-worker")
  await git(repo, ["worktree", "add", "-b", "current-worker", current, "main"])
  expect(await startWorker(ctx, "ses_o", { task: "GILIR-1", title: "Task", worktree: current, brief: "do it" })).toBe(
    "ses_w",
  )
  expect(created).toBe(1)
})

test("--land merges into a server branch without a worktree and leaves the laptop checkout untouched", async () => {
  const f = await fixture()
  const laptop = join(f.root, "laptop", "feature-repo")
  await makeRepo(laptop)
  const server = join(f.serverRepos, "feature-repo")
  await cloneRepo(laptop, server)
  await f.register(server)
  await git(laptop, ["switch", "-q", "-c", "feature"])
  const head = await commitFile(laptop, "feature.txt", "feature\n", "feature work")
  const storage = memoryStorage()

  const launch = await startRemoteLaunch(
    { checkout: laptop, name: "feature-launch", tasks: ["GILIR-1"], mode: "land" },
    "test-server",
    { storage },
  )
  expect(launch.baseBranch).toBe("feature")
  expect((await git(server, ["rev-parse", "refs/heads/feature"])).trim()).toBe(head)
  const mainBefore = (await git(server, ["rev-parse", "refs/heads/main"])).trim()
  const landed = await commitFile(launch.worktree, "done.txt", "done\n", "landed work")

  const result = await finishLaunch({ worktree: launch.worktree, branch: launch.branch, mode: "land" })
  expect(result.outcome).toBe("landed")
  const serverFeature = (await git(server, ["rev-parse", "refs/heads/feature"])).trim()
  expect(serverFeature).not.toBe(head)
  expect((await git(server, ["merge-base", "--is-ancestor", landed, serverFeature])).trim()).toBe("")
  expect((await git(server, ["rev-parse", "refs/heads/main"])).trim()).toBe(mainBefore)
  expect(await git(server, ["worktree", "list", "--porcelain"])).toContain("branch refs/heads/feature")

  expect((await git(laptop, ["rev-parse", "HEAD"])).trim()).toBe(head)
  expect((await git(laptop, ["symbolic-ref", "--short", "HEAD"])).trim()).toBe("feature")
  expect((await git(laptop, ["status", "--porcelain"])).trim()).toBe("")

  await git(laptop, ["fetch", "-q", `ssh://test-server${server}`, "feature"])
  expect((await git(laptop, ["rev-parse", "FETCH_HEAD"])).trim()).toBe(serverFeature)
  expect((await git(laptop, ["rev-parse", "HEAD"])).trim()).toBe(head)
  expect((await git(laptop, ["status", "--porcelain"])).trim()).toBe("")
})
