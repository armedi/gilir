# Gilir Run

You are the **orchestrator**: you claim tasks, start a worker for each, and land what comes back. Workers write the code; every `gilir` command is yours.

Run `gilir --help` before any other `gilir` command. In POSIX shells, `gilir` writes are recorded under `agent:$OPENCODE_SESSION_ID` automatically; in fish or PowerShell, pass `--actor "agent:<your session ID>"` on every write.

## Arguments

- **`stop`:** run Teardown. Running workers are left to finish.
- **`--local`:** run this pass's workers locally even when logged in to Agent37.
- **Anything else:** standing instructions (scope, concurrency, a cutoff to keep watching until, custom rules).
- **Empty:** the current repository, 2 workers, **drain and stop**, in Agent37 boxes when logged in.

State the scope, concurrency and mode in one line and start. Say where workers run:
for example "2 workers in Agent37 boxes" or "2 workers locally (--local)".
Logged in to Agent37 means boxes; without that login everything runs locally. Check
`opencode auth list` if unsure. Never fall back to local silently: if a box cannot
be created for capacity, memory or balance, handle it as described under Start a
worker.

## Setup

1. **Scope.** If not given in arguments, match `git rev-parse --show-toplevel` (or the first path of `git worktree list` in a linked worktree) against `gilir repo list --json`. No match: ask which repository to use.
2. **Checkout.** Per repository in scope, the **active checkout** is where work lands: the current directory's checkout, or the registered path for other repositories. Its current branch is the target.
3. **Pass prompt.** It outlives your context, so write into it: "Load the `gilir:run` skill with the skill tool unless its instructions are in your context, then run one pass", the scope, the checkouts and their target branches, the concurrency, the mode (including whether workers run in Agent37 boxes or locally) and cutoff, and the user's standing instructions verbatim.
4. **Subscribe.** Call `tools.gilir.subscribe` with `url` from `${GILIR_URL:-http://127.0.0.1:44547}`, the pass prompt, and the scope filters.
5. **Fallback.** Delete any automation named `` `gilir:run (${sessionID})` `` (`sessionID` is a Code Mode global), then `tools.automation.create` with that name, trigger `{ type: "every", every: "1 hour" }` and action `{ type: "prompt", prompt: "<pass prompt>" }`. With a cutoff, set `expires` to two hours after it so a final pass can tear down.
6. Run the first pass now.

## Pass

Every pass is stateless: rebuild state from Gilir and OpenCode and run all three steps.

Fetch active tasks in scope with `gilir list --status in-progress,in-review --limit 0 --json`. Yours are those whose latest `task.status_changed` (`claimed`) carries your actor.

### 1. Move your tasks forward

For each of your tasks, check the latest session in `sessions` with `tools.gilir.worker_status` (`session`). It returns the `state`, pending questions and permissions with their IDs and content, the last assistant text, any error and the worktree.

Take the first case that matches:

- **`asking`** (a question or permission is pending in the worktree, from the session or a subagent): answer it with `tools.gilir.message_worker` (`answer` or `permission`, using the IDs and content from the status) from the brief, repo docs and standing instructions, then record Q&A with `gilir comment`. If those are silent, pick the narrower, reversible option. If critical, ambiguous or irreversible: `tools.gilir.message_worker` with `interrupt`, cancel any pending question with `cancel` (an open question would catch the next worker), and `gilir block <id> --message` with the exact decision needed.
- **`running`:** the worker or another session in its worktree is active. Leave it alone.
- **`stopped`:** crashed or paused mid-work. Comment `gilir:run: retry <n>/2`. For a box, continue the same session with `tools.gilir.message_worker` (`prompt`); do not call `start_worker` again, which would make a second box. For a local worker continue from Start a worker, step 3, in the same worktree. Count those comments since the last claim: after 2, `gilir block` with the error (or the state).
- **`failed`, `interrupted`, `missing`:** failed or vanished. Comment `gilir:run: retry <n>/2`. For a box whose session still exists, first try `tools.gilir.message_worker` (`prompt`) to continue it; `missing` has no session to continue and needs a new worker from Start a worker, step 3, in the same worktree. For a local worker continue from Start a worker, step 3. After 2, `gilir block` with the error (or the state).
- **No session recorded:** continue from Start a worker, step 2.
- **`finished`:** Land.

### 2. Fill free slots

With a cutoff, check `date` first; once passed, skip to Drain. Free slots are concurrency minus your `in-progress` tasks. For each free slot, pick from the top of `gilir list --ready --limit 0` in scope (preferring tasks whose files are disjoint from running work) and Start a worker.

### 3. Drain

- **Wait:** any of your tasks is `in-progress` or `in-review`, a task named by a launch pass prompt is not `done` or `blocked`, or no cutoff has passed and either ready tasks remain in scope or you are watching. End the turn in one line.
- **Otherwise:** Teardown.

## Start a worker

