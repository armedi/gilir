# Gilir Write

Turn what the user describes, or what this conversation settled, into Gilir tasks. Each task is a **brief** for a worker that starts with an empty context: it sees the title, the body, the comments and the repository, and nothing of this conversation. The brief carries the relevant context from here and leaves it nothing to decide again.

Run `gilir --help` before any other `gilir` command. Before writing, check existing tasks so new tasks depend on existing blockers instead of duplicating covered work.

Make small, reversible calls yourself. Ask the user with your recommendation only when an open decision changes the outcome; if they postpone it, keep that task in `backlog` with the question in the body.

When the user names an existing task, read it with `gilir show` and rewrite it with `gilir update`. For new tasks, create them in `backlog`, add any dependencies, and only then move settled tasks to `todo`: a queued task can be claimed before its dependency exists. When `gilir:launch` loaded this skill, leave them all in `backlog`; it queues them.

## Remote

Before creating tasks, call `tools.gilir.prepare_remote` with the checkout's top-level path. On `kind: "local"`, skip the rest of this section. On `ambiguous` or `unknown`, follow its `message`; if the user declines to create the repository, stop.

On `remote`, create the tasks with `--repo <repository.id>`, the server's ID. Before moving any to `todo`, call it again with `repository` set to that ID, the new and rewritten tasks as `tasks`, and the first call's `commit` as `expectedCommit`: this pins each task to the code its brief describes. Report any warnings.

## Sizing

One task is one change worth merging on its own, which leaves the target branch working and which one worker session can finish within a 400k-token context window without compaction, counting the code it reads, test output and review rounds. Split anything larger, and anything that holds independent changes; combine pieces that are only useful together, if they fit. Prefer tasks that touch different files, because workers run in parallel. Add a dependency only where a task needs the other's merged result, or where both must edit the same lines.

## The brief

**Title:** the outcome as a short imperative, such as "Reject expired invite links". It becomes the merge commit's subject.

**Body:** these sections in this order. Leave out one that would be empty, except Outcome and Done when.

- **Outcome:** what is true afterwards that is not true now, and why it matters.
- **Context:** relevant files, functions and facts from this conversation, by path and name.
- **Decisions:** each choice already made, with its reason, so the worker neither reopens it nor breaks it by accident.
- **Constraints:** what must keep working or stay as it is, and nearby work that belongs to another task.
- **Done when:** a checklist that a reviewer can hold against the diff: observable behavior and the exact commands that must pass.

Describe the work only. Claiming, status changes, merging and pushing are handled around the worker.
