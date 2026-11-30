# Gilir manual

Gilir is a task queue for coding agents. This manual carries the workflows and
invariants; for flags and arguments, run `gilir --help` or
`gilir <command> --help`.

## IDs

`<task_id>` is the full task ID, including the `GILIR-` prefix. Project,
repository and comment IDs are bare positive integers.

## Working a task

The brief in your opening message is the task as dispatched. Run
`gilir show <task_id>` for later comments, and when resuming a prior attempt,
read its `sessions` and `activity` before editing.

Work in the OpenCode worktree listed on the task's latest session, not in the
repository's main checkout. Gilir neither creates nor tracks branches. The
worktree is reused for every attempt, and Gilir never deletes it.

### Updating a task

Tag every write with your own actor. Comment edit and removal require the actor
that wrote the comment. A dispatched parent reads its session ID from
`sessions` in `gilir show <task_id>`; a subagent uses its own.

```sh
task_id='<task_id>'
session_id=ses_your_opencode_session
gilir comment "$task_id" "Progress: parser and tests are in place." --actor "agent:$session_id"
```

If you cannot continue, block the task instead of finishing it:

```sh
gilir block "$task_id" --message "Waiting on the **ledger** migration." --actor "agent:$session_id"
gilir unblock "$task_id" --message "Migration landed." --actor "agent:$session_id"
```

A blocked task is never dispatched, and a run that finishes while the task is
blocked stays `in-progress`, so its dependents stay held. Unblocking an idle
`in-progress` task returns it to `todo`, ahead of other tasks at the same
priority.

When the work is ready, move the task to review:

```sh
gilir update "$task_id" --status in-review --actor "agent:$session_id"
```

A successful run also moves the task to `in-review`; a failed one leaves it
`in-progress` marked `error`, and moving it back to `todo` retries it.

## Human-requested queue and planning work

Only do these when the human asks.

```sh
gilir repo add /srv/payments                 # auto-creates project "payments"
gilir repo add /srv/payments --project 3     # links an existing project
gilir repo list                              # every repo with its project_ids
gilir create "Fix rounding" --repo 1 --status todo --priority high
gilir depend '<task_id>' '<blocker_task_id>' # the first task waits for the second
gilir delete '<task_id>'
```

- Repository paths resolve on the service host, not yours. A repository shared
  by several projects needs `--project` on `create`; a single-project
  repository infers it.
- `create` defaults to `backlog`; `--status todo` enqueues it.
- `depend` requires both tasks in one project. A dependency clears when the
  blocker reaches `in-review` or `done`, so a blocked blocker keeps dependents
  waiting.
- `delete` refuses a task with a reserved dispatch attempt or with dependents.
  The audit history survives.
- Queue controls run only on the machine hosting the service, never through a
  remote `GILIR_URL`: `gilir service status`, `gilir service pause`,
  `gilir service resume`, `gilir service concurrency 2`.
- `gilir self-update` replaces the binary under the running service. When a
  task needs a newer release, tell the human rather than running it.

### Writing task bodies

The body becomes the implementer's brief. The implementer is usually a smaller
model with none of your context and weaker judgement than yours, so write a
self-contained brief that leaves it no design decisions. Record every decision
already made, with its reason, so it is carried out rather than reopened:

- **Decisions:** approach, naming, data shapes, API and CLI surface, and
  rejected alternatives with why.
- **Where:** exact files, functions, types, and existing code to pattern after.
- **Steps:** in order, when the change spans more than one place.
- **Constraints:** what must not change, conventions, known pitfalls.
- **Out of scope:** adjacent work to leave alone.
- **Done when:** tests to add or update, and commands that must pass.
- **Open questions:** anything undecided, with an instruction to block the task
  until a human answers.

A long brief beats a guess.

## Human-requested reviews

Review only when the human asks, and never approve a task you worked on.
Approval moves an `in-review` task to `done`. Requesting changes requires a
message, returns the task to `todo`, marks it `changes-requested`, and records
the message as a comment:

```sh
gilir approve '<task_id>' --actor "agent:$session_id"
gilir request-changes '<task_id>' --message "Add a rounding test." --actor "agent:$session_id"
```
