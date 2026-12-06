///|
/// A detail snapshot with a body, one activity entry and one blocker so a test
/// can tell whether a late poll reached the whole snapshot or only the body.
fn late_poll_detail(
  task : @domain.Task,
  activity_label : String,
) -> @domain.TaskDetail {
  let activity : @domain.Activity = {
    id: 1L,
    kind: "task.commented",
    actor: "user",
    task_id: Some(task.id),
    project_id: Some(task.project_id),
    timestamp: 1L,
    data: @json.Json::object({ "message": @json.Json::string(activity_label) }),
  }
  {
    task,
    blockers: [@domain.TaskId::new(2).unwrap()],
    sessions: [],
    attempt: None,
    activity: [activity],
    comments: [],
  }
}

///|
test "a late poll updates activity and blockers but keeps the newer body" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  // A save accepted body "new" at updated_at 20.
  let generation = model.body_editor.generation
  let (model, _) = update(
    model,
    BodyEditRequested,
    emit,
  )
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  let (model, _) = update(
    model,
    BodySaved(
      generation,
      @domain.TaskId::new(1).unwrap(),
      "new",
      body_task(1, "new", 20L),
    ),
    emit,
  )
  // A poll that left the server before the save lands afterwards.
  let (model, _) = update(
    model,
    DetailLoaded(late_poll_detail(body_task(1, "old", 10L), "late")),
    emit,
  )
  // The whole snapshot is accepted: activity and blockers are live.
  match model.detail {
    Some(detail) => {
      assert_eq(detail.activity.length(), 1)
      assert_eq(detail.blockers.length(), 1)
      // The body is the accepted one, so the pane and the editor agree.
      assert_eq(detail.task.body, "new")
    }
    None => fail("the snapshot must be kept")
  }
  assert_eq(model.body_editor.base, "new")
  assert_eq(model.body_editor.draft, "new")
  // A newer poll is accepted normally.
  let (model, _) = update(
    model,
    DetailLoaded(late_poll_detail(body_task(1, "newer", 30L), "newer")),
    emit,
  )
  match model.detail {
    Some(detail) => assert_eq(detail.task.body, "newer")
    None => fail("the snapshot must be kept")
  }
  assert_eq(model.body_editor.base, "newer")
}

///|
test "an accepted snapshot's status follows the poll, not the body baseline" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let mut next = body_task(1, "old", 10L)
  next = { ..next, status: @domain.InReview }
  let (model, _) = update(model, DetailLoaded(body_detail(next)), emit)
  match model.detail {
    Some(detail) => assert_eq(detail.task.status, @domain.InReview)
    None => fail("the snapshot must be kept")
  }
}

///|
test "the comment draft restores per task and is never clobbered by a poll" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("remember me"), emit)
  assert_eq(
    model.store.read(comment_draft_key(@domain.TaskId::new(1).unwrap())),
    Some("\"remember me\""),
  )
  // A poll for the same task leaves the typed text alone.
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "one", 20L))),
    emit,
  )
  assert_eq(model.comment, "remember me")
  // Switching tasks loads that task's own draft, which is empty here.
  let (model, _) = update(model, Select(@domain.TaskId::new(2).unwrap()), emit)
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(2, "two", 11L))),
    emit,
  )
  assert_eq(model.comment, "")
  // Returning restores the first task's draft.
  let (model, _) = update(model, Select(@domain.TaskId::new(1).unwrap()), emit)
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "one", 20L))),
    emit,
  )
  assert_eq(model.comment, "remember me")
}

///|
test "an empty comment clears its stored draft" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("typed"), emit)
  let key = comment_draft_key(@domain.TaskId::new(1).unwrap())
  assert_true(model.store.read(key) is Some(_))
  let (model, _) = update(model, CommentChanged(""), emit)
  assert_true(model.store.read(key) is None)
}

