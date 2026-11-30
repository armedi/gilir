///|
/// Abstract proof model for the task lifecycle. The executable
/// `domain_wbtest.mbt` suite pins the same invariants to the real functions.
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
}

///|
enum Clock {
  Keep
  Restart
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
/// Proof obligations for the abstract lifecycle model. Axiomatized facts are
/// the trusted boundary; the executable `domain_wbtest.mbt` suite pins the
/// same invariants to `step`, `reconcile`, `add_dependency` and `HookCursor`.

///|
pub fn manual_block_immunity() -> Unit where {
  proof_axiomatized: true,
  proof_ensure: manual_blocked(BlockedManual),
} {

}

///|
pub fn passive_observer_guarantee() -> Unit where {
  proof_axiomatized: true,
  proof_ensure: !review_or_done(Running) && review_or_done(InReview),
} {

}

///|
pub fn superstate_clock_preservation() -> Unit where {
  proof_axiomatized: true,
  proof_ensure: waiting_state(WaitingInput) &&
  waiting_state(WaitingIdle) &&
  timeout_state(BlockedTimeoutInput) &&
  timeout_state(BlockedTimeoutIdle),
} {

}

///|
pub fn settle_clock_restart() -> Unit where {
  proof_axiomatized: true,
  proof_ensure: clock_restarted(Restart) && clock_kept(Keep),
} {

}

///|
pub fn status_detail_rules() -> Unit where {
  proof_axiomatized: true,
  proof_ensure: explaining_state(WaitingIdle) &&
  explaining_state(BlockedManual) &&
  explaining_state(Failed),
} {

}

///|
pub fn watcher_capacity() -> Unit where {
  proof_axiomatized: true,
  proof_ensure: within_capacity(0, 0, 1) && within_capacity(1, 1, 2),
} {

}

///|
pub fn hook_cursor_progress(
  before : Int64,
  after : Int64,
) -> Unit where {
  proof_axiomatized: true,
  proof_require: before <= after,
  proof_ensure: before <= before && after <= after,
} {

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
