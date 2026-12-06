///|
/// Passive watcher shell. The planner is pure (`shared/domain`); this module
/// gathers observations, applies decisions and performs reservations.
using @domain {
  type DispatchAttempt,
  type OpenCodeObservation,
  type StoreSnapshot,
}

///|
pub async fn tick(
  store : @store.Store,
  client : @opencode.Client,
  service_url : String,
) -> @domain.WatcherPlan raise @protocol.AppError {
  let mut tasks = store.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  let mut attempts = store.list_open_attempts()
  let dependencies = store.all_dependencies()
  let queue = store.queue_settings()
  // Read the active session trees once: they decide which sessions a person
  // resumed and what every attempt's tree is doing. An unreadable server says
  // nothing about either, so the observation below fails closed.
  let active : @opencode.ActiveTrees? = Some(client.active_trees()) catch {
    _ => None
  }
  // Re-attach tasks whose linked sessions a person continued by hand before the
  // attempts are observed. This runs while paused too: pausing stops new
  // dispatch, not observation. The new attempts are read back so the same tick
  // observes and counts them.
  match active {
    Some(trees) => {
      let pid = client.server_pid() catch { _ => 0L }
      if pid > 0L {
        let roots = @domain.reattach_roots(
          attempts,
          trees.trees.keys().to_array(),
        )
        if roots.length() > 0 {
          // A failure here is not a racing state machine refusal: the selection
          // and the transition read the same rows in one transaction. Surface it
          // rather than silently retrying a broken write every tick.
          let resumed = store.resume_sessions(
            client.url(),
            pid,
            roots,
            @store.Store::now(),
          )
          let _ = resumed
          tasks = store.list_tasks({
            project_id: None,
            repo_id: None,
            status: None,
            priority: None,
          })
          attempts = store.list_open_attempts()
        }
      }
    }
    None => ()
  }
  // A failed active-tree read must fail the tick closed. Re-reading here would
  // let a later success dispatch without the re-attach pass that depends on the
  // same read, admitting a slot the resumed session will then also take.
  let observation : OpenCodeObservation = match active {
    Some(trees) => @opencode.observe_active(client, trees, attempts)
    None => {
      health: @domain.Unavailable(message="cannot read OpenCode sessions"),
      attempts: [],
      server_pid: None,
    }
  }
  let snapshot : StoreSnapshot = {
    tasks,
    attempts,
    dependencies,
    queue,
    in_review_blockers: [],
  }
  // A task that is still in-progress.starting has a reserved attempt whose
  // bootstrap did not finish (a crash or restart between reservation and
  // PromptAccepted). Resume it with the same IDs instead of leaving it stuck:
  // every step below is idempotent, so re-running is safe.
  match observation.health {
    @domain.Available =>
      for attempt in attempts {
        if attempt.task_status == @domain.InProgress(@domain.Starting) &&
          attempt.state == @domain.AttemptState::Reserved {
          // Only resume against the server that reserved it: same origin and
          // same pid, so a restarted or replaced OpenCode is refused.
          let pid = observation.server_pid
          let same_pid = match pid {
            Some(current) => current == attempt.server_pid
            None => false
          }
          let same_server = same_pid && client.url() == attempt.server_url
          // Never send a new prompt into a tree that is already running: a
          // session that started before its link was persisted (or that a
          // person resumed) must be followed, not steered. It keeps its slot
          // through `attempt_holds_slot`; once the tree goes quiet the resume
          // below can create, link and prompt idempotently.
          let busy = match observation.attempt(attempt.id) {
            Some(item) => item.own_tree_active
            None => false
          }
          if same_server && !busy {
            match find_task(tasks, attempt.task_id) {
              Some(task) =>
                if task.status == @domain.InProgress(@domain.Starting) {
                  start_attempt(
                    store,
                    client,
                    service_url,
                    attempt,
                    attempt.task_id,
                  )
                }
              None => ()
            }
          }
        }
      }
    _ => ()
  }
  let plan = @domain.reconcile(snapshot, observation, @store.Store::now())
  for decision in plan.decisions {
    match decision {
      @domain.WaitFor(attempt_id~, trigger~) =>
        match find_attempt_task(attempts, attempt_id) {
          Some(task_id) => {
            // A trigger the task's state rejects means the task already left
            // the run (a person moved it to review, blocked it, ...). That is a
            // normal end of the attempt, not a tick failure: close it once its
            // tree stops, and keep processing the other attempts.
            let outcome : Unit? = (() => {
              let next = store.fire("system", task_id, trigger)
              if !next.status.scheduler_owned() &&
                next.status != Blocked(Manual) &&
                !tree_active_for(observation, attempt_id) {
                close_attempt(store, attempt_id)
              }
              Some(())
            })() catch {
              (error : @protocol.AppError) => {
                match error {
                  Conflict(_) =>
                    close_if_departed(
                      store,
                      attempt_id,
                      task_id,
                      observation,
                    )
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
            // The task may have moved between the observation and this write;
            // a refused trigger then is a normal end, not a tick failure.
            let _ = store.fire("system", task_id, SessionFailed(Some(detail))) catch {
              (error : @protocol.AppError) =>
                match error {
                  Conflict(_) => store.show(task_id).task
                  _ => raise error
                }
            }
          }
          None => ()
        }
      @domain.CloseDeparted(attempt_id~, outcome~, detail~) => {
        // The task already left the run and its tree has stopped: close the
        // attempt without firing a trigger that the task's state would reject.
        // The write re-checks the status, so an Unblock between the observation
        // and here leaves the attempt open instead of stranding the task.
        let closed = store.finish_attempt_leaving_task(
          attempt_id,
          outcome,
          detail,
          [InReview, Done, Backlog, Todo(Queued), Todo(ChangesRequested),
            Todo(Unblocked)],
        ) catch {
          (error : @protocol.AppError) =>
            match error {
              Conflict(_) | NotFound(_) => false
              _ => raise error
            }
        }
        let _ = closed
      }
      @domain.Dispatch(..) => ()
      @domain.Idle => ()
    }
  }
  // The decisions above may have released or resumed work (a wait timeout
  // frees a slot, TreeActive keeps one), so both the capacity check and the
  // published count use the state as it is now, not as it was planned.
  let occupied = store.open_slot_count(observation) catch { _ => return plan }
  let plan = { ..plan, occupied, }
  match plan.reserve_task {
    Some(task_id) => {
      // A failed identity lookup means the server is not verifiably the one
      // this queue was observed against, so fail closed instead of guessing.
      let pid = client.server_pid() catch {
        (error : @protocol.AppError) => {
          let _ = error
          return plan
        }
      }
      // `server_pid` suspends, so another request can Unblock a quiet attempt
      // and make it hold a slot before this reservation. Recount with no
      // suspension between the check and the reserve, and never reserve on a
      // paused queue.
      let occupied = store.open_slot_count(observation) catch {
        _ => return plan
      }
      let settings = store.queue_settings() catch { _ => return plan }
      if occupied >= settings.max_concurrency || settings.paused {
        return { ..plan, occupied, }
      }
      match store.reserve(client.url(), pid, task_id) {
        Some(attempt) =>
          start_attempt(store, client, service_url, attempt, task_id)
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
/// Conflict for any other reason must not end the attempt. A task that left the
/// run while its session tree still runs keeps its attempt: closing it would let
/// the next tick re-attach the session and bounce the task back to running.
fn close_if_departed(
  store : @store.Store,
  attempt_id : String,
  task_id : @domain.TaskId,
  observation : @domain.OpenCodeObservation,
) -> Unit {
  let _ = (() => {
    let detail = store.show(task_id)
    if !detail.task.status.scheduler_owned() &&
      detail.task.status != Blocked(Manual) &&
      !tree_active_for(observation, attempt_id) {
      close_attempt(store, attempt_id)
    }
    Some(())
  })() catch {
    _ => None
  }
}

///|
/// Whether the tick observed the attempt's own session tree still doing work.
/// An unobserved attempt counts as quiet: the tick already failed closed for
/// anything it could not read.
fn tree_active_for(
  observation : @domain.OpenCodeObservation,
  attempt_id : String,
) -> Bool {
  match observation.attempt(attempt_id) {
    Some(item) => item.tree_active
    None => false
  }
}

///|
fn find_task(tasks : Array[@domain.Task], id : @domain.TaskId) -> @domain.Task? {
  for task in tasks {
    if task.id == id {
      return Some(task)
    }
  }
  None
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
  service_url : String,
  attempt : DispatchAttempt,
  task_id : @domain.TaskId,
) -> Unit noraise {
  let _ = start_attempt_inner(store, client, service_url, attempt, task_id) catch {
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
  let out = StringBuilder()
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
fn brief(
  task : @domain.Task,
  worktree : String,
  review_comment : String?,
  service_url : String,
  actor : String,
) -> String {
  let feedback = match review_comment {
    Some(text) =>
      "\n## Review feedback\n\nThis task came back for changes:\n\n" +
      text +
      "\n"
    None => ""
  }
  "# " +
  task.id.to_string() +
  " - " +
  task.title +
  "\n\nWorktree: " +
  worktree +
  "\n\n## Task\n\n" +
  task.body +
  feedback +
  "\n## How to work\n\n" +
  "- Make the change in the worktree above; do not touch other checkouts.\n" +
  "- Run the project's tests before you finish.\n" +
  "- Mutate this task only through the service that dispatched you, so the audit\n" +
  "  trail and queue stay correct:\n" +
  "  `GILIR_URL=" +
  service_url +
  " gilir ... --actor " +
  actor +
  "`.\n" +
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
  service_url : String,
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
      let created = reusing_worktree(client, project, name)
      store.set_task_worktree(attempt.id, created)
    }
  }
  // 2. Create the session with a deterministic id so a retry cannot duplicate
  //    it, then link it before prompting.
  let session_id = @domain.attempt_session_id(attempt.id)
  let session = client.create_session(session_id, task.title, worktree)
  store.link_session(attempt.id, session.id, client.link(session.id), "active")
  if !attempt.prompt_claimed {
    // 3. Claim the prompt before sending it: a crash between these steps leaves
    //    a claimed prompt that the watcher treats as possibly in flight.
    store.mark_prompt_claimed(attempt.id)
    // Re-dispatch of a task that came back for changes carries the review that
    // sent it back, so the agent does not repeat the rejected work. Reservation
    // has already moved the task to starting, so read the feedback by content,
    // not by the current status.
    let review = store.review_feedback(task.id)
    client.prompt(
      session.id,
      @domain.attempt_message_id(attempt.id),
      brief(task, worktree, review, service_url, "agent:" + session.id),
    )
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
    // Match a whole path component: `contains` would let GILIR-1 reuse
    // GILIR-10's worktree or any parent directory whose name happens to
    // include the slug.
    if basename(worktree.directory) == name {
      return worktree.directory
    }
  }
  let created = client.create_worktree(project, name)
  created.directory
}

///|
fn basename(path : String) -> String {
  let mut start = 0
  for i = 0; i < path.length(); i = i + 1 {
    if path.get_char(i).unwrap() == '/' {
      start = i + 1
    }
  }
  path[start:].to_owned()
}

///|
/// What a tick publishes to `service.status`. `occupied` is the number of
/// dispatch slots this database's open attempts hold, and `error` is the last
/// tick's failure, already phrased for humans. `occupied` is `None` while
/// watcher health is unknown, so the status stays honest instead of reporting
/// a stale zero. `revision` advances only when `occupied` or `error` changes,
/// so a listener can tell a real service change from a tick that observed the
/// same state again.
#derive(Eq, @debug.Debug)
pub(all) struct RuntimeStatus {
  occupied : Int32?
  error : String
  revision : Int64
}

///|
/// The snapshot before the first tick: health is unknown. main starts its
/// watcher with `Error: "not yet polled"`, so the header shows the unknown
/// occupancy and the warning state until the first tick proves otherwise.
pub const NOT_YET_POLLED : String = "not yet polled"

///|
pub fn initial_status() -> RuntimeStatus {
  { occupied: None, error: NOT_YET_POLLED, revision: 0L }
}

///|
/// Change detection over a tick's raw result. main bumps `Snapshot.Revision`
/// only when `Occupied` or `Error` differs from the previous snapshot, so an
/// observer (the SSE feed) is told to republish only on a real change and a
/// steady stream of identical ticks costs nothing.
pub(all) struct RuntimeTracker {
  priv mut latest : RuntimeStatus
}

///|
pub fn RuntimeTracker::new() -> RuntimeTracker {
  { latest: initial_status() }
}

///|
pub fn RuntimeTracker::latest(self : RuntimeTracker) -> RuntimeStatus {
  self.latest
}

///|
/// Fold one tick's result into the snapshot. Returns the new status when
/// `occupied`/`error` changed, and `None` when the tick observed the same
/// state, in which case the revision stays put.
pub fn RuntimeTracker::observe(
  self : RuntimeTracker,
  occupied : Int32?,
  error : String,
) -> RuntimeStatus? {
  let previous = self.latest
  if previous.occupied == occupied && previous.error == error {
    return None
  }
  let next : RuntimeStatus = {
    occupied,
    error,
    revision: previous.revision + 1L,
  }
  self.latest = next
  Some(next)
}

///|
/// Run one tick every `interval_ms`, reporting each changed result through
/// `publish`. A tick that observes the same occupancy and health as the
/// previous one publishes nothing, so listeners wake only on real changes.
/// The server cancels this task on shutdown.
pub async fn run(
  store : @store.Store,
  client : @opencode.Client,
  service_url : String,
  interval_ms : Int32,
  publish : (RuntimeStatus) -> Unit,
) -> Unit {
  let tracker = RuntimeTracker::new()
  while true {
    let (occupied, error) : (Int32?, String) = try {
      let plan = tick(store, client, service_url)
      match plan.fail {
        // An unreadable server says nothing about which slots are in use:
        // report the error and leave the count unknown.
        Some(ObservationUnavailable(reason~)) => (None, reason)
        _ => (Some(plan.occupied), "")
      }
    } catch {
      (error : @protocol.AppError) => (None, error.message())
    }
    match tracker.observe(occupied, error) {
      Some(status) => publish(status)
      None => ()
    }
    @async.sleep(interval_ms)
  }
}
