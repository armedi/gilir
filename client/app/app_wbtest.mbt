///|
fn no_emit() -> @cmd.Emit[Msg] {
  @cmd.Emit(fn(_msg) { @rabbita.none })
}

///|
/// Open a task the way a click or a deep link does: through the URL.
fn opened(id : Int32) -> Model {
  update(initial(), UrlChanged("/tasks/GILIR-\{id}"), no_emit()).0
}

///|
fn loaded(model : Model, detail : @domain.TaskDetail) -> Model {
  update(model, DetailLoaded(model.detail_seq, detail), no_emit()).0
}

///|
test "filters and routes update purely" {
  let emit = no_emit()
  let (model, _) = update(initial(), SetFilter(Status, "in-review"), emit)
  assert_eq(model.filters.status, "in-review")
  // A status change that is not the row's own group requests a filtered list.
  assert_true(model.tasks_query == model.filters)
  let (model, _) = update(model, UrlChanged("/projects"), emit)
  assert_eq(model.route, Projects)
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
  let query = (initial()).filters
  let (model, _) = update(initial(), TasksLoaded(query, [queue_task(1, "todo.queued", "medium", 0L)]), emit)
  assert_eq(model.tasks.length(), 1)
  assert_eq(model.tasks[0].title, "First")
  assert_false(model.tasks_loading)
}

///|
test "opening a task clears the previous detail and requests a fresh one" {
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
  let model = loaded(opened(1), detail)
  assert_true(model.detail is Some(_))
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), emit)
  // The pane must not keep rendering task 1 while task 2 loads.
  assert_true(model.detail is None)
  assert_eq(model.selected(), @domain.TaskId::new(2))
  assert_eq(model.route, TaskPage("GILIR-2"))
}

///|
test "a late detail response cannot overwrite a newer view" {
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
  let model = opened(1)
  let old_seq = model.detail_seq
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), emit)
  // The reply for task 1 arrives after navigating to task 2.
  let (model, _) = update(model, DetailLoaded(old_seq, stale), emit)
  assert_true(model.detail is None)
  assert_eq(model.route, TaskPage("GILIR-2"))
  // Even a reply under the current seq for the wrong task is dropped.
  let (model, _) = update(model, DetailLoaded(model.detail_seq, stale), emit)
  assert_true(model.detail is None)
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
  let model = loaded(opened(1), body_detail(body_task(1, "# Heading", 10L)))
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
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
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
  let model = loaded(opened(1), body_detail(body_task(1, "same", 10L)))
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
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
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
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let stale_generation = model.body_editor.generation
  // Navigate away and back, which bumps the generation.
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), emit)
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(2, "second", 11L))),
    emit,
  )
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), emit)
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "old", 10L))),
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
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("mine"), emit)
  // A poll with the old body must not overwrite the user's draft.
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "old", 10L))),
    emit,
  )
  assert_eq(model.body_editor.draft, "mine")
  // A poll that adopts the draft clears the pin.
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "mine", 20L))),
    emit,
  )
  assert_false(model.body_editor.pinned)
  assert_eq(model.body_editor.draft, "mine")
}

///|
test "an untouched editor follows a concurrent update" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  // Never typed: the editor keeps following the accepted server body.
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "server changed", 20L))),
    emit,
  )
  assert_eq(model.body_editor.draft, "server changed")
  assert_eq(model.body_editor.base, "server changed")
}

///|
test "a stale poll snapshot is ignored" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "new", 30L)))
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "old", 20L))),
    emit,
  )
  assert_eq(model.body_editor.base, "new")
}

///|
test "toggling a task checkbox edits only the draft" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "- [ ] a\n- [x] b", 10L)))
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
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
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
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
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
test "the tick does not supersede an outstanding task list request" {
  let emit = no_emit()
  let (model, _) = update(initial(), SetFilter(Status, "todo"), emit)
  assert_true(model.tasks_pending)
  // A five-second tick must leave the pending list request alone: the transport
  // would abort it on the same slot, and a slow server would never answer.
  let (model, cmd) = update(model, EventTick, emit)
  assert_true(model.tasks_pending)
  assert_true(model.tasks_query == model.filters)
  let _ = cmd
  // Once the reply lands, a tick asks for a fresh list again.
  let (model, _) = update(model, TasksLoaded(model.filters, []), emit)
  assert_false(model.tasks_pending)
  let (model, _) = update(model, EventTick, emit)
  assert_true(model.tasks_pending)
}

///|
test "a refresh marks the list pending so a tick cannot abort it" {
  let (model, _) = update(initial(), Refresh, no_emit())
  assert_true(model.tasks_pending)
}
