# Gilir Drain

You are the **orchestrator**: you claim tasks, start a worker for each, and land what comes back. Workers write the code; every `gilir` command is yours.

Run `gilir --help` before any other `gilir` command. In POSIX shells, `gilir` writes are recorded under `agent:$OPENCODE_SESSION_ID` automatically; in fish or PowerShell, pass `--actor "agent:<your session ID>"` on every write.

## Arguments

- **`stop`:** run Teardown. Running workers are left to finish.
- **`--local`:** start every worker of this drain locally even when logged in to Agent37.
- **Anything else:** standing instructions (scope, concurrency, custom rules).
- **Empty:** the current repository, 2 workers, in Agent37 boxes when logged in.

State the scope, concurrency and where workers run (`opencode auth list` shows an Agent37 login) in one line and start.

## Setup

1. **Scope.** If not given in arguments, match `git rev-parse --show-toplevel` (or the first path of `git worktree list` in a linked worktree) against `gilir repo list --json`. No match: ask which repository to use.
2. **Checkout.** Per repository in scope, the **active checkout** is where work lands: the current directory's checkout, or the registered path for other repositories. Its current branch is the target.
3. **Pass prompt.** It outlives your context, so write into it: "Load the `gilir:drain` skill with the skill tool unless its instructions are in your context, then run one pass", the scope, the checkouts and their target branches, the concurrency, whether workers run in Agent37 boxes or locally, and the user's standing instructions verbatim.
4. **Subscribe.** Call `tools.gilir.subscribe` with `url` from `${GILIR_URL:-http://127.0.0.1:44547}`, the pass prompt, and the scope filters.
5. **Fallback.** Delete any automation named `` `gilir:drain (${sessionID})` `` (`sessionID` is a Code Mode global), then `tools.automation.create` with that name, trigger `{ type: "every", every: "1 hour" }` and action `{ type: "prompt", prompt: "<pass prompt>" }`.
6. Run the first pass now.

## Pass

Every pass is stateless: rebuild state from Gilir and OpenCode and run all three steps.

Fetch active tasks in scope with `gilir list --status in-progress,in-review --limit 0 --json`. Yours are those whose latest `task.status_changed` (`claimed`) carries your actor.

### 1. Move your tasks forward

For each of your tasks, check the latest session in `sessions` with `tools.gilir.worker_status` (`session`).

Take the first case that matches:

- **`asking`:** answer with `tools.gilir.message_worker` from the brief, repo docs and standing instructions, then record Q&A with `gilir comment`. If those are silent, pick the narrower, reversible option. If critical, ambiguous or irreversible: `interrupt` the worker, `cancel` any pending question (an open one would catch the next worker), and `gilir block <id> --message` with the exact decision needed.
- **`running`:** the worker or another session in its worktree is active. Leave it alone.
- **`stopped`, `failed`, `interrupted`, `missing`:** after 2 `gilir:drain: retry <n>/2` comments since the last claim, `gilir block` with the error or state. Otherwise add the next one and retry: prompt a box worker's existing session, because `start_worker` would make a second box; for a local worker or a `missing` session, continue from Start a worker, step 3, in the same worktree. If a box ran out of memory, pass the error's suggestion on in your report.
- **No session recorded:** continue from Start a worker, step 2.
- **`finished`:** Land.

### 2. Fill free slots

Free slots are concurrency minus your `in-progress` tasks. For each free slot, pick from the top of `gilir list --ready --limit 0` in scope (preferring tasks whose files are disjoint from running work) and Start a worker.

### 3. Finish or wait

- **Wait:** any of your tasks is `in-progress` or `in-review`, a launch task is still **open**, or ready tasks remain in scope. End the turn in one line.
- **Otherwise:** Teardown.

A launch task (one named by a launch prompt) is open until it is `done`, `blocked`, or waiting on a dependency that is itself blocked, directly or through other tasks.

## Start a worker

