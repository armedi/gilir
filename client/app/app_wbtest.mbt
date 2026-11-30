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
