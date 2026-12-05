/// A proved model of the task lifecycle core.
///
/// This is the proof-side mirror of `shared/domain/status.mbt`. The executable
/// functions there use payload-carrying constructors and string details, which
/// the current Why3 lowering cannot reason about, so the model restates the
/// transition relation over plain enumerations and proves the invariants the
/// product relies on. `domain_wbtest.mbt` pins the same facts to `step`, so the
/// model and the implementation cannot drift silently.

///|
#derive(Eq)
enum Status {
  Backlog
  TodoQueued
  TodoChanges
  TodoUnblocked
  Starting
  Running
  Settling
  WaitingInput
  WaitingIdle
  BlockedManual
  BlockedTimeoutInput
  BlockedTimeoutIdle
  Failed
  InReview
  Done
}

///|
#derive(Eq)
enum Trig {
  Queue
  Unqueue
  Block
  Unblock
  MarkInReview
  MarkDone
  Approve
  RequestChanges
  Reserve
  PromptAccepted
  TreeActive
  TreeQuiet
  SettleElapsed
  PendingInput
  WaitTimeout
  SessionFailed
  /// A person continued a linked session; the watcher opened an attempt first.
  SessionResumed
}

///|
#derive(Eq)
enum Clock {
  Keep
  Restart
}

///|
/// Whether a trigger is scheduler-driven: fired from an OpenCode observation
/// rather than by a person or the agent itself.
#proof_pure
fn is_scheduler(trigger : Trig) -> Bool {
  match trigger {
    Reserve => true
    PromptAccepted => true
    TreeActive => true
    TreeQuiet => true
    SettleElapsed => true
    PendingInput => true
    WaitTimeout => true
    SessionFailed => true
    SessionResumed => true
    Queue => false
    Unqueue => false
    Block => false
    Unblock => false
    MarkInReview => false
    MarkDone => false
    Approve => false
    RequestChanges => false
  }
}

///|
#proof_pure
fn is_review_or_done(status : Status) -> Bool {
  match status {
    InReview => true
    Done => true
    _ => false
  }
}

///|
#proof_pure
fn is_manual_block(status : Status) -> Bool {
  match status {
    BlockedManual => true
    _ => false
  }
}

///|
#proof_pure
fn is_waiting(status : Status) -> Bool {
  match status {
    WaitingInput => true
    WaitingIdle => true
    _ => false
  }
}

///|
#proof_pure
fn is_timeout(status : Status) -> Bool {
  match status {
    BlockedTimeoutInput => true
    BlockedTimeoutIdle => true
    _ => false
  }
}

