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
| `gilir:run` | When you mention it: `@gilir:run`, `@gilir:run only payments, 3 workers`, `@gilir:run stop` |
| `gilir:template` | When you mention it: `@gilir:template` builds or refreshes an Agent37 VM template |
| `gilir:launch` | When you mention it: `@gilir:launch <idea>`, with `--land`, `--pr` or `--branch <name>` |

A `gilir` skill installed as a file, for example with `npx skills add`, takes
precedence over the plugin's. Remove it to use the plugin's version.

The plugin also sets `GILIR_ACTOR` to `agent:<session-id>` in agent shell commands
that mention `gilir`, so writes are recorded under the session that made them.
Commands you type yourself keep the default actor. This works in POSIX shells; in
any other, agents have to pass `--actor`.

## Build an Agent37 template

Agent37 is optional. `gilir:run` still uses local worktrees. A template saves
the tool installation and OpenCode setup for future task VMs (boxes).

1. Run `opencode auth login`, select **Agent37** and enter your API key.
   The plugin reads only the active OpenCode login. Keep the key out of
   environment variables, plugin options and chat.
2. Review your global OpenCode config and skills before uploading them.
   **Keys written inline in config end up in the template and every box
   created from it.** Treat the template as private.
3. Ask OpenCode for `@gilir:template`. It calls `tools.gilir.build_template({})`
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
in `gilir/agent37/`. Only the local Agent37 tunnel process receives the API
key in its environment.

The template starts from `agent37-ubuntu` with Docker and Compose. It adds Git,
the SSH client, jq, Node.js, Bun and the local OpenCode version. It copies
the global `opencode.json` / `opencode.jsonc` (or `OPENCODE_CONFIG`), global
instructions, agents, commands, skills, tools and plugins, plus `~/.agents/skills`.
It honors `XDG_CONFIG_HOME` and leaves project settings alone. It removes
`opencode-gilir` from the copied plugin list so boxes cannot start builds,
installs the remaining configured package plugins with `opencode plugin add`,
then loads OpenCode to check them. The OpenCode login store,
`.env*` files, symlinks and `node_modules` are excluded.

## Launching tasks on an integration branch

`@gilir:launch <idea>` writes the tasks with `gilir:write`, then starts working
on them at once in a separate run session on a new integration branch
`gilir/<short-name>` in its own worktree. The branch and worktree you launched
from stay untouched. If the checkout has uncommitted changes, the launch stops
and asks.

- `--branch <name>` joins an existing integration branch and its worktree
  instead of creating a new one. Two runs sharing a branch land one at a time.
- No finish flag keeps the integration branch when all tasks are done.
- `--land` merges the integration branch into the branch the launch started
  from, in that branch's worktree, if it is clean.
- `--pr` pushes the integration branch and opens one pull request against the
  branch the launch started from, with `gh` for GitHub or `glab` for GitLab. No
  remote or no known tool keeps the branch and reports why.
- If any launch task is blocked, the branch is kept and the report says what is
  needed.

The launching session is free as soon as the run session starts.

## How `gilir:run` is woken

The session that runs `gilir:run` subscribes with `tools.gilir.subscribe`. The
plugin then prompts it to run a pass when:

- a worker it started goes idle, fails, is interrupted or is deleted;
- a worker or one of its subagents asks a question or for permission;
- someone else changes a task in its scope. The plugin reads this from Gilir's
  event feed, so it works with `gilir serve` and `gilir service` alike and needs no
  hook files.

Events that arrive together, or during a pass, become one follow-up pass.
Subscriptions are kept in the plugin's storage and survive a restart: delivery
resumes, from where the feed was left, once OpenCode loads the plugin again, which
it does when a session or project is opened. An hourly automation covers missed
events, for example while Gilir is unreachable. `@gilir:run stop` removes both.

Workers are top-level sessions started by `tools.gilir.start_worker`. They run on
OpenCode's default model unless you name another one, not on the model of the
session that runs `gilir:run`.

## Worker tools

The `gilir:run` skill works on each worker only through these `tools.gilir.*` tools:

- `start_worker` starts a worker session in an existing worktree and returns its
  session ID. Its input is unchanged.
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
  HEAD and whether the worktree is clean.
- `close_worker` takes `session` and removes the worktree without force. It
  refuses with a clear reason when there is uncommitted or unmerged work.

`worker_status` and `message_worker` need `opencode` on the `PATH` of the
OpenCode server for the queries and replies OpenCode's plugin API does not expose.
`collect_worker` and `close_worker` need `git`.

## Development

```sh
bun install
bun run typecheck
bun test
```

To try a checkout, add its absolute path to `plugins` in `opencode.jsonc`.
