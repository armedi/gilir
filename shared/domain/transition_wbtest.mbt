///|
/// The proof model's name for a runtime status.
fn model_status(status : TaskStatus) -> @proof.Status {
  match status {
    Backlog => @proof.Backlog
    Todo => @proof.Todo
    InProgress => @proof.InProgress
    Blocked => @proof.Blocked
    InReview => @proof.InReview
    Done => @proof.Done
  }
}

///|
fn model_trigger(trigger : Trigger) -> @proof.Trigger {
  match trigger {
    Move(next) => @proof.Move(model_status(next))
    Claim(blockers_done~) => @proof.Claim(blockers_done~)
    Block(message) => @proof.Block(has_message=!is_blank(message))
    Unblock => @proof.Unblock
    RequestChanges(message) =>
      @proof.RequestChanges(has_message=!is_blank(message))
    Approve => @proof.Approve
  }
}

///|
fn all_triggers() -> Array[Trigger] {
  let triggers = all_statuses().map(fn(status) { Move(status) })
  triggers.append([
    Claim(blockers_done=true),
    Claim(blockers_done=false),
    Block("  waiting on legal \n"),
    Block(" \u{00A0}\n"),
    Unblock,
    RequestChanges("handle the empty case"),
    RequestChanges(" "),
    Approve,
  ])
  triggers
}

///|
/// Everything proved about `@proof.target` holds for `step` because the two
/// agree on every state and trigger.
test "the machine matches the proved model everywhere" {
  for status in all_statuses() {
    assert_eq(
      status.clears_dependency(),
      @proof.clears_dependency(model_status(status)),
    )
    for trigger in all_triggers() {
      let expected = @proof.target(model_status(status), model_trigger(trigger))
      match (step(status, trigger), expected) {
        (None, None) => ()
        (Some(next), Some(model)) => {
          assert_true(model_status(next.status) == model)
          assert_eq(
            next.detail.length() > 0,
            @proof.keeps_detail(model_trigger(trigger)),
          )
          assert_true(next.reason.length() > 0)
        }
        _ =>
          fail(
            "model and machine disagree on \{status.to_string()} for \{Repr(trigger)}",
          )
      }
    }
  }
}

///|
test "every status can be set from every other one" {
  for from in all_statuses() {
    for to in all_statuses() {
      match update_trigger(from, to, "because") {
        None => assert_eq(from, to)
        Some(trigger) =>
          match step(from, trigger) {
            Some(next) => assert_eq(next.status, to)
            // Only live work has something to block.
            None => assert_true(to == Blocked && (from == Backlog || from == Done))
          }
      }
    }
  }
}

///|
test "an update takes the workflow step it spells" {
  assert_eq(update_trigger(InReview, Todo, "fix"), Some(RequestChanges("fix")))
  assert_eq(update_trigger(InReview, Done, ""), Some(Approve))
  assert_eq(update_trigger(Blocked, Todo, ""), Some(Unblock))
  assert_eq(update_trigger(Todo, Blocked, "why"), Some(Block("why")))
  assert_eq(update_trigger(InReview, InProgress, ""), Some(Move(InProgress)))
}

///|
test "a block records its trimmed reason" {
  let blocked = step(InProgress, Block("  waiting on legal \n")).unwrap()
  assert_eq(blocked.detail, "waiting on legal")
  assert_eq(blocked.reason, "blocked")
}
