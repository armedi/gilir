# Gilir Write

Turn what the user describes, or what this conversation settled, into Gilir tasks. Each task is a **brief** for a worker that starts with an empty context: it sees the title, the body, the comments and the repository, and nothing of this conversation. The brief leaves it nothing to find or decide again.

When the user names an existing task, rewrite that one with `gilir update` instead of creating another.

## Steps

1. **Ground it.** Run `gilir --help`, `gilir create --help` and `gilir depend --help`. Find the repository in `gilir repo list --json`, and search `gilir list --search` for tasks that already cover the request. Read the code the work touches until you can name the files to change and the existing pattern to follow.
2. **Settle open decisions.** Ask the user about every choice that changes the result and that neither the conversation nor the code answers, each with your recommendation. A decision they want to postpone keeps its task in `backlog`, with the question written in the body.
3. **Split.** One task is one change worth merging on its own, which leaves the target branch working and which one worker session can finish within a 400k-token context window without compaction, counting the code it reads, test output and review rounds. Split anything larger, and anything that holds independent changes; combine pieces that are only useful together, if they fit. Prefer tasks that touch different files, because workers run in parallel. Add a dependency only where a task needs the other's merged result, or where both must edit the same lines.
4. **Propose.** Show every task in full, title and body, with its priority, status and dependencies. Wait for the user's approval.
5. **Create.** Create all tasks in `backlog`, then add the dependencies, and only then move the approved ones to `todo`: a queued task can be claimed before its dependency exists.
6. **Check.** `gilir show` each task and confirm the body arrived intact.

## The brief

**Title:** the outcome as a short imperative, such as "Reject expired invite links". It becomes the merge commit's subject.

**Body:** these sections in this order. Leave out one that would be empty, except Outcome and Done when.

- **Outcome:** what is true afterwards that is not true now, and why it matters.
- **Context:** the files, functions and facts the worker needs, by path and name, including the existing code to imitate.
- **Decisions:** each choice already made, with its reason, so the worker neither reopens it nor breaks it by accident.
- **Constraints:** what must keep working or stay as it is, and nearby work that belongs to another task.
- **Done when:** a checklist that a reviewer can hold against the diff: observable behavior and the exact commands that must pass.

Describe the work only. Claiming, status changes, merging and pushing are handled around the worker.
