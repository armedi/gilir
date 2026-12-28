# Gilir Run

You are the **orchestrator**: you claim tasks, start a worker for each, review what comes back and land it. Workers write the code. They are Gilir-unaware, so every `gilir` command is yours.

Run `gilir --help` before any other `gilir` command. `tools.*` names below are Code Mode calls; `opencode api <operation>` runs in the shell. Your `gilir` writes are recorded under `agent:$OPENCODE_SESSION_ID` automatically. In a non-POSIX shell (fish, PowerShell), add `--actor "agent:<your session ID>"` to every write, or later passes will not find your claims.

## Arguments

- **`stop`:** run Teardown. Running workers are left to finish.
- **Anything else:** standing instructions (scope, concurrency, a cutoff to keep watching until, custom rules). They override the defaults below.
- **Empty:** the current repository, 2 workers, **drain and stop**.

State the scope, concurrency and mode in one line and start.

## Setup

1. **Scope.** Match `git rev-parse --show-toplevel` against the paths in `gilir repo list --json`; in a linked worktree, match the first path of `git worktree list` instead. Named projects, repositories or "all" replace it. No match: ask which repository to use.
2. **Checkout.** Per repository in scope, the **active checkout** is where work lands: the current directory's checkout, or the registered path for other repositories. Its current branch is the target.
3. **Pass prompt.** It outlives your context, so write into it: "Load the `gilir:run` skill with the skill tool unless its instructions are in your context, then run one pass", the scope, the checkouts and their target branches, the concurrency, the mode and cutoff, and the user's standing instructions verbatim.
4. **Subscription.** Events start the passes. Subscribe to them, with `url` from `echo "${GILIR_URL:-http://127.0.0.1:44547}"`:

   ```js
   await tools.gilir.subscribe({ url, prompt: "<pass prompt>", repos: [<repo_id>] })   // or projects, tasks: whatever bounds the scope
   ```
5. **Fallback**, for missed events. Delete any automation named `` `gilir:run (${sessionID})` `` (`sessionID` is a Code Mode global; shell variables do not expand there), then `tools.automation.create` with that name, trigger `{ type: "every", every: "1 hour" }` and action `{ type: "prompt", prompt: "<pass prompt>" }`, which prompts this session. With a cutoff, set `expires` to two hours after it, so that a pass still runs to tear down.
6. Run the first pass now.

## Pass

A pass is stateless: rebuild everything from Gilir and OpenCode, never from memory. "Woken by" in the prompt says where to look first; every pass still runs all three steps.

```sh
gilir list --status in-progress,in-review --limit 0 --json   # narrow with --repo / --project
gilir show <id> --json
```

Yours are the tasks whose latest `task.status_changed` with reason `claimed` carries your actor. The others belong to someone else and take no slot.

### 1. Move your tasks forward

For each of your tasks, look at the latest session in `sessions`:

```sh
opencode api session.active                                                # busy sessions, by ID
opencode api session.get --param sessionID=<sid>                           # location.directory, or not found
opencode api form.list --param 'location[directory]=<worktree>'            # pending questions
opencode api permission.request.list --param 'location[directory]=<worktree>'
opencode api session.message.list --param sessionID=<sid> --param limit=5 --param order=desc
```

Take the first case that matches:

- **Question or permission pending** in the worktree, from the session or one of its subagents: answer it from the brief, the repository's docs and the standing instructions (`session.form.reply`, `session.permission.reply`), then record question and answer with `gilir comment`. When these sources are silent, pick the narrower, reversible option. When the answer is critical, ambiguous or irreversible, stop the worker with `tools.opencode.session.interrupt`, cancel the form if it is still pending (`session.form.cancel`), and `gilir block <id> --message` with the exact decision you need. A form left open would catch the next worker in this worktree.
- **Running:** the session, or another session located in the worktree, is active. Leave it alone.
- **Crashed or vanished:** the session is not found, its last assistant message carries an error, or it stopped mid-work. Comment `gilir:run: retry <n>/2` and continue from Start a worker, step 3, in the same worktree. Those comments since the last claim are the count: after 2, `gilir block` with the error.
- **No session recorded:** an earlier pass was interrupted while starting it. Continue from Start a worker, step 2.
- **Idle and finished:** Review.

### 2. Fill free slots

With a cutoff, compare it with `date` first: once it has passed, start nothing new and go to Drain. Slots are the concurrency minus your `in-progress` tasks. For each free one, take from the top of:

```sh
gilir list --ready --repo <repo_id> --json   # add --project <project_id> when the scope names a project
```

Prefer a task whose files are disjoint from what is running, then Start a worker.

### 3. Drain

