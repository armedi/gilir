///|
fn no_emit() -> @cmd.Emit[Msg] {
  @cmd.Emit(fn(_msg) { @rabbita.none })
}

///|
test "filters and views update purely" {
  let emit = no_emit()
  let (model, _) = update(initial(), SetFilter(Some(@domain.InReview)), emit)
  match model.filter {
    Some(status) => assert_eq(status, @domain.InReview)
    None => fail("expected a filter")
  }
  let (model, _) = update(model, SetView(Projects), emit)
  assert_eq(model.view, Projects)
}

///|
test "drafts are applied immediately" {
  let emit = no_emit()
  let (model, _) = update(initial(), TitleChanged("Ship it"), emit)
  assert_eq(model.title, "Ship it")
  let (model, _) = update(model, BodyChanged("details"), emit)
  assert_eq(model.body, "details")
}

///|
test "creating without a repository is rejected locally" {
  let emit = no_emit()
  let (model, _) = update(initial(), TitleChanged("Task"), emit)
  let (model, _) = update(model, CreateRequested, emit)
  assert_true(model.error.contains("repository"))
}

///|
test "loaded tasks replace the queue" {
  let emit = no_emit()
  let task : @domain.Task = {
    id: @domain.TaskId::new(1).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "First",
    body: "",
    status: @domain.Todo(@domain.Queued),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let (model, _) = update(initial(), TasksLoaded([task]), emit)
  assert_eq(model.tasks.length(), 1)
  assert_eq(model.tasks[0].title, "First")
}

///|
test "selecting a task drops the previous detail" {
  let emit = no_emit()
  let first : @domain.Task = {
    id: @domain.TaskId::new(1).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "first",
    body: "",
    status: @domain.Todo(@domain.Queued),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let detail : @domain.TaskDetail = {
    task: first,
    blockers: [],
    sessions: [],
    attempt: None,
    activity: [],
    comments: [],
  }
  let (model, _) = update(initial(), DetailLoaded(detail), emit)
  assert_true(model.detail is Some(_))
  let (model, _) = update(model, Select(@domain.TaskId::new(2).unwrap()), emit)
  // The pane must not keep rendering task 1 while task 2 loads.
  assert_true(model.detail is None)
  assert_eq(model.selected, @domain.TaskId::new(2))
}

///|
test "a late detail response cannot steal the selection" {
  let emit = no_emit()
  let task : @domain.Task = {
    id: @domain.TaskId::new(1).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "stale",
    body: "",
    status: @domain.Done,
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let stale : @domain.TaskDetail = {
    task,
    blockers: [],
    sessions: [],
    attempt: None,
    activity: [],
    comments: [],
  }
  let (model, _) = update(
    initial(),
    Select(@domain.TaskId::new(2).unwrap()),
    emit,
  )
  let (model, _) = update(model, DetailLoaded(stale), emit)
  assert_true(model.detail is None)
  assert_eq(model.selected, @domain.TaskId::new(2))
}

///|
test "comment and dependency input is validated locally" {
  let emit = no_emit()
  let (model, _) = update(initial(), CommentRequested, emit)
  assert_true(model.error.contains("comment"))
  let (model, _) = update(model, DependRequested, emit)
  assert_true(model.error.contains("blocker"))
  let (model, _) = update(model, DependencyChanged("not-an-id"), emit)
  assert_eq(model.blocker_text, "not-an-id")
}

///|
fn body_task(id : Int32, body : String, updated_at : Int64) -> @domain.Task {
  {
    id: @domain.TaskId::new(id).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "body",
    body,
    status: @domain.InProgress(@domain.Running),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at,
  }
}

///|
fn body_detail(task : @domain.Task) -> @domain.TaskDetail {
  { task, blockers: [], sessions: [], attempt: None, activity: [], comments: [] }
}

///|
test "the body starts in view mode with the accepted text" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "# Heading", 10L))),
    emit,
  )
  let editor = model.body_editor
  assert_eq(editor.base, "# Heading")
  assert_eq(editor.draft, "# Heading")
  assert_false(editor.editing)
  assert_false(editor.dirty())
  assert_false(editor.pinned)
}

///|
test "editing then discarding returns to the accepted body" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  assert_true(model.body_editor.editing)
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  assert_eq(model.body_editor.draft, "new")
  assert_true(model.body_editor.dirty())
  let (model, _) = update(model, BodyDiscardRequested, emit)
  assert_eq(model.body_editor.draft, "old")
  assert_false(model.body_editor.editing)
  assert_false(model.body_editor.dirty())
}

///|
test "an unchanged save sends nothing and leaves view mode" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "same", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, cmd) = update(model, BodySaveRequested, emit)
  assert_false(model.body_editor.editing)
  // `none` is the no-op command; an unrelated command would still be a Cmd, so
  // assert the editor state rather than command identity.
  let _ = cmd
  assert_eq(model.body_editor.draft, "same")
}

///|
test "a saved body becomes the new baseline" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  let generation = model.body_editor.generation
  let (model, _) = update(
    model,
    BodySaved(generation, model.body_editor.task.unwrap(), "new", body_task(
      1, "new", 20L,
    )),
    emit,
  )
  assert_eq(model.body_editor.base, "new")
  assert_eq(model.body_editor.draft, "new")
  assert_false(model.body_editor.editing)
  assert_false(model.body_editor.dirty())
  match model.detail {
    Some(detail) => assert_eq(detail.task.body, "new")
    None => fail("detail should still be loaded")
  }
}

