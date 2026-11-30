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
            let next = store.fire("system", task_id, trigger) catch {
              _ => return plan
            }
            if !next.status.scheduler_owned() && next.status != Blocked(Manual) {
              // The task left the run: review, done, backlog or todo. The
              // session finished, so close the attempt instead of stranding it.
              store.finish_attempt(
                attempt_id,
                @domain.AttemptOutcome::Success,
                "OpenCode session finished",
              ) catch {
                _ => ()
              }
            }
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
async fn start_attempt_inner(
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
  task_id : @domain.TaskId,
) -> Unit raise @protocol.AppError {
  let task = store.show(task_id).task
  let session_id = client.create_session(attempt.repo_path, task.title)
  if session_id.length() == 0 {
    raise @protocol.Internal("OpenCode returned an empty session id")
  }
  store.link_session(
    attempt.id,
    session_id,
    client.url() + "/server/" + session_id,
    "active",
  )
  store.mark_prompt_claimed(attempt.id)
  let message = if task.body.trim().length() > 0 {
    "# " + task.title + "\n\n" + task.body
  } else {
    "# " + task.title
  }
  client.prompt(session_id, "gilir-prompt-" + attempt.id, message)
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