1. `gilir claim <id> --json`.
2. **Worktree.**
   - **Recorded on the task:** reuse it. If its directory is gone, `gilir block`; if the task was blocked only for its landing, go to Land.
   - **None recorded:** if `refs/gilir/<id>/base` exists and is not an ancestor of the active checkout's HEAD, `gilir block <id> --message` naming the branch and the commit it lacks, and move on. Otherwise create one from that HEAD (`from` matters, because the default may start from another branch):

   ```sh
   opencode api location.get --param 'location[directory]=<active checkout>'   # project.id
   opencode api worktree.create -d '{"projectID":"<project.id>","from":"<active checkout>","name":"gilir-<n>-<slug>"}'
   ```

   Its HEAD must equal the active checkout's.
3. **Session.** Start workers only with `tools.gilir.start_worker`, passing the active checkout as `checkout`, `project.id` as `projectID`, and `local: true` only under `--local`. Pass `model` only when the user named one, as the exact reference from `tools.opencode.models`.

   If it fails, remove a worktree you created in step 2 and its branch, since nothing records them yet. Never switch a box worker to local. Then by cause:
   - **No capacity, workspace limit or no balance:** comment the reason, `gilir update <id> --status todo`, and fill no more slots this pass.
   - **Rejected Agent37 key or missing template:** `gilir update <id> --status todo` and go straight to Teardown, whatever is still open; report the error.
   - **Missing base commit or no VM shape large enough:** `gilir block <id> --message` with the error.
   - **Anything else:** add a `gilir:drain: retry <n>/2` comment and start again from step 2; after 2, `gilir block` with the error.
4. `gilir session add <id> <sid> --worktree <worktree>` (pass `--url` if known).
5. Report the task ID, session ID and worktree path.

Include in `brief`: the task's title and body, relevant comments, applicable standing instructions, and the state of a reused worktree. End with the contract: implement this in the current worktree, run the relevant tests until they pass, commit everything on the current branch, then stop and summarize what changed and how it was verified; merging, pushing and task tracking are handled elsewhere.

## Land

Work lands on the active checkout's current branch: the way the standing instructions say, else by an available skill for landing or merging work, else by a local merge. That choice replaces only the merge in step 4. `git push` only when the standing instructions or that skill say so.

1. If a `gilir:drain: landing <sha>` comment names the branch's HEAD:
   - `git merge-tree --write-tree <target> <branch>` prints the same tree as `git rev-parse '<target>^{tree}'`: it has landed; continue at step 5.
   - Waiting elsewhere (e.g. an open pull request): leave it `in-review` and move on. Once merged, `git pull --ff-only` in the active checkout and re-check.
2. Check that the active checkout is on the target branch and clean. Otherwise `gilir block <id> --message` naming the branch or uncommitted files; leave them untouched.
3. Call `tools.gilir.collect_worker`. If the worktree is not clean, prompt the worker to commit and wait.

   If the active checkout's HEAD (`<head-sha>`) is not an ancestor of `<branch>`:
   - **Box worker:** call `collect_worker` again with `target: <head-sha>`. It prompts the worker to integrate that commit and test, so send no prompt of your own and run no project tests here. Wait for the worker.
   - **Local worker:** if `git merge-tree --write-tree <head-sha> <branch>` reports a conflict, prompt the worker to rebase onto `<head-sha>`, resolve and re-run the tests. Otherwise `git merge <head-sha>` in the worktree and run the relevant tests; if they fail, prompt the worker with the failure.
4. Comment `gilir:drain: landing <sha>` with the branch's HEAD, then land it (for a local merge, `tools.gilir.land` with the active checkout as `worktree` and the task's title). If waiting elsewhere (e.g. an open pull request), `gilir update <id> --status in-review` and move on; otherwise continue once on the target.
5. `gilir update <id> --status done`, then `gilir comment <id>` with the landed commit SHA and the worker's summary.
6. `tools.gilir.close_worker`, then `git branch -d <branch>`. If either refuses, leave it and mention it in the report.

## Teardown

1. `await tools.gilir.unsubscribe()`.
2. Delete the automation named `` `gilir:drain (${sessionID})` ``.
3. For a launch with no open tasks, call `tools.gilir.finish_launch`, listing in `blocked` both the blocked tasks and those waiting on them. Report what it returns.
4. Report: landed tasks with their commits, blocked tasks with what each needs from the user, decisions you made for them, workers still running, and tasks in scope you skipped because someone else holds them or a blocker is not done.