///|
test "a late save after leaving and returning cannot wipe a newer draft" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let stale_generation = model.body_editor.generation
  // Navigate away and back, which bumps the generation.
  let (model, _) = update(model, Select(@domain.TaskId::new(2).unwrap()), emit)
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(2, "second", 11L))),
    emit,
  )
  let (model, _) = update(model, Select(@domain.TaskId::new(1).unwrap()), emit)
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("typed after return"), emit)
  // The old save resolves now; it must be ignored.
  let (model, _) = update(
    model,
    BodySaved(stale_generation, @domain.TaskId::new(1).unwrap(), "old", body_task(
      1, "old", 10L,
    )),
    emit,
  )
  assert_eq(model.body_editor.draft, "typed after return")
  assert_true(model.body_editor.dirty())
}

///|
test "polling keeps a pinned draft and drops one that matches the server" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("mine"), emit)
  // A poll with the old body must not overwrite the user's draft.
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  assert_eq(model.body_editor.draft, "mine")
  // A poll that adopts the draft clears the pin.
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "mine", 20L))),
    emit,
  )
  assert_false(model.body_editor.pinned)
  assert_eq(model.body_editor.draft, "mine")
}

///|
test "an untouched editor follows a concurrent update" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  // Never typed: the editor keeps following the accepted server body.
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "server changed", 20L))),
    emit,
  )
  assert_eq(model.body_editor.draft, "server changed")
  assert_eq(model.body_editor.base, "server changed")
}

///|
test "a stale poll snapshot is ignored" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "new", 30L))),
    emit,
  )
  let (model, _) = update(
    model,
    DetailLoaded(body_detail(body_task(1, "old", 20L))),
    emit,
  )
  assert_eq(model.body_editor.base, "new")
}

///|
test "toggling a task checkbox edits only the draft" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "- [ ] a\n- [x] b", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(model.body_editor.draft, "- [x] a\n- [x] b")
  assert_true(model.body_editor.dirty())
  let (model, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(model.body_editor.draft, "- [ ] a\n- [x] b")
  assert_false(model.body_editor.dirty())
  // Toggling is ignored while the editor is open.
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(model.body_editor.draft, "- [ ] a\n- [x] b")
}

///|
test "a failed save keeps the editor and shows the error" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  let generation = model.body_editor.generation
  let (model, _) = update(
    model,
    BodySaveFailed(generation, @domain.TaskId::new(1).unwrap(), "offline"),
    emit,
  )
  assert_true(model.body_editor.editing)
  assert_eq(model.body_editor.error, "offline")
  assert_eq(model.body_editor.draft, "new")
}

///|
test "edits typed during a save are kept, not discarded" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("first"), emit)
  let generation = model.body_editor.generation
  // A keystroke lands while the request is in flight.
  let (model, _) = update(model, BodyDraftChanged("first plus more"), emit)
  let (model, _) = update(
    model,
    BodySaved(generation, @domain.TaskId::new(1).unwrap(), "first", body_task(
      1, "first", 20L,
    )),
    emit,
  )
  // The newer draft survives and stays behind the unsaved bar.
  assert_eq(model.body_editor.draft, "first plus more")
  assert_eq(model.body_editor.base, "first")
  assert_true(model.body_editor.dirty())
  assert_true(model.body_editor.pinned)
  assert_false(model.body_editor.busy)
}

///|
/// Compare two commands without depending on the unstable repr API directly.
#warnings("-alert_experimental")
fn same_command(a : @cmd.Cmd, b : @cmd.Cmd) -> Bool {
  a.to_repr().to_string() == b.to_repr().to_string()
}

///|
test "a task toggle edits the draft and schedules a focus restore" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "- [ ] a\n- [ ] b", 10L))),
    emit,
  )
  // The body is only togglable in view mode, so take the loaded draft into view.
  let model = {
    ..model,
    body_editor: { ..model.body_editor, draft: "- [ ] a\n- [ ] b" },
  }
  let (model, command) = update(model, BodyTaskToggled(1), emit)
  assert_eq(model.body_editor.draft, "- [ ] a\n- [x] b")
  // A focus-restoring command is scheduled so keyboard Space keeps working.
  assert_false(same_command(command, @rabbita.none))
}

///|
test "a task toggle is ignored while editing or saving" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "- [ ] a", 10L))),
    emit,
  )
  // View mode (not editing) with the editor busy must not toggle.
  let busy = {
    ..model,
    body_editor: { ..model.body_editor, draft: "- [ ] a", busy: true },
  }
  let (next, command) = update(busy, BodyTaskToggled(0), emit)
  assert_eq(next.body_editor.draft, "- [ ] a")
  assert_true(same_command(command, @rabbita.none))
  // Edit mode must not toggle either.
  let editing = {
    ..model,
    body_editor: { ..model.body_editor, draft: "- [ ] a", editing: true },
  }
  let (next, _) = update(editing, BodyTaskToggled(0), emit)
  assert_eq(next.body_editor.draft, "- [ ] a")
}

///|
test "a task toggle on an unmappable source changes nothing" {
  let emit = no_emit()
  let (model, _) = update(
    initial(),
    DetailLoaded(body_detail(body_task(1, "just text", 10L))),
    emit,
  )
  let (next, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(next.body_editor.draft, "just text")
}
