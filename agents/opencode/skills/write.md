# Gilir Write

Turn what the user describes, or what this conversation settled, into Gilir tasks. Each task is a **brief** for a worker that starts with an empty context: it sees the title, the body, the comments and the repository, and nothing of this conversation. It also has weaker judgement than yours, so the brief leaves it nothing to find or decide again.

When the user names an existing task, rewrite that one with `gilir update` instead of creating another.

## Steps

1. **Ground it.** Run `gilir --help`, `gilir create --help` and `gilir depend --help`. Find the repository in `gilir repo list --json`, and search `gilir list --search` for tasks that already cover the request. Read the code the work touches until you can name the files to change and the existing pattern to follow.
2. **Settle open decisions.** Ask the user about every choice that changes the result and that neither the conversation nor the code answers, each with your recommendation. A decision they want to postpone keeps its task in `backlog`, with the question written in the body.
3. **Split.** One task is one reviewable merge that leaves the target branch working. Prefer tasks that touch different files, because workers run in parallel. Add a dependency only where a task needs the other's merged result, or where both must edit the same lines.
4. **Propose.** Show every task in full, title and body, with its priority, status and dependencies. Wait for the user's approval.
5. **Create.** Create all tasks in `backlog`, then add the dependencies, and only then move the approved ones to `todo`: a queued task can be claimed before its dependency exists. Pass bodies through a quoted heredoc so the shell leaves backticks and `$` alone:

   ```sh
   gilir create "<title>" --repo <id> --priority <priority> --json --body "$(cat <<'EOF'
   <body>
   EOF
   )"
   ```

6. **Check.** `gilir show` each task, confirm the body arrived intact, and report the IDs with their dependencies.

## The brief

**Title:** the outcome as a short imperative, such as "Reject expired invite links". It becomes the merge commit's subject.

**Body:** these sections in this order. Leave out one that would be empty, except Outcome and Done when.

- **Outcome:** what is true afterwards that is not true now, and why it matters.
- **Context:** the files, functions and facts the worker needs, by path and name, including the existing code to imitate.
- **Decisions:** each choice already made, with its reason, so the worker neither reopens it nor breaks it by accident.
- **Constraints:** what must keep working or stay as it is, and nearby work that belongs to another task.
- **Done when:** a checklist that a reviewer can hold against the diff: observable behavior, the tests that prove it, and the exact commands that must pass.

Write facts out where they are needed: "as discussed" and "see the other task" point at things the worker cannot see. Describe the work only. Claiming, status changes, merging and pushing are handled around the worker.

## Example

Title: `Reject expired invite links`

```markdown
## Outcome
Opening an invite link more than 7 days old shows "This invite has expired" and
creates no account. Today old links work forever, which support has flagged as a
security problem.

## Context
- `acceptInvite` in `src/invites/accept.ts` validates the token. `Invite.createdAt`
  is already stored, in UTC.
- `src/password/reset.ts` rejects expired tokens the same way. Follow its
  `ExpiredError` pattern.

## Decisions
- Compute expiry from `createdAt` instead of adding a column: no migration, and
  links already sent expire too.

## Constraints
- Links that were already accepted keep redirecting to the login page.
- Resending an expired invite is a separate task.

## Done when
- [ ] A link aged 7 days and 1 second is rejected with the message above and
      creates no account.
- [ ] A link aged 6 days still works.
- [ ] Both cases are covered in `test/invites/accept.test.ts`.
- [ ] `npm test` and `npm run typecheck` pass.
```