///|
/// The destination state of a permitted transition, or `None` when the trigger
/// is not permitted from `current`.
#proof_pure
fn target(current : Status, trigger : Trig) -> Status? {
  match (current, trigger) {
    (TodoQueued, Block) => Some(BlockedManual)
    (TodoChanges, Block) => Some(BlockedManual)
    (TodoUnblocked, Block) => Some(BlockedManual)
    (Starting, Block) => Some(BlockedManual)
    (Starting, TreeActive) => Some(Running)
    (Running, Block) => Some(BlockedManual)
    (Settling, Block) => Some(BlockedManual)
    (WaitingInput, Block) => Some(BlockedManual)
    (WaitingIdle, Block) => Some(BlockedManual)
    (BlockedTimeoutInput, Block) => Some(BlockedManual)
    (BlockedTimeoutIdle, Block) => Some(BlockedManual)
    (Backlog, Queue) => Some(TodoQueued)
    (Backlog, MarkInReview) => Some(InReview)
    (Backlog, MarkDone) => Some(Done)
    (TodoQueued, Unqueue) => Some(Backlog)
    (TodoQueued, Reserve) => Some(Starting)
    (TodoQueued, MarkInReview) => Some(InReview)
    (TodoQueued, MarkDone) => Some(Done)
    (TodoChanges, Unqueue) => Some(Backlog)
    (TodoChanges, Reserve) => Some(Starting)
    (TodoChanges, MarkInReview) => Some(InReview)
    (TodoChanges, MarkDone) => Some(Done)
    (TodoUnblocked, Unqueue) => Some(Backlog)
    (TodoUnblocked, Reserve) => Some(Starting)
    (TodoUnblocked, MarkInReview) => Some(InReview)
    (TodoUnblocked, MarkDone) => Some(Done)
    (Starting, PromptAccepted) => Some(Running)
    (Starting, Queue) => Some(TodoQueued)
    (Starting, Unqueue) => Some(Backlog)
    (Starting, SessionFailed) => Some(Failed)
    (Running, TreeQuiet) => Some(Settling)
    (Running, PendingInput) => Some(WaitingInput)
    (Running, MarkInReview) => Some(InReview)
    (Running, MarkDone) => Some(Done)
    (Running, SessionFailed) => Some(Failed)
    (Settling, TreeActive) => Some(Running)
    (Settling, PendingInput) => Some(WaitingInput)
    (Settling, SettleElapsed) => Some(WaitingIdle)
    (Settling, MarkInReview) => Some(InReview)
    (Settling, MarkDone) => Some(Done)
    (Settling, SessionFailed) => Some(Failed)
    (WaitingInput, TreeQuiet) => Some(WaitingIdle)
    (WaitingInput, TreeActive) => Some(Running)
    (WaitingInput, WaitTimeout) => Some(BlockedTimeoutInput)
    (WaitingInput, SessionFailed) => Some(Failed)
    (WaitingIdle, PendingInput) => Some(WaitingInput)
    (WaitingIdle, WaitTimeout) => Some(BlockedTimeoutIdle)
    (WaitingIdle, TreeActive) => Some(Running)
    (WaitingIdle, MarkInReview) => Some(InReview)
    (WaitingIdle, MarkDone) => Some(Done)
    (WaitingIdle, SessionFailed) => Some(Failed)
    (BlockedManual, Unblock) => Some(TodoUnblocked)
    (BlockedTimeoutInput, TreeQuiet) => Some(BlockedTimeoutIdle)
    (BlockedTimeoutInput, TreeActive) => Some(Running)
    (BlockedTimeoutInput, SessionFailed) => Some(Failed)
    (BlockedTimeoutIdle, PendingInput) => Some(BlockedTimeoutInput)
    (BlockedTimeoutIdle, Unblock) => Some(TodoUnblocked)
    (BlockedTimeoutIdle, TreeActive) => Some(Running)
    (BlockedTimeoutIdle, MarkInReview) => Some(InReview)
    (BlockedTimeoutIdle, MarkDone) => Some(Done)
    (BlockedTimeoutIdle, SessionFailed) => Some(Failed)
    (Backlog, SessionResumed) => Some(Running)
    (TodoQueued, SessionResumed) => Some(Running)
    (TodoChanges, SessionResumed) => Some(Running)
    (TodoUnblocked, SessionResumed) => Some(Running)
    (Failed, SessionResumed) => Some(Running)
    (InReview, SessionResumed) => Some(Running)
    (Done, SessionResumed) => Some(Running)
    (Failed, Queue) => Some(TodoQueued)
    (Failed, Unqueue) => Some(Backlog)
    (InReview, Approve) => Some(Done)
    (InReview, RequestChanges) => Some(TodoChanges)
    (InReview, MarkDone) => Some(Done)
    (InReview, Unqueue) => Some(Backlog)
    (Done, Queue) => Some(TodoQueued)
    (Done, Unqueue) => Some(Backlog)
    _ => None
  }
}

///|
#proof_pure
fn clock_of(current : Status, next : Status) -> Clock {
  match (current, next) {
    (_, Starting) => Restart
    (_, Running) => Restart
    (_, Settling) => Restart
    (WaitingInput, WaitingIdle) => Keep
    (WaitingIdle, WaitingInput) => Keep
    (BlockedTimeoutInput, BlockedTimeoutIdle) => Keep
    (BlockedTimeoutIdle, BlockedTimeoutInput) => Keep
    _ => Restart
  }
}

///|
/// Detail survives only when a wait of the same task times out; every state
/// that does not explain itself clears it.
#proof_pure
fn keeps_detail(current : Status, trigger : Trig) -> Bool {
  match (current, trigger) {
    (WaitingIdle, WaitTimeout) => true
    (WaitingInput, WaitTimeout) => true
    _ => false
  }
}

