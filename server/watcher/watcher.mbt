///|
/// Passive watcher shell. The planner is pure (`shared/domain`); this module
/// gathers observations, applies decisions and performs reservations.
///
/// One `Watcher` carries the only state a tick needs across ticks: the set of
/// attempts whose first prompt was sent but not confirmed. Such an attempt keeps
/// its dispatch slot and is resent with the same message id on a later tick,
/// exactly as main's `uncertain` map does.
using @domain {
  type DispatchAttempt,
  type OpenCodeObservation,
  type StoreSnapshot,
}

///|
pub struct Watcher {
  mut uncertain : Set[String]
}

///|
pub fn Watcher::new() -> Watcher {
  { uncertain: Set([]), }
}

///|
/// Run one tick, holding an attempt whose prompt send was uncertain across
/// ticks.
pub async fn Watcher::tick(
  self : Watcher,
  store : @store.Store,
  client : @opencode.Client,
) -> @domain.WatcherPlan raise Error {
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
  // Drop uncertain entries that no longer describe an open, starting attempt
  // bound to this server before they are stamped and counted: a prompt that was
  // accepted, an attempt that ended, a task a person moved away, and a
  // reservation made against another server (a restart or URL change) all stop
  // being retry candidates, so none of them holds a slot forever. An attempt
  // whose once-uncertain prompt this tick observed landing (`tree_active`) is
  // no longer uncertain either: the run is under way.
  prune_uncertain(self, attempts, client, observation)
  // Stamp this tick's observation with the attempts whose first prompt send is
  // still uncertain. Their slot is held by the same `attempt_holds_slot` rule
  // the planner and the store recheck share, so an uncertain attempt cannot be
  // double-counted or overlooked.
  let observation : OpenCodeObservation = {
    ..observation,
    attempts: observation.attempts.map(fn(item) {
      { ..item, prompt_uncertain: self.uncertain.contains(item.attempt_id) }
    }),
  }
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
  let occupied = store.open_slot_count(observation) catch {
    _ => return plan
  }
  let plan = { ..plan, occupied, }
  // Never bootstrap while the queue is paused or OpenCode is unreadable.
  if observation.health != @domain.Available {
    return plan
  }
  let settings = store.queue_settings() catch { _ => return plan }
  if settings.paused {
    return plan
  }
  // Pass 2: resume or retry the oldest stranded candidate first, one per tick,
  // so a crash can never push the queue past `max_concurrency` and a later
  // uncertain attempt can still retry behind a capacity-blocked older one.
  let mut occupied_now = store.open_slot_count(observation) catch {
    _ => return plan
  }
  let mut blocked = false
  let candidates = try {
    Some(store.list_open_attempts())
  } catch {
    _ => None
  }
  match candidates {
    Some(items) =>
      for attempt in items {
        if attempt.state != @domain.AttemptState::Reserved ||
          attempt.task_status != @domain.InProgress(@domain.Starting) {
          continue
        }
        // Only resume against the server that reserved it: the same origin and
        // the same pid, so a restarted or replaced OpenCode is refused.
        let same_pid = match observation.server_pid {
          Some(current) => current == attempt.server_pid
          None => false
        }
        if !same_pid || client.url() != attempt.server_url {
          continue
        }
        let own = if @domain.attempt_holds_slot(
          attempt,
          observation.attempt(attempt.id),
        ) {
          1
        } else {
          0
        }
        let others = occupied_now - own
        if others >= settings.max_concurrency {
          blocked = true
          continue
        }
        // A non-definitive send failure raised out of bootstrap fails the tick
        // after marking the attempt uncertain, exactly as main does: the error
        // propagates so the published status says the count is unknown.
        let done = self.bootstrap(store, client, attempt, others, active)
        if !done {
          // A prompt is in flight (sent or uncertain): one per tick.
          return { ..plan, occupied: occupied_now, }
        }
        occupied_now = store.open_slot_count(observation) catch {
          _ => occupied_now
        }
      }
    None => ()
  }
  if blocked || occupied_now >= settings.max_concurrency {
    return { ..plan, occupied: occupied_now, }
  }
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
        Some(attempt) => {
          let _ = self.bootstrap(store, client, attempt, occupied, active)
        }
        None => ()
      }
    }
    None => ()
  }
  plan
}

///|
/// Whether this tick observed a running tree for a session. An unreadable
/// active-tree read means the tick already failed closed.
fn tree_busy(active : @opencode.ActiveTrees?, session_id : String) -> Bool {
  match active {
    Some(trees) =>
      match trees.trees.get(session_id) {
        Some(members) => members.length() > 0
        None => false
      }
    None => false
  }
}

