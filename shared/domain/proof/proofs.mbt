///|
/// A proved model of the task state machine and dependency graph.
///
/// `target` mirrors `step` in `shared/domain/status.mbt`, whose string payloads
/// the Why3 lowering cannot reason about: a message becomes whether it is blank.
/// `transition_wbtest.mbt` compares the two on every state and trigger, so the
/// proofs below hold for the machine the product runs.
#derive(Eq)
pub(all) enum Status {
  Backlog
  Todo
  InProgress
  Blocked
  InReview
  Done
}

///|
#derive(Eq)
pub(all) enum Trigger {
  Move(Status)
  Claim(blockers_done~ : Bool)
  Block(has_message~ : Bool)
  Unblock
  RequestChanges(has_message~ : Bool)
  Approve
}

///|
/// Structural equality, spelled out because the lowering has no derived `Eq`.
#proof_pure
fn same(a : Status, b : Status) -> Bool {
  match (a, b) {
    (Backlog, Backlog) => true
    (Todo, Todo) => true
    (InProgress, InProgress) => true
    (Blocked, Blocked) => true
    (InReview, InReview) => true
    (Done, Done) => true
    _ => false
  }
}

///|
/// The destination of a permitted transition, or `None` when it is refused.
#proof_pure
pub fn target(current : Status, trigger : Trigger) -> Status? {
  match trigger {
    Move(next) =>
      match (current, next) {
        (_, Blocked) => None
        (InReview, Todo) => None
        _ => if same(current, next) { None } else { Some(next) }
      }
    Claim(blockers_done~) =>
      match current {
        Todo => if blockers_done { Some(InProgress) } else { None }
        _ => None
      }
    Block(has_message~) =>
      match current {
        Todo => if has_message { Some(Blocked) } else { None }
        InProgress => if has_message { Some(Blocked) } else { None }
        InReview => if has_message { Some(Blocked) } else { None }
        _ => None
      }
    Unblock =>
      match current {
        Blocked => Some(Todo)
        _ => None
      }
    RequestChanges(has_message~) =>
      match current {
        InReview => if has_message { Some(Todo) } else { None }
        _ => None
      }
    Approve =>
      match current {
        InReview => Some(Done)
        _ => None
      }
  }
}

///|
/// Whether a permitted transition records a status detail.
#proof_pure
pub fn keeps_detail(trigger : Trigger) -> Bool {
  match trigger {
    Block(..) => true
    _ => false
  }
}

///|
#proof_pure
pub fn clears_dependency(status : Status) -> Bool {
  match status {
    Done => true
    _ => false
  }
}

///|
#proof_pure
fn permitted(current : Status, trigger : Trigger) -> Bool {
  match target(current, trigger) {
    Some(_) => true
    None => false
  }
}

///|
#proof_pure
fn reaches(current : Status, trigger : Trigger, next : Status) -> Bool {
  match target(current, trigger) {
    Some(actual) => same(actual, next)
    None => false
  }
}

///|
/// A dependency clears only on `done`; work in review still blocks.
pub fn only_done_clears_dependencies(
  status : Status,
) -> Unit where {
  proof_ensure: clears_dependency(status) == same(status, Done),
} {

}

///|
/// A claim starts exactly the `todo` tasks whose blockers are all done.
pub fn claim_needs_todo_and_done_blockers(
  current : Status,
  trigger : Trigger,
) -> Unit where {
  proof_ensure: match trigger {
    Claim(blockers_done~) =>
      permitted(current, trigger) == (same(current, Todo) && blockers_done) &&
      permitted(current, trigger) == reaches(current, trigger, InProgress)
    _ => true
  },
} {

}

///|
/// A blocked task is never blocked again, whatever the trigger.
pub fn blocked_is_never_reblocked(
  trigger : Trigger,
) -> Unit where {
  proof_ensure: !reaches(Blocked, trigger, Blocked),
} {

}

///|
/// The only way into `blocked` is a block that says why.
pub fn blocking_needs_a_reason(
  current : Status,
  trigger : Trigger,
) -> Unit where {
  proof_require: reaches(current, trigger, Blocked),
  proof_ensure: match trigger {
    Block(has_message~) => has_message
    _ => false
  },
} {

}

