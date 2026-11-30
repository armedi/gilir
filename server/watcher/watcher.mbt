///|
/// Passive watcher shell. The planner is pure (`shared/domain`); this module
/// gathers observations, applies decisions and performs reservations.
using @domain {
  type DispatchAttempt,
  type WatcherPlan,
  type DispatchDecision,
  type OpenCodeObservation,
  type StoreSnapshot,
  type Trigger,
}

///|
pub struct WatcherConfig {
  server_url : String
  server_pid : Int64
}

///|
pub async fn tick(
  store : @store.Store,
  client : @opencode.Client,
) -> @domain.WatcherPlan raise @protocol.AppError {
  let tasks = store.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  let attempts = store.list_open_attempts()
  let dependencies = store.all_dependencies()
  let queue = store.queue_settings()
  let observation : OpenCodeObservation = @opencode.observe(client, attempts) catch {
    error =>
      {
        health: @domain.Unavailable(message=error.message()),
        active_trees: 0,
        attempts: [],
      }
  }
  let snapshot : StoreSnapshot = {
    tasks,
    attempts,
    dependencies,
    queue,
    in_review_blockers: [],
  }
  let plan = @domain.reconcile(snapshot, observation, @store.Store::now())
  for decision in plan.decisions {
    match decision {
      @domain.WaitFor(attempt_id~, trigger~) =>
        match find_attempt_task(attempts, attempt_id) {
          Some(task_id) => {
            // A trigger the task's state rejects means the task already left
            // the run (a person moved it to review, blocked it, ...). That is a
            // normal end of the attempt, not a tick failure: close the attempt
            // and keep processing the other attempts.
            let outcome : Unit? = (() => {
              let next = store.fire("system", task_id, trigger)
              if !next.status.scheduler_owned() &&
                next.status != Blocked(Manual) {
                close_attempt(store, attempt_id)
              }
              Some(())
            })() catch {
              (error : @protocol.AppError) => {
                match error {
                  Conflict(_) => close_if_departed(store, attempt_id, task_id)
                  _ =>
                    // Unreadable or unwritable state: fail closed for this
                    // tick without touching any other attempt.
                    ()
                }
                None
              }
            }
            let _ = outcome
          }
          None => ()
        }
      @domain.FailAttempt(attempt_id~, detail~) =>
        match find_attempt_task(attempts, attempt_id) {
          Some(task_id) => {
            store.finish_attempt(
              attempt_id,
              @domain.AttemptOutcome::Failure,
              detail,
            )
            let _ = store.fire("system", task_id, SessionFailed(Some(detail)))
          }
          None => ()
        }
      @domain.Dispatch(..) => ()
      @domain.Idle => ()
    }
  }
  match plan.reserve_task {
    Some(task_id) => {
      let pid = client.server_pid() catch { _ => 0L }
      let pid = if pid > 0L { pid } else { 1L }
      match store.reserve(client.url(), pid, task_id) {
        Some(attempt) => start_attempt(store, client, attempt, task_id)
        None => ()
      }
    }
    None => ()
  }
  plan
}

///|
/// Close an attempt whose task is no longer scheduler-owned.
fn close_attempt(store : @store.Store, attempt_id : String) -> Unit {
  store.finish_attempt(
    attempt_id,
    @domain.AttemptOutcome::Success,
    "OpenCode session finished",
  ) catch {
    _ => ()
  }
}

///|
/// Close the attempt only when the task really left scheduler ownership; a
/// Conflict for any other reason must not end the attempt.
fn close_if_departed(
  store : @store.Store,
  attempt_id : String,
  task_id : @domain.TaskId,
) -> Unit {
  let _ = (() => {
    let detail = store.show(task_id)
    if !detail.task.status.scheduler_owned() {
      close_attempt(store, attempt_id)
    }
    Some(())
  })() catch {
    _ => None
  }
}

///|
fn find_attempt_task(
  attempts : Array[DispatchAttempt],
  attempt_id : String,
) -> @domain.TaskId? {
  for attempt in attempts {
    if attempt.id == attempt_id {
      return Some(attempt.task_id)
    }
  }
  None
}

