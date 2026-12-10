///|
fn render_composer(model : Model) -> String {
  new_task_pane(model, no_emit()).render_to_string()
}

///|
test "the composer renders main's fields, hints and actions" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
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
/// The rendered opening tag of the element carrying `id="<id>"`, so an
/// assertion talks about the control rather than any attribute anywhere.
fn tag_with_id(html : String, id : String) -> String {
  let needle = "id=\"" + id + "\""
  let index = html.find(needle).unwrap_or(0)
  let mut start = index
  while start > 0 && html.unsafe_get(start) != '<' {
    start = start - 1
  }
  let rest = html[start:]
  rest[:rest.find(">").unwrap() + 1].to_owned()
}

///|
test "the repository select is bound to the form state, matching D10" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
  let html = render_composer(model)
  // Rabbita writes a controlled `value` property on the select itself, so the
  // bound repository is selected before the user touches the control; this is
  // the bug that made a single-repository create fail.
  let select = tag_with_id(html, "new-task-repository")
  assert_true(select.contains("value=\"1\""))
  // The matching option is selected too, so a SSR/hydrated first paint agrees.
  assert_true(
    html.contains("<option title=\"/srv/alpha\" value=\"1\" selected>"),
  )
}

///|
test "the project select is bound to the auto-selected project" {
  let (model, _) = update(
    memory_model(),
    ReposLoaded(multi_project_repos()),
    no_emit(),
  )
  let (model, _) = update(
    model,
    ProjectsLoaded(multi_project_projects()),
    no_emit(),
  )
  let (model, _) = update(model, SetView(NewTask), no_emit())
  let html = render_composer(model)
  let select = tag_with_id(html, "new-task-project")
  assert_true(select.contains("value=\"1\""))
  // The placeholder is not selected when a project is chosen.
  assert_false(html.contains("value=\"\" selected"))
}

///|
test "the composer shows the multi-project select and its hint" {
  let (model, _) = update(
    memory_model(),
    ReposLoaded(multi_project_repos()),
    no_emit(),
  )
  let (model, _) = update(
    model,
    ProjectsLoaded(multi_project_projects()),
    no_emit(),
  )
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
    ReposLoaded([{ id: 1L, path: "/srv/orphan", project_ids: [], }]),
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
test "the composer waits for repositories like the original's mount" {
  let emit = no_emit()
  let (model, _) = update(memory_model(), SetView(NewTask), emit)
  let html = render_composer(model)
  // Main renders NewTaskPane only once repositories exist, so a direct load
  // shows the loading state rather than a form with an empty repository select.
  assert_true(html.contains("Loading repositories…"))
  assert_true(html.contains("role=\"status\""))
  assert_false(html.contains("id=\"new-task-repository\""))
  assert_false(html.contains("id=\"new-task-title\""))
}

///|
test "the submit button shows Creating… while a create is in flight" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let busy = { ..model, composer: { ..model.composer, busy: true, }, }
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

///|
test "the idle composer's title and body are editable" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
  let html = render_composer(model)
  // Main renders `disabled={busy()}`; the port must not ship an HTML
  // `disabled` attribute for an idle form, which would disable it for good.
  let title = html.find("<input autocomplete=\"off\"")
  match title {
    Some(index) => {
      let rest = html[index:]
      let tag = rest[:rest.find(">").unwrap() + 1]
      assert_true(tag.contains("id=\"new-task-title\""))
      assert_false(tag.contains("disabled"))
    }
    None => fail("the title input must render")
  }
}

///|
test "the title and body are disabled while a create is in flight" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
  let busy = { ..model, composer: { ..model.composer, busy: true, }, }
  let html = render_composer(busy)
  assert_true(html.contains("disabled"))
  assert_true(html.contains("aria-required=\"true\""))
}

///|
test "the composer is a center pane on mobile" {
  let (model, _) = update(composer_model(), SetView(NewTask), no_emit())
  assert_true(model.mobile_center_open())
  // The stylesheet hides the center pane below 860px unless the workbench says
  // which one is open.
  let html = main_view(model, no_emit()).render_to_string()
  assert_true(html.contains("workbench mobile-center-open"))
  // Only the queue keeps the sidebar on a phone, as main's `mobileLayer` says.
  let (queue, _) = update(model, SetView(Queue), no_emit())
  assert_false(queue.mobile_center_open())
  let (projects, _) = update(queue, SetView(Projects), no_emit())
  assert_true(projects.mobile_center_open())
  let html = main_view(projects, no_emit()).render_to_string()
  assert_true(html.contains("workbench mobile-center-open"))
}

///|
test "the mobile back bar and Cancel return to the queue, not the old task" {
  let emit = no_emit()
  // Open a task, then the composer, then cancel.
  let (model, _) = update(memory_model(), UrlChanged("/tasks/GILIR-1"), emit)
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "body", 10L))),
    emit,
  )
  let (model, _) = update(model, UrlChanged("/tasks/new"), emit)
  let (model, _) = update(model, UrlChanged("/"), emit)
  // Main's `goToQueue` clears the selection, so the previous task does not come
  // back behind the queue.
  assert_eq(model.selected(), None)
  assert_true(model.detail is None)
  assert_false(model.mobile_center_open())
}
