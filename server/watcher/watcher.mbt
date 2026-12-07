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
}

///|
pub fn Watcher::new() -> Watcher {
  { uncertain: Set([]), }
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
  let mut attempts = store.list_open_attempts()
  let dependencies = store.all_dependencies()
  let queue = store.queue_settings()
  // Observation shares one read of the server identity and active trees.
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
    let resumed = store.resume_sessions(client.url(), pid, roots, Some(now()))
    let _ = resumed
    tasks = store.list_tasks({
      project_id: None,
      repo_id: None,
      status: None,
      priority: None,
    })
    attempts = store.list_open_attempts()
  }
  let observed = @opencode.observe_active(client, trees, attempts, pid, now~)
  // Uncertainty does not change the evidence about the session link. It only
  // holds capacity until a receipt is observed or the reservation is gone.
  let live : Set[String] = Set([])
  for attempt in attempts {
    if attempt.state == @domain.AttemptState::Reserved &&
      attempt.task_status == @domain.InProgress(@domain.Starting) &&
      attempt.server_pid == pid &&
      attempt.server_url == client.url() &&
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
      attempt.server_url == client.url() &&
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
    if store.reserve(client.url(), pid) is Some(attempt) {
      self.bootstrap(store, client, attempt, observation)
    }
  }
  plan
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
pub const TICK_INTERVAL_MS : Int32 = 1000

///|
/// Run the watcher until the server cancels it on shutdown.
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
        Some(ObservationUnavailable(reason~)) =>
          { occupied: None, error: reason, }
        _ => { occupied: Some(plan.occupied), error: "", }
      }
    } catch {
      @protocol.AppError::_ as error =>
        { occupied: None, error: error.message(), }
      @opencode.OpenCodeError::_ as error =>
        { occupied: None, error: error.message(), }
      error => { occupied: None, error: error.to_string(), }
    }
    publish(status)
    @async.sleep(interval_ms)
  }
}
