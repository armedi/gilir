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
///   * a vanished session still holds one while a worktree shell runs, and an
///     undelivered prompt still holds one while the session is active — main
///     classifies both as occupying before it looks at the task status;
///   * in-progress.starting holds one once its prompt is claimed or its send
///     is uncertain, or as soon as its own session tree runs;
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
    Some(item) => item.tree_active()
    None => false
  }
  let bootstrap_holds_slot = match observed {
    Some(item) => item.own_tree_active || item.prompt_uncertain
    None => false
  }
  // Two observations main returns as `occupying` regardless of the task status:
  // a session that vanished while its worktree shell runs, and a prompt the
  // server has not delivered while the session is active.
  let owns_work = match observed {
    Some(item) =>
      match item.link {
        Vanished => item.busy
        Undelivered => item.active
        _ => false
      }
    None => false
  }
  if owns_work {
    return true
  }
  match attempt.task_status {
    InProgress(Starting) => attempt.prompt_claimed || bootstrap_holds_slot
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
/// The failure text for an observed failed/interrupted session.
fn session_failure(item : AttemptObservation) -> String {
  match item.outcome {
    Some(value) => "OpenCode session " + value
    None => "OpenCode session failed"
  }
}

///|
/// Whether the OpenCode server changed under a still-reserved attempt, so any
/// outcome it recorded is stale. A missing observed pid says nothing and never
/// counts as a restart.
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
/// An attempt with no accepted prompt: keep it as a bootstrap candidate, unless
/// its task left the run (abandon it) or it was reserved against an earlier
/// server process (fail it visibly) so a stale reservation cannot hold its task
/// forever.
fn unprompted_decision(
  attempt : DispatchAttempt,
  observation : OpenCodeObservation,
) -> DispatchDecision {
  if !attempt.task_status.scheduler_owned() &&
    attempt.task_status != Blocked(Manual) {
    // The task moved away before its prompt was sent: the attempt is abandoned,
    // never prompted. The store re-checks the move in the same transaction.
    return SettleUnprompted(
      attempt_id=attempt.id,
      detail="task moved to " +
      attempt.task_status.to_string() +
      " before the prompt was sent",
    )
  }
  if !server_restarted(attempt, observation) {
    return Idle
  }
  let pid = match observation.server_pid {
    Some(value) => value
    None => 0L
  }
  SettleUnprompted(
    attempt_id=attempt.id,
    detail="OpenCode server restarted (pid " +
      attempt.server_pid.to_string() +
      " -> " +
      pid.to_string() +
      ") before the task prompt was sent; move the task to todo to retry",
  )
}

///|
/// Classify one observed attempt into the decision main's `observe` reaches.
/// `attempt.task_status` is the status this tick's classification starts from:
/// a `starting` attempt whose prompt was accepted is classified as `running`.
fn decision_for(
  attempt : DispatchAttempt,
  item : AttemptObservation,
  observation : OpenCodeObservation,
) -> DispatchDecision {
  let status = attempt.task_status
  let restarted = server_restarted(attempt, observation)
  match item.link {
    // Bootstrap order is create, link, prompt: no link means unprompted.
    Unlinked => unprompted_decision(attempt, observation)
    // A worktree shell can outlive its session. If one still runs under the
    // attempt, the work is not over: keep the slot until it ends rather than
    // failing the task out from under it.
    Vanished =>
      if item.busy {
        Idle
      } else {
        let sid = match attempt.session_id {
          Some(value) => value
          None => attempt.id
        }
        FailAttempt(
          attempt_id=attempt.id,
          detail="OpenCode session " + sid + " no longer exists",
        )
      }
    // The session exists but never got our prompt. A run it shows is somebody
    // else's turn: follow it, or fail if it already ended, or treat the
    // attempt as unprompted.
    Undelivered =>
      if item.active {
        Idle
      } else if item.outcome == Some("failed") ||
        item.outcome == Some("interrupted") {
        FailAttempt(
          attempt_id=attempt.id,
          detail="OpenCode session " +
          item.outcome.unwrap() +
          " before the task prompt was delivered",
        )
      } else {
        unprompted_decision(attempt, observation)
      }
    Queued | Delivered(_) | Resumed => {
      let terminal_failure = !item.busy &&
        !item.active &&
        item.ran_after_prompt() &&
        (item.outcome == Some("failed") || item.outcome == Some("interrupted"))
      if terminal_failure {
        // A failed or interrupted run is terminal even if it left a question or
        // permission behind: the task is failed, not waiting on a person. An
        // active tree means someone continued the session after that outcome,
        // so the old outcome is stale and must not fail the task again.
        FailAttempt(attempt_id=attempt.id, detail=session_failure(item))
      } else if item.busy {
        // Work is ongoing. Busy wins over a pending question (N17): a tree that
        // still works elsewhere is not waiting on a person.
        match status {
          InProgress(Settling) | Waiting(_) | Blocked(Timeout(_)) =>
            WaitFor(attempt_id=attempt.id, trigger=TreeActive)
          _ => Idle
        }
      } else if restarted {
        // The server changed under this attempt and nothing in its tree runs:
        // the run is gone. Settle it before a leftover question, permission or
        // recorded success is read as progress.
        let pid = match observation.server_pid {
          Some(value) => value
          None => 0L
        }
        FailAttempt(
          attempt_id=attempt.id,
          detail="OpenCode server restarted (pid " +
          attempt.server_pid.to_string() +
          " -> " +
          pid.to_string() +
          ") and the session is not running",
        )
      } else {
        match item.waiting_for {
          Some(detail) =>
            match status {
              InProgress(Running)
              | InProgress(Settling)
              | Waiting(Idle)
              | Blocked(Timeout(Idle)) =>
                WaitFor(
                  attempt_id=attempt.id,
                  trigger=PendingInput(Some(detail)),
                )
              Waiting(Input) =>
                if item.wait_elapsed {
                  WaitFor(attempt_id=attempt.id, trigger=WaitTimeout)
                } else {
                  Idle
                }
              _ => Idle
            }
          None => {
            let succeeded = item.delivered_at() != None &&
              item.outcome == Some("succeeded") &&
              item.ran_after_prompt()
            if succeeded {
              if !status.scheduler_owned() {
                // The task already left the run: the agent moved it to review or
                // blocked it, or a person moved it. Close the attempt only if the
                // task is still where it was observed, so a concurrent move keeps
                // it open instead of stranding a running task.
                CloseDeparted(
                  attempt_id=attempt.id,
                  outcome=Success,
                  detail="OpenCode session finished",
                  expected=status,
                )
              } else {
                match status {
                  Waiting(Input) =>
                    if item.wait_elapsed {
                      WaitFor(attempt_id=attempt.id, trigger=WaitTimeout)
                    } else {
                      WaitFor(attempt_id=attempt.id, trigger=TreeQuiet)
                    }
                  InProgress(Running) | Blocked(Timeout(Input)) =>
                    WaitFor(attempt_id=attempt.id, trigger=TreeQuiet)
                  InProgress(Settling) =>
                    if item.settle_elapsed {
                      WaitFor(attempt_id=attempt.id, trigger=SettleElapsed)
                    } else {
                      Idle
                    }
                  Waiting(Idle) =>
                    if item.wait_elapsed {
                      WaitFor(attempt_id=attempt.id, trigger=WaitTimeout)
                    } else {
                      Idle
                    }
                  _ => Idle
                }
              }
            } else {
              Idle
            }
          }
        }
      }
    }
  }
}

///|
/// The decisions main's `observe` makes for one attempt. A `starting` attempt
/// whose prompt OpenCode accepted is first moved to running (PromptAccepted),
/// then classified from its new state.
fn observe_decisions(
  attempt : DispatchAttempt,
  item : AttemptObservation,
  observation : OpenCodeObservation,
) -> Array[DispatchDecision] {
  let decisions : Array[DispatchDecision] = []
  let mut basis = attempt
  if attempt.task_status == InProgress(Starting) && item.prompt_seen() {
    decisions.push(WaitFor(attempt_id=attempt.id, trigger=PromptAccepted))
    basis = { ..attempt, task_status: InProgress(Running) }
  }
  match decision_for(basis, item, observation) {
    Idle => ()
    decision => decisions.push(decision)
  }
  decisions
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
      // untouched until the next tick. An attempt the observation does not
      // mention is likewise left alone: absence is not evidence.
      for attempt in snapshot.attempts {
        if attempt.state == Reserved {
          match observation.attempt(attempt.id) {
            Some(item) =>
              for decision in observe_decisions(attempt, item, observation) {
                decisions.push(decision)
              }
            None => ()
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
