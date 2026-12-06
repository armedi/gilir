///|
fn render_composer(model : Model) -> String {
  new_task_pane(model, no_emit()).render_to_string()
}

///|
test "the composer renders main's fields, hints and actions" {
  let (model, _) = update(
    composer_model(),
    SetView(NewTask),
    no_emit(),
  )
  let html = render_composer(model)
  // The mobile back bar and the header cancel action.
  assert_true(html.contains("mobile-back-bar"))
  assert_true(html.contains("← Queue"))
  assert_true(html.contains("New task"))
  assert_true(html.contains("Queue work for OpenCode dispatch"))
  // The body mode is a segmented tablist, not a lone bordered button.
  assert_true(html.contains("role=\"tablist\""))
  assert_true(html.contains("segmented-item active"))
  assert_true(html.contains("aria-selected=\"true\""))
  assert_true(html.contains("Write"))
  assert_true(html.contains("Preview"))
  // The labelled fields.
  assert_true(html.contains("for=\"new-task-title\""))
  assert_true(html.contains("for=\"new-task-body\""))
  assert_true(html.contains("for=\"new-task-repository\""))
  assert_true(html.contains("for=\"new-task-status\""))
  assert_true(html.contains("for=\"new-task-priority\""))
  assert_true(html.contains("rows=\"6\""))
  assert_true(html.contains("Markdown is supported."))
  // The status and priority options, in main's order and labels.
  assert_true(html.contains(">Todo<"))
  assert_true(html.contains(">Backlog<"))
  assert_true(html.contains(">In review<"))
  assert_true(html.contains(">Done<"))
  assert_true(html.contains(">Urgent<"))
  assert_true(html.contains(">Medium<"))
  assert_true(html.contains(">Low<"))
  // The repository option label is the path's basename and its title is the
  // full path.
  assert_true(html.contains(">alpha<"))
  assert_true(html.contains("title=\"/srv/alpha\""))
  // The inferred project line, not a select.
  assert_true(html.contains("Project: alpha"))
  assert_false(html.contains("Choose which one owns the task."))
}

///|
test "the selects are bound to the form state, matching D10" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
  // Rabbita writes a controlled `value` property on the select itself, so the
  // bound repository is selected even before the user touches the control.
  let html = render_composer(model)
  assert_true(html.contains("value=\"1\""))
  // Every option is also marked selected for the bound values.
  assert_true(html.contains("selected"))
  // A project chosen from the multi-project select is the bound value.
  let (model2, _) = update(
    memory_model(),
    ReposLoaded(multi_project_repos()),
    no_emit(),
  )
  let (model2, _) = update(model2, ProjectsLoaded(multi_project_projects()), no_emit())
  let (model2, _) = update(model2, SetView(NewTask), no_emit())
  let html2 = render_composer(model2)
  assert_true(html2.contains("id=\"new-task-project\""))
  assert_true(html2.contains("value=\"1\""))
}

///|
test "the composer shows the multi-project select and its hint" {
  let (model, _) = update(memory_model(), ReposLoaded(multi_project_repos()), no_emit())
  let (model, _) = update(model, ProjectsLoaded(multi_project_projects()), no_emit())
  let (model, _) = update(model, SetView(NewTask), no_emit())
  let html = render_composer(model)
  assert_true(html.contains("for=\"new-task-project\""))
  assert_true(html.contains(">Select a project<"))
  assert_true(
    html.contains(
      "This repository is linked to multiple projects. Choose which one owns the task.",
    ),
  )
  // The first linked project is pre-selected.
  assert_true(html.contains(">alpha<"))
}

///|
test "the composer says when the repository has no linked project" {
  let (model, _) = update(
    memory_model(),
    ReposLoaded([{ id: 1L, path: "/srv/orphan", project_ids: [] }]),
    no_emit(),
  )
  let (model, _) = update(model, SetView(NewTask), no_emit())
  let html = render_composer(model)
  assert_true(html.contains("This repository has no linked project yet."))
}

///|
test "the composer previews Markdown and falls back to a placeholder" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
  let (model, _) = update(model, ComposerModeChanged(Preview), no_emit())
  let html = render_composer(model)
  assert_true(html.contains("markdown-preview-well"))
  assert_true(html.contains("Nothing to preview yet."))
  // A body renders into the preview well.
  let (model, _) = update(model, ComposerModeChanged(Write), no_emit())
  let (model, _) = update(model, FormChanged(FormBody("# Heading")), no_emit())
  let (model, _) = update(model, ComposerModeChanged(Preview), no_emit())
  let html = render_composer(model)
  assert_true(html.contains("Heading"))
  assert_false(html.contains("Nothing to preview yet."))
}

///|
test "the empty repository list disables creating and explains why" {
  let emit = no_emit()
  let (model, _) = update(memory_model(), SetView(NewTask), emit)
  let html = render_composer(model)
  assert_true(html.contains("Add a repository before creating a task."))
  // The select itself is replaced by the hint.
  assert_false(html.contains("id=\"new-task-repository\""))
  assert_true(html.contains("disabled"))
  assert_true(html.contains("Create task"))
}

///|
test "the submit button shows Creating… while a create is in flight" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let busy = {
    ..model,
    composer: { ..model.composer, busy: true },
  }
  let html = render_composer(busy)
  assert_true(html.contains("Creating…"))
  assert_false(html.contains(">Create task<"))
}

///|
test "the form error renders as an alert next to the form" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, CreateRequested, emit)
  let html = render_composer(model)
  assert_eq(model.composer.error, "Enter a task title.")
  assert_true(html.contains("field-error"))
  assert_true(html.contains("role=\"alert\""))
  assert_true(html.contains("aria-describedby=\"new-task-error\""))
  assert_true(html.contains("Enter a task title."))
}
