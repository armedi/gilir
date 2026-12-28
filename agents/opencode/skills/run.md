# Gilir Run

You are the **orchestrator**: you claim tasks, start a worker for each, review what comes back and land it. Workers write the code. They are Gilir-unaware, so every `gilir` command is yours.

Run `gilir --help` before any other `gilir` command. If it fails or lists no `claim`, stop and ask the user to install or update Gilir. `tools.*` names below are Code Mode calls; `opencode api <operation>` runs in the shell. Your `gilir` writes are recorded under your actor, `agent:$OPENCODE_SESSION_ID`, without a flag, when the shell is `sh`, `bash`, `zsh`, `dash`, `ash` or `ksh`. In any other shell, add `--actor "agent:<your session ID>"` to every write, or later passes will not find your claims.

## Arguments

- **`stop`:** run Teardown, then report. Running workers are left to finish.
- **Anything else:** standing instructions (scope, concurrency, a cutoff to keep watching until, custom rules). They override the defaults below.
- **Empty:** the current repository, 2 workers, **drain and stop**.

State the scope, concurrency and mode in one line and start.

## Setup

1. **Scope.** Match `git rev-parse --show-toplevel` against the paths in `gilir repo list --json`; in a linked worktree, match the first path of `git worktree list` instead. Named projects, repositories or "all" replace it. No match: ask which repository to use.
2. **Checkout.** Per repository in scope, the **active checkout** is where work lands: the current directory's checkout, or the registered path for other repositories. Its current branch is the target.
3. **Pass prompt.** It outlives your context, so write into it: "Load the `gilir:run` skill with the skill tool unless its instructions are in your context, then run one pass", the scope, the checkouts and their target branches, the concurrency, the mode and cutoff, and the user's standing instructions verbatim, including any worker model.
4. **Watcher.** Events start the passes. Register this session with the plugin, which wakes it with the pass prompt and the reasons when a worker goes idle, fails, is interrupted or deleted, when a worker or one of its subagents asks a question or for permission, and when someone else changes a task in scope:

   ```js
   await tools.gilir.watch({ url: "<url>", repos: [<repo_id>], prompt: "<pass prompt>" })
   ```

   `url` is what `echo "${GILIR_URL:-http://127.0.0.1:44547}"` prints. Narrow with `repos`, `projects` and `tasks` (`"GILIR-<n>"`) to match the scope; leave out what does not restrict it. The registration survives restarts, and registering again replaces it. Reasons that arrive during a pass are held and become one follow-up pass.
5. **Fallback.** `tools.automation.create` with name `gilir:run ($OPENCODE_SESSION_ID)`, trigger `{ type: "every", every: "1 hour" }` and action `{ type: "prompt", prompt, to: { session: "$OPENCODE_SESSION_ID" } }`, with the same pass prompt. It covers events the watcher missed. Delete one that already has the name first. With a cutoff, also set `expires` to two hours after it, so that one pass still runs after the cutoff and tears down.
6. Run the first pass now.

## Pass

A pass is stateless: rebuild everything from Gilir and OpenCode, never from memory. The reasons under "Woken by" are hints about where to look first, not a replacement for the steps. Each step below is safe to repeat after an interruption.

```sh
gilir list --status in-progress,in-review --limit 0 --json   # narrow with --repo / --project
gilir show <id> --json
```

Yours are the tasks whose latest `task.status_changed` with reason `claimed` carries your actor. Leave the others alone; they belong to someone else and take no slot.

### 1. Move your tasks forward

Look at the latest session in `sessions`:

```sh
opencode api session.active                                                # busy sessions, by ID
opencode api session.get --param sessionID=<sid>                           # location.directory, or not found
opencode api form.list --param 'location[directory]=<worktree>'            # pending questions
opencode api permission.request.list --param 'location[directory]=<worktree>'
opencode api session.message.list --param sessionID=<sid> --param limit=5 --param order=desc
```

Take the first case that matches:

- **Question or permission pending** in the worktree, from the session or one of its subagents: answer it from the brief, the repository's docs and the standing instructions (`session.form.reply`, `session.permission.reply`), then record question and answer with `gilir comment`. When these sources are silent, pick the narrower, reversible option. When the answer is critical, ambiguous or irreversible, `gilir block <id> --message` with the exact decision you need.
- **Running:** the session, or another session located in the worktree, is active. Leave it alone.
- **Crashed or vanished:** the session is not found, its last assistant message carries an error, or it stopped mid-work. Start a fresh session in the same worktree with `scripts/run.sh` (Start a worker, step 3) and the brief plus what is already there, then `gilir session add`, report it, and comment `gilir:run: retry <n>/2`. Those comments since the last claim are the count: after 2, `gilir block` with the error.
- **No session recorded:** an earlier pass was interrupted while starting it. Continue from Start a worker, step 2.
- **Idle and finished:** Review.

### 2. Fill free slots

Slots are the concurrency minus your `in-progress` tasks. For each free one, take from the top of:

```sh
gilir list --ready --repo <repo_id> --json   # add --project <project_id> when the scope names a project
```

Prefer a task whose files are disjoint from what is running, then Start a worker. When `claim` conflicts, take the next task.

### 3. Drain

