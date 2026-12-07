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
/// The observation recorded for one attempt, when this tick has one.
pub fn OpenCodeObservation::attempt(
  self : OpenCodeObservation,
  attempt_id : String,
) -> AttemptObservation? {
  observation_for(self, attempt_id)
}

///|
/// Whether one open attempt holds a dispatch slot, given what the watcher saw
/// of its session tree. `observed` is `None` when there is no observation for
/// the attempt; a manual block then keeps its slot, because a failed lookup
/// must never free a slot that is really in use.
///
/// The rules, shared with `Store::open_slot_count` so the scheduler and the
/// pre-reservation recheck cannot drift:
///   * waiting, in-progress.running and in-progress.settling always hold one;
///   * in-progress.starting holds one once its prompt may be in flight, or as
///     soon as its own session tree runs (the link may not be persisted yet);
///   * blocked.manual holds one only while its session tree or worktree shells
///     are active;
///   * a timed-out block never holds one.
pub fn attempt_holds_slot(
  attempt : DispatchAttempt,
  observed : AttemptObservation?,
) -> Bool {
  if attempt.state != Reserved {
    return false
  }
  if attempt.task_status.holds_slot() {
    return true
  }
  let tree_active = match observed {
    Some(item) => item.tree_active
    None => false
  }
  let own_tree_active = match observed {
    Some(item) => item.own_tree_active
    None => false
  }
  match attempt.task_status {
    InProgress(Starting) => attempt.prompt_claimed || own_tree_active
    Blocked(Manual) =>
      match observed {
        Some(_) => tree_active
        None => true
      }
    _ => false
  }
}

///|
/// Slots held by this database's open attempts, the value `max_concurrency` is
/// compared with. OpenCode sessions Gilir did not dispatch never count, so
/// interactive chats and a finished attempt's session resumed by hand can
/// never stall the queue.
fn occupied_slots(
  snapshot : StoreSnapshot,
  observation : OpenCodeObservation,
) -> Int32 {
  let mut occupied = 0
  for attempt in snapshot.attempts {
    if attempt_holds_slot(attempt, observation.attempt(attempt.id)) {
      occupied = occupied + 1
    }
  }
  occupied
}

///|
/// A resume candidate is one linked session the watcher saw active again,
/// read with the task it belongs to and that task's link order.
pub(all) struct ResumeCandidate {
  session_id : String
  session_seq : Int64
  task_id : TaskId
  task_status : TaskStatus
}

///|
/// Active session roots that are not already owned by an open attempt. An open
/// attempt owns the session it linked, and the deterministic
/// `ses_gilir_<attempt>` session its bootstrap creates, so neither is mistaken
/// for a person's resume. The result is trimmed, de-duplicated and sorted so a
/// tick is deterministic.
pub fn reattach_roots(
  attempts : Array[DispatchAttempt],
  active_roots : Array[String],
) -> Array[String] {
  let owned : Map[String, Bool] = Map([])
  for attempt in attempts {
    owned[attempt_session_id(attempt.id)] = true
    match attempt.session_id {
      Some(session_id) => owned[session_id] = true
      None => ()
    }
  }
  let seen : Map[String, Bool] = Map([])
  let roots : Array[String] = []
  for raw in active_roots {
    let id = raw.trim().to_owned()
    if id.length() == 0 || seen.contains(id) || owned.contains(id) {
      continue
    }
    seen[id] = true
    roots.push(id)
  }
  roots.sort()
  roots
}

///|
/// Pick the sessions to re-attach. A person continuing any historical session of
/// a task means the work runs again: the task moves to `in-progress.running`.
///
/// * A task with an open attempt is skipped: its wrap-up turn must not bounce
///   the task it just moved to review.
/// * A manual block and the runtime states are skipped; `step` refuses the
///   trigger there, and a manual block is a human decision.
/// * When several sessions of one task are active, the newest link wins, so at
///   most one attempt is opened per task and the choice is deterministic.
pub fn select_reattach(
  candidates : Array[ResumeCandidate],
  open_tasks : Array[TaskId],
) -> Array[ResumeCandidate] {
  let open : Map[Int32, Bool] = Map([])
  for task_id in open_tasks {
    open[task_id.value] = true
  }
  let ordered = candidates.copy()
  ordered.sort_by(fn(left, right) {
    if right.session_seq > left.session_seq {
      1
    } else if right.session_seq < left.session_seq {
      -1
    } else {
      0
    }
  })
  let attached : Map[Int32, Bool] = Map([])
  let selected : Array[ResumeCandidate] = []
  for candidate in ordered {
    if open.contains(candidate.task_id.value) ||
      attached.contains(candidate.task_id.value) {
      continue
    }
    let outcome = step(
      { has_open_attempt: true },
      candidate.task_status,
      "",
      SessionResumed,
    )
    match outcome {
      Changed(transition) =>
        if transition.status == InProgress(Running) {
          attached[candidate.task_id.value] = true
          selected.push(candidate)
        }
      _ => ()
    }
  }
  selected
}

