///|
/// The header and shell behave like main's: notices, banners, panels and the
/// mobile layer. Each test drives the
/// pure `update` and reads the rendered HTML, so it asserts observable output.
fn shell_render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
fn apply(model : Model, msg : Msg) -> Model {
  update(model, msg, no_emit()).0
}

///|
fn shell_at(model : Model, path : String) -> Model {
  apply(model, UrlChanged(path))
}

///|
/// Find the start tag carrying `needle`.
fn shell_tag(html : String, needle : String) -> String {
  let at = match html.find(needle) {
    Some(value) => value
    None => return ""
  }
  let mut start = at
  while start > 0 {
    if html.get_char(start - 1).unwrap() == '<' {
      break
    }
    start = start - 1
  }
  let end = match html[start:].find(">") {
    Some(value) => value
    None => return html[start:].to_owned()
  }
  html[start:start + end + 1].to_owned()
}

///|
/// A notice renders in the header with main's live region and dot, and only the
/// current sequence expires it.
test "notices render and expire only when current" {
  let shown = apply(initial(), Notify("Task updated"))
  assert_eq(shown.notice, "Task updated")
  let html = shell_render(shown)
  let notice = shell_tag(html, "header-notice")
  assert_true(notice.contains("role=\"status\""))
  assert_true(notice.contains("aria-live=\"polite\""))
  assert_true(html.contains("header-notice-dot"))
  assert_true(html.contains(">Task updated<"))

  // A stale expiry leaves the latest notice alone.
  let second = apply(shown, Notify("Task created"))
  assert_eq(second.notice_seq, shown.notice_seq + 1)
  let stale = apply(second, NoticeExpired(shown.notice_seq))
  assert_eq(stale.notice, "Task created")
  let cleared = apply(second, NoticeExpired(second.notice_seq))
  assert_eq(cleared.notice, "")
  // An empty notice is ignored.
  assert_eq(apply(initial(), Notify("")).notice, "")
}

///|
/// The global error string no longer renders in the header; it stays on the
/// surfaces that own it. The new-task form owns a composer-local error
/// (`composer.error`), which is where a create failure lands, so the form shows
/// `boom` while the header does not.
test "action errors do not render as a header notice" {
  let failed = apply(initial(), Failed("boom"))
  assert_false(shell_render(failed).contains("boom"))
  // The composer's own error is what the form renders (GILIR-29); a global
  // failure writes the header's `error` only. The form only mounts once a
  // repository exists, as main's `NewTaskPage` does.
  let with_repo = apply(
    initial(),
    ReposLoaded([{ id: 1L, path: "/srv/alpha", project_ids: [] }]),
  )
  let form_failed = apply(with_repo, CreateFailed("boom"))
  assert_true(
    new_task_pane(form_failed, no_emit()).render_to_string().contains("boom"),
  )
}

///|
/// Completed actions show main's notice strings.
test "actions report their notice" {
  assert_eq(
    apply(initial(), ActionSucceeded("Task approved")).notice,
    "Task approved",
  )
  assert_eq(apply(initial(), Created(Some("GILIR-1"))).notice, "Task created")
  // BodySaved only applies for the loaded task and matching generation.
  let opened = at(initial(), "/tasks/GILIR-1")
  let detail : @domain.TaskDetail = {
    task: {
      id: @domain.TaskId::new(1).unwrap(),
      project_id: 1L,
      repo_id: 1L,
      title: "t",
      body: "old",
      status: @domain.Todo,
      status_detail: "",
      status_since: 0L,
      priority: @domain.Medium,
      worktree: None,
      created_at: 0L,
      updated_at: 0L,
    },
    blockers: [],
    sessions: [],
    repo_path: "/srv/gilir",
    activity: [],
    comments: [],
  }
  let shown = apply(opened, DetailLoaded(opened.detail_seq, detail))
  let generation = shown.body_editor.generation
  let body = apply(
    shown,
    BodySaved(generation, @domain.TaskId::new(1).unwrap(), "x", {
      id: @domain.TaskId::new(1).unwrap(),
      project_id: 1L,
      repo_id: 1L,
      title: "t",
      body: "x",
      status: @domain.Todo,
      status_detail: "",
      status_since: 0L,
      priority: @domain.Medium,
      worktree: None,
      created_at: 0L,
      updated_at: 1L,
    }),
  )
  assert_eq(body.notice, "Body updated")
}

// ---------------------------------------------------------------------------
// Banners
// ---------------------------------------------------------------------------

