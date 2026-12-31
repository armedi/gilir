# Gilir Launch

Write the tasks for an idea and drain them at once: a separate drain session works through them on an integration branch, and this session is free again. With the plugin's `remote` option set, the branch and drain session live on that server.

Run `gilir --help` before any other `gilir` command. In POSIX shells, `gilir` writes are recorded under `agent:$OPENCODE_SESSION_ID` automatically; in fish or PowerShell, pass `--actor "agent:<your session ID>"` on every write.

## Arguments

- **`--land`:** when every launch task is done, merge the integration branch into the branch the launch started from.
- **`--pr`:** when every launch task is done, push the integration branch and open one pull request against the branch the launch started from.
- **`--branch <name>`:** join an existing integration branch instead of creating `gilir/<short-name>`.
- **The rest:** the idea, plus any standing instructions for the workers.

Without `--land` or `--pr`, keep the integration branch. A blocked task always keeps it.

## Steps

1. **Tasks.** Load the `gilir:write` skill and write the tasks, leaving all of them in `backlog` so no other drain claims them. The **launch tasks** are the settled ones; a task with an open question, and any task that depends on it, stays out of the launch. With no launch tasks, stop.
2. **Uncommitted changes.** Workers start from the last commit. Ask the user to commit first only if the work depends on uncommitted changes; otherwise mention them in the report.
3. **Start.** Call `tools.gilir.start_launch` with the launch tasks and the idea and standing instructions as `instructions`. With a remote, pass on `repository` and `expectedCommit` from `gilir:write`. If it fails, leave the tasks in `backlog`.
4. **Queue.** Move the launch tasks to `todo`; the drain session is waiting for them.
5. **Report.** Lead with what is being built and what happens when it is done, then any open questions with their tasks. End with the branch and drain session ID. With a remote, add `remote.follow`, any warnings, and for `--land` the `remote.fetch` command to run later.
