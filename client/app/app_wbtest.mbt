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