///|
/// A status detail is recorded exactly when the task becomes `blocked`, so
/// every transition out of `blocked` clears it.
pub fn detail_belongs_to_blocked(
  current : Status,
  trigger : Trigger,
) -> Unit where {
  proof_require: permitted(current, trigger),
  proof_ensure: keeps_detail(trigger) == reaches(current, trigger, Blocked),
} {

}

///|
/// Reviewed work returns to `todo` only with feedback.
pub fn returning_reviewed_work_needs_feedback(
  trigger : Trigger,
) -> Unit where {
  proof_require: reaches(InReview, trigger, Todo),
  proof_ensure: match trigger {
    RequestChanges(has_message~) => has_message
    _ => false
  },
} {

}

///|
/// Requesting changes applies to `in-review` alone and always lands in `todo`.
pub fn request_changes_returns_to_todo(
  current : Status,
  trigger : Trigger,
) -> Unit where {
  proof_require: permitted(current, trigger),
  proof_ensure: match trigger {
    RequestChanges(..) =>
      same(current, InReview) && reaches(current, trigger, Todo)
    _ => true
  },
} {

}

///|
/// No permitted transition leaves a task where it was.
pub fn transitions_change_status(
  current : Status,
  trigger : Trigger,
) -> Unit where {
  proof_ensure: !reaches(current, trigger, current),
} {

}

// ---------------------------------------------------------------------------
// Dependency graph. `graph.mbtp` states what the arrays below mean.

///|
/// The check `add_dependency` makes before inserting `task -> blocker`.
#proof_pure
fn edge_accepted(same_task : Bool, blocker_reaches_task : Bool) -> Bool {
  !same_task && !blocker_reaches_task
}

///|
/// Whether `x` is on a cycle once `task -> blocker` is inserted: it already
/// was, or it gets to `task`, crosses the new edge, and returns from `blocker`.
fn cyclic_after(
  cyclic : FixedArray[Bool],
  to_task : FixedArray[Bool],
  from_blocker : FixedArray[Bool],
  task : Int,
  blocker : Int,
  x : Int,
) -> Bool where {
  proof_require: acyclic_graph(cyclic, to_task, from_blocker, task, blocker),
  proof_require: 0 <= x && x < cyclic.length(),
  proof_ensure: result => result ==
    (cyclic[x] ||
    ((x == task || to_task[x]) && (x == blocker || from_blocker[x]))),
} {
  cyclic[x] || ((x == task || to_task[x]) && (x == blocker || from_blocker[x]))
}

///|
/// Accepting an edge keeps the graph acyclic: no task `x` reaches itself.
pub fn accepted_edge_keeps_graph_acyclic(
  cyclic : FixedArray[Bool],
  to_task : FixedArray[Bool],
  from_blocker : FixedArray[Bool],
  task : Int,
  blocker : Int,
  x : Int,
) -> Bool where {
  proof_require: acyclic_graph(cyclic, to_task, from_blocker, task, blocker),
  proof_require: 0 <= x && x < cyclic.length(),
  proof_require: edge_accepted(task == blocker, to_task[blocker]),
  proof_ensure: result => !result,
} {
  cyclic_after(cyclic, to_task, from_blocker, task, blocker, x)
}

///|
/// The check refuses nothing safe: a refused edge would put `task` on a cycle.
pub fn refused_edge_would_close_a_cycle(
  cyclic : FixedArray[Bool],
  to_task : FixedArray[Bool],
  from_blocker : FixedArray[Bool],
  task : Int,
  blocker : Int,
) -> Bool where {
  proof_require: acyclic_graph(cyclic, to_task, from_blocker, task, blocker),
  proof_require: !edge_accepted(task == blocker, to_task[blocker]),
  proof_ensure: result => result,
} {
  cyclic_after(cyclic, to_task, from_blocker, task, blocker, task)
}

///|
/// A task never depends on itself.
pub fn self_edge_is_rejected(
  blocker_reaches_task : Bool,
) -> Unit where {
  proof_ensure: !edge_accepted(true, blocker_reaches_task),
} {

}
