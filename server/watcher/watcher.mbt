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
            Some(@store.Store::now()),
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
  // every step below is idempotent, so re-running is safe. A paused or full
  // queue holds instead, exactly as it does for a fresh reservation, so a crash
  // can never push the queue past `max_concurrency`.
  // Counting is a read; when it fails there is no evidence the queue has room,
  // so the recovery pass holds rather than risking an oversubscription.
  let before_recovery = try {
    Some(store.open_slot_count(observation))
  } catch {
    _ => None
  }
  let recovery_allowed = match before_recovery {
    Some(occupied) => !queue.paused && occupied < queue.max_concurrency
    None => false
  }
  match observation.health {
    @domain.Available =>
      if recovery_allowed {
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
      }
    _ => ()
  }
  // One tick is one observation: every scheduler trigger below is stamped with
  // this time, so settle and wait timers run on the watcher's clock rather than
  // whenever a write happens to land.
  let observed_at = @store.Store::now()
  let plan = @domain.reconcile(snapshot, observation, observed_at)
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
              let (next, _) = store.transition_attempt(
                attempt_id,
                trigger,
                Some(observed_at),
              )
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
      @domain.FailAttempt(attempt_id~, detail~) => {
        // The store fails the task itself when the attempt is the task's latest
        // and it is still scheduler-owned, so no separate trigger is needed.
        let _ = store.finish_attempt(
          attempt_id,
          @domain.AttemptOutcome::Failure,
          detail,
        ) catch {
          (error : @protocol.AppError) =>
            match error {
              Conflict(_) | NotFound(_) => ()
              _ => raise error
            }
        }
      }
      @domain.CloseDeparted(attempt_id~, outcome~, detail~) => {
        // The task already left the run and its tree has stopped: close the
        // attempt without firing a trigger that the task's state would reject.
        // The write re-checks the status, so an Unblock between the observation
        // and here leaves the attempt open instead of stranding the task. A
        // quiet manual block is only ever closed at its own observed status:
        // any other status change must already have settled its attempt.
        let mut expected : Array[@domain.TaskStatus] = @domain.close_expected_statuses(
          InReview,
        )
        match find_attempt(attempts, attempt_id) {
          Some(attempt) =>
            expected = @domain.close_expected_statuses(attempt.task_status)
          None => ()
        }
        let closed = store.finish_attempt_leaving_task(
          attempt_id,
          outcome,
          detail,
          expected,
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
    Some(_) => {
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
      // The store chooses the task inside its write transaction; the planner's
      // choice only decides that this tick reserves at all.
      match store.reserve(client.url(), pid) {
        Some(attempt) =>
          start_attempt(
            store,
            client,
            service_url,
            attempt,
            attempt.task_id,
          )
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
fn find_attempt(
  attempts : Array[DispatchAttempt],
  attempt_id : String,
) -> DispatchAttempt? {
  for attempt in attempts {
    if attempt.id == attempt_id {
      return Some(attempt)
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
    (error : @protocol.AppError) => {
      // A bootstrap that fails leaves the attempt closed and, while the task is
      // still scheduler-owned, fails the task with the reason so a person can
      // see it and retry from todo.
      let _ = store.finish_attempt(
        attempt.id,
        @domain.AttemptOutcome::Failure,
        error.message(),
      ) catch {
        _ => ()
      }
    }
  }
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
      let directories : Array[String] = []
      for worktree in client.list_worktrees(project) {
        directories.push(worktree.directory)
      }
      let (name, existing) = store.reserve_worktree_name(
        attempt.id,
        project,
        directories,
      )
      let directory = if existing {
        // An earlier tick reserved this exact name and may already have sent
        // the create request. Adopt the directory it made instead of asking for
        // a second worktree with the same name.
        let mut recovered : String? = None
        for candidate in directories {
          if candidate == attempt.repo_path ||
            basename(candidate) != name {
            continue
          }
          match recovered {
            Some(previous) =>
              if previous != candidate {
                let _ = store.finish_attempt(
                  attempt.id,
                  @domain.AttemptOutcome::Failure,
                  "multiple OpenCode worktrees are named \"" +
                  name +
                  "\"; resolve the duplicate before retrying",
                )
                raise @protocol.Conflict(
                  "multiple OpenCode worktrees are named \{name}",
                )
              }
            None => recovered = Some(candidate)
          }
        }
        match recovered {
          Some(path) => path
          None => {
            let created = client.create_worktree(project, name)
            created.directory
          }
        }
      } else {
        let created = client.create_worktree(project, name)
        created.directory
      }
      store.set_task_worktree(attempt.id, directory)
    }
  }
  // 2. Create the session with a deterministic id so a retry cannot duplicate
  //    it, then link it before prompting. A pre-existing session in another
  //    directory cannot serve this attempt, so refuse it rather than prompting
  //    a checkout the task does not own.
  let session_id = @domain.attempt_session_id(attempt.id)
  let session = client.create_session(session_id, task.title, worktree)
  if clean_directory(session.directory) != clean_directory(worktree) {
    let _ = store.finish_attempt(
      attempt.id,
      @domain.AttemptOutcome::Failure,
      "OpenCode session " +
      session.id +
      " exists in \"" +
      session.directory +
      "\", not the task worktree \"" +
      worktree +
      "\"; delete the session or recreate the task",
    )
    return
  }
  store.link_session(attempt.id, session.id, client.link(session.id), worktree)
  if !attempt.prompt_claimed {
    // 3. Claim the prompt before sending it: a crash between these steps leaves
    //    a claimed prompt that the watcher treats as possibly in flight. A
    //    concurrent block or another tick that already claimed it wins, so this
    //    one sends nothing.
    //
    // The worktree and session calls above suspend, so a person may have moved
    // or blocked the task since the reservation was read. Re-read it in the
    // same transaction as the claim: a task that left `in-progress.starting`
    // must not start a run, and its attempt is left for the watcher to settle.
    if !store.claim_prompt_for_starting(attempt.id) {
      return
    }
    // Re-dispatch of a task that came back for changes carries the review that
    // sent it back, so the agent does not repeat the rejected work. Reservation
    // has already moved the task to starting, so read the feedback by content,
    // not by the current status.
    let review = store.review_feedback(task.id)
    let sent = try {
      client.prompt(
        session.id,
        @domain.attempt_message_id(attempt.id),
        brief(task, worktree, review, service_url, "agent:" + session.id),
      )
      true
    } catch {
      _ => false
    }
    if !sent {
      // Nothing was accepted with this message id, so the claim is given back
      // rather than left looking possibly in flight.
      store.release_prompt(attempt.id) catch { _ => () }
      raise @protocol.Internal("OpenCode did not accept the task prompt")
    }
  }
  // 4. Only now is the session actually running the task. A conflict means the
  //    task left the run between linking and this acknowledgement (a person
  //    blocked or moved it). The attempt stays open for the observer to settle
  //    once the run ends: abandoning it here would cut off live work.
  let _ = try {
    Some(store.transition_attempt(attempt.id, PromptAccepted, None))
  } catch {
    (error : @protocol.AppError) =>
      match error {
        Conflict(_) => None
        _ => raise error
      }
  }
}

///|
/// Compare two directory paths after collapsing `.`/`..` and repeated or
/// trailing separators, so a session the server reports with a normalized path
/// still matches the worktree the task requested.
fn clean_directory(path : String) -> String {
  if !path.has_prefix("/") {
    return path.trim().to_owned()
  }
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() == 0 || part == "." {
      continue
    }
    if part == ".." {
      let _ = segments.pop()
    } else {
      segments.push(part.to_owned())
    }
  }
  match segments.length() {
    0 => "/"
    _ => "/" + segments.join("/")
  }
}

///|
/// The last path component, ignoring trailing separators. Matching whole
/// components is what keeps `GILIR-1` from reusing `GILIR-10`'s worktree.
fn basename(path : String) -> String {
  if path.length() == 0 {
    return "."
  }
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() > 0 {
      segments.push(part.to_owned())
    }
  }
  match segments.length() {
    0 => "/"
    _ => segments[segments.length() - 1]
  }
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
/// Run one tick every `interval_ms`, reporting each result through `publish`.
/// The server cancels this task on shutdown.
pub async fn run(
  store : @store.Store,
  client : @opencode.Client,
  service_url : String,
  interval_ms : Int32,
  publish : (RuntimeStatus) -> Unit,
) -> Unit {
  while true {
    let status : RuntimeStatus = try {
      let plan = tick(store, client, service_url)
      match plan.fail {
        // An unreadable server says nothing about which slots are in use:
        // report the error and leave the count unknown.
        Some(ObservationUnavailable(reason~)) =>
          { occupied: None, error: reason, }
        _ => { occupied: Some(plan.occupied), error: "", }
      }
    } catch {
      (error : @protocol.AppError) =>
        { occupied: None, error: error.message(), }
    }
    publish(status)
    @async.sleep(interval_ms)
  }
}