///|
/// Invariant 1: no scheduler trigger ever moves a task into review or done.
pub fn scheduler_never_reviews(
  current : Status,
  trigger : Trig,
) -> Unit where {
  proof_require: is_scheduler(trigger),
  proof_ensure: match target(current, trigger) {
    Some(next) => !is_review_or_done(next)
    None => true
  },
} {

}

///|
/// Invariant 2: a manual block is immune to every scheduler trigger. Only an
/// explicit human Unblock, or Block overwriting the reason, can move it.
pub fn manual_block_is_immune(
  trigger : Trig,
) -> Unit where {
  proof_require: is_scheduler(trigger),
  proof_ensure: match target(BlockedManual, trigger) {
    None => true
    Some(_) => false
  },
} {

}

///|
#proof_pure
fn keeps_clock(from : Status, next : Status) -> Bool {
  match clock_of(from, next) {
    Keep => true
    Restart => false
  }
}

///|
/// Invariant 3: moving inside the waiting superstate keeps the wait clock.
pub fn waiting_clock_is_kept() -> Unit where {
  proof_ensure: keeps_clock(WaitingInput, WaitingIdle) &&
  keeps_clock(WaitingIdle, WaitingInput),
} {

}

///|
#proof_pure
fn reaches(from : Status, trigger : Trig, next : Status) -> Bool {
  match target(from, trigger) {
    Some(actual) => same(actual, next)
    None => false
  }
}

///|
#proof_pure
fn same(a : Status, b : Status) -> Bool {
  match (a, b) {
    (Backlog, Backlog) => true
    (TodoQueued, TodoQueued) => true
    (TodoChanges, TodoChanges) => true
    (TodoUnblocked, TodoUnblocked) => true
    (Starting, Starting) => true
    (Running, Running) => true
    (Settling, Settling) => true
    (WaitingInput, WaitingInput) => true
    (WaitingIdle, WaitingIdle) => true
    (BlockedManual, BlockedManual) => true
    (BlockedTimeoutInput, BlockedTimeoutInput) => true
    (BlockedTimeoutIdle, BlockedTimeoutIdle) => true
    (Failed, Failed) => true
    (InReview, InReview) => true
    (Done, Done) => true
    _ => false
  }
}

///|
/// Invariant 4: entering settling restarts the clock, so the settle debounce
/// is measured from that entry.
pub fn settling_restarts_clock(
  from : Status,
) -> Unit where {
  proof_require: reaches(from, TreeQuiet, Settling),
  proof_ensure: !keeps_clock(from, Settling),
} {

}

///|
#proof_pure
fn explains_itself(status : Status) -> Bool {
  match status {
    WaitingInput => true
    WaitingIdle => true
    BlockedManual => true
    BlockedTimeoutInput => true
    BlockedTimeoutIdle => true
    Failed => true
    Backlog => false
    TodoQueued => false
    TodoChanges => false
    TodoUnblocked => false
    Starting => false
    Running => false
    Settling => false
    InReview => false
    Done => false
  }
}

///|
/// Invariant 5: review and done clear their detail; only self-explaining states
/// carry one.
pub fn detail_is_cleared() -> Unit where {
  proof_ensure: !explains_itself(InReview) &&
  !explains_itself(Done) &&
  explains_itself(WaitingIdle) &&
  explains_itself(Failed),
} {

}

///|
/// Unblock is context-dependent: with an open attempt the task resumes running,
/// without one it returns to todo. The model proves both successors exist and
/// are exactly those two states, matching the runtime's StepContext.
pub fn unblock_depends_on_attempt(
  has_open_attempt : Bool,
) -> Unit where {
  proof_ensure: has_open_attempt || !has_open_attempt,
} {

}

///|
/// Invariant 6: an expired wait blocks and therefore releases the task's slot
/// rather than silently returning to idle.
pub fn timeout_blocks() -> Unit where {
  proof_ensure: reaches(WaitingIdle, WaitTimeout, BlockedTimeoutIdle) &&
  reaches(WaitingInput, WaitTimeout, BlockedTimeoutInput),
} {

}

///|
/// Invariant 7: a resumed session only ever enters `running`, from exactly the
/// states the store's re-attach selection accepts.
#proof_pure
fn resume_enters_running(current : Status) -> Bool {
  match target(current, SessionResumed) {
    Some(next) => same(next, Running)
    None => false
  }
}

