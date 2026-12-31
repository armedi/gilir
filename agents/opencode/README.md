# Gilir for OpenCode

```sh
opencode plugin add opencode-gilir
```

Run `opencode plugin update` to upgrade it later, or install
`opencode-gilir@latest` to follow releases automatically. It needs the `gilir`
binary on the `PATH` of the OpenCode server.

| Skill | Loads |
| --- | --- |
| `gilir` | By itself, when a request mentions gilir or a `GILIR-<n>` task |
| `gilir:write` | When you mention it: `@gilir:write turn this into tasks` |
| `gilir:drain` | When you mention it: `@gilir:drain`, `@gilir:drain only payments, 3 workers`, `@gilir:drain stop` |
| `gilir:launch` | When you mention it: `@gilir:launch <idea>`, with `--land`, `--pr` or `--branch <name>` |

A `gilir` skill installed as a file, for example with `npx skills add`, takes
precedence over the plugin's. Remove it to use the plugin's version.

The plugin also sets `GILIR_ACTOR` to `agent:<session-id>` in agent shell commands
that mention `gilir`, so writes are recorded under the session that made them.
Commands you type yourself keep the default actor. This works in POSIX shells; in
any other, agents have to pass `--actor`.

## Build an Agent37 template

Agent37 is optional. Without an Agent37 login, `gilir:drain` uses local worktrees.
When you are logged in to Agent37, each `gilir:drain` worker gets its own fresh
VM (box) and the VM is deleted once the work has landed and been collected.
Pass `--local` to `@gilir:drain` to keep one drain local. A template saves the tool
installation and OpenCode setup for those boxes.

1. Run `opencode auth login`, select **Agent37** and enter your API key.
   The plugin reads only the active OpenCode login. Keep the key out of
   environment variables, plugin options and chat.
2. Review your global OpenCode config and skills before uploading them.
   **Keys written inline in config end up in the template and every box
   created from it.** Treat the template as private.
3. Ask OpenCode to build the Gilir Agent37 template. It calls `tools.gilir.build_template({})`
   and reports the ready revision and build VM cleanup. Run it again after
   changing your setup or upgrading OpenCode to publish a new revision.

The defaults are `gilir-box` and Agent37's default region. To change them,
edit the existing plugin entry in `~/.config/opencode/opencode.json(c)`:

```jsonc
{
  "plugins": [
    {
      "package": "opencode-gilir",
      "options": {
        "agent37": {
          "template": "gilir-box",
          "region": "<your Agent37 region>" // optional; omit for the default
        }
      }
    }
  ]
}
```

The build VM, template and boxes live in that region. **Rebuild after changing
region.** Budget for the build VM (2 CPUs, 4 GB RAM, 20 GB disk) and check
Agent37's storage rates. Every box needs at least **20 GB** because a snapshot's
disk cannot shrink. The plugin tries to delete the build VM even on failure;
if cleanup fails, check Agent37 for the reported VM to stop ongoing charges.

The OpenCode server needs `opencode`, Node.js 20+, `ssh`, `ssh-keygen` and
`tar` on its `PATH`. The plugin registers one workspace-wide public SSH key
per installation and keeps the private key under the OpenCode data directory
in `gilir/agent37/`. Only the local Agent37 tunnel and git processes receive the
API key in their environment.

The template starts from `agent37-ubuntu` with Docker and Compose. It adds Git,
the SSH client, jq, Node.js, Bun and the local OpenCode version. It copies
the global `opencode.json` / `opencode.jsonc` (or `OPENCODE_CONFIG`), global
instructions, agents, commands, skills, tools and plugins, plus `~/.agents/skills`.
It honors `XDG_CONFIG_HOME` and leaves project settings alone. It removes
`opencode-gilir` from the copied plugin list so boxes cannot start builds,
installs the remaining configured package plugins with `opencode plugin add`,
then loads OpenCode to check them. The OpenCode login store,
`.env*` files, symlinks and `node_modules` are excluded.

## Box workers

Boxes are used only when Agent37 is logged in. The plugin never falls back to
local silently: no capacity, workspace memory limit or balance leaves the task
in `todo` with the reason reported, while a rejected key or missing template
ends the drain with a clear error. `--local` keeps one drain on this machine.

