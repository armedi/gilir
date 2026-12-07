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
  now~ : (() -> Int64) = @store.Store::now,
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
  // The server identity and its active session trees are read once per tick.
  // Both are required: without the pid a reservation cannot be verified and a
  // restart cannot be detected, and without the trees an attempt's work cannot
  // be classified. Either failing fails the whole tick before any write, so the
  // state is left untouched rather than guessed at.
  let pid = client.server_pid()
  let trees = client.active_trees()
  // Re-attach tasks whose linked sessions a person continued by hand before the
  // attempts are observed. This runs while paused too: pausing stops new
  // dispatch, not observation. The new attempts are read back so the same tick
  // observes and counts them.
  let roots = @domain.reattach_roots(attempts, trees.trees.keys().to_array())
  if roots.length() > 0 {
    // A failure here is not a racing state machine refusal: the selection and
    // the transition read the same rows in one transaction. Surface it rather
    // than silently retrying a broken write every tick.
    let resumed = store.resume_sessions(
      client.url(),
      pid,
      roots,
      Some(now()),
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
  let observation : OpenCodeObservation = @opencode.observe_active(
    client,
    trees,
    attempts,
    pid,
    now~,
  )
  let snapshot : StoreSnapshot = {
    tasks,
    attempts,
    dependencies,
    queue,
    in_review_blockers: [],
  }
  // One tick is one observation: every scheduler trigger below is stamped with
  // this time, so settle and wait timers run on the watcher's clock rather than
  // whenever a write happens to land.
  let observed_at = now()
  let plan = @domain.reconcile(snapshot, observation, observed_at)
  for decision in plan.decisions {
    match decision {
      @domain.WaitFor(attempt_id~, trigger~) => {
        // A trigger the task's state rejects means a person moved the task
        // since it was observed. That is a normal race, not a tick failure:
        // reload is main's behavior, and the attempt is left for the success or
        // failure evidence to settle. Swallow the conflict and keep processing
        // the other attempts.
        let _ : Unit = try {
          let _ = store.transition_attempt(
            attempt_id,
            trigger,
            Some(observed_at),
          )
        } catch {
          (error : @protocol.AppError) =>
            match error {
              Conflict(_) | NotFound(_) => ()
              _ => raise error
            }
        }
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
      @domain.CloseDeparted(attempt_id~, outcome~, detail~, expected~) => {
        // The task already left the run and its tree has stopped: close the
        // attempt without firing a trigger that the task's state would reject.
        // The write re-checks the observed status, so an Unblock between the
        // observation and here leaves the attempt open instead of stranding the
        // task.
        let closed = store.finish_attempt_leaving_task(
          attempt_id,
          outcome,
          detail,
          [expected],
        ) catch {
          (error : @protocol.AppError) =>
            match error {
              Conflict(_) | NotFound(_) => false
              _ => raise error
            }
        }
        let _ = closed
      }
      @domain.SettleUnprompted(attempt_id~, detail~) => {
        // The reservation was made against a previous server process. Abandon
        // it if the task moved away, otherwise fail it visibly so a person can
        // retry from todo. Either way it must not hold its task forever.
        let moved = store.abandon_attempt_before_prompt(attempt_id) catch {
          (error : @protocol.AppError) =>
            match error {
              Conflict(_) | NotFound(_) => true
              _ => raise error
            }
        }
        if !moved {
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
      }
      @domain.Dispatch(..) => ()
      @domain.Idle => ()
    }
  }
  // A task still in in-progress.starting has a reserved attempt whose bootstrap
  // did not finish (a crash or restart between reservation and PromptAccepted).
  // Resume it with the same IDs after the decisions above, so an attempt the
  // observation just failed or settled is not re-created first. A paused or full
  // queue holds instead, exactly as it does for a fresh reservation, so a crash
  // can never push the queue past `max_concurrency`.
  let occupied = store.open_slot_count(observation) catch {
    _ => return plan
  }
  let plan = { ..plan, occupied, }
  let recovery_allowed = !queue.paused && occupied < queue.max_concurrency
  let mut recovered = false
  if recovery_allowed {
    // Re-read: the decisions above may have closed attempts or moved tasks.
    let remaining = store.list_open_attempts()
    let current_tasks = store.list_tasks({
      project_id: None,
      repo_id: None,
      status: None,
      priority: None,
    })
    for attempt in remaining {
      // At most one bootstrap per tick, like main's one dispatch per tick: two
      // quiet reservations must never both prompt past a one-slot cap.
      if recovered {
        break
      }
      if attempt.task_status == @domain.InProgress(@domain.Starting) &&
        attempt.state == @domain.AttemptState::Reserved &&
        attempt.server_pid == pid &&
        client.url() == attempt.server_url {
        let mut may_start = true
        match observation.attempt(attempt.id) {
          // Only an attempt that still awaits its prompt and whose own tree is
          // not already running is a candidate. A vanished session or a run
          // that already ended is settled by a decision, never resumed.
          Some(item) =>
            if !item.awaits_prompt() || item.own_tree_active {
              may_start = false
            }
          None => may_start = false
        }
        if may_start {
          match find_task(current_tasks, attempt.task_id) {
            Some(task) =>
              if task.status == @domain.InProgress(@domain.Starting) {
                recovered = true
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
  // The decisions above may have released or resumed work (a wait timeout
  // frees a slot, TreeActive keeps one), so both the capacity check and the
  // published count use the state as it is now, not as it was planned.
  let occupied = store.open_slot_count(observation) catch { _ => return plan }
  let plan = { ..plan, occupied, }
  // A decision may have freed the only slot this tick (a terminal failure or an
  // expired wait). Re-plan from the fresh state so the freed slot is used in
  // the same tick, as main does, instead of sitting empty until the next one.
  let reserve = match plan.reserve_task {
    Some(task) => Some(task)
    None =>
      if !recovery_allowed && !queue.paused {
        None
      } else {
        let fresh_tasks = store.list_tasks({
          project_id: None,
          repo_id: None,
          status: None,
          priority: None,
        })
        let fresh_attempts = store.list_open_attempts()
        let fresh : StoreSnapshot = {
          tasks: fresh_tasks,
          attempts: fresh_attempts,
          dependencies: store.all_dependencies(),
          queue: store.queue_settings(),
          in_review_blockers: [],
        }
        @domain.reconcile(fresh, observation, observed_at).reserve_task
      }
  }
  match reserve {
    Some(_) => {
      // `server_pid` and `active_trees` suspend, so another request can Unblock
      // a quiet attempt and make it hold a slot before this reservation.
      // Recount with no suspension between the check and the reserve, and never
      // reserve on a paused queue.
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
fn find_task(tasks : Array[@domain.Task], id : @domain.TaskId) -> @domain.Task? {
  for task in tasks {
    if task.id == id {
      return Some(task)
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