///|
/// The project and repo lists own their refresh banners; a successful load
/// clears them. A task failure never becomes a header or detail error.
test "list refresh failures show their own banners" {
  let projects = apply(
    initial(),
    ProjectsFailed({ code: "timeout", message: "timeout", status: 0 }),
  )
  let html = shell_render(projects)
  // The banner is a warning-alert div; the span follows it.
  assert_true(html.contains("class=\"banner warning\""))
  assert_true(html.contains("<div role=\"alert\" class=\"banner warning\">"))
  assert_true(html.contains("Project list refresh failed. timeout"))
  assert_eq(apply(projects, ProjectsLoaded([])).projects_error, None)

  let repos = apply(
    initial(),
    ReposFailed({ code: "network_error", message: "nope", status: 0 }),
  )
  assert_true(
    shell_render(repos).contains("Repository list refresh failed. nope"),
  )
  assert_eq(apply(repos, ReposLoaded([])).repos_error, None)

  let tasks = apply(initial(), TasksFailed(initial().filters, "slow"))
  assert_eq(tasks.tasks_error, Some("slow"))
  assert_eq(tasks.error, "")
}

///|
/// The left toggle reflects and flips the queue panel; the inspector toggle
/// only exists on a task page and flips the inspector.
test "panel toggles show, hide and reflect their panels" {
  let queue = shell_render(initial())
  let toggle = shell_tag(queue, "Hide queue panel")
  assert_true(toggle.contains("panel-icon-btn desktop-panel-toggle active"))
  assert_true(toggle.contains("aria-pressed=\"true\""))
  assert_true(queue.contains("class=\"queue-panel\""))

  let hidden = shell_render(apply(initial(), ToggleLeftPanel))
  assert_false(hidden.contains("class=\"queue-panel\""))
  assert_false(hidden.contains("aria-label=\"Resize queue panel\""))
  assert_true(
    shell_tag(hidden, "Show queue panel").contains("aria-pressed=\"false\""),
  )

  // No task page, no inspector toggle.
  assert_false(queue.contains("inspector-panel"))
  assert_false(queue.contains("Hide inspector panel"))

  let task = shell_at(initial(), "/tasks/GILIR-1")
  let task_html = shell_render(task)
  assert_true(
    shell_tag(task_html, "Hide inspector panel").contains(
      "aria-pressed=\"true\"",
    ),
  )
  assert_true(task_html.contains("class=\"inspector-panel\""))

  let closed = shell_render(apply(task, ToggleRightPanel))
  assert_false(closed.contains("class=\"inspector-panel\""))
  assert_true(
    shell_tag(closed, "Show inspector panel").contains("aria-pressed=\"false\""),
  )
}

///|
/// The panels render main's default widths and a role=separator resizer on each
/// side; dragging adds the `dragging` class until release.
test "panels render their widths and resizer separators" {
  let queue = shell_render(initial())
  assert_true(
    shell_tag(queue, "class=\"queue-panel\"").contains("style=\"width:312px\""),
  )
  let resizer = shell_tag(queue, "Resize queue panel")
  assert_true(resizer.contains("role=\"separator\""))
  assert_true(resizer.contains("aria-orientation=\"vertical\""))

  let task_html = shell_render(shell_at(initial(), "/tasks/GILIR-1"))
  assert_true(
    shell_tag(task_html, "class=\"inspector-panel\"").contains(
      "style=\"width:300px\"",
    ),
  )
  assert_true(
    shell_tag(task_html, "Resize inspector panel").contains(
      "role=\"separator\"",
    ),
  )

  let dragging = apply(initial(), ResizeStarted(QueueSide, 10.0))
  assert_true(dragging.dragging == Some(QueueSide))
  assert_true(
    shell_tag(shell_render(dragging), "Resize queue panel").contains("dragging"),
  )
  let released = apply(dragging, ResizeEnded(QueueSide, 400))
  assert_eq(released.left_width, 400)
  assert_true(released.dragging is None)
}

///|
/// A released width is clamped to each side's range.
test "released panel widths clamp to their ranges" {
  assert_eq(apply(initial(), ResizeEnded(QueueSide, 999)).left_width, 460)
  assert_eq(apply(initial(), ResizeEnded(QueueSide, 1)).left_width, 250)
  assert_eq(apply(initial(), ResizeEnded(InspectorSide, 999)).right_width, 420)
  assert_eq(apply(initial(), ResizeEnded(InspectorSide, 1)).right_width, 250)
}