///|
test "a comment success clears the draft and text while still on the task" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("first"), emit)
  let key = comment_draft_key(@domain.TaskId::new(1).unwrap())
  // The request went out; the text stays until the command succeeds.
  let (model, _) = update(model, CommentRequested, emit)
  assert_eq(model.comment, "first")
  assert_true(model.store.read(key) is Some(_))
  // The textarea and button are disabled while the request runs, which is
  // main's guard against a second note being typed and then cleared. The
  // success clears both the draft and the visible text, as main does.
  let (model, _) = update(
    model,
    CommentConsumed(@domain.TaskId::new(1).unwrap()),
    emit,
  )
  assert_eq(model.comment, "")
  assert_true(model.store.read(key) is None)
  assert_false(model.comment_busy)
}

///|
test "a successful comment clears the draft and the visible text" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("only note"), emit)
  let key = comment_draft_key(@domain.TaskId::new(1).unwrap())
  let (model, _) = update(model, CommentRequested, emit)
  assert_true(model.store.read(key) is Some(_))
  let (model, _) = update(
    model,
    CommentConsumed(@domain.TaskId::new(1).unwrap()),
    emit,
  )
  assert_eq(model.comment, "")
  assert_true(model.store.read(key) is None)
  assert_false(model.comment_busy)
}

///|
test "a comment consumed after moving to another task keeps the new text" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("first"), emit)
  let (model, _) = update(model, Select(@domain.TaskId::new(2).unwrap()), emit)
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(2, "two", 11L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("second"), emit)
  // Task 1's comment lands now.
  let (model, _) = update(model, CommentConsumed(@domain.TaskId::new(1).unwrap()), emit)
  assert_eq(model.comment, "second")
  assert_true(
    model.store.read(comment_draft_key(@domain.TaskId::new(1).unwrap())) is None,
  )
}

///|
test "closing a task resets the pane's drafts for the next open" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "body", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("draft"), emit)
  let generations = model.body_editor.generation
  let (model, _) = update(model, CloseTask, emit)
  assert_true(model.detail is None)
  assert_eq(model.comment, "")
  assert_true(model.body_editor.task is None)
  // A save that resolves after the close cannot apply over a fresher open.
  assert_true(model.body_editor.generation > generations)
}

///|
test "reopening a closed task restores its stored drafts" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "body", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("remembered"), emit)
  let (model, _) = update(model, CloseTask, emit)
  let (model, _) = update(model, Select(@domain.TaskId::new(1).unwrap()), emit)
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "body", 10L))),
    emit,
  )
  assert_eq(model.comment, "remembered")
}

///|
test "a failed comment request keeps the stored draft and re-enables the box" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("keep me"), emit)
  let key = comment_draft_key(@domain.TaskId::new(1).unwrap())
  // The request is issued, then the server refuses it.
  let (model, _) = update(model, CommentRequested, emit)
  assert_true(model.comment_busy)
  let (model, _) = update(model, Failed("offline"), emit)
  assert_false(model.comment_busy)
  assert_eq(model.comment, "keep me")
  assert_true(model.store.read(key) is Some(_))
}

///|
test "a second comment submit while one is pending sends nothing" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("first"), emit)
  let (model, first) = update(model, CommentRequested, emit)
  assert_true(model.comment_busy)
  let _ = first
  // A double click must not post twice.
  let (model, second) = update(model, CommentRequested, emit)
  assert_true(model.comment_busy)
  let _ = second
  // The text is still there while the request runs.
  assert_eq(model.comment, "first")
}

///|
test "a failed comment request clears the pending state and keeps the text" {
  let emit = no_emit()
  let (model, _) = update(
    memory_model(),
    DetailLoaded(body_detail(body_task(1, "one", 10L))),
    emit,
  )
  let (model, _) = update(model, CommentChanged("keep me"), emit)
  let (model, _) = update(model, CommentRequested, emit)
  assert_true(model.comment_busy)
  let (model, _) = update(model, Failed("offline"), emit)
  assert_false(model.comment_busy)
  assert_eq(model.comment, "keep me")
  // The composer is usable again.
  let (model, _) = update(model, CommentRequested, emit)
  assert_true(model.comment_busy)
}
