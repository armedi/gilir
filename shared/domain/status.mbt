///|
/// Task lifecycle status.
///
/// The hierarchy is expressed by the payload-carrying constructors, so an
/// impossible combination (for example `waiting.starting`) cannot be built:
///
///   todo(queued | changes_requested | unblocked)
///   in-progress(starting | running | settling)
///   waiting(input | idle)
///   blocked(manual | timeout(input | idle))
///
/// Only leaves are persisted. Parent statuses exist for filter parsing and for
/// the intuitive `--status todo` transition target.
#derive(Eq, @debug.Debug)
pub(all) enum TaskStatus {
  Backlog
  Todo(TodoReason)
  InProgress(ProgressPhase)
  Waiting(WaitKind)
  Blocked(BlockReason)
  Failed
  InReview
  Done
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum TodoReason {
  Queued
  ChangesRequested
  Unblocked
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum ProgressPhase {
  Starting
  Running
  Settling
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum WaitKind {
  Input
  Idle
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum BlockReason {
  Manual
  Timeout(WaitKind)
}

///|
pub fn TodoReason::to_string(self : TodoReason) -> String {
  match self {
    Queued => "queued"
    ChangesRequested => "changes_requested"
    Unblocked => "unblocked"
  }
}

///|
pub fn ProgressPhase::to_string(self : ProgressPhase) -> String {
  match self {
    Starting => "starting"
    Running => "running"
    Settling => "settling"
  }
}

///|
pub fn WaitKind::to_string(self : WaitKind) -> String {
  match self {
    Input => "input"
    Idle => "idle"
  }
}

///|
pub fn BlockReason::to_string(self : BlockReason) -> String {
  match self {
    Manual => "manual"
    Timeout(kind) => "timeout_" + kind.to_string()
  }
}

///|
pub fn TaskStatus::to_string(self : TaskStatus) -> String {
  match self {
    Backlog => "backlog"
    Todo(reason) => "todo." + reason.to_string()
    InProgress(phase) => "in-progress." + phase.to_string()
    Waiting(kind) => "waiting." + kind.to_string()
    Blocked(reason) => "blocked." + reason.to_string()
    Failed => "failed"
    InReview => "in-review"
    Done => "done"
  }
}

///|
pub fn TaskStatus::is_leaf(self : TaskStatus) -> Bool {
  match self {
    Todo(_) | InProgress(_) | Waiting(_) | Blocked(_) => true
    Backlog | Failed | InReview | Done => true
  }
}

///|

///|
/// Coarse top-level status. `blocked.timeout_idle` is `Blocked(Timeout(_))`
/// and its coarse parent is `Blocked(Manual)` only for display grouping.

///|
/// True when `self` is `parent` or nested anywhere below it. Parent matching is
/// coarse: `Blocked(Manual)` also matches every timeout leaf, matching the
/// historical top-level `blocked` grouping.
/// A status filter, which the protocol must preserve exactly: `--status todo`
/// means the whole todo group, while `--status todo.queued` means one leaf.
/// `TaskStatus` alone cannot express that, because both parse to the same leaf.
#derive(Eq, @debug.Debug)
pub(all) enum StatusFilter {
  Group(TaskStatus)
  Leaf(TaskStatus)
}

///|
pub fn StatusFilter::to_string(self : StatusFilter) -> String {
  match self {
    Group(status) =>
      match status {
        Todo(_) => "todo"
        InProgress(_) => "in-progress"
        Waiting(_) => "waiting"
        Blocked(Manual) => "blocked"
        Blocked(Timeout(_)) => "blocked.timeout"
        _ => status.to_string()
      }
    Leaf(status) => status.to_string()
  }
}

///|
/// Parse a filter exactly as written. Group names map to `Group`, leaf names to
/// `Leaf`; anything else is rejected.
pub fn StatusFilter::parse(text : String) -> StatusFilter? {
  match text {
    "todo" => Some(Group(Todo(Queued)))
    "in-progress" => Some(Group(InProgress(Starting)))
    "waiting" => Some(Group(Waiting(Input)))
    "blocked" => Some(Group(Blocked(Manual)))
    "blocked.timeout" => Some(Group(Blocked(Timeout(Input))))
    _ =>
      match TaskStatus::parse(text) {
        Some(status) => Some(Leaf(status))
        None => None
      }
  }
}

///|
pub fn StatusFilter::matches(self : StatusFilter, status : TaskStatus) -> Bool {
  match self {
    Group(group) => status.is_within(group)
    Leaf(leaf) => status == leaf
  }
}

///|
pub fn StatusFilter::leaf(self : StatusFilter) -> TaskStatus {
  match self {
    Group(group) => group
    Leaf(leaf) => leaf
  }
}

///|
pub fn TaskStatus::is_within(self : TaskStatus, parent : TaskStatus) -> Bool {
  match parent {
    Todo(_) =>
      match self {
        Todo(_) => true
        _ => false
      }
    InProgress(_) =>
      match self {
        InProgress(_) => true
        _ => false
      }
    Waiting(_) =>
      match self {
        Waiting(_) => true
        _ => false
      }
    Blocked(Manual) =>
      match self {
        Blocked(_) => true
        _ => false
      }
    Blocked(Timeout(_)) =>
      match self {
        Blocked(Timeout(_)) => true
        _ => false
      }
    _ => self == parent
  }
}

///|
pub fn TaskStatus::scheduler_owned(self : TaskStatus) -> Bool {
  self.is_within(InProgress(Starting)) ||
  self.is_within(Waiting(Input)) ||
  self.is_within(Blocked(Timeout(Input)))
}

///|
/// Whether an open attempt in this state always occupies a dispatch slot.
/// `in-progress.starting` holds one only while its prompt is unconfirmed or its
/// own session tree is already active, `blocked.manual` only while its session
/// tree or worktree shells are active, and `blocked.timeout_*` never does; the
/// scheduler accounts for those separately in `attempt_holds_slot`.
pub fn TaskStatus::holds_slot(self : TaskStatus) -> Bool {
  match self {
    InProgress(Running) | InProgress(Settling) | Waiting(_) => true
    _ => false
  }
}

///|
pub fn TaskStatus::is_dispatchable(self : TaskStatus) -> Bool {
  self.is_within(Todo(Queued))
}

///|
pub fn TaskStatus::clears_dependency(self : TaskStatus) -> Bool {
  self == InReview || self == Done
}

///|
/// States whose detail explains why the task is parked.
pub fn TaskStatus::explains_detail(self : TaskStatus) -> Bool {
  match self {
    Waiting(_) | Blocked(_) | Failed => true
    _ => false
  }
}

///|
pub fn TaskStatus::parse(text : String) -> TaskStatus? {
  match text {
    "backlog" => Some(Backlog)
    "todo" => Some(Todo(Queued))
    "todo.queued" => Some(Todo(Queued))
    "todo.changes_requested" => Some(Todo(ChangesRequested))
    "todo.unblocked" => Some(Todo(Unblocked))
    "in-progress" => Some(InProgress(Starting))
    "in-progress.starting" => Some(InProgress(Starting))
    "in-progress.running" => Some(InProgress(Running))
    "in-progress.settling" => Some(InProgress(Settling))
    "waiting" => Some(Waiting(Input))
    "waiting.input" => Some(Waiting(Input))
    "waiting.idle" => Some(Waiting(Idle))
    "blocked" => Some(Blocked(Manual))
    "blocked.manual" => Some(Blocked(Manual))
    "blocked.timeout" => Some(Blocked(Timeout(Input)))
    "blocked.timeout_input" => Some(Blocked(Timeout(Input)))
    "blocked.timeout_idle" => Some(Blocked(Timeout(Idle)))
    "failed" => Some(Failed)
    "in-review" => Some(InReview)
    "done" => Some(Done)
    _ => None
  }
}

///|
pub fn all_leaf_statuses() -> Array[TaskStatus] {
  [
    Backlog,
    Todo(Queued),
    Todo(ChangesRequested),
    Todo(Unblocked),
    InProgress(Starting),
    InProgress(Running),
    InProgress(Settling),
    Waiting(Input),
    Waiting(Idle),
    Blocked(Manual),
    Blocked(Timeout(Input)),
    Blocked(Timeout(Idle)),
    Failed,
    InReview,
    Done,
  ]
}

///|

///|
pub const DETAIL_WAITING_IDLE : String = "OpenCode session went idle without moving the task to in-review"

///|
pub const DETAIL_WAITING_INPUT : String = "OpenCode is waiting for input"

///|
pub const DETAIL_TIMEOUT_IDLE : String = "OpenCode session stayed idle without moving the task to in-review"

///|
pub const DETAIL_FAILED : String = "OpenCode session failed"

///|
/// Trim leading and trailing Unicode white space, like Go's `strings.TrimSpace`
/// which main uses before validating a message or a title. Every guard that
/// decides "is this blank?" must agree with it, including the domain's
/// request-changes guard, or a non-breaking space would slip through one layer
/// while the other rejects it.
pub fn trim_unicode_space(text : String) -> String {
  let mut start = 0
  let mut end = text.length()
  while start < end && text.get_char(start).unwrap().is_whitespace() {
    start = start + 1
  }
  while end > start && text.get_char(end - 1).unwrap().is_whitespace() {
    end = end - 1
  }
  text[start:end].to_owned()
}

///|
/// Whether `text` is empty once Unicode white space is removed.
pub fn is_blank(text : String) -> Bool {
  trim_unicode_space(text).length() == 0
}

///|
/// Triggers that only the scheduler/watcher may fire from an OpenCode
/// observation. Humans and agents control review and block transitions.
#derive(Eq, @debug.Debug)
pub(all) enum Trigger {
  Queue
  Unqueue
  Block(String)
  Unblock(String?)
  MarkInReview
  MarkDone
  Approve
  RequestChanges(String)
  Reserve
  PromptAccepted
  TreeActive
  TreeQuiet
  SettleElapsed
  PendingInput(String?)
  WaitTimeout
  SessionFailed(String?)
  /// A person continued one of the task's linked OpenCode sessions by hand.
  /// The watcher opens a fresh attempt first, so this trigger always fires
  /// with an open attempt. It never lifts a manual block.
  SessionResumed
}

///|
pub fn Trigger::is_scheduler(self : Trigger) -> Bool {
  match self {
    Reserve
    | PromptAccepted
    | TreeActive
    | TreeQuiet
    | SettleElapsed
    | PendingInput(_)
    | WaitTimeout
    | SessionFailed(_)
    | SessionResumed => true
    _ => false
  }
}

///|
pub fn Trigger::reason(self : Trigger) -> String {
  match self {
    Queue => "queued"
    Unqueue => "unqueued"
    Block(_) => "blocked"
    Unblock(_) => "unblocked"
    MarkInReview => "mark_in_review"
    MarkDone => "mark_done"
    Approve => "review_approved"
    RequestChanges(_) => "changes_requested"
    Reserve => "reserve"
    PromptAccepted => "prompt_accepted"
    TreeActive => "tree_active"
    TreeQuiet => "tree_quiet"
    SettleElapsed => "settle_elapsed"
    PendingInput(_) => "pending_input"
    WaitTimeout => "wait_timeout"
    SessionFailed(_) => "session_failed"
    SessionResumed => "session_resumed"
  }
}

///|
pub fn Trigger::detail(self : Trigger) -> String? {
  match self {
    Block(message) =>
      if !is_blank(message) {
        Some(trim_unicode_space(message))
      } else {
        None
      }
    Unblock(message) =>
      match message {
        Some(text) =>
          if !is_blank(text) {
            Some(trim_unicode_space(text))
          } else {
            None
          }
        None => None
      }
    RequestChanges(message) =>
      if !is_blank(message) {
        Some(trim_unicode_space(message))
      } else {
        None
      }
    PendingInput(detail) =>
      match detail {
        Some(text) =>
          if !is_blank(text) {
            Some(trim_unicode_space(text))
          } else {
            None
          }
        None => None
      }
    SessionFailed(detail) =>
      match detail {
        Some(text) =>
          if !is_blank(text) {
            Some(trim_unicode_space(text))
          } else {
            None
          }
        None => None
      }
    _ => None
  }
}

///|
pub(all) struct StepContext {
  has_open_attempt : Bool
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum ClockAction {
  Keep
  Restart
}

///|
pub(all) struct Transition {
  status : TaskStatus
  detail : String
  reason : String
  clock : ClockAction
}

///|
pub(all) enum Step {
  Changed(Transition)
  Ignored
  NotPermitted
}

///|
fn clock_for(before : TaskStatus, after : TaskStatus) -> ClockAction {
  // Entering an in-progress leaf always restarts the settle clock.
  match after {
    InProgress(_) => Restart
    _ =>
      // Waiting and blocked.timeout move inside a superstate without
      // restarting the wait clock; entering them from outside restarts it.
      if after.is_within(Waiting(Input)) {
        if before.is_within(Waiting(Input)) {
          Keep
        } else {
          Restart
        }
      } else if after.is_within(Blocked(Timeout(Input))) {
        if before.is_within(Blocked(Timeout(Input))) {
          Keep
        } else {
          Restart
        }
      } else if after.is_within(Todo(Queued)) {
        if before.is_within(Todo(Queued)) {
          Keep
        } else {
          Restart
        }
      } else {
        // Every other leaf (backlog, blocked.manual, failed, in-review,
        // done) is a fresh top-level entry.
        Restart
      }
  }
}

///|
fn detail_for(
  _current : TaskStatus,
  current_detail : String,
  trigger : Trigger,
  next : TaskStatus,
) -> String {
  let supplied = trigger.detail()
  match next {
    Waiting(Input) =>
      match supplied {
        Some(text) => text
        None => DETAIL_WAITING_INPUT
      }
    Waiting(Idle) =>
      match supplied {
        Some(text) => text
        None => DETAIL_WAITING_IDLE
      }
    Blocked(Manual) =>
      // Main's state machine carries no default detail for a manual block: the
      // CLI renders the state name, and an untrimmed message stays empty.
      match supplied {
        Some(text) => text
        None => ""
      }
    Blocked(Timeout(Input)) =>
      // A timed-out wait keeps what OpenCode was waiting for; only a timeout
      // with no recorded detail falls back to the default.
      match trigger {
        WaitTimeout =>
          if current_detail.length() > 0 {
            current_detail
          } else {
            DETAIL_WAITING_INPUT
          }
        _ =>
          match supplied {
            Some(text) => text
            None => DETAIL_WAITING_INPUT
          }
      }
    Blocked(Timeout(Idle)) =>
      match trigger {
        WaitTimeout =>
          if current_detail.length() > 0 {
            current_detail
          } else {
            DETAIL_TIMEOUT_IDLE
          }
        _ =>
          match supplied {
            Some(text) => text
            None => DETAIL_TIMEOUT_IDLE
          }
      }
    Failed =>
      match supplied {
        Some(text) => text
        None => DETAIL_FAILED
      }
    _ => ""
  }
}

///|
/// The reason recorded on a status change. Main keys one entry action on the
/// source state: a `TREE_ACTIVE` that lifts a timeout block means OpenCode
/// came back, not that a tree merely became active, so it is recorded as
/// `auto_unblocked`.
fn reason_for(
  current : TaskStatus,
  trigger : Trigger,
  next : TaskStatus,
) -> String {
  match next {
    InProgress(Running) =>
      match current {
        Blocked(Timeout(_)) => "auto_unblocked"
        _ => trigger.reason()
      }
    _ => trigger.reason()
  }
}

///|
fn transition(
  _ctx : StepContext,
  current : TaskStatus,
  current_detail : String,
  trigger : Trigger,
  next : TaskStatus,
) -> Step {
  let detail = detail_for(current, current_detail, trigger, next)
  Changed({
    status: next,
    detail,
    reason: reason_for(current, trigger, next),
    clock: clock_for(current, next),
  })
}

///|
/// A resumed session is only meaningful with an attempt to run in: the store
/// opens a fresh attempt before firing the trigger, so a `running` task without
/// one is an inconsistency, not a transition. This is stricter than the Go
/// implementation, which relied on the caller alone.
fn resumed(ctx : StepContext, current : TaskStatus, current_detail : String) -> Step {
  if ctx.has_open_attempt {
    transition(
      ctx,
      current,
      current_detail,
      SessionResumed,
      InProgress(Running),
    )
  } else {
    NotPermitted
  }
}

///|
/// Pure task state machine. It returns `Ignored` for idempotent repeats the
/// machine deliberately swallows, and `NotPermitted` for a trigger that has no
/// meaning in the current state.
pub fn step(
  ctx : StepContext,
  current : TaskStatus,
  current_detail : String,
  trigger : Trigger,
) -> Step {
  match current {
    Backlog =>
      match trigger {
        Queue => transition(ctx, current, current_detail, trigger, Todo(Queued))
        MarkInReview =>
          transition(ctx, current, current_detail, trigger, InReview)
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        SessionResumed => resumed(ctx, current, current_detail)
        _ => NotPermitted
      }
    Todo(_) =>
      match trigger {
        Unqueue => transition(ctx, current, current_detail, trigger, Backlog)
        Reserve =>
          transition(
            ctx,
            current,
            current_detail,
            trigger,
            InProgress(Starting),
          )
        Block(message) =>
          transition(
            ctx,
            current,
            current_detail,
            Block(message),
            Blocked(Manual),
          )
        MarkInReview =>
          transition(ctx, current, current_detail, trigger, InReview)
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        SessionResumed => resumed(ctx, current, current_detail)
        _ => NotPermitted
      }
    InProgress(Starting) =>
      match trigger {
        PromptAccepted =>
          transition(ctx, current, current_detail, trigger, InProgress(Running))
        Queue => transition(ctx, current, current_detail, trigger, Todo(Queued))
        Unqueue => transition(ctx, current, current_detail, trigger, Backlog)
        Block(message) =>
          transition(
            ctx,
            current,
            current_detail,
            Block(message),
            Blocked(Manual),
          )
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        // Main deliberately leaves `in-progress.starting` with only these:
        // a tree that is already active proves the bootstrap prompt landed but
        // its acknowledgement was lost, which the scheduler resolves by firing
        // PROMPT_ACCEPTED first. Every other trigger is refused here rather
        // than ignored, so a wrong observation is a visible conflict.
        _ => NotPermitted
      }
    InProgress(Running) =>
      match trigger {
        TreeQuiet =>
          transition(
            ctx,
            current,
            current_detail,
            trigger,
            InProgress(Settling),
          )
        PendingInput(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            PendingInput(detail),
            Waiting(Input),
          )
        MarkInReview =>
          transition(ctx, current, current_detail, trigger, InReview)
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        Block(message) =>
          transition(
            ctx,
            current,
            current_detail,
            Block(message),
            Blocked(Manual),
          )
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        TreeActive | PromptAccepted => Ignored
        _ => NotPermitted
      }
    InProgress(Settling) =>
      match trigger {
        TreeActive =>
          transition(ctx, current, current_detail, trigger, InProgress(Running))
        PendingInput(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            PendingInput(detail),
            Waiting(Input),
          )
        SettleElapsed =>
          transition(ctx, current, current_detail, trigger, Waiting(Idle))
        MarkInReview =>
          transition(ctx, current, current_detail, trigger, InReview)
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        Block(message) =>
          transition(
            ctx,
            current,
            current_detail,
            Block(message),
            Blocked(Manual),
          )
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        TreeQuiet => Ignored
        _ => NotPermitted
      }
    Waiting(Input) =>
      match trigger {
        TreeQuiet =>
          transition(ctx, current, current_detail, trigger, Waiting(Idle))
        WaitTimeout =>
          transition(
            ctx,
            current,
            current_detail,
            trigger,
            Blocked(Timeout(Input)),
          )
        TreeActive =>
          transition(ctx, current, current_detail, trigger, InProgress(Running))
        Block(message) =>
          transition(
            ctx,
            current,
            current_detail,
            Block(message),
            Blocked(Manual),
          )
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        PendingInput(_) => Ignored
        _ => NotPermitted
      }
    Waiting(Idle) =>
      match trigger {
        PendingInput(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            PendingInput(detail),
            Waiting(Input),
          )
        WaitTimeout =>
          transition(
            ctx,
            current,
            current_detail,
            trigger,
            Blocked(Timeout(Idle)),
          )
        MarkInReview =>
          transition(ctx, current, current_detail, trigger, InReview)
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        TreeActive =>
          transition(ctx, current, current_detail, trigger, InProgress(Running))
        Block(message) =>
          transition(
            ctx,
            current,
            current_detail,
            Block(message),
            Blocked(Manual),
          )
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        TreeQuiet | SettleElapsed => Ignored
        _ => NotPermitted
      }
    Blocked(Manual) =>
      match trigger {
        // A manual block is a human decision. OpenCode activity never lifts
        // it, and a failing session leaves it in place for the human to read.
        Unblock(_) =>
          if ctx.has_open_attempt {
            transition(
              ctx,
              current,
              current_detail,
              trigger,
              InProgress(Running),
            )
          } else {
            transition(ctx, current, current_detail, trigger, Todo(Unblocked))
          }
        TreeActive | TreeQuiet | PendingInput(_) | SessionFailed(_) => Ignored
        _ => NotPermitted
      }
    Blocked(Timeout(Input)) =>
      match trigger {
        TreeQuiet =>
          transition(
            ctx,
            current,
            current_detail,
            trigger,
            Blocked(Timeout(Idle)),
          )
        TreeActive =>
          transition(ctx, current, current_detail, trigger, InProgress(Running))
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        PendingInput(_) | WaitTimeout => Ignored
        _ => NotPermitted
      }
    Blocked(Timeout(Idle)) =>
      match trigger {
        PendingInput(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            PendingInput(detail),
            Blocked(Timeout(Input)),
          )
        Unblock(_) =>
          transition(ctx, current, current_detail, trigger, Todo(Unblocked))
        MarkInReview =>
          transition(ctx, current, current_detail, trigger, InReview)
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        TreeActive =>
          transition(ctx, current, current_detail, trigger, InProgress(Running))
        SessionFailed(detail) =>
          transition(
            ctx,
            current,
            current_detail,
            SessionFailed(detail),
            Failed,
          )
        TreeQuiet | WaitTimeout => Ignored
        _ => NotPermitted
      }
    Failed =>
      match trigger {
        Queue => transition(ctx, current, current_detail, trigger, Todo(Queued))
        Unqueue => transition(ctx, current, current_detail, trigger, Backlog)
        SessionResumed => resumed(ctx, current, current_detail)
        _ => NotPermitted
      }
    InReview =>
      match trigger {
        Approve => transition(ctx, current, current_detail, trigger, Done)
        // Main guards request-changes on a non-blank message (`hasMessage`), so
        // a blank request is refused by the machine, not only by the caller.
        RequestChanges(message) if !is_blank(message) =>
          transition(
            ctx,
            current,
            current_detail,
            RequestChanges(message),
            Todo(ChangesRequested),
          )
        MarkDone => transition(ctx, current, current_detail, trigger, Done)
        Unqueue => transition(ctx, current, current_detail, trigger, Backlog)
        SessionResumed => resumed(ctx, current, current_detail)
        _ => NotPermitted
      }
    Done =>
      match trigger {
        Queue => transition(ctx, current, current_detail, trigger, Todo(Queued))
        Unqueue => transition(ctx, current, current_detail, trigger, Backlog)
        SessionResumed => resumed(ctx, current, current_detail)
        _ => NotPermitted
      }
  }
}

///|
/// The outcome detail of an idle attempt closed by Unblock so the task can be
/// dispatched again. Its session did real work, so the next attempt continues
/// from it.
pub const DETAIL_ABANDONED_FOR_FRESH_ATTEMPT : String = "unblocked for a fresh attempt"

///|
/// What a person's status move does to the task's open attempt, decided in the
/// same transaction as the transition:
///
/// * an `in-progress.starting` task whose prompt was never claimed leaves the
///   run, so its attempt is abandoned before anything can prompt it;
/// * a settling or idle task moved to in-review or done closes its attempt as a
///   success, because only a finished session can be that quiet;
/// * an idle block lifted back to `todo.unblocked` abandons its attempt so a
///   fresh dispatch can replace it.
///
/// A reservation with a claimed prompt is left to the watcher: only it can tell
/// whether the prompt was accepted, and abandoning live work would cut it off.
pub fn settle_after_move(
  before : TaskStatus,
  after : TaskStatus,
  prompt_claimed : Bool,
) -> (AttemptOutcome, String)? {
  if before == after {
    return None
  }
  match before {
    InProgress(Starting) =>
      if prompt_claimed || after.is_within(InProgress(Starting)) {
        None
      } else {
        Some((
          Abandoned,
          "task moved to \{after.to_string()} before the prompt was accepted",
        ))
      }
    Blocked(Timeout(Idle)) =>
      if after == Todo(Unblocked) {
        Some((Abandoned, DETAIL_ABANDONED_FOR_FRESH_ATTEMPT))
      } else {
        idle_session_finished(after)
      }
    InProgress(Settling) | Waiting(Idle) => idle_session_finished(after)
    _ => None
  }
}

///|
/// An idle run (settling or waiting.idle) that reaches review or done has
/// finished: its attempt succeeds. Any other destination leaves it open.
fn idle_session_finished(
  after : TaskStatus,
) -> (AttemptOutcome, String)? {
  if after.clears_dependency() {
    Some((
      Success,
      "task moved to \{after.to_string()} while the OpenCode session was idle",
    ))
  } else {
    None
  }
}

///|
/// The task statuses a departed-attempt close may still observe. A quiet manual
/// block is only ever closed at its own status: any other move already settled
/// its attempt. Every other departed task may have moved on to any non-runtime
/// status before the write lands, so the wider list is kept for that path.
pub fn close_expected_statuses(observed : TaskStatus) -> Array[TaskStatus] {
  match observed {
    Blocked(Manual) => [Blocked(Manual)]
    _ => [
      InReview,
      Done,
      Backlog,
      Todo(Queued),
      Todo(ChangesRequested),
      Todo(Unblocked),
    ]
  }
}

///|
/// Human-facing transition targets accepted by `task update --status`.
///
/// A group name and its first leaf parse to the same `TaskStatus`, so the
/// request is carried as a `StatusFilter` to keep the distinction main's
/// `updateTrigger` makes: a group the task is already in is a silent no-op, a
/// leaf that differs is a real move.
pub(all) enum StatusRequest {
  AlreadyThere
  Move(Trigger)
  /// `blocked` or any `blocked.*`: blocking takes a message, through `block`.
  NeedsBlock
  /// Any other runtime state; only the scheduler enters it.
  SchedulerManaged
}

///|
pub fn resolve_status_request(
  current : TaskStatus,
  requested : StatusFilter,
  message : String,
) -> StatusRequest {
  if requested.matches(current) {
    return AlreadyThere
  }
  match requested.leaf() {
    Todo(Queued) =>
      if current == InReview {
        Move(RequestChanges(message))
      } else {
        Move(Queue)
      }
    Backlog => Move(Unqueue)
    InReview => Move(MarkInReview)
    Done => Move(MarkDone)
    Blocked(_) => NeedsBlock
    _ => SchedulerManaged
  }
}

///|
/// Whether the machine accepts `trigger` from `current`, as main's `canFire`:
/// a trigger the machine deliberately ignores is accepted, because it changes
/// nothing and the caller must not report it as refused.
pub fn can_fire(
  ctx : StepContext,
  current : TaskStatus,
  trigger : Trigger,
) -> Bool {
  !(step(ctx, current, "", trigger) is NotPermitted)
}

///|
/// Return the leaf a creatable status names, or `None` for runtime states.
pub fn creatable_status(status : TaskStatus) -> TaskStatus? {
  match status {
    Backlog => Some(Backlog)
    Todo(Queued) => Some(Todo(Queued))
    InReview => Some(InReview)
    Done => Some(Done)
    _ => None
  }
}
