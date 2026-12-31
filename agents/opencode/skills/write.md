# Gilir Write

Turn what the user describes, or what this conversation settled, into Gilir tasks. Each task is a **brief** for a worker that starts with an empty context: it sees the title, the body, the comments and the repository, and nothing of this conversation. The brief carries the relevant context from here and leaves it nothing to decide again.

Run `gilir --help` before any other `gilir` command. Before writing, check existing tasks so new tasks depend on existing blockers instead of duplicating covered work.

Make small, reversible calls yourself. Ask the user with your recommendation only when an open decision changes the outcome; if they postpone it, keep that task in `backlog` with the question in the body.

When the user names an existing task, read it with `gilir show` and rewrite it with `gilir update`. For new tasks, create them in `backlog`, add any dependencies, and only then move settled tasks to `todo`: a queued task can be claimed before its dependency exists.

## Remote repository and commit

First call `tools.gilir.prepare_remote` with the checkout (the absolute path from `git rev-parse --show-toplevel`). It matches the repository on the server by its first commit and returns JSON:

- **`kind: "local"`:** no remote is configured; continue as before without the remote steps below.
- **`kind: "ambiguous"`:** show the candidates (`id`, `path`) and ask which one to use; retry with that `repository` ID or path.
- **`kind: "unknown"`:** ask whether to create the repository on the server at `suggestedPath` (or another absolute `createPath`); retry with `createPath` only after the user agrees.
- **`kind: "remote"`:** use `repository.id` for `gilir create --repo <id>` and remember `commit` as `expectedCommit`. If the user declines creation or the checkout has uncommitted changes, stop and ask them to commit, stash or discard those changes.

After creating or rewriting tasks, and before moving any to `todo`, call `tools.gilir.prepare_remote` again with the checkout, `repository`, the task IDs as `tasks`, and `expectedCommit`. It publishes each task's base commit under `refs/gilir/<task>/base` and the server branch. If it reports that the checkout moved, ask the user before continuing. Report any warnings (Git LFS or submodules are not transferred). When `gilir:launch` invoked this skill, leave the tasks in `backlog` for the launch to queue.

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