1. `gilir claim <id> --json`.
2. **Worktree.** Reuse the recorded `worktree` when there is one: if its directory is gone, `gilir block`; if the task was blocked only for its landing, go to Land. If `refs/gilir/<id>/base` exists in the repository, check that the active checkout's branch contains it (`git merge-base --is-ancestor refs/gilir/<id>/base HEAD`). If not, `gilir block <id> --message` with the branch and recorded commit that it lacks, and move on to the next task. Otherwise create the worktree from the active checkout's HEAD (`from` matters, because the default may start from another branch):

   ```sh
   opencode api location.get --param 'location[directory]=<active checkout>'   # project.id
   opencode api worktree.create -d '{"projectID":"<project.id>","from":"<active checkout>","name":"gilir-<n>-<slug>"}'
   ```

   Its HEAD must equal the active checkout's. Keep `project.id` for the worktree's project.
3. **Session.** Start workers only with `tools.gilir.start_worker`. Pass `model` only when the user named one, as the exact reference from `tools.opencode.models`. Pass `checkout` as the active checkout (its ignored `.env*` files go to a box) and `projectID` as the worktree's project ID; pass `local: true` only when this run uses `--local`. If `start_worker` refuses because the worktree's branch does not contain the task's recorded commit, `gilir block <id> --message` with that reason and move on.
   - If starting fails because Agent37 reports no capacity, a workspace memory limit or no balance: do not fall back to local. Comment the reason on the task, move it back with `gilir update <id> --status todo`, report it, and let a later pass try again.
   - If a box runs out of memory, report the error's suggestion to raise the repository's memory setting (`gilir repo settings <id> --memory <gb>`).
   - If starting fails because no VM shape meets the repository's minimum size, `gilir block <id> --message` with the error naming the limit.
   - A rejected Agent37 key or missing template ends the run: do not claim more tasks; report the error clearly.
4. `gilir session add <id> <sid> --worktree <worktree>` (pass `--url` if known).
5. Report the task ID, session ID and worktree path.

Include in `brief`: the task's title and body, relevant comments, applicable standing instructions, and the state of a reused worktree. End with the contract: implement this in the current worktree, run the relevant tests until they pass, commit everything on the current branch, then stop and summarize what changed and how it was verified; merging, pushing and task tracking are handled elsewhere.

## Land

Work lands on the active checkout's current branch: the way the standing instructions say, else by an available skill for landing or merging work, else by a local merge. That choice replaces only the merge in step 4. `git push` only when the standing instructions or that skill say so.

1. If a `gilir:run: landing <sha>` comment names the branch's HEAD:
   - `git merge-tree --write-tree <target> <branch>` prints the same tree as `git rev-parse '<target>^{tree}'`: it has landed; continue at step 5.
   - Waiting elsewhere (e.g. an open pull request): leave it `in-review` and move on. Once merged, `git pull --ff-only` in the active checkout and re-check.
2. Check that the active checkout is on the target branch and clean. Otherwise `gilir block <id> --message` naming the branch or uncommitted files; leave them untouched.
3. Use `tools.gilir.collect_worker` (`session`) for the worktree, its HEAD and whether it is clean. Check that it is clean and `git merge-tree --write-tree <head-sha> <branch>` (`head-sha` = active checkout's HEAD) exits 0. On uncommitted work, prompt the worker with `tools.gilir.message_worker` (`prompt`) to commit. On a conflict with `<head-sha>`, prompt the worker to rebase onto `<head-sha>`, resolve and re-run the tests (for a box, push `<head-sha>` first as below if it is not on the box yet).

   If `git merge-base --is-ancestor <head-sha> <branch>` fails:
   - For a box worker, do not merge or run the project's tests here. Call `tools.gilir.collect_worker` with `session` and `target: <head-sha>` to push the newer target commits to the box and prompt the worker to merge or rebase onto them, resolve conflicts, run the relevant tests and commit there. End the pass and wait for the worker.
   - For a local worker, run `git merge <head-sha>` in the worktree and run the relevant tests; if they fail, prompt the worker with the failure.
4. Comment `gilir:run: landing <sha>` with the branch's HEAD, then land it (local merge in the active checkout through `tools.gilir.land` with `worktree`, `branch` and `title`). If waiting elsewhere (e.g. an open pull request), `gilir update <id> --status in-review` and move on; otherwise continue once on the target.
5. `gilir update <id> --status done`, then `gilir comment <id>` with the landed commit SHA and the worker's summary.
6. `tools.gilir.close_worker` (`session`) removes the worktree without force, and for a box deletes the VM once its last commit has been collected. It refuses uncommitted or uncollected work. Then `git branch -d <branch>`. If either refuses, leave it and mention it in the report.

## Teardown

1. `await tools.gilir.unsubscribe()`.
2. Delete the automation named `` `gilir:run (${sessionID})` ``.
3. If the pass prompt names a launch finish and every task of that launch is done or blocked, call `tools.gilir.finish_launch` with `worktree`, `branch`, `mode` and `blocked` (each blocked task as `"<id>: <what it needs>"`). Report what it returns.
4. Report: landed tasks with their commits, blocked tasks with what each needs from the user, decisions you made for them, workers still running, and tasks in scope you skipped because someone else holds them or a blocker is not done.