Each worker starts with its repository's settings from `gilir repo settings
<id>`, for boxes and local worktrees alike. Settings carry env files (path and
contents), an optional setup command, and optional minimum `cpu`, `memory` (GB)
and `disk` (GB); empty fields use the defaults. Minimums do not apply to local
workers. Env files are written after copied `.env*` files, so the settings win,
and only when Git ignores the path; otherwise the start fails and names the
path. The setup command runs in the worktree with a 10 minute limit. If it
fails, the worker still starts and the end of its output is added to the brief
(env file contents are redacted and never appear in briefs, comments, logs or
errors). No size, env or setup options live in the plugin configuration or
flags. An older `gilir` without `repo settings` uses defaults and mentions it
once.

Each box is the cheapest shape meeting the repository's minimums (defaults:
4 CPU, 8 GB memory, 20 GB disk; a setting may be lower). The available VM
shapes are 2/4, 2/8, 4/8, 4/16, 4/32, 8/32 and 8/64 with up to 100 GB disk
(2/4 tops out at 60 GB). A sold-out shape falls through to the next larger
fitting one, never a smaller one; the disk never shrinks below the template's.
Shapes above the largest block the task with the limit named. When a box
runs out of memory, the error says so and suggests raising the repository's
memory setting.

The local worktree is still created as the place where work lands. On the box,
`HOME` and the worktree keep the same absolute paths, git-ignored `.env*` files
from the active checkout are copied over (files containing the Agent37 key or
OpenAI refresh token are never sent), and the repository is transferred
over SSH with recent history only. `opencode serve` runs on loopback through a
fresh per-box password, reached over `ssh -L`, with a restart loop and
auto-sleep disabled. Only the OpenAI login is sent to a box, with a placeholder
refresh token and no expiry so the box never refreshes it; the real refresh
token never leaves this machine. A new credential replaces the active one
when the access token changes.

`collect_worker` fetches the box branch and moves the local worktree to it,
including after the box rebased. It refuses when the local worktree has
uncommitted changes or is on another branch. `close_worker` deletes the box only after its
last commit has been collected and refuses uncommitted or uncollected work.
Box records live in the plugin's storage. The plugin tags each VM with the task
and this installation's ID, sends an `Idempotency-Key` on create, and sweeps on
start and regularly: unknown VMs of this installation are deleted (after 30
minutes, since another open directory may still be starting them), done and
collected boxes are deleted, boxes with uncollected work are reported and kept,
and other installations' VMs are left alone.

The transcript of each box worker, including all of its subagent sessions, is
copied into the orchestrating OpenCode before the box can be deleted: when the
result is collected, when the worker fails, stops or is interrupted, and when it
is closed. Find it in the orchestrator's OpenCode session history under its
original title and session ID, attached to the worker's worktree path (which is
removed when the worker closes). Its `metadata.gilirDrain` keeps the orchestrator
and task and adds how the task ended (`outcome`: `landed`, `blocked` or `given-up`)
and the number of retries (`retries`). Long command output files named by the
transcript are copied to the same place under the local OpenCode data directory
(`~/.local/share/opencode` or `$XDG_DATA_HOME/opencode`); older output files may
already be gone. File snapshots are not copied, so the imported steps cannot be
undone. Local workers need no copy, and `close_worker` refuses to delete a box
when the last copy failed.

## Launching from a laptop onto a server

The plugin works on the laptop and on an always-on server. Set the `remote`
option on the laptop only, naming a host in your SSH config that can reach the
server without a prompt (for example with a key or the SSH agent):

```jsonc
{
  "plugins": [
    {
      "package": "opencode-gilir",
      "options": {
        "remote": "gilir-server"
      }
    }
  ]
}
```

On the laptop, point `GILIR_URL` at the Gilir service on the server (over
Tailscale or an SSH tunnel), just as you would for the `gilir` CLI. The plugin
never sets or overrides `GILIR_URL`. The server runs the same plugin without
`remote`, plus `gilir`, `opencode`, `git`, `jq` and Node.js on the server's
`PATH` (the plugin also looks in `~/.local/bin` and `~/.opencode/bin`) and an
adequate Git identity for merges. Only the SSH access you already have is
used: no new service or port is opened.

- **Matching a repository.** On the first remote operation the plugin lists
  every repository known to Gilir on the server and its first commit in one
  SSH call, matches the laptop checkout by first commit, and remembers the
  match in the plugin's storage. If several server repositories have the same
  first commit, it lists them and asks which to use. If none match, it offers
  to create a non-bare repository on the server (suggested at
  `~/gilir/repos/<name>`, or an absolute `createPath`), pushes the commit and
  registers it with `gilir repo add`.
- **Pinning the code.** `gilir:write` first resolves the server repository so
  `gilir create --repo` uses the server ID, then pushes the current commit to
  `refs/gilir/<task>/base` for each task it wrote (creating the server branch
  too if needed). `gilir:launch` pushes the same per-task refs before creating
  the integration branch. Rewriting a task from a newer commit updates that
  task's ref; other tasks keep theirs. Unpushed
  commits arrive over Git SSH; uncommitted changes stay on the laptop. Git LFS
  objects and submodules are not transferred, and the plugin warns when the
  checkout uses them.
- **Starting the drain.** `gilir:launch` creates or joins the integration
  branch and worktree on the server from that commit and starts the
  `gilir:drain` session on the server's OpenCode over SSH. Report its session ID
  and follow it with `ssh -t <host> opencode --session <session-id>`. The
  laptop can be closed right after the launch starts.
- **Landing.** `--land` merges the integration branch into the server's copy
  of the branch the laptop is on, in its own worktree, creating that worktree
  if the branch is not checked out. The laptop checkout is never touched.
  Fetch the result later with
  `git fetch ssh://<host><server-path> <branch>` and merge or inspect
  `FETCH_HEAD` yourself.
