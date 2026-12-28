///|
pub fn skill_markdown() -> String {
  (
    #|# Gilir manual
    #|
    #|Gilir is a task queue for coding agents: tasks, their dependencies, their
    #|comments and a record of the sessions that worked on them. It never starts,
    #|watches or stops an agent. Whoever works a task, a person, an agent or an
    #|orchestrator, moves it through its states with the commands below. This manual
    #|carries the workflows and invariants; for flags and arguments, run
    #|`gilir --help` or `gilir <command> --help`.
    #|
    #|## IDs
    #|
    #|`<task_id>` is the full task ID, including the `GILIR-` prefix. Project,
    #|repository and comment IDs are bare positive integers. Session IDs are whatever
    #|your harness calls its sessions; Gilir stores them as given.
    #|
    #|## Task states
    #|
    #|Every task is in exactly one state:
    #|
    #|- `backlog`: written down, not queued.
    #|- `todo`: queued. It is *ready* once every direct blocker is `done`.
    #|- `in-progress`: claimed; someone is working on it.
    #|- `blocked`: cannot proceed; `status_detail` says why.
    #|- `in-review`: the work is finished and waits for a verdict.
    #|- `done`: accepted.
    #|
    #|Only `done` clears a dependency. Work in review may still change, so it keeps
    #|its dependents waiting.
    #|
    #|`gilir update <task_id> --status <status>` sets any state directly. Steps with
    #|a rule of their own keep it, whichever command spells them:
    #|
    #|- into `blocked` needs `--message`, and only from `todo`, `in-progress` or
    #|  `in-review`; the message becomes `status_detail` until the task leaves
    #|  `blocked`.
    #|- `in-review` to `todo` needs `--message`: the changes to make.
    #|
    #|Those messages are also recorded as comments.
    #|
    #|## Finding work
    #|
    #|`gilir list --ready` prints the tasks that can be claimed now, in the order to
    #|take them: urgent, high, medium, low, then oldest first. Narrow it with `--repo`,
    #|`--project` or `--priority`.
    #|
    #|Plain `gilir list` shows everything except `backlog` and `done`, most urgent
    #|first, capped at 30 rows. `--all` widens it to every status, `--status <s1,s2>`
    #|selects states, and `--search <query>` matches every term case-insensitively
    #|across title, body and status detail in all states. `--limit <n>` changes the
    #|cap and `--limit 0` removes it. Rows are summaries; `gilir show <task_id>` has
    #|the body, comments, sessions and activity.
    #|
    #|## Working a task
    #|
    #|Tag every write with your own actor. Editing or removing a comment requires the
    #|actor that wrote it.
    #|
    #|```sh
    #|export GILIR_ACTOR="agent:$session_id"
    #|
    #|gilir claim "$task_id" --session "$session_id" --worktree "$PWD" --json
    #|```
    #|
    #|The export lasts only as long as its shell. If your harness runs each command in
    #|a new one, pass `--actor "agent:$session_id"` on every write instead; a write
    #|with neither is recorded as `user`.
    #|
    #|`claim` moves a ready task from `todo` to `in-progress` and returns the whole
    #|brief in one call: body, comments, blockers, repository path, recorded worktree
    #|and earlier sessions. It is atomic: of two callers exactly one wins. A conflict
    #|means the task was taken, moved, or still has a blocker that is not `done`; pick
    #|another one. If earlier sessions or comments exist, read them before editing:
    #|the task has been tried or reviewed before.
    #|
    #|`--session`, `--worktree` and `--url` are optional records for whoever looks at
    #|the task later. When a further session takes over the same task, record it with
    #|`gilir session add "$task_id" "$session_id" --worktree <path>`. Neither command
    #|creates a worktree or a session, and recording one never changes the status.
    #|
    #|```sh
    #|gilir comment "$task_id" "Parser and tests are in place."
    #|gilir update "$task_id" --status in-review
    #|gilir block "$task_id" --message "Needs the **ledger** credentials."
    #|gilir unblock "$task_id" --message "Credentials are in the vault."
    #|```
    #|
    #|- Move finished work to `in-review` yourself; nothing else will.
    #|- Block a task you cannot continue without a person, and say exactly what you
    #|  need. `unblock` returns it to `todo`, so it has to be claimed again.
    #|- To give up a claim without blocking, move the task back to `todo`.
    #|
    #|## Reviewing
    #|
    #|Review only when asked to, and not work you did yourself unless your
    #|instructions say so.
    #|
    #|```sh
    #|gilir approve "$task_id"                                          # in-review -> done
    #|gilir request-changes "$task_id" --message "Add a rounding test." # in-review -> todo
    #|```
    #|
    #|## Planning work
    #|
    #|Only do these when the human asks.
    #|
    #|```sh
    #|gilir repo add /srv/payments                 # auto-creates project "payments"
    #|gilir repo add /srv/payments --project 3     # links an existing project
    #|gilir repo list                              # every repo with its project_ids
    #|gilir create "Fix rounding" --repo 1 --status todo --priority high
    #|gilir depend '<task_id>' '<blocker_task_id>' # the first task waits for the second
    #|gilir delete '<task_id>'
    #|```
    #|
    #|- Repository paths resolve on the service host, not yours. A repository shared
    #|  by several projects needs `--project` on `create`; a single-project
    #|  repository infers it.
    #|- `create` defaults to `backlog`; `--status todo` queues it.
    #|- `depend` requires both tasks in one project and refuses a cycle.
    #|- `delete` refuses a task that others depend on. The audit history survives.
    #|- A task's repository cannot change once a worktree is recorded on it.
    #|- `gilir service` commands act on the machine hosting the service, never on a
    #|  remote `GILIR_URL`.
    #|- `gilir self-update` replaces the binary under the running service. When a
    #|  task needs a newer release, tell the human rather than running it.
    #|
    #|### Writing task bodies
    #|
    #|The body becomes the implementer's brief. The implementer has none of your
    #|context and weaker judgement than yours, so the brief leaves it nothing to find
    #|or decide again: the outcome, the files and facts it needs, every decision
    #|already made with its reason, constraints, and completion criteria.
    #|
    #|## Hooks
    #|
    #|Hooks run a command or call a URL when something changes in Gilir. Managed
    #|`gilir service` loads one hook object per `*.json` file from
    #|`$XDG_DATA_HOME/gilir/hooks/` (default `~/.local/share/gilir/hooks/`);
    #|non-`.json` files are ignored. After adding, editing or removing a file, run
    #|`gilir service reload` on the host. Standalone `gilir serve` loads hooks only
    #|when `GILIR_HOOKS` points to a JSON array file (which overrides the default
    #|folder if set on `gilir service`).
    #|
    #|```json
    #|{"name": "notify", "events": ["task.status_changed"], "command": ["/path/to/hook.sh"]}
    #|```
    #|
    #|- Fields: `name` (cursor key, unique across files), optional `events`
    #|  (defaults to task, dependency and session events), and exactly one of
    #|  `command` (argv array, no shell, event JSON on stdin) or `url` (HTTP POST).
    #|- Envelope: `{"id", "timestamp", "actor", "type", "data"}`. For
    #|  `task.status_changed`, `data` has `task_id`, `old`, `new`, `reason`, `detail`.
    #|  Other key events: `task.created`, `task.commented`, `session.linked`.
    #|- **30s timeout and process-group kill:** finish synchronously within 30s, and
    #|  trigger long work via an async HTTP/API call before exiting 0. Gilir runs
    #|  command hooks in their own process group and sends `SIGKILL` to the group on
    #|  exit, terminating backgrounded children.
    #|- New hooks start at the latest event (no history replay). Delivery is
    #|  at-least-once with backoff retry (blocking only that hook's cursor). Command
    #|  hooks receive `GILIR_ACTOR=hook:<name>`, `GILIR_EVENT_ID` and the service's
    #|  own `GILIR_URL`, and never receive their own writes back.
  ) +
  "\n"
}
