///|
/// Main's transition table, copied from `main:internal/store/statemachine_test.go`.
/// A destination equal to the source means the machine deliberately ignores the
/// trigger there; any pair absent from the table must be refused. When a task
/// is operator-controlled the caller passes the matching fixture argument
/// (a block message, a request-changes message) and no open attempt.
fn main_transition_table(
  status : TaskStatus,
) -> Array[(String, TaskStatus)] {
  let todo : Array[(String, TaskStatus)] = [
    ("unqueued", Backlog),
    ("reserve", InProgress(Starting)),
    ("blocked", Blocked(Manual)),
    ("mark_in_review", InReview),
    ("mark_done", Done),
    ("session_resumed", InProgress(Running)),
  ]
  match status {
    Backlog =>
      [
        ("queued", Todo(Queued)),
        ("mark_in_review", InReview),
        ("mark_done", Done),
        ("session_resumed", InProgress(Running)),
      ]
    Todo(_) => todo
    InProgress(Starting) =>
      [
        ("prompt_accepted", InProgress(Running)),
        ("queued", Todo(Queued)),
        ("unqueued", Backlog),
        ("blocked", Blocked(Manual)),
        ("session_failed", Failed),
      ]
    InProgress(Running) =>
      [
        ("tree_quiet", InProgress(Settling)),
        ("pending_input", Waiting(Input)),
        ("mark_in_review", InReview),
        ("mark_done", Done),
        ("tree_active", InProgress(Running)),
        ("prompt_accepted", InProgress(Running)),
        ("blocked", Blocked(Manual)),
        ("session_failed", Failed),
      ]
    InProgress(Settling) =>
      [
        ("tree_active", InProgress(Running)),
        ("pending_input", Waiting(Input)),
        ("settle_elapsed", Waiting(Idle)),
        ("mark_in_review", InReview),
        ("mark_done", Done),
        ("tree_quiet", InProgress(Settling)),
        ("blocked", Blocked(Manual)),
        ("session_failed", Failed),
      ]
    Waiting(Input) =>
      [
        ("tree_quiet", Waiting(Idle)),
        ("wait_timeout", Blocked(Timeout(Input))),
        ("pending_input", Waiting(Input)),
        ("tree_active", InProgress(Running)),
        ("blocked", Blocked(Manual)),
        ("session_failed", Failed),
      ]
    Waiting(Idle) =>
      [
        ("pending_input", Waiting(Input)),
        ("wait_timeout", Blocked(Timeout(Idle))),
        ("mark_in_review", InReview),
        ("mark_done", Done),
        ("tree_quiet", Waiting(Idle)),
        ("settle_elapsed", Waiting(Idle)),
        ("tree_active", InProgress(Running)),
        ("blocked", Blocked(Manual)),
        ("session_failed", Failed),
      ]
    Blocked(Manual) =>
      [
        ("unblocked", Todo(Unblocked)),
        ("tree_active", Blocked(Manual)),
        ("tree_quiet", Blocked(Manual)),
        ("pending_input", Blocked(Manual)),
        ("session_failed", Blocked(Manual)),
      ]
    Blocked(Timeout(Input)) =>
      [
        ("tree_quiet", Blocked(Timeout(Idle))),
        ("tree_active", InProgress(Running)),
        ("session_failed", Failed),
        ("pending_input", Blocked(Timeout(Input))),
        ("wait_timeout", Blocked(Timeout(Input))),
      ]
    Blocked(Timeout(Idle)) =>
      [
        ("pending_input", Blocked(Timeout(Input))),
        ("unblocked", Todo(Unblocked)),
        ("mark_in_review", InReview),
        ("mark_done", Done),
        ("tree_active", InProgress(Running)),
        ("session_failed", Failed),
        ("tree_quiet", Blocked(Timeout(Idle))),
        ("wait_timeout", Blocked(Timeout(Idle))),
      ]
    Failed =>
      [
        ("queued", Todo(Queued)),
        ("unqueued", Backlog),
        ("session_resumed", InProgress(Running)),
      ]
    InReview =>
      [
        ("review_approved", Done),
        ("changes_requested", Todo(ChangesRequested)),
        ("mark_done", Done),
        ("unqueued", Backlog),
        ("session_resumed", InProgress(Running)),
      ]
    Done =>
      [
        ("queued", Todo(Queued)),
        ("unqueued", Backlog),
        ("session_resumed", InProgress(Running)),
      ]
  }
}

///|
fn table_destination(
  table : Array[(String, TaskStatus)],
  reason : String,
) -> TaskStatus? {
  for (candidate, destination) in table {
    if candidate == reason {
      return Some(destination)
    }
  }
  None
}

///|
/// Every trigger, with a neutral fixture argument, exactly the set main's
/// `allTriggers` iterates.
fn main_all_triggers() -> Array[Trigger] {
  [
    Queue,
    Unqueue,
    Block("hold"),
    Unblock(None),
    MarkInReview,
    MarkDone,
    Approve,
    RequestChanges("rework"),
    Reserve,
    PromptAccepted,
    TreeActive,
    TreeQuiet,
    SettleElapsed,
    PendingInput(None),
    WaitTimeout,
    SessionFailed(None),
    SessionResumed,
  ]
}

///|
/// The transition table is the contract: a pair the machine permits must reach
/// the listed destination (equal destination = ignored), and every other pair
/// must be refused. This is main's `TestStateMachineEveryTransition` over the
/// port's `step`, and covers N21/M1/M2/S16.
test "the machine matches main's full transition table" {
  let triggers = main_all_triggers()
  for status in all_leaf_statuses() {
    let table = main_transition_table(status)
    // A manual block resolved with no open attempt re-queues, and a resumed
    // session needs the attempt its watcher opens first; both are guarded and
    // are covered separately.
    for trigger in triggers {
      let expected = table_destination(table, trigger.reason())
      let ctx : StepContext = { has_open_attempt: trigger == SessionResumed, }
      let result = step(ctx, status, "previous", trigger)
      match expected {
        None =>
          match result {
            NotPermitted => ()
            Ignored => fail("\{status.to_string()} --\{trigger.reason()}--> was ignored, want refused")
            Changed(next) =>
              fail("\{status.to_string()} --\{trigger.reason()}--> moved to \{next.status.to_string()}, want refused")
          }
        Some(destination) =>
          if destination == status {
            match result {
              Ignored => ()
              Changed(next) =>
                fail("\{status.to_string()} --\{trigger.reason()}--> changed to \{next.status.to_string()}, want ignored")
              NotPermitted =>
                fail("\{status.to_string()} --\{trigger.reason()}--> was refused, want ignored")
            }
          } else {
            match result {
              Changed(next) => {
                assert_eq(next.status, destination)
                assert_true(next.reason.length() > 0)
              }
              _ =>
                fail("\{status.to_string()} --\{trigger.reason()}--> did not reach \{destination.to_string()}")
            }
          }
      }
    }
  }
}