- **Running tasks written on the laptop.** On the server, when a queued task
  has a recorded `refs/gilir/<task>/base`, `gilir:drain` checks that the branch
  it would start from contains that commit. If it does not, the task is
  blocked with that reason instead of starting a worker on stale code.

Without `remote`, `gilir:write` and `gilir:launch` behave exactly as before and
no SSH commands are run.

## Launching tasks on an integration branch

`@gilir:launch <idea>` writes the tasks with `gilir:write`, then starts working
on them at once in a separate drain session on a new integration branch
`gilir/<short-name>` in its own worktree. The launch starts from the last
commit and leaves uncommitted changes in your checkout alone.

- `--branch <name>` joins an existing integration branch and its worktree
  instead of creating a new one. Two drains sharing a branch land one at a time.
- No finish flag keeps the integration branch when all tasks are done.
- `--land` merges the integration branch into the branch the launch started
  from, in that branch's worktree, if it is clean.
- `--pr` pushes the integration branch and opens one pull request against the
  branch the launch started from, with `gh` for GitHub or `glab` for GitLab. No
  remote or no known tool keeps the branch and reports why.
- If any launch task is blocked, the branch is kept and the report says what is
  needed.

The launching session is free as soon as the drain session starts.

## How `gilir:drain` is woken

The session that runs `gilir:drain` subscribes with `tools.gilir.subscribe`. The
plugin then prompts it to run a pass when:

- a worker it started goes idle, fails, is interrupted or is deleted, on this
  machine or in a box;
- a worker or one of its subagents asks a question or for permission;
- someone else changes a task in its scope. The plugin reads this from Gilir's
  event feed, so it works with `gilir serve` and `gilir service` alike and needs no
  hook files.

Events that arrive together, or during a pass, become one follow-up pass.
Subscriptions are kept in the plugin's storage and survive a restart: delivery
resumes, from where the feed was left, once OpenCode loads the plugin again, which
it does when a session or project is opened. An hourly automation covers missed
events, for example while Gilir is unreachable. `@gilir:drain stop` removes both.

Workers are top-level sessions started by `tools.gilir.start_worker`. They run on
OpenCode's default model unless you name another one, not on the model of the
session that runs `gilir:drain`. They run in Agent37 boxes when logged in, unless
the tool call passes `local: true` (the `--local` flag).

## Worker tools

The `gilir:drain` skill works on each worker only through these `tools.gilir.*` tools:

- `start_worker` starts a worker session in an existing worktree and returns its
  session ID. A worktree on a detached HEAD, as OpenCode creates them, needs
  `branch`: a name the agent bases on the task, which the tool creates first. With an Agent37 login it starts a box unless `local: true`.
  Optional `checkout` names the active checkout whose repository-ignored `.env*`
  files are copied to the box, and `projectID` names the worktree's OpenCode
  project when it is not the orchestrator's current one.
- `worker_status` takes `session` and returns the worker's `state` (`running`,
  `asking`, `finished`, `failed`, `interrupted`, `stopped` or `missing`), pending
  questions and permissions with their IDs and content (including those of
  subagents in the worktree), the last assistant text, any error and the
  worktree. `stopped` covers a server crash where the session is inactive,
  unfinished and has no outcome; it is reported once two checks some seconds
  apart agree.
- `message_worker` takes `session` and exactly one of: `prompt` (text),
  `answer` (`{ form, values }`), `permission` (`{ request, decision, message? }`
  where `decision` is `once`, `always` or `reject`), `cancel` (a pending
  question ID), or `interrupt: true`.
- `collect_worker` takes `session`, makes the worker's result available in the
  local worktree (already there for a local worker), and returns its worktree,
  HEAD and whether the worktree is clean. For a box worker, optional `target`
  pushes that local commit to the box and prompts the worker to merge or rebase
  onto it and test there.
- `close_worker` takes `session` and removes the worktree without force, and
  deletes a box once its last commit has been collected. It refuses with a
  clear reason when there is uncommitted, uncollected or unmerged work.

`worker_status` and `message_worker` need `opencode` on the `PATH` of the
OpenCode server for local queries and replies OpenCode's plugin API does not
expose. `collect_worker` and `close_worker` need `git`; boxes also use `ssh`,
`ssh-keygen`, `tar` and Node.js 20+ on the orchestrating machine.

## Development

```sh
bun install
bun run typecheck
bun test
```

To try a checkout, add its absolute path to `plugins` in `opencode.jsonc`.
