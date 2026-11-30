///|
/// Pure watcher tick planner.
///
/// The imperative shell gathers one `StoreSnapshot` and one
/// `OpenCodeObservation`, calls `reconcile`, then applies the returned
/// decisions through the store. Keeping this pure makes the fail-closed and
/// capacity invariants provable.
fn observation_for(
  observation : OpenCodeObservation,
  attempt_id : String,
) -> AttemptObservation? {
  for item in observation.attempts {
    if item.attempt_id == attempt_id {
      return Some(item)
    }
  }
  None
}

///|
fn occupied_slots(
  snapshot : StoreSnapshot,
  observation : OpenCodeObservation,
) -> Int32 {
  let mut occupied = 0
  for attempt in snapshot.attempts {
    if attempt.state != Reserved {
      continue
    }
    // Waiting, in-progress.running/settling always hold a slot.
    if attempt.task_status.holds_slot() {
      occupied = occupied + 1
      continue
    }
    // Starting holds a slot only once its first prompt may be in flight.
    if attempt.task_status == InProgress(Starting) && attempt.prompt_claimed {
      occupied = occupied + 1
      continue
    }
    // A manual block holds a slot only while its session tree is active.
    if attempt.task_status == Blocked(Manual) {
      match observation_for(observation, attempt.id) {
        Some(item) => if item.tree_active { occupied = occupied + 1 }
        None => ()
      }
    }
  }
  occupied
}

///|
fn decision_for(
  attempt : DispatchAttempt,
  observation : OpenCodeObservation,
) -> DispatchDecision {
  match observation_for(observation, attempt.id) {
    None =>
      FailAttempt(attempt_id=attempt.id, detail="OpenCode session vanished")
    Some(item) => {
      // Both waiting leaves have a clock that can expire; a running or
      // settling task must never be timed out from here.
      let expired = item.wait_elapsed &&
        attempt.task_status.is_within(Waiting(Input))
      if item.failed {
        FailAttempt(
          attempt_id=attempt.id,
          detail=match item.failure_detail {
            Some(text) => text
            None => "OpenCode session failed"
          },
        )
      } else if item.pending_input {
        if expired {
          WaitFor(attempt_id=attempt.id, trigger=WaitTimeout)
        } else {
          WaitFor(attempt_id=attempt.id, trigger=PendingInput(None))
        }
      } else if item.tree_active {
        WaitFor(attempt_id=attempt.id, trigger=TreeActive)
      } else if item.settle_elapsed &&
        attempt.task_status == InProgress(Settling) {
        WaitFor(attempt_id=attempt.id, trigger=SettleElapsed)
      } else if expired {
        WaitFor(attempt_id=attempt.id, trigger=WaitTimeout)
      } else if item.quiet {
        WaitFor(attempt_id=attempt.id, trigger=TreeQuiet)
      } else {
        Idle
      }
    }
  }
}

///|
fn candidate_key(task : Task) -> (Int32, Int32, Int32) {
  let changes_bonus = match task.status {
    Todo(ChangesRequested) | Todo(Unblocked) => 0
    _ => 1
  }
  (task.priority.rank(), changes_bonus, task.id.value)
}

///|
fn better_candidate(left : Task, right : Task) -> Bool {
  let a = candidate_key(left)
  let b = candidate_key(right)
  if a.0 != b.0 {
    return a.0 < b.0
  }
  if a.1 != b.1 {
    return a.1 < b.1
  }
  a.2 < b.2
}

///|
/// Plan one watcher tick.
///
/// Fail-closed rules:
///   * an unavailable OpenCode observation produces no reservation;
///   * a paused queue produces no reservation;
///   * `occupied + planned dispatches` never exceeds `max_concurrency`;
///   * at most one new dispatch is planned per tick.
pub fn reconcile(
  snapshot : StoreSnapshot,
  observation : OpenCodeObservation,
  _now : Int64,
) -> WatcherPlan {
  let decisions : Array[DispatchDecision] = []
  let mut fail : WatcherFailure? = None
  match observation.health {
    Unavailable(message~) => fail = Some(ObservationUnavailable(reason=message))
    Available =>
      // An unavailable observation says nothing about any attempt, so it must
      // never be read as "the session vanished". Fail closed and leave state
      // untouched until the next tick.
      for attempt in snapshot.attempts {
        if attempt.state == Reserved {
          let decision = decision_for(attempt, observation)
          match decision {
            Idle => ()
            _ => decisions.push(decision)
          }
        }
      }
  }

  let occupied = occupied_slots(snapshot, observation)
  let mut reserve_task : TaskId? = None

  if snapshot.queue.paused {
    fail = Some(QueueDrained)
  }

  match fail {
    Some(_) => ()
    None =>
      if occupied < snapshot.queue.max_concurrency {
        let statuses : Array[(TaskId, TaskStatus)] = []
        for task in snapshot.tasks {
          statuses.push((task.id, task.status))
        }
        let open_ids : Array[TaskId] = []
        for attempt in snapshot.attempts {
          if attempt.state == Reserved {
            open_ids.push(attempt.task_id)
          }
        }
        let mut candidate : Task? = None
        for task in snapshot.tasks {
          if dispatch_eligible(snapshot.dependencies, statuses, task, open_ids) {
            match candidate {
              None => candidate = Some(task)
              Some(current) =>
                if better_candidate(task, current) {
                  candidate = Some(task)
                }
            }
          }
        }
        match candidate {
          Some(task) => reserve_task = Some(task.id)
          None => ()
        }
      }
  }

  {
    fail,
    decisions,
    reserve_task,
    occupied,
    active_trees: observation.active_trees,
  }
}

///|
/// Convenience used by the shell and tests: whether a plan may reserve.
pub fn WatcherPlan::will_reserve(self : WatcherPlan) -> Bool {
  match (self.fail, self.reserve_task) {
    (None, Some(_)) => true
    _ => false
  }
}

///|
pub fn WatcherPlan::planned_dispatches(self : WatcherPlan) -> Int32 {
  match self.reserve_task {
    Some(_) => 1
    None => 0
  }
}