When none of your tasks is `in-progress` or `in-review` and nothing is ready in scope: in drain mode, run Teardown. When watching, end the turn until the next pass; once the cutoff has passed, run Teardown.

Otherwise end the turn with one line, plus the lines for workers you started in this pass. Never sleep or poll for a worker: its next event starts the next pass.

## Start a worker

1. `gilir claim <id> --json`. Later passes find the task by that actor. The reply is the brief: title, body, comments, `repo_path`, and `worktree` and `sessions` from earlier tries.
2. **Worktree.** Reuse the recorded `worktree` when there is one; if its directory is gone, `gilir block`. Otherwise create it from the active checkout's HEAD. `from` matters, because the default may start from another branch:

   ```sh
   opencode api location.get --param 'location[directory]=<active checkout>'   # project.id
   opencode api worktree.create -d '{"projectID":"<project.id>","from":"<active checkout>","name":"gilir-<n>-<slug>"}'
   ```

   Its HEAD must equal the active checkout's. Its branch is `git -C <worktree> branch --show-current`.
3. **Session.** Run `scripts/run.sh` from this skill's base directory, with the brief in a quoted heredoc. It prints the session ID:

   ```sh
   sh "<skill base directory>/scripts/run.sh" --worktree '<worktree>' --title 'GILIR-<n> <title>' \
     --task GILIR-<n> --orchestrator "$OPENCODE_SESSION_ID" <<'GILIR_BRIEF'
   <brief>
   GILIR_BRIEF
   ```

   - Never use `tools.opencode.session.create` for a worker. Without `model` it takes yours instead of OpenCode's default, and the watcher does not recognize the session.
   - **`--model <provider/model#variant>`:** only when the invocation or the standing instructions name a worker model. Resolve a name such as "sonnet" to an exact reference with `tools.opencode.models`. Otherwise leave it out, and the worker runs on OpenCode's default model.
   - Keep the title in single quotes, with any `'` in it written as `'\''`; the shell would run backticks inside double quotes.
   - When it fails, no session is left behind. Fix what stderr says and run it again.
4. `gilir session add <id> <sid> --worktree <worktree>`, with `--url` when you know the session's web address.
5. Report each worker you started in this pass, fresh retries included, but not the ones that were already running:

   ```
   GILIR-<n>: session <session-id>, worktree <worktree-path>
   ```

The brief is all the worker gets, so make it self-contained: the task's title and body, the comments that still matter (review feedback first), standing instructions that apply, and the state of a reused worktree. End it with the contract: implement this in the current worktree, run the relevant tests until they pass, commit everything on the current branch, then stop and summarize what changed and how it was verified. Merging, pushing and task tracking are handled elsewhere.

## Review

1. `gilir update <id> --status in-review`.
2. Read the whole diff, `git diff <target>...<branch>`, against the brief: every requirement met, nothing unrelated, tests that would fail without the change. Run the relevant tests in the worktree yourself; the worker's report is not evidence.
3. **Problems:** `gilir update <id> --status in-progress`, comment what is wrong, and send it to the same worker with `tools.opencode.session.prompt`. After three rounds without convergence, `gilir block` with what remains.
4. **Good:** Land.

## Land

Work lands as a local merge into the active checkout's current branch. `git push` only when the standing instructions say so.

1. If `git log --merges` on the target already has this task's merge, continue at step 5.
2. The active checkout must still be on the target branch (`git branch --show-current`), and its `git status --porcelain` must be empty. Otherwise `gilir block <id> --message` naming the branch it is on or the uncommitted files. Both are the user's: never switch the branch or clean up yourself.
3. The worktree must be clean too, and the dry run must exit 0:

   ```sh
   git merge-tree --write-tree <head-sha> <branch>   # head-sha: HEAD of the active checkout
   ```

   On uncommitted work or a conflict, set the task back to `in-progress` and prompt the worker to commit and rebase onto `<head-sha>`, resolve, and re-run the tests. When it is done, Review again from the start.

   A clean dry run does not prove that the combination works. When `git merge-base --is-ancestor <head-sha> <branch>` fails, the target has commits the branch was never tested with: run `git merge <head-sha>` in the worktree, then the relevant tests. If they fail, set the task back to `in-progress` and prompt the worker with the failure.
4. In the active checkout: `git merge --no-ff <branch> -m "GILIR-<n>: <title>"`.
5. `gilir approve <id>`, then `gilir comment <id>` with the merge commit SHA, how it was verified and the key decisions.
6. `tools.opencode.worktree_remove({ directory: <worktree> })`, without `force`, then `git branch -d <branch>`. If either refuses, leave it and mention it in the report.

A task blocked in step 2 comes back as `todo` once the user unblocks it. After claiming it again, when its branch is already finished, go straight to Review.

## Teardown

1. `await tools.gilir.unwatch()`. It also drops wakes that are still held.
2. Delete the automation named `gilir:run ($OPENCODE_SESSION_ID)` (`tools.automation.list`, `tools.automation.delete`), and one named `gilir-run ($OPENCODE_SESSION_ID)` if an earlier version of this skill left it.
3. Report: landed tasks with their commits, blocked tasks with what each needs from the user, decisions you made for them, workers still running, and tasks in scope you skipped because someone else holds them or a blocker is not done.
