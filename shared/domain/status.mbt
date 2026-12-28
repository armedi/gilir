///|
/// Task lifecycle status: six flat states. The same names are persisted, sent
/// on the wire, and accepted by every status flag and filter.
#derive(Eq, @debug.Debug)
pub(all) enum TaskStatus {
  Backlog
  Todo
  InProgress
  Blocked
  InReview
  Done
}

///|
/// Every status, in workflow order.
pub fn all_statuses() -> Array[TaskStatus] {
  [Backlog, Todo, InProgress, Blocked, InReview, Done]
}

///|
pub fn TaskStatus::to_string(self : TaskStatus) -> String {
  match self {
    Backlog => "backlog"
    Todo => "todo"
    InProgress => "in-progress"
    Blocked => "blocked"
    InReview => "in-review"
    Done => "done"
  }
}

///|
pub fn TaskStatus::parse(text : String) -> TaskStatus? {
  match text {
    "backlog" => Some(Backlog)
    "todo" => Some(Todo)
    "in-progress" => Some(InProgress)
    "blocked" => Some(Blocked)
    "in-review" => Some(InReview)
    "done" => Some(Done)
    _ => None
  }
}

///|
/// Whether a task in this status releases the tasks that depend on it. Work
/// under review may still change, so only `done` does.
pub fn TaskStatus::clears_dependency(self : TaskStatus) -> Bool {
  self == Done
}

///|
/// Whether a task may be created in this status. `in-progress` is entered by a
/// claim or an update, and `blocked` needs a reason.
pub fn TaskStatus::is_creatable(self : TaskStatus) -> Bool {
  match self {
    Backlog | Todo | InReview | Done => true
    InProgress | Blocked => false
  }
}

///|
/// Trim leading and trailing Unicode white space, like Go's `strings.TrimSpace`
/// which main uses before validating a message or a title. Every guard that
/// decides "is this blank?" must agree with it, including the domain's
/// request-changes guard, or a non-breaking space would slip through one layer
/// while the other rejects it.
pub fn trim_unicode_space(text : String) -> String {
  let mut start = 0
  let mut end = text.length()
  while start < end && text.get_char(start) is Some(ch) && ch.is_whitespace() {
    start = start + 1
  }
  while end > start && text.get_char(end - 1) is Some(ch) && ch.is_whitespace() {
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
/// What a caller asks of a task's status. `Move` is a plain status change; the
/// others are workflow steps with their own guard.
#derive(Eq, @debug.Debug)
pub(all) enum Trigger {
  Move(TaskStatus)
  /// Start work. The caller reports whether every direct blocker is done.
  Claim(blockers_done~ : Bool)
  /// Park the task with the reason it cannot proceed.
  Block(String)
  Unblock
  /// Return reviewed work with the feedback to address.
  RequestChanges(String)
  Approve
}

///|
pub(all) struct Transition {
  status : TaskStatus
  /// The block reason, and empty in every status but `blocked`.
  detail : String
  /// The machine-readable cause recorded on `task.status_changed`.
  reason : String
}

///|
/// The pure task state machine. `None` means `trigger` is not permitted from
/// `current`. `shared/domain/proof` proves the invariants of this relation and
/// `transition_wbtest.mbt` pins the two together.
pub fn step(current : TaskStatus, trigger : Trigger) -> Transition? {
  match trigger {
    // Blocking needs a reason and returning reviewed work needs feedback, so
    // neither is reachable as a plain move.
    Move(Blocked) => None
    Move(Todo) if current == InReview => None
    Move(next) =>
      if next == current {
        None
      } else {
        Some({ status: next, detail: "", reason: "moved", })
      }
    Claim(blockers_done~) =>
      if current == Todo && blockers_done {
        Some({ status: InProgress, detail: "", reason: "claimed", })
      } else {
        None
      }
    Block(message) =>
      match current {
        Todo | InProgress | InReview if !is_blank(message) =>
          Some({
            status: Blocked,
            detail: trim_unicode_space(message),
            reason: "blocked",
          })
        _ => None
      }
    Unblock =>
      if current == Blocked {
        Some({ status: Todo, detail: "", reason: "unblocked", })
      } else {
        None
      }
    RequestChanges(message) =>
      if current == InReview && !is_blank(message) {
        Some({ status: Todo, detail: "", reason: "changes_requested", })
      } else {
        None
      }
    Approve =>
      if current == InReview {
        Some({ status: Done, detail: "", reason: "review_approved", })
      } else {
        None
      }
  }
}

///|
/// The trigger behind `task.update --status <requested>`. An update that spells
/// a workflow step is that step, so `in-review -> todo` needs feedback and
/// `blocked` needs a reason whichever command asked. `None` means the task is
/// already there.
pub fn update_trigger(
  current : TaskStatus,
  requested : TaskStatus,
  message : String,
) -> Trigger? {
  if current == requested {
    return None
  }
  match (current, requested) {
    (_, Blocked) => Some(Block(message))
    (Blocked, Todo) => Some(Unblock)
    (InReview, Todo) => Some(RequestChanges(message))
    (InReview, Done) => Some(Approve)
    _ => Some(Move(requested))
  }
}
