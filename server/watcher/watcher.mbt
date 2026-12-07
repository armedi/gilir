///|
/// Passive watcher shell. The planner is pure (`shared/domain`); this module
/// gathers observations, applies decisions and performs reservations.
using @domain {
  type DispatchAttempt,
  type OpenCodeObservation,
  type StoreSnapshot,
}

///|
pub struct Watcher {
  uncertain : Set[String]
  runtime : RuntimeTracker
}

///|
pub fn Watcher::new() -> Watcher {
  { uncertain: Set([]), runtime: RuntimeTracker::new() }
}

///|
pub async fn Watcher::tick(
  self : Watcher,
  store : @store.Store,
  client : @opencode.Client,
  now~ : () -> Int64 = @store.Store::now,
) -> @domain.WatcherPlan {
  let mut tasks = store.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  let dependencies = store.all_dependencies()
  let queue = store.queue_settings()
  // Observation shares one read of the server identity and active trees.
  // Both are required: without the pid a reservation cannot be verified and a
  // restart cannot be detected, and without the trees an attempt's work cannot
  // be classified. Either failing fails the whole tick before any write, so the
  // state is left untouched rather than guessed at.
  let pid = client.server_pid()
  let trees = client.active_trees()
  let server_url = client.url()
  let existing = store.list_open_attempts()
  for attempt in existing {
    if !same_server_url(attempt.server_url, server_url) {
      raise @protocol.Internal(
        "watcher: attempt \{attempt.id} for task \{attempt.task_id.to_string()} belongs to OpenCode server \{attempt.server_url}, not \{server_url}",
      )
    }
  }
  let observed_at = now()
  let clock = () => observed_at
  // Observe existing attempts before any re-attachment writes. Both groups
  // use the same active trees, session cache, server PID and clock.
  let observed = @opencode.observe_active(
    client,
    trees,
    existing,
    pid,
    now=clock,
  )
  let mut attempts = existing
  let roots = @domain.reattach_roots(existing, trees.trees.keys().to_array())
  if roots.length() > 0 {
    let resumed = store.resume_sessions(
      server_url,
      pid,
      roots,
      Some(observed_at),
    )
    let fresh = @opencode.observe_active(client, trees, resumed, pid, now=clock)
    observed.attempts.push_iter(fresh.attempts.iter())
    tasks = store.list_tasks({
      project_id: None,
      repo_id: None,
      status: None,
      priority: None,
    })
    attempts = store.list_open_attempts()
  }
  // Uncertainty does not change the evidence about the session link. It only
  // holds capacity until a receipt is observed or the reservation is gone.
  let live : Set[String] = Set([])
  for attempt in attempts {
    if attempt.state == @domain.AttemptState::Reserved &&
      attempt.task_status == @domain.InProgress(@domain.Starting) &&
      attempt.server_pid == pid &&
      same_server_url(attempt.server_url, server_url) &&
      observed.attempt(attempt.id) is Some(item) &&
      item.awaits_prompt() {
      live.insert(attempt.id)
    }
  }
  for id in self.uncertain.to_array() {
    if !live.contains(id) {
      self.uncertain.remove(id)
    }
  }
  let observation : OpenCodeObservation = {
    ..observed,
    attempts: observed.attempts.map(item => {
      ..item,
      prompt_uncertain: self.uncertain.contains(item.attempt_id),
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
  let occupied = store.open_slot_count(observation) catch { _ => return plan }
  let plan = { ..plan, occupied, }
  let settings = store.queue_settings()
  if settings.paused {
    return plan
  }
  // Recover one still-unprompted reservation after applying observation.
  // Count only the other attempts against the cap so a stale claim or an
  // uncertain send can retry using its existing slot.
  let remaining = store.list_open_attempts()
  for attempt in remaining {
    guard attempt.state == @domain.AttemptState::Reserved &&
      attempt.task_status == @domain.InProgress(@domain.Starting) &&
      attempt.server_pid == pid &&
      same_server_url(attempt.server_url, server_url) &&
      observation.attempt(attempt.id) is Some(item) &&
      item.awaits_prompt() &&
      !item.own_tree_active else {
      continue
    }
    let own = if @domain.attempt_holds_slot(attempt, Some(item)) {
      1
    } else {
      0
    }
    if occupied - own >= settings.max_concurrency {
      continue
    }
    self.bootstrap(store, client, attempt, observation)
    return plan
  }
  if occupied >= settings.max_concurrency {
    return plan
  }
  // A decision may have freed the only slot this tick. Re-plan from the
  // current rows and use the slot immediately; the store picks the task
  // inside its reservation transaction.
  let fresh : StoreSnapshot = {
    tasks: store.list_tasks({
      project_id: None,
      repo_id: None,
      status: None,
      priority: None,
    }),
    attempts: remaining,
    dependencies: store.all_dependencies(),
    queue: settings,
    in_review_blockers: [],
  }
  if @domain.reconcile(fresh, observation, observed_at).will_reserve() {
    if store.reserve(server_url, pid) is Some(attempt) {
      self.bootstrap(store, client, attempt, observation)
    }
  }
  plan
}

///|
/// An attempt may have stored its origin before URLs were canonicalized.
fn same_server_url(left : String, right : String) -> Bool {
  if left == right {
    return true
  }
  let origin = @opencode.parse_origin(left) catch { _ => return false }
  origin.to_string() == right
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
pub const TICK_INTERVAL_MS : Int32 = 1000

///|
/// Resolve the client per tick and retry once when the connector refreshes
/// credentials. Both passes use the same watcher's pending prompt state.
pub async fn Watcher::tick_once(
  self : Watcher,
  store : @store.Store,
  connector : @opencode.Connector,
) -> RuntimeStatus {
  let (occupied, message) : (Int32?, String) = try {
    let plan = self.tick(store, connector.client()) catch {
      error =>
        if connector.failed(error) {
          self.tick(store, connector.client())
        } else {
          raise error
        }
    }
    match plan.fail {
      Some(ObservationUnavailable(reason~)) =>
        (None, connector.redact(reason))
      _ => (Some(plan.occupied), "")
    }
  } catch {
    error =>
      (None, connector.redact(@opencode.describe(error)))
  }
  self.runtime.observe(occupied, message).unwrap_or(self.runtime.latest())
}

///|
/// The snapshot before the first tick: health is unknown until a tick proves
/// otherwise, matching main's watcher start state.
pub fn initial_status() -> RuntimeStatus {
  { occupied: None, error: @protocol.NOT_YET_POLLED, revision: 0L }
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
  connector : @opencode.Connector,
  interval_ms : Int32,
  publish : (RuntimeStatus) -> Unit,
) -> Unit {
  let watcher = Watcher::new()
  while true {
    let revision = watcher.runtime.latest().revision
    let status = watcher.tick_once(store, connector)
    if status.revision != revision {
      publish(status)
    }
    @async.sleep(interval_ms)
  }
}