///|
/// Whether a manually blocked attempt's session has finished its work.
///
/// A claim alone does not prove delivery: the bootstrap message may still sit
/// in OpenCode's inbox. The run counts as finished only when nothing of the tree
/// is active or waiting on a person and the recorded success came after the
/// attempt's bootstrap was delivered, so an outcome left over from an earlier
/// turn cannot close a fresh attempt. A resumed session has no bootstrap prompt
/// and is taken as already delivered, as main does: its observable `outcome` is
/// the only finish signal Gilir has.
fn blocked_session_finished(
  attempt : DispatchAttempt,
  item : AttemptObservation,
  observation : OpenCodeObservation,
) -> Bool {
  if item.tree_active || item.pending_input {
    return false
  }
  if item.outcome != Some("succeeded") {
    return false
  }
  if server_restarted(attempt, observation) {
    return false
  }
  let idle_at = match item.idle_at {
    Some(value) => value
    None => return false
  }
  match item.prompt_delivered_at {
    Some(delivered_at) => idle_at >= delivered_at
    None =>
      // No bootstrap delivery evidence. Only a resumed session qualifies: its
      // linked session is not the deterministic bootstrap one. A person's
      // session was already prompted by the attempt that created it, so main
      // treats it as delivered with no reattachment-time cutoff; the quiet,
      // succeeded outcome is the whole finish signal. A bootstrap with a
      // queued message must stay open.
      match attempt.session_id {
        Some(session_id) => session_id != attempt_session_id(attempt.id)
        None => false
      }
  }
}

///|
/// Whether the OpenCode server changed under a still-reserved attempt, so an
/// outcome recorded by the previous server is stale. A missing observed pid
/// says nothing and never counts as a restart.
fn server_restarted(
  attempt : DispatchAttempt,
  observation : OpenCodeObservation,
) -> Bool {
  match observation.server_pid {
    Some(current) => current != attempt.server_pid
    None => false
  }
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
      // A task that left scheduler ownership (review, done, backlog, todo)
      // keeps its attempt open until its session tree stops. Closing it while
      // the tree runs would make the next tick re-attach the session and bounce
      // the task back to running. A manual block is human-owned and never
      // closes here; the slot accounting already stops counting its work.
      let departed = !attempt.task_status.scheduler_owned() &&
        attempt.task_status != Blocked(Manual)
      if departed {
        if item.tree_active || item.pending_input {
          Idle
        } else if item.failed {
          CloseDeparted(
            attempt_id=attempt.id,
            outcome=Failure,
            detail=match item.failure_detail {
              Some(text) => text
              None => "OpenCode session failed"
            },
          )
        } else {
          CloseDeparted(
            attempt_id=attempt.id,
            outcome=Success,
            detail="OpenCode session finished",
          )
        }
      } else if attempt.task_status == Blocked(Manual) &&
        blocked_session_finished(attempt, item, observation) {
        // A manual block keeps its attempt while the session may still be
        // working. Once its prompt was delivered and the run has ended, the
        // attempt is over: there is nothing left for the block to hold open,
        // and the next Unblock must start a fresh attempt instead.
        CloseDeparted(
          attempt_id=attempt.id,
          outcome=Success,
          detail="OpenCode session finished",
        )
      } else if attempt.task_status == Blocked(Manual) &&
        !item.tree_active &&
        server_restarted(attempt, observation) {
        // OpenCode restarted under this attempt and nothing of its tree runs:
        // the run is gone, so a leftover success cannot be read as progress.
        CloseDeparted(
          attempt_id=attempt.id,
          outcome=Failure,
          detail="OpenCode server restarted and the session is not running",
        )
      } else {
        // Both waiting leaves have a clock that can expire; a running or
        // settling task must never be timed out from here.
        let expired = item.wait_elapsed &&
          attempt.task_status.is_within(Waiting(Input))
        if item.failed && !item.tree_active {
          // A failed or interrupted run is terminal only once no session of the
          // tree is active. An active tree means someone continued the session
          // after that outcome, so the old outcome is stale and the pending or
          // busy case owns the turn.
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
}

///|
/// Order candidates the way the store's selection query does: strict priority,
/// then `todo.changes_requested`/`todo.unblocked`, then fewer direct blockers
/// currently in review, then task order.
fn candidate_key(
  task : Task,
  edges : Array[Dependency],
  statuses : Array[(TaskId, TaskStatus)],
) -> (Int32, Int32, Int32, Int32) {
  let changes_bonus = match task.status {
    Todo(ChangesRequested) | Todo(Unblocked) => 0
    _ => 1
  }
  let mut in_review = 0
  for edge in edges {
    if edge.task_id == task.id {
      for pair in statuses {
        if pair.0 == edge.depends_on && pair.1 == InReview {
          in_review = in_review + 1
        }
      }
    }
  }
  (task.priority.rank(), changes_bonus, in_review, task.id.value)
}

///|
fn better_candidate(
  left : Task,
  right : Task,
  edges : Array[Dependency],
  statuses : Array[(TaskId, TaskStatus)],
) -> Bool {
  let a = candidate_key(left, edges, statuses)
  let b = candidate_key(right, edges, statuses)
  if a.0 != b.0 {
    return a.0 < b.0
  }
  if a.1 != b.1 {
    return a.1 < b.1
  }
  if a.2 != b.2 {
    return a.2 < b.2
  }
  a.3 < b.3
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
                if better_candidate(
                  task,
                  current,
                  snapshot.dependencies,
                  statuses,
                ) {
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

  { fail, decisions, reserve_task, occupied, }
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