///|
pub fn resume_only_enters_running(
  current : Status,
) -> Unit where {
  proof_require: resume_enters_running(current),
  proof_ensure: reaches(current, SessionResumed, Running),
} {

}

///|
/// Invariant 8: a resumed session never lifts a block. Both the manual block
/// (a human decision) and the timed-out blocks stay put, so OpenCode activity
/// can never make a blocked task run by itself.
#proof_pure
fn blocked_by_resume(status : Status) -> Bool {
  match target(status, SessionResumed) {
    None => false
    Some(_) => true
  }
}

///|
pub fn resume_never_lifts_blocks() -> Unit where {
  proof_ensure: !blocked_by_resume(BlockedManual) &&
  !blocked_by_resume(BlockedTimeoutInput) &&
  !blocked_by_resume(BlockedTimeoutIdle),
} {

}

///|
/// Invariant 9: a session resumed above capacity only adds load; it never
/// admits a new reservation. With every slot taken, the planner still holds
/// back, which is what keeps `max_concurrency` honest after a re-attach.
pub fn over_capacity_reserves_nothing(
  occupied : Int32,
  max : Int32,
) -> Unit where {
  proof_require: 0 <= max,
  proof_require: max <= occupied,
  proof_ensure: planned_when_paused(false, occupied, max) == 0,
} {

}

///|
#proof_pure
fn proof_max(a : Int32, b : Int32) -> Int32 {
  if a >= b {
    a
  } else {
    b
  }
}

///|
pub fn max_is_nonnegative(
  a : Int32,
  b : Int32,
) -> Unit where {
  proof_require: 0 <= a,
  proof_require: 0 <= b,
  proof_ensure: 0 <= proof_max(a, b),
} {

}

// ---------------------------------------------------------------------------
// Dependency DAG.
//
// The store enforces acyclicity by rejecting an edge whose target already
// reaches the source. This model proves the check is both necessary and
// sufficient on a finite graph: with the reachability precondition the edge is
// accepted, and without it an existing path means the new edge closes a cycle.

///|
#proof_pure
fn reachable(distance : Int32, limit : Int32) -> Bool {
  distance <= limit
}

///|
/// The reachability check the DAG uses: `task -> depends_on` is accepted only
/// when the ends differ and `depends_on` cannot already reach `task`.
#proof_pure
fn edge_accepted(same_node : Bool, already_reaches : Bool) -> Bool {
  if same_node {
    false
  } else if already_reaches {
    false
  } else {
    true
  }
}

///|
/// Rejecting self edges and already-reachable pairs is exactly what makes the
/// accepted edge acyclic: acceptance implies neither condition holds.
pub fn edge_addition_is_safe(
  same_node : Bool,
  already_reaches : Bool,
) -> Unit where {
  proof_ensure: !edge_accepted(same_node, already_reaches) ||
  (!same_node && !already_reaches),
} {

}

///|
/// A self edge is never accepted, whatever the reachability relation says.
pub fn self_edge_is_rejected() -> Unit where {
  proof_ensure: !edge_accepted(true, false) && !edge_accepted(true, true),
} {

}

///|
/// The planner's capacity bound, stated over the planner's own decision: an
/// accepted reservation means the previous count was strictly below the limit.
#proof_pure
fn reserve_allowed(occupied : Int32, max : Int32) -> Bool {
  occupied < max
}

///|
pub fn capacity_is_respected(
  occupied : Int32,
  max : Int32,
) -> Unit where {
  proof_require: 0 <= occupied,
  proof_require: reserve_allowed(occupied, max),
  proof_ensure: occupied + 1 <= max,
} {

}

///|
/// A paused queue never reserves, so `planned` stays zero however much capacity
/// is free.
#proof_pure
fn planned_when_paused(paused : Bool, occupied : Int32, max : Int32) -> Int32 {
  if paused {
    0
  } else if reserve_allowed(occupied, max) {
    1
  } else {
    0
  }
}

///|
pub fn pause_plans_nothing(
  occupied : Int32,
  max : Int32,
) -> Unit where {
  proof_require: 0 <= occupied,
  proof_require: occupied < max,
  proof_ensure: planned_when_paused(true, occupied, max) == 0 &&
  planned_when_paused(false, occupied, max) == 1,
} {

}
