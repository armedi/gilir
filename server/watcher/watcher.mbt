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
  connector : @opencode.Connector,
  service_url : String,
) -> @domain.WatcherPlan raise Error {
  // Resolve the client for this tick, then read everything the tick depends on
  // before touching the store. A read failure therefore reaches the caller
  // before any write, which keeps the tick fail-closed.
  let client = connector.client()
  let server_url = client.url()
  let pid = client.server_pid()
  let active = client.active_trees()
  let mut tasks = store.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  let existing = store.list_open_attempts()
  // Every open attempt must belong to the server this tick is talking to; a
  // different origin means a restart or a rotated endpoint and the attempt's
  // IDs are meaningless here. Compare canonical origins so an attempt stored
  // before origin canonicalisation (a different case or port spelling) is not
  // mistaken for a different server.
  for attempt in existing {
    if !same_server_url(attempt.server_url, server_url) {
      raise @protocol.Internal(
        "watcher: attempt " +
        attempt.id +
        " for task " +
        attempt.task_id.to_string() +
        " belongs to OpenCode server " +
        attempt.server_url +
        ", not " +
        server_url,
      )
    }
  }
  let dependencies = store.all_dependencies()
  let queue = store.queue_settings()
  // Observe the attempts that were already open before the re-attach pass
  // writes anything: a read failure must fail the tick closed before a resumed
  // task is reopened.
  let existing_observation = @opencode.observe_active(
    client,
    active,
    existing,
    pid,
  )
  // Re-attach tasks whose linked sessions a person continued by hand. This runs
  // while paused too: pausing stops new dispatch, not observation. The new
  // attempts are read back so the same tick observes and counts them.
  let trees = active.trees
  let roots = @domain.reattach_roots(existing, trees.keys().to_array())
  let mut attempts = existing
  let observations = existing_observation.attempts.copy()
  if roots.length() > 0 {
    // A failure here is not a racing state machine refusal: the selection and
    // the transition read the same rows in one transaction. Surface it rather
    // than silently retrying a broken write every tick.
    let resumed = store.resume_sessions(server_url, pid, roots, @store.Store::now())
    let _ = resumed
    tasks = store.list_tasks({
      project_id: None,
      repo_id: None,
      status: None,
      priority: None,
    })
    attempts = store.list_open_attempts()
    // Observe only the attempts this pass just opened; the existing ones were
    // observed above against the same active snapshot.
    let known : Map[String, Bool] = Map([])
    for attempt in existing {
      known[attempt.id] = true
    }
    let fresh : Array[DispatchAttempt] = []
    for attempt in attempts {
      if !known.get(attempt.id).unwrap_or(false) {
        fresh.push(attempt)
      }
    }
    let fresh_observation = @opencode.observe_active(client, active, fresh, pid)
    for item in fresh_observation.attempts {
      observations.push(item)
    }
  }
  // The same active read feeds the observation, so the re-attach pass and the
  // slot count can never disagree about which trees are running.
  let observation : OpenCodeObservation = {
    health: @domain.Available,
    attempts: observations,
    server_pid: Some(pid),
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
          let same_server = same_pid &&
            same_server_url(server_url, attempt.server_url)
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
                    connector,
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
      // Recount with no suspension between the check and the reserve, and never
      // reserve on a paused queue. The identity this reservation records is the
      // one this tick read, so a later tick can prove it is still the same
      // server.
      let occupied = store.open_slot_count(observation) catch {
        _ => return plan
      }
      let settings = store.queue_settings() catch { _ => return plan }
      if occupied >= settings.max_concurrency || settings.paused {
        return { ..plan, occupied, }
      }
      match store.reserve(server_url, pid, task_id) {
        Some(attempt) =>
          start_attempt(store, connector, client, service_url, attempt, task_id)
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
/// Whether two server URLs name the same canonical origin. Historical attempts
/// may store a pre-canonicalisation spelling, so compare parsed origins when
/// both parse.
fn same_server_url(left : String, right : String) -> Bool {
  if left == right {
    return true
  }
  let a : @opencode.Origin = @opencode.parse_origin(left) catch {
    _ => return false
  }
  let b : @opencode.Origin = @opencode.parse_origin(right) catch {
    _ => return false
  }
  a.to_string() == b.to_string()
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
  connector : @opencode.Connector,
  client : @opencode.Client,
  service_url : String,
  attempt : DispatchAttempt,
  task_id : @domain.TaskId,
) -> Unit {
  start_attempt_inner(store, client, service_url, attempt, task_id) catch {
    e => {
      // Cancellation never reaches this arm: a shutdown leaves the attempt open
      // so the next process resumes it with the same deterministic IDs.
      let detail = connector.redact(@opencode.error_message(e))
      try {
        store.finish_attempt(
          attempt.id,
          @domain.AttemptOutcome::Abandoned,
          detail,
        )
        let _ = store.fire("system", task_id, SessionFailed(Some(detail)))
      } catch {
        _ => ()
      }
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
) -> Unit raise Error {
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
) -> String raise Error {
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
/// a stale zero.
pub(all) struct RuntimeStatus {
  occupied : Int32?
  error : String
}

///|
/// One tick's outcome: the plan it produced, or the error that stopped it.
priv struct TickOutcome {
  plan : @domain.WatcherPlan?
  failure : Error?
}

///|
/// Run one tick, retrying it once when the connector reports that new
/// credentials or a new endpoint were made available. The result is the status
/// the service publishes, with every error already redacted and phrased for
/// humans.
pub async fn tick_once(
  store : @store.Store,
  connector : @opencode.Connector,
  service_url : String,
) -> RuntimeStatus {
  let first = run_tick(store, connector, service_url)
  let outcome = match first.plan {
    Some(_) => first
    None =>
      match first.failure {
        Some(e) =>
          if connector.failed(e) {
            run_tick(store, connector, service_url)
          } else {
            first
          }
        None => first
      }
  }
  match outcome.plan {
    Some(plan) =>
      match plan.fail {
        // An unreadable server says nothing about which slots are in use:
        // report the error and leave the count unknown.
        Some(ObservationUnavailable(reason~)) =>
          { occupied: None, error: connector.redact(reason) }
        _ => { occupied: Some(plan.occupied), error: "" }
      }
    None =>
      match outcome.failure {
        Some(e) => { occupied: None, error: connector.redact(@opencode.describe(e)) }
        None => { occupied: None, error: "watcher: tick produced no result" }
      }
  }
}

///|
/// Run one tick and record either its plan or its error. A shutdown is
/// re-raised instead of being reported as a tick failure.
async fn run_tick(
  store : @store.Store,
  connector : @opencode.Connector,
  service_url : String,
) -> TickOutcome {
  let mut failure : Error? = None
  let plan = (() => {
    Some(tick(store, connector, service_url))
  })() catch {
    e => {
      failure = Some(e)
      None
    }
  }
  { plan, failure }
}
///|
/// Run one tick every `interval_ms`, reporting each result through `publish`.
/// The server cancels this task on shutdown.
pub async fn run(
  store : @store.Store,
  connector : @opencode.Connector,
  service_url : String,
  interval_ms : Int32,
  publish : (RuntimeStatus) -> Unit,
) -> Unit {
  while true {
    publish(tick_once(store, connector, service_url))
    @async.sleep(interval_ms)
  }
}
