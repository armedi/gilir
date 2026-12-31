# Gilir Launch

Turn an idea into Gilir tasks and start working on them at once on an integration branch. The branch you are on stays untouched; the result is one branch that can be kept, merged or turned into one pull request.

Run `gilir --help` before any other `gilir` command. In POSIX shells, `gilir` writes are recorded under `agent:$OPENCODE_SESSION_ID` automatically; in fish or PowerShell, pass `--actor "agent:<your session ID>"` on every write.

## Arguments

- **`--land`:** when every launch task is done, merge the integration branch into the branch the launch started from.
- **`--pr`:** when every launch task is done, push the integration branch and open one pull request against the branch the launch started from.
- **`--branch <name>`:** join an existing integration branch instead of creating `gilir/<short-name>`.
- **The rest:** the idea, plus any standing instructions for the workers.

Without `--land` or `--pr`, keep the integration branch. A blocked task always keeps it.

## Steps

1. **Checkout.** Run `git status --porcelain` in the current checkout. If it prints anything, stop and ask the user to commit, stash or discard those changes first; the tasks would otherwise start without them.
2. **Tasks.** Load the `gilir:write` skill with the skill tool and write the tasks for the idea as briefs. Create them in `backlog` and record each new task ID from the `gilir create ... --json` result; do not move them to `todo` yet, so no other run claims them. If no tasks were written, stop.
3. **Start.** Call `tools.gilir.start_launch` with the checkout, the new task IDs, the finish `mode` (`keep`, `land` or `pr`), a short `title`, the idea as `instructions`, and either a short `name` for a new branch or `branch` when `--branch` was given. It creates or joins the integration branch and its worktree and starts a separate top-level run session there. On failure, leave the tasks in `backlog` and report the error.
4. **Queue.** Move the new tasks to `todo` (`gilir update <id> --status todo`) now that the branch and run session are ready. The run session waits while they are in `backlog` or `todo`.
5. **Report.** Give the branch, worktree, task IDs, finish mode and run session ID in one line. You are free again; the run session continues on its own.