///|
/// Keep only the uncertain entries that still describe an open, starting
/// attempt bound to the same OpenCode server. A prompt that was accepted, an
/// attempt that ended, a task a person moved away, and a reservation made
/// against a different server (a restart or URL change) all stop being retry
/// candidates, so none of them holds a slot forever.
fn prune_uncertain(
  watcher : Watcher,
  open : Array[DispatchAttempt],
  client : @opencode.Client,
  observation : @domain.OpenCodeObservation,
) -> Unit {
  let live : Set[String] = Set([])
  for attempt in open {
    let same_pid = match observation.server_pid {
      Some(current) => current == attempt.server_pid
      None => true
    }
    let landed = match observation.attempt(attempt.id) {
      Some(item) => item.tree_active
      None => false
    }
    if attempt.state == @domain.AttemptState::Reserved &&
      attempt.task_status == @domain.InProgress(@domain.Starting) &&
      same_pid &&
      client.url() == attempt.server_url &&
      !landed {
      live.insert(attempt.id)
    }
  }
  let kept : Array[String] = []
  watcher.uncertain.each(fn(id) {
    if live.contains(id) {
      kept.push(id)
    }
  })
  watcher.uncertain = Set::from_array(kept)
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
/// The three-way answer to a bootstrap's re-gate: send, hold for a later tick,
/// or the attempt is already resolved without sending.
priv enum BootstrapGate {
  Proceed
  Hold
  Resolved
}

///|
/// Bootstrap one attempt with no accepted prompt: create or reuse its worktree,
/// create and link its session, and send the first prompt. `done` reports that
/// the attempt was resolved without sending, so the caller may move on.
///
/// Every step is idempotent (the worktree name, session id and message id are
/// deterministic), so a retry after a crash or an uncertain send repeats the
/// same work instead of duplicating it.
async fn Watcher::bootstrap(
  self : Watcher,
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
  others : Int32,
  active : @opencode.ActiveTrees?,
) -> Bool raise Error {
  let session_id = @domain.attempt_session_id(attempt.id)
  let message_id = @domain.attempt_message_id(attempt.id)
  // Gate 1: a task that left the run is abandoned, and a paused or full queue
  // holds without sending.
  match ready(store, attempt, others) {
    Resolved => return true
    Hold => return false
    Proceed => ()
  }
  // Never create a worktree or session for a tree this tick already saw
  // running: the run is already in progress and is followed, not steered.
  if tree_busy(active, session_id) {
    return true
  }
  let worktree = match self.worktree(store, client, attempt) {
    WorktreeReady(directory~) => directory
    WorktreeResolved => return true
  }
  let task_id = attempt.task_id
  let title = "Gilir task " + task_id.to_string()
  let session = client.create_session(session_id, title, worktree) catch {
    (error : @opencode.OpenCodeError) =>
      match error {
        DirectoryMismatch(got~, ..) => {
          let _ = self.finish(
            store,
            attempt,
            @domain.AttemptOutcome::Failure,
            "OpenCode session " +
            session_id +
            " exists in \"" +
            got +
            "\", not the task worktree \"" +
            worktree +
            "\"; delete the session or recreate the task",
          )
          return true
        }
        _ => {
          let done = self.rejected(store, attempt, "create session", error)
          if !done {
            raise error
          }
          return done
        }
      }
  }
  let _ = session
  let linked = try {
    store.link_session(attempt.id, session_id, client.link(session_id), worktree)
    true
  } catch {
    (error : @protocol.AppError) =>
      if closed_meanwhile(store, attempt, error) {
        false
      } else {
        raise error
      }
  }
  if !linked {
    return true
  }
  // Gate 2: the worktree and session calls suspend for a long time, so a
  // person may have moved or paused the queue since gate 1.
  match ready(store, attempt, others) {
    Resolved => return true
    Hold => return false
    Proceed => ()
  }
  // Read the task (with this attempt's session already linked) before the
  // claim, so a read failure cannot leave a claim that no send follows.
  let detail = store.show(task_id)
  // Re-read the server just before sending: minutes may have passed and the
  // session may have started on its own.
  if running(client, session_id) {
    return true
  }
  // Claim the prompt before sending it, so a concurrent block or another tick
  // that already claimed it wins. A starting attempt that is *already* claimed
  // can only be a stale claim from an earlier process (one watcher per
  // database, and every failure path releases the claim): resending the same
  // message id is idempotent, so recover it instead of leaving the slot held
  // forever.
  let mut send = false
  let claimed = store.claim_prompt(attempt.id) catch {
    (error : @protocol.AppError) =>
      match error {
        NotFound(_) => return true
        Conflict(_) => return true
        _ => raise error
      }
  }
  if claimed {
    send = true
  } else {
    match (try {
      Some(store.open_attempt_by_id(attempt.id))
    } catch {
      _ => None
    }) {
      Some(Some(open)) =>
        if open.state == @domain.AttemptState::Reserved &&
          open.task_status == @domain.InProgress(@domain.Starting) &&
          open.prompt_claimed {
          send = true
        }
      _ => ()
    }
  }
  if !send {
    return true
  }
  let sent = try {
    client.prompt(session_id, message_id, dispatch_prompt(detail, attempt.id))
    true
  } catch {
    (error : @opencode.OpenCodeError) => {
      // The prompt id is deterministic and resending it returns the original
      // message, so a retry is safe: release the claim and retry the same id.
      store.release_prompt(attempt.id) catch { _ => () }
      if self.rejected(store, attempt, "send prompt", error) {
        true
      } else {
        self.uncertain.insert(attempt.id)
        raise error
      }
    }
  }
  if !sent {
    return true
  }
  self.uncertain.remove(attempt.id)
  // OpenCode accepted the message: the run has started from Gilir's side.
  let _ = try {
    let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
    Some(())
  } catch {
    (error : @protocol.AppError) =>
      match error {
        Conflict(_) | NotFound(_) => None
        _ => raise error
      }
  }
  false
}

///|
/// Re-gate a bootstrap: abandon an attempt whose task left the run, hold while
/// paused or full, and otherwise proceed.
fn ready(
  store : @store.Store,
  attempt : DispatchAttempt,
  others : Int32,
) -> BootstrapGate raise Error {
  let abandoned = store.abandon_attempt_before_prompt(attempt.id) catch {
    (error : @protocol.AppError) =>
      match error {
        NotFound(_) => true
        _ => raise error
      }
  }
  if abandoned {
    return Resolved
  }
  let settings = store.queue_settings()
  if settings.paused || others >= settings.max_concurrency {
    Hold
  } else {
    Proceed
  }
}

///|
/// Whether a session tree runs on the server right now. An unreadable server
/// counts as running so the attempt waits rather than guessing.
async fn running(client : @opencode.Client, session_id : String) -> Bool {
  let trees = client.active_trees() catch {
    (error : @protocol.AppError) => {
      let _ = error
      return true
    }
  }
  match trees.trees.get(session_id) {
    Some(members) => members.length() > 0
    None => false
  }
}

///|
/// Whether an attempt was finished while it was being bootstrapped, as when a
/// person moves a task back to the queue and the store abandons its attempt.
fn closed_meanwhile(
  store : @store.Store,
  attempt : DispatchAttempt,
  error : @protocol.AppError,
) -> Bool {
  match error {
    Conflict(_) =>
      match (try {
        Some(store.open_attempt_by_id(attempt.id))
      } catch {
        _ => None
      }) {
        Some(Some(open)) => open.state != @domain.AttemptState::Reserved
        _ => true
      }
    _ => false
  }
}

///|
/// Fail an attempt when OpenCode definitively refused a request with a 4xx
/// response. A 401/403 (bad or rotated password), 408 (timeout) and 429 (rate
/// limit) are left to retry; a 5xx or a lost response is left uncertain.
fn Watcher::rejected(
  self : Watcher,
  store : @store.Store,
  attempt : DispatchAttempt,
  op : String,
  error : @opencode.OpenCodeError,
) -> Bool {
  match error {
    Status(code~, ..) =>
      if definitive(code) {
        let _ = self.finish(
          store,
          attempt,
          @domain.AttemptOutcome::Failure,
          "OpenCode rejected " + op + ": " + error.message(),
        )
        true
      } else {
        false
      }
    _ => false
  }
}

///|
/// Whether a status code is a permanent refusal. Auth, timeout and rate-limit
/// 4xx are retryable; every other 4xx is definitive.
fn definitive(code : Int) -> Bool {
  code >= 400 && code < 500 && code != 401 && code != 403 && code != 408 &&
  code != 429
}

///|
/// Close an attempt with an outcome, swallowing a race that already closed it.
fn Watcher::finish(
  self : Watcher,
  store : @store.Store,
  attempt : DispatchAttempt,
  outcome : @domain.AttemptOutcome,
  detail : String,
) -> Unit {
  self.uncertain.remove(attempt.id)
  // A failure to close a race-lost attempt is not something this tick can act
  // on; the attempt's outcome is already decided by whichever write won.
  store.finish_attempt(attempt.id, outcome, detail) catch {
    _ => ()
  }
}

///|
/// The worktree a bootstrap runs in, or a resolved attempt that must not start.
priv enum BootstrapWorktree {
  WorktreeReady(directory~ : String)
  WorktreeResolved
}

///|
/// Resolve the attempt's worktree. A recorded directory is reused and fails
/// closed when it disappeared; otherwise a named worktree is reserved and
/// created from the task's repository, and its directory is persisted before
/// any session exists.
async fn Watcher::worktree(
  self : Watcher,
  store : @store.Store,
  client : @opencode.Client,
  attempt : DispatchAttempt,
) -> BootstrapWorktree raise Error {
  match store.task_worktree(attempt.task_id) {
    Some(existing) => {
      let kind = @fs.kind(existing) catch {
        (error) => {
          let _ = self.finish(
            store,
            attempt,
            @domain.AttemptOutcome::Failure,
            "task worktree " +
            existing +
            " is not accessible (" +
            error.to_string() +
            "); restore it with `git -C " +
            attempt.repo_path +
            " worktree add --detach " +
            existing +
            "` or recreate the task",
          )
          return WorktreeResolved
        }
      }
      if kind == @fs.FileKind::Directory {
        return WorktreeReady(directory=existing)
      }
      let _ = self.finish(
        store,
        attempt,
        @domain.AttemptOutcome::Failure,
        "task worktree " +
        existing +
        " is no longer a directory; restore it or recreate the task",
      )
      return WorktreeResolved
    }
    None => {
      let project = client.project_id(attempt.repo_path) catch {
        (error : @protocol.AppError) =>
          match error {
            NotFound(_) => {
              let _ = self.finish(
                store,
                attempt,
                @domain.AttemptOutcome::Failure,
                "OpenCode does not know repository " +
                attempt.repo_path +
                "; re-add it to a running OpenCode server",
              )
              return WorktreeResolved
            }
            _ => raise error
          }
      }
      let directories : Array[String] = []
      for worktree in client.list_worktrees(project) {
        directories.push(worktree.directory)
      }
      let (name, reserved) = store.reserve_worktree_name(
        attempt.id,
        project,
        directories,
      )
      let directory = if reserved {
        // An earlier tick reserved this exact name and may already have sent
        // the create request. Adopt the directory it made instead of asking for
        // a second worktree with the same name.
        let mut recovered : String? = None
        for candidate in directories {
          if candidate == attempt.repo_path || basename(candidate) != name {
            continue
          }
          match recovered {
            Some(previous) =>
              if previous != candidate {
                let _ = self.finish(
                  store,
                  attempt,
                  @domain.AttemptOutcome::Failure,
                  "multiple OpenCode worktrees are named \"" +
                  name +
                  "\"; resolve the duplicate before retrying",
                )
                return WorktreeResolved
              }
            None => recovered = Some(candidate)
          }
        }
        match recovered {
          Some(path) => path
          None => {
            let created = client.create_worktree(project, name, from=attempt.repo_path) catch {
              (error : @opencode.OpenCodeError) => {
                let done = self.rejected(store, attempt, "create worktree", error)
                if done {
                  return WorktreeResolved
                }
                raise error
              }
            }
            created.directory
          }
        }
      } else {
        let created = client.create_worktree(project, name, from=attempt.repo_path) catch {
          (error : @opencode.OpenCodeError) => {
            let done = self.rejected(store, attempt, "create worktree", error)
            if done {
              return WorktreeResolved
            }
            raise error
          }
        }
        created.directory
      }
      let _ = store.set_task_worktree(attempt.id, directory)
      WorktreeReady(directory~)
    }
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
/// The pause between ticks. One second, like main.
pub const TICK_INTERVAL_MS : Int32 = 1000

///|
/// Run one tick every `interval_ms`, reporting each result through `publish`.
/// The server cancels this task on shutdown.
pub async fn run(
  store : @store.Store,
  client : @opencode.Client,
  interval_ms : Int32,
  publish : (RuntimeStatus) -> Unit,
) -> Unit {
  let watcher = Watcher::new()
  while true {
    let status : RuntimeStatus = try {
      let plan = watcher.tick(store, client)
      match plan.fail {
        // An unreadable server says nothing about which slots are in use:
        // report the error and leave the count unknown.
        Some(ObservationUnavailable(reason~)) =>
          { occupied: None, error: reason, }
        _ => { occupied: Some(plan.occupied), error: "", }
      }
    } catch {
      (error : Error) =>
        { occupied: None, error: error_message(error), }
    }
    publish(status)
    @async.sleep(interval_ms)
  }
}

///|
/// The human-readable text for any error a tick can raise, so the published
/// status never loses the reason.
fn error_message(error : Error) -> String {
  if error is @protocol.Internal(message) {
    message
  } else if error is @protocol.Invalid(message) {
    message
  } else if error is @protocol.Conflict(message) {
    message
  } else if error is @protocol.NotFound(message) {
    message
  } else if error is @opencode.OpenCodeError::Status(verb~, path~, code~, tag~, detail~) {
    let error : @opencode.OpenCodeError = Status(
      verb~,
      path~,
      code~,
      tag~,
      detail~,
    )
    error.message()
  } else if error is @opencode.OpenCodeError::Failure(message~) {
    message
  } else if error is @opencode.OpenCodeError::DirectoryMismatch(got~, want~) {
    let error : @opencode.OpenCodeError = DirectoryMismatch(got~, want~)
    error.message()
  } else {
    error.to_string()
  }
}