///|
async fn start_attempt(
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
  task_id : @domain.TaskId,
) -> Unit noraise {
  let _ = start_attempt_inner(store, client, attempt, task_id) catch {
    (error : @protocol.AppError) =>
      try {
        store.finish_attempt(
          attempt.id,
          @domain.AttemptOutcome::Abandoned,
          error.message(),
        )
        let _ = store.fire(
          "system",
          task_id,
          SessionFailed(Some(error.message())),
        )
      } catch {
        _ => ()
      }
  }
}

///|
/// A stable slug for a task's worktree, derived from the task id. Retries reuse
/// the same name so a partially completed bootstrap cannot create a second
/// worktree.
fn worktree_name(task_id : @domain.TaskId) -> String {
  let id = task_id.to_string()
  let out = StringBuilder::new()
  for i = 0; i < id.length(); i = i + 1 {
    let ch = id.get_char(i).unwrap()
    if (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') {
      out.write_char(ch)
    } else {
      out.write_char('-')
    }
  }
  out.to_string()
}

///|
/// The brief Gilir sends as the first prompt: the task, the worktree, and the
/// workflow rules the agent must follow.
fn brief(task : @domain.Task, worktree : String) -> String {
  "# " +
  task.id.to_string() +
  " - " +
  task.title +
  "\n\nWorktree: " +
  worktree +
  "\n\n## Task\n\n" +
  task.body +
  "\n\n## How to work\n\n" +
  "- Make the change in the worktree above; do not touch other checkouts.\n" +
  "- Run the project's tests before you finish.\n" +
  "- Move the task to in-review yourself when the work is complete:\n" +
  "  `gilir update " +
  task.id.to_string() +
  " --status in-review`.\n" +
  "- If you are blocked on a human decision, record it with\n" +
  "  `gilir block " +
  task.id.to_string() +
  " --message \"<what you need>\"`.\n" +
  "- Do not mark the task done; a person reviews it first.\n"
}

///|
async fn start_attempt_inner(
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
  task_id : @domain.TaskId,
) -> Unit raise @protocol.AppError {
  let task = store.show(task_id).task
  // 1. Resolve the project and reserve a worktree once per task.
  let worktree = match store.task_worktree(task_id) {
    Some(existing) => existing
    None => {
      let project = client.project_id(attempt.repo_path)
      let name = worktree_name(task_id)
      let created = reusing_worktree(client, project, name) catch {
        error => raise error
      }
      store.set_task_worktree(attempt.id, created)
    }
  }
  // 2. Create the session with a deterministic id so a retry cannot duplicate
  //    it, then link it before prompting.
  let session_id = "ses_gilir_" + attempt.id
  let session = client.create_session(session_id, task.title, worktree)
  store.link_session(attempt.id, session.id, client.link(session.id), "active")
  if !attempt.prompt_claimed {
    // 3. Claim the prompt before sending it: a crash between these steps leaves
    //    a claimed prompt that the watcher treats as possibly in flight.
    store.mark_prompt_claimed(attempt.id)
    client.prompt(session.id, "msg_gilir_" + attempt.id, brief(task, worktree))
  }
  // 4. Only now is the session actually running the task.
  let _ = store.fire("system", task_id, PromptAccepted)
}

///|
/// Reuse a worktree with the same slug if an earlier bootstrap created it,
/// otherwise create one. OpenCode is not idempotent here, so the list check is
/// what makes a retry safe.
async fn reusing_worktree(
  client : @opencode.Client,
  project : String,
  name : String,
) -> String raise @protocol.AppError {
  for worktree in client.list_worktrees(project) {
    if worktree.directory.contains(name) {
      return worktree.directory
    }
  }
  let created = client.create_worktree(project, name)
  created.directory
}

///|
/// Run one tick every `interval_ms`. The server cancels this task on shutdown.
pub async fn run(
  store : @store.Store,
  client : @opencode.Client,
  interval_ms : Int32,
) -> Unit {
  while true {
    let _ = try {
      let _plan = tick(store, client)
      ()
    } catch {
      _ => ()
    }
    @async.sleep(interval_ms)
  }
}