///|
/// A stored width is used only when it is a number inside the range.
test "stored widths parse like main's readStoredNumber" {
  assert_eq(parse_width("300", 312, LEFT_MIN, LEFT_MAX), 300)
  assert_eq(parse_width(" 300 ", 312, LEFT_MIN, LEFT_MAX), 300)
  assert_eq(parse_width("300.6", 312, LEFT_MIN, LEFT_MAX), 301)
  assert_eq(parse_width("460", 312, LEFT_MIN, LEFT_MAX), 460)
  assert_eq(parse_width("249", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("461", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("abc", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("", 312, LEFT_MIN, LEFT_MAX), 312)
}

// ---------------------------------------------------------------------------
// Mobile
// ---------------------------------------------------------------------------

///|
/// The workbench class follows the route and the inspector overlay, and returning
/// to a task resets the overlay main would have left open.
test "the mobile layer follows the route and resets on navigation" {
  assert_true(
    shell_tag(shell_render(initial()), "workbench").contains(
      "class=\"workbench\"",
    ),
  )

  let task = shell_at(initial(), "/tasks/GILIR-1")
  assert_true(shell_render(task).contains("workbench mobile-center-open"))

  let opened = apply(task, OpenMobileInspector)
  assert_true(shell_render(opened).contains("workbench mobile-inspector-open"))

  let closed = apply(opened, CloseMobileInspector)
  assert_true(shell_render(closed).contains("workbench mobile-center-open"))

  // A -> B -> A does not reopen the overlay.
  let other = at(opened, "/tasks/GILIR-2")
  assert_true(other.mobile_inspector_for is None)
  let back = at(other, "/tasks/GILIR-1")
  assert_true(shell_render(back).contains("workbench mobile-center-open"))

  // The queue is its own layer; the composer, projects and a 404 show the center.
  assert_true(
    shell_tag(shell_render(initial()), "workbench").contains(
      "class=\"workbench\"",
    ),
  )
  for path in ["/tasks/new", "/projects", "/nope"] {
    assert_true(
      shell_render(shell_at(initial(), path)).contains(
        "workbench mobile-center-open",
      ),
    )
  }
}

///|
/// Every phone view has a back bar: the task stream, the inspector, the composer
/// and the management screen.
test "every phone view has its back bar" {
  let task_html = shell_render(shell_at(initial(), "/tasks/GILIR-1"))
  assert_true(task_html.contains("mobile-back-bar"))
  assert_true(task_html.contains(">← Queue<"))
  assert_true(task_html.contains(">Inspector<"))
  assert_true(task_html.contains(">← Back to task<"))

  let composer = shell_render(shell_at(initial(), "/tasks/new"))
  assert_true(composer.contains("mobile-back-bar"))

  let projects = shell_render(shell_at(initial(), "/projects"))
  assert_true(projects.contains(">← Back to queue<"))
}

///|
/// A phone cannot land on a hidden inspector: if the desktop inspector is
/// collapsed, or the task vanished, the layer falls back to the center instead
/// of hiding every panel.
test "the mobile inspector layer falls back when the panel cannot render" {
  let task = shell_at(initial(), "/tasks/GILIR-1")
  let opened = apply(task, OpenMobileInspector)
  assert_true(shell_render(opened).contains("workbench mobile-inspector-open"))

  // Collapsing the desktop inspector while the overlay is open must not blank
  // the workbench.
  let collapsed = apply(opened, ToggleRightPanel)
  assert_true(shell_render(collapsed).contains("workbench mobile-center-open"))

  // A task that becomes missing drops the overlay too.
  let gone = apply(
    opened,
    DetailFailed(opened.detail_seq, {
      code: "not_found",
      message: "gone",
      status: 404,
    }),
  )
  assert_true(shell_render(gone).contains("workbench mobile-center-open"))
}

///|
/// Stored widths reject non-finite numbers the way main's `Number.isFinite` does.
test "stored widths reject non-finite values" {
  assert_eq(parse_width("NaN", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("Infinity", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("inf", 312, LEFT_MIN, LEFT_MAX), 312)
}

///|
/// The Inspector button still reveals the panel after it was collapsed on
/// desktop, and closing via the header toggle drops the mobile overlay so a
/// narrow viewport does not jump back into it.
test "the mobile inspector button reopens a collapsed panel" {
  let task = shell_at(initial(), "/tasks/GILIR-1")
  let collapsed = apply(task, ToggleRightPanel)
  assert_false(collapsed.right_open)
  let opened = apply(collapsed, OpenMobileInspector)
  assert_true(opened.right_open)
  assert_true(shell_render(opened).contains("workbench mobile-inspector-open"))

  // Closing with the header toggle clears the overlay too.
  let closed = apply(opened, ToggleRightPanel)
  assert_false(closed.right_open)
  assert_true(closed.mobile_inspector_for is None)
  assert_true(shell_render(closed).contains("workbench mobile-center-open"))
}