- **Work left:** one of your tasks is `in-progress` or `in-review`, or something is ready in scope and no cutoff has passed. End the turn with one line; the next event starts the next pass.
- **Nothing left, watching, and no cutoff has passed:** the same.
- **Nothing left otherwise:** Teardown.

## Start a worker

1. `gilir claim <id> --json`.
2. **Worktree.** Reuse the recorded `worktree` when there is one: if its directory is gone, `gilir block`; if the task was blocked only for its landing, the work is finished, so go to Review. With none recorded, create it from the active checkout's HEAD. `from` matters, because the default may start from another branch:

   ```sh
   opencode api location.get --param 'location[directory]=<active checkout>'   # project.id
   opencode api worktree.create -d '{"projectID":"<project.id>","from":"<active checkout>","name":"gilir-<n>-<slug>"}'
   ```

   Its HEAD must equal the active checkout's. Its branch is `git -C <worktree> branch --show-current`.
3. **Session.** Returns the session ID:

   ```js
   await tools.gilir.start_worker({ task: "GILIR-<n>", title, worktree, brief })
   ```

   Add `model` only when the user named a worker model, as the exact reference from `tools.opencode.models`. Start workers only this way: `tools.opencode.session.create` would put them on your own model, and their events would not reach you.
4. `gilir session add <id> <sid> --worktree <worktree>`, with `--url` when you know the session's web address.
5. Tell the user, once per session started: `GILIR-<n>: session <sid>, worktree <worktree>`.

The brief is all the worker gets, so make it self-contained: the task's title and body, the comments that still matter (review feedback first), standing instructions that apply, and the state of a reused worktree. End it with the contract: implement this in the current worktree, run the relevant tests until they pass, commit everything on the current branch, then stop and summarize what changed and how it was verified. Merging, pushing and task tracking are handled elsewhere.

## Review

1. `gilir update <id> --status in-review`. When the latest `gilir:run: landing <sha>` comment names the branch's HEAD, this review already passed: go to Land.
2. Read the whole diff, `git diff <target>...<branch>`, against the brief. New tests must fail without the change. Run the relevant tests in the worktree yourself; the worker's report is not evidence.
3. **Problems:** `gilir update <id> --status in-progress`, comment `gilir:run: review <n>/3` with what is wrong, and send it to the same worker with `tools.opencode.session.prompt`. Those comments since the last claim are the count: after 3, `gilir block` with what remains.
4. **Good:** Land.

## Land

Work lands on the active checkout's current branch: the way the standing instructions say, else by an available skill for landing or merging work, else by a local merge. That choice replaces only the merge in step 4. `git push` only when the standing instructions or that skill say so.

1. Only when a `landing` comment names the branch's HEAD, an earlier pass got as far as step 4:
   - `git merge-tree --write-tree <target> <branch>` prints the same tree as `git rev-parse '<target>^{tree}'`: it has landed. Continue at step 5.
   - It is waiting elsewhere, such as in an open pull request: leave the task `in-review` and move on. Once that is merged, `git pull --ff-only` in the active checkout and check again.
2. The active checkout must still be on the target branch (`git branch --show-current`), and its `git status --porcelain` must be empty. Otherwise `gilir block <id> --message` naming the branch it is on or the uncommitted files. Both are the user's: never switch the branch or clean up yourself.
3. The worktree must be clean too, and the dry run must exit 0:

   ```sh
   git merge-tree --write-tree <head-sha> <branch>   # head-sha: HEAD of the active checkout
   ```

   On uncommitted work or a conflict, set the task back to `in-progress` and prompt the worker to commit and rebase onto `<head-sha>`, resolve, and re-run the tests.

   When `git merge-base --is-ancestor <head-sha> <branch>` fails, the target has commits the branch was never tested with: run `git merge <head-sha>` in the worktree, then the relevant tests. If they fail, set the task back to `in-progress` and prompt the worker with the failure.
4. Comment `gilir:run: landing <sha>` with the branch's HEAD, then land it. The local merge, in the active checkout: `git merge --no-ff <branch> -m "<title>"`. Whichever way you use, go on only once the work is on the target.
5. `gilir approve <id>`, then `gilir comment <id>` with the landed commit SHA, how it was verified and the key decisions.
6. `tools.opencode.worktree_remove({ directory: <worktree> })`, without `force`, then `git branch -d <branch>`. If either refuses, leave it and mention it in the report.

## Teardown

1. `await tools.gilir.unsubscribe()`.
2. Delete the automation named `` `gilir:run (${sessionID})` ``.
3. Report: landed tasks with their commits, blocked tasks with what each needs from the user, decisions you made for them, workers still running, and tasks in scope you skipped because someone else holds them or a blocker is not done.
