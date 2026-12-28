///|
/// The header and shell behave like main's: notices, banners and
/// widths. Each test drives the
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
/// The drawer renders its width and a role=separator resizer; dragging adds the
/// `dragging` class until release, and a released width is clamped and stored.
test "the drawer keeps, clamps and stores its width" {
  let model = shell_at(initial_with(DraftStore::memory()), "/tasks/GILIR-1")
  let html = shell_render(model)
  assert_true(
    shell_tag(html, "class=\"drawer\"").contains("style=\"width:560px\""),
  )
  let resizer = shell_tag(html, "Resize drawer")
  assert_true(resizer.contains("role=\"separator\""))
  assert_true(resizer.contains("aria-orientation=\"vertical\""))

  let dragging = apply(model, ResizeStarted(10.0))
  assert_true(shell_tag(shell_render(dragging), "Resize drawer").contains("dragging"))
  let released = apply(dragging, ResizeEnded(700))
  assert_eq(released.drawer_width, 700)
  assert_false(released.drawer_dragging)
  assert_eq(released.store.load_text(DRAWER_WIDTH_KEY), Some("700"))
  assert_eq(initial_with(released.store).drawer_width, 700)
  assert_eq(apply(model, ResizeEnded(9999)).drawer_width, DRAWER_MAX)
  assert_eq(apply(model, ResizeEnded(1)).drawer_width, DRAWER_MIN)
}

///|
/// A stored width is used only when it is a number inside the range.
test "stored widths parse like main's readStoredNumber" {
  assert_eq(parse_width("300", 312, 250, 460), 300)
  assert_eq(parse_width(" 300 ", 312, 250, 460), 300)
  assert_eq(parse_width("300.6", 312, 250, 460), 301)
  assert_eq(parse_width("460", 312, 250, 460), 460)
  assert_eq(parse_width("249", 312, 250, 460), 312)
  assert_eq(parse_width("461", 312, 250, 460), 312)
  assert_eq(parse_width("abc", 312, 250, 460), 312)
  assert_eq(parse_width("", 312, 250, 460), 312)
}

///|
/// Stored widths reject non-finite numbers the way main's `Number.isFinite` does.
test "stored widths reject non-finite values" {
  assert_eq(parse_width("NaN", 312, 250, 460), 312)
  assert_eq(parse_width("Infinity", 312, 250, 460), 312)
  assert_eq(parse_width("inf", 312, 250, 460), 312)
}
