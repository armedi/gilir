///|
/// The queue sidebar's filters, loading/error/empty states, groups and rows, as
/// the dashboard renders them. These are the observable outcomes of main's
/// `Filters.jsx`, `TaskListPanel.jsx`, `TaskList.jsx` and `QueuePage.jsx`.
fn queue_html(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
fn with_repos(model : Model, repos : Array[Repo]) -> Model {
  update(model, ReposLoaded(repos), no_emit()).0
}

///|
fn with_projects(model : Model, projects : Array[Project]) -> Model {
  update(model, ProjectsLoaded(projects), no_emit()).0
}

///|
fn with_tasks(model : Model, rows : Array[QueueTask]) -> Model {
  update(model, TasksLoaded(model.filters, rows), no_emit()).0
}

///|
fn served_model(
  rows : Array[QueueTask],
  repos : Array[Repo],
  projects : Array[Project],
) -> Model {
  initial() |> with_projects(projects) |> with_repos(repos) |> with_tasks(rows)
}

///|
fn alpha_repo() -> Repo {
  { id: 1L, path: "/srv/alpha", project_ids: [1L] }
}

///|
fn beta_repo() -> Repo {
  { id: 2L, path: "/srv/beta", project_ids: [2L] }
}

///|
fn alpha_project() -> Project {
  { id: 1L, name: "alpha" }
}

///|
fn beta_project() -> Project {
  { id: 2L, name: "beta" }
}

///|
/// The opening tag of the first `<select>` carrying `marker`, so an assertion
/// talks about the control rather than any attribute elsewhere in the document.
///|
/// The opening tag of the element carrying `marker`, so an assertion reads that
/// element's own attributes rather than any `aria-expanded` in the document.
fn tag_for(html : String, marker : String) -> String {
  let index = match html.find(marker) {
    Some(index) => index
    None => abort("expected " + marker)
  }
  let open = match html[:index].rev_find("<") {
    Some(index) => index
    None => abort("expected a tag before " + marker)
  }
  let end = match html[open:].find(">") {
    Some(index) => open + index
    None => abort("unterminated tag for " + marker)
  }
  html[open:end].to_owned()
}

///|
fn select_tag(html : String, id : String) -> String {
  let marker = "id=\"" + id + "\""
  let index = match html.find(marker) {
    Some(index) => index
    None => abort("expected a select with " + marker)
  }
  let start = match html[:index].rev_find("<select") {
    Some(index) => index
    None => abort("expected a select before " + marker)
  }
  let end = match html[start:].find("</select>") {
    Some(index) => start + index
    None => abort("unterminated select tag")
  }
  html[start:end].to_owned()
}

///|
test "the queue filter region carries its accessible name and sr-only labels" {
  let html = queue_html(initial())
  assert_true(html.contains("aria-label=\"Queue filters\""))
  for (label, id) in [
    ("Project", "queue-filter-project"),
    ("Status", "queue-filter-status"),
  ] {
    assert_true(html.contains("for=\"" + id + "\""))
    assert_true(html.contains(">" + label + "</label>"))
  }
  // The project and status selects bind to their current value.
  assert_eq(select_tag(html, "queue-filter-project").contains("value=\"\""), true)
}

///|
test "the project and status selects list main's options in main's order" {
  let model = served_model([], [alpha_repo()], [alpha_project(), beta_project()])
  let html = queue_html(model)
  let project = select_tag(html, "queue-filter-project")
  assert_true(project.contains("value=\"1\""))
  assert_true(project.contains("value=\"2\""))
  // Status follows TASK_GROUPS: In review first, Done last.
  let review = match html.find(">In review</option>") {
    Some(index) => index
    None => fail("expected an In review option")
  }
  let done = match html.find(">Done</option>") {
    Some(index) => index
    None => fail("expected a Done option")
  }
  assert_true(review < done)
}

///|
test "More filters opens the extra panel and counts repo and priority only" {
  let model = served_model([], [alpha_repo()], [alpha_project()])
  let (model, _) = update(model, SetFilter(Priority, "high"), no_emit())
  let html = queue_html(model)
  // A set priority opens the panel even before the toggle was pressed.
  assert_true(html.contains("extra-filters"))
  assert_true(html.contains("More filters (1 active)"))
  assert_true(html.contains("class=\"filter-icon-btn active\""))
  assert_true(html.contains("class=\"filter-count\""))
  // Repository and Priority get their sr-only labels too.
  assert_true(html.contains("for=\"queue-filter-repo\""))
  assert_true(html.contains("for=\"queue-filter-priority\""))
  // Reset appears because a filter is set.
  assert_true(html.contains(">Reset</button>"))
}

///|
test "with no filters the extra panel is closed until toggled" {
  let model = served_model([], [alpha_repo()], [alpha_project()])
  let html = queue_html(model)
  assert_false(html.contains("extra-filters"))
  assert_true(html.contains("More filters\""))
  assert_false(html.contains("Reset</button>"))
  let (model, _) = update(model, ToggleMoreFilters, no_emit())
  let opened = queue_html(model)
  assert_true(opened.contains("extra-filters"))
  // The panel is open but nothing is filtered, so no count and no Reset.
  assert_false(opened.contains("filter-count"))
  assert_false(opened.contains("Reset</button>"))
}

///|
test "Reset clears every filter" {
  let model = served_model([], [alpha_repo()], [alpha_project()])
  let (model, _) = update(model, SetFilter(Project, "1"), no_emit())
  let (model, _) = update(model, SetFilter(Priority, "low"), no_emit())
  assert_true(model.filters.has_filters())
  let (model, _) = update(model, ClearFilters, no_emit())
  assert_false(model.filters.has_filters())
  assert_eq(model.filters, empty_filters())
}

///|
test "a project change scopes the repository list to its linked repos" {
  let model =
    served_model([], [alpha_repo(), beta_repo()], [alpha_project(), beta_project()])
  let (model, _) = update(model, SetFilter(Project, "1"), no_emit())
  let (model, _) = update(model, ToggleMoreFilters, no_emit())
  let html = queue_html(model)
  let repo = select_tag(html, "queue-filter-repo")
  // A selected project yields a flat list: no optgroups, only its own repos.
  assert_false(html.contains("<optgroup"))
  assert_true(repo.contains("value=\"1\""))
  assert_false(repo.contains("value=\"2\""))
}

///|
test "with no project the repository filter groups repos by project" {
  let model =
    served_model([], [alpha_repo(), beta_repo()], [alpha_project(), beta_project()])
  let (model, _) = update(model, ToggleMoreFilters, no_emit())
  let html = queue_html(model)
  assert_true(html.contains("<optgroup label=\"alpha\""))
  assert_true(html.contains("<optgroup label=\"beta\""))
  assert_true(html.contains("title=\"/srv/alpha\""))
}

///|
test "a project with no linked repos disables the repository select" {
  let model = served_model([], [], [alpha_project()])
  let (model, _) = update(model, SetFilter(Project, "1"), no_emit())
  // No repo filter is set, so only the toggle opens the panel.
  let (model, _) = update(model, ToggleMoreFilters, no_emit())
  let html = queue_html(model)
  let repo = select_tag(html, "queue-filter-repo")
  assert_true(repo.contains("disabled"))
  assert_true(repo.contains("title=\"No repositories match this project\""))
}

///|
test "a filter change reloads and clears rows, then a reply fills them" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, cmd) = update(model, SetFilter(Status, "todo"), no_emit())
  assert_eq(model.tasks.length(), 0)
  assert_true(model.tasks_loading)
  assert_true(model.tasks_query == model.filters)
  assert_false(@debug.to_string(cmd) == "[]")
  let (model, _) = update(model, TasksLoaded(model.filters, [
    queue_task(2, "todo", "medium", 2L),
  ]), no_emit())
  assert_eq(model.tasks.length(), 1)
  assert_false(model.tasks_loading)
}

///|
test "a reply for a stale query is dropped" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let stale = model.filters
  let (model, _) = update(model, SetFilter(Status, "done"), no_emit())
  // The old query's reply lands after the filter changed.
  let (model, _) = update(model, TasksLoaded(stale, [
    queue_task(9, "todo", "medium", 9L),
  ]), no_emit())
  assert_eq(model.tasks.length(), 0)
  assert_eq(model.tasks_query, model.filters)
}

///|
test "a task-list failure shows the queue banner and leaves the header error alone" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, _) = update(model, TasksFailed(model.filters, "Cannot reach the Gilir API."), no_emit())
  assert_eq(model.tasks_error, Some("Cannot reach the Gilir API."))
  assert_eq(model.error, "")
  assert_false(model.tasks_loading)
  let html = queue_html(model)
  // Rows exist, so the banner says updates are paused and offers Retry.
  assert_true(html.contains("Live updates paused. Cannot reach the Gilir API."))
  assert_true(html.contains(">Retry</button>"))
  // An empty list words it as a load failure instead.
  let (model, _) = update(initial(), TasksFailed(empty_filters(), "offline"), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("Could not load tasks. offline"))
}

///|
test "the empty states distinguish no repos, no filters and no matches" {
  // No repositories: the queue asks for one.
  let (model, _) = update(initial(), TasksLoaded(empty_filters(), []), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("No repositories connected"))
  assert_true(html.contains("Connect a local Git repository to start queuing work."))
  assert_true(html.contains("href=\"/projects/repos/new\""))
  // Repositories, no filters, nothing queued.
  let model = served_model([], [alpha_repo()], [alpha_project()])
  let html = queue_html(model)
  assert_true(html.contains("Queue is clear"))
  assert_true(html.contains("href=\"/tasks/new\""))
  // Repositories and filters, but nothing matches.
  let (model, _) = update(model, SetFilter(Status, "done"), no_emit())
  let (model, _) = update(model, TasksLoaded(model.filters, []), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("No matching tasks"))
  assert_true(html.contains("Widen your active filters to see other tasks in the queue."))
  assert_true(html.contains(">Clear filters</button>"))
  // The center pane switches to its filtered-empty copy too.
  assert_true(html.contains("Adjust or reset your filters in the queue panel to inspect other tasks."))
  assert_false(html.contains("Task queue"))
}

///|
test "loading shows a status only before the first rows arrive" {
  let model = with_repos(with_projects(initial(), [alpha_project()]), [alpha_repo()])
  // The initial paint is loading with no rows.
  let html = queue_html(model)
  assert_true(html.contains("Loading tasks…"))
  assert_true(html.contains("aria-busy=\"true\""))
  // Once rows arrive the loader is gone.
  let model = with_tasks(model, [queue_task(1, "todo", "medium", 1L)])
  let html = queue_html(model)
  assert_false(html.contains("Loading tasks…"))
  assert_true(html.contains("aria-busy=\"false\""))
}

///|
test "the tasks panel is addressable as #tasks" {
  let html = queue_html(initial())
  assert_true(html.contains("id=\"tasks\""))
  assert_true(html.contains("aria-labelledby=\"tasks-title\""))
}

///|
test "Done is collapsed by default and expands under the Done filter" {
  let rows = [
    queue_task(1, "todo", "medium", 1L),
    queue_task(2, "done", "medium", 1L),
  ]
  let model = served_model(rows, [alpha_repo()], [alpha_project()])
  let html = queue_html(model)
  let done_toggle = tag_for(html, "id=\"task-group-done-heading\"")
  assert_true(done_toggle.contains("aria-expanded=\"false\""))
  assert_true(done_toggle.contains("aria-controls=\"task-group-done-panel\""))
  let todo_toggle = tag_for(html, "id=\"task-group-todo-heading\"")
  assert_true(todo_toggle.contains("aria-expanded=\"true\""))
  assert_true(html.contains("id=\"task-group-done-panel\""))
  assert_true(html.contains("aria-controls=\"task-group-done-panel\""))
  assert_true(html.contains("aria-labelledby=\"task-group-done-heading\""))
  // The Done panel is hidden; the Todo panel is not.
  assert_true(html.contains("task-group-done-panel\" hidden"))
  assert_false(html.contains("task-group-todo-panel\" hidden"))
  // Filtering to Done expands it.
  let (model, _) = update(model, SetFilter(Status, "done"), no_emit())
  let (model, _) = update(model, TasksLoaded(model.filters, [queue_task(2, "done", "medium", 1L)]), no_emit())
  let html = queue_html(model)
  assert_false(html.contains("task-group-done-panel\" hidden"))
}

///|
test "a group toggles open and closed and the chevron follows" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, _) = update(model, ToggleGroup("todo"), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("task-group-todo-panel\" hidden"))
  let todo_toggle = tag_for(html, "id=\"task-group-todo-heading\"")
  assert_true(todo_toggle.contains("aria-expanded=\"false\""))
  assert_true(html.contains("task-group-chevron collapsed"))
  let (model, _) = update(model, ToggleGroup("todo"), no_emit())
  let html = queue_html(model)
  assert_false(html.contains("task-group-todo-panel\" hidden"))
  assert_true(html.contains("task-group-chevron"))
}

///|
test "rows are grouped in urgency order with their sorted members" {
  let rows = [
    queue_task(1, "todo", "low", 10L),
    queue_task(2, "todo", "urgent", 10L),
    queue_task(3, "in-review", "medium", 10L),
  ]
  let model = served_model(rows, [alpha_repo()], [alpha_project()])
  let html = queue_html(model)
  let review = match html.find("task-group-in-review-heading") {
    Some(index) => index
    None => fail("expected an In review group")
  }
  let todo = match html.find("task-group-todo-heading") {
    Some(index) => index
    None => fail("expected a Todo group")
  }
  assert_true(review < todo)
  // Inside Todo, urgent (GILIR-2) precedes low (GILIR-1).
  let urgent = match html.find("GILIR-2</span>") {
    Some(index) => index
    None => fail("expected GILIR-2")
  }
  let low = match html.find("GILIR-1</span>") {
    Some(index) => index
    None => fail("expected GILIR-1")
  }
  assert_true(urgent < low)
}

///|
test "a row shows the repo only when it differs from the project name" {
  // The alpha repo and alpha project share a name, so only the project shows.
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let html = queue_html(model)
  let row_start = match html.find("class=\"task-row") {
    Some(index) => index
    None => abort("expected a task row")
  }
  let row = html[row_start:]
  let row_end = match row.find("</li>") {
    Some(index) => index
    None => fail("unterminated row")
  }
  let row = row[:row_end]
  assert_true(row.contains(">alpha</span>"))
  // No separator and no second "alpha" from the repo.
  assert_false(row.contains("task-repo-mono"))
}

///|
test "a row shows the repo when its name differs from the project name" {
  let repos : Array[Repo] = [{ id: 1L, path: "/srv/other", project_ids: [1L] }]
  let model = served_model([queue_task(1, "todo", "medium", 1L)], repos, [
    alpha_project(),
  ])
  let html = queue_html(model)
  let row_start = match html.find("class=\"task-row") {
    Some(index) => index
    None => abort("expected a task row")
  }
  let row = html[row_start:]
  assert_true(row.contains("task-repo-mono"))
  assert_true(row.contains(">other</span>"))
  assert_true(row.contains("aria-hidden=\"true\">/</span>"))
}

///|
test "an unknown priority renders a neutral mark instead of dropping the row" {
  let model = served_model([queue_task(1, "todo", "critical", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let html = queue_html(model)
  assert_true(html.contains("priority-mark priority-neutral"))
  assert_true(html.contains("Priority: Critical"))
  assert_true(html.contains("GILIR-1"))
}

///|
test "a missing timestamp renders a dash without a datetime attribute" {
  let model = served_model([queue_task(1, "todo", "medium", 0L)], [alpha_repo()], [
    alpha_project(),
  ])
  let html = queue_html(model)
  let time_start = match html.find("<time") {
    Some(index) => index
    None => abort("expected a task time")
  }
  let time_tag = html[time_start:][:match html[time_start:].find(">") {
    Some(index) => index
    None => abort("unterminated time tag")
  }]
  assert_false(time_tag.contains("datetime="))
  assert_true(time_tag.contains("title=\"Unknown time\""))
  assert_true(html.contains(">-</time>"))
}

///|
test "rows with duplicate or empty ids still render separately" {
  let first = queue_task(1, "todo", "medium", 1L)
  let duplicate = { ..first, title: "Second" }
  let model = served_model([first, duplicate], [alpha_repo()], [alpha_project()])
  let html = queue_html(model)
  // Two rows, not one merged entry.
  assert_true(html.contains("First"))
  assert_true(html.contains("Second"))
}

///|
test "loaded rows are sorted for display" {
  // Deliberately unsorted: low before urgent.
  let rows = [
    queue_task(1, "todo", "low", 10L),
    queue_task(2, "todo", "urgent", 10L),
  ]
  let (model, _) = update(initial(), TasksLoaded(empty_filters(), rows), no_emit())
  assert_eq(queue_task_ids(model.tasks), ["GILIR-2", "GILIR-1"])
}

///|
test "a project change clears the repository filter" {
  let model =
    served_model([], [alpha_repo(), beta_repo()], [alpha_project(), beta_project()])
  let (model, _) = update(model, SetFilter(Repo, "1"), no_emit())
  assert_eq(model.filters.repo, "1")
  let (model, _) = update(model, SetFilter(Project, "2"), no_emit())
  assert_eq(model.filters.project, "2")
  assert_eq(model.filters.repo, "")
}

///|
test "a refresh with the same query keeps the rows on screen" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, _) = update(model, Refresh, no_emit())
  assert_eq(model.tasks.length(), 1)
  assert_false(model.tasks_loading)
}

///|
test "a query change drops every collapse override" {
  let model = served_model([
    queue_task(1, "done", "medium", 1L),
    queue_task(2, "todo", "medium", 1L),
  ], [alpha_repo()], [alpha_project()])
  // Expand Done and collapse Todo manually.
  let (model, _) = update(model, ToggleGroup("done"), no_emit())
  let (model, _) = update(model, ToggleGroup("todo"), no_emit())
  assert_eq(model.collapsed.get("done"), Some(false))
  assert_eq(model.collapsed.get("todo"), Some(true))
  // main's `TaskList` owns the overrides and unmounts when the query changes,
  // so both reset: Done collapses again and Todo reopens.
  let (model, _) = update(model, SetFilter(Status, "done"), no_emit())
  assert_eq(model.collapsed.length(), 0)
  assert_true(group_collapsed(model.collapsed, "done", "done") == false)
}

///|
test "the selected row is marked as the current page" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("aria-current=\"page\""))
  // A row that is not selected has no aria-current.
  let (model, _) = update(model, UrlChanged("/"), no_emit())
  let html = queue_html(model)
  assert_false(html.contains("aria-current=\"page\""))
}

///|
test "a same-query refresh keeps a manual Done collapse" {
  let model = served_model([queue_task(1, "done", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, _) = update(model, SetFilter(Status, "done"), no_emit())
  // The auto-expand dropped any earlier override; a manual collapse now holds.
  let (model, _) = update(model, ToggleGroup("done"), no_emit())
  assert_eq(model.collapsed.get("done"), Some(true))
  let (model, _) = update(model, TasksLoaded(model.filters, [queue_task(1, "done", "medium", 1L)]), no_emit())
  assert_eq(model.collapsed.get("done"), Some(true))
}

///|
test "retrying a failed list keeps the rows and the loader state" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, _) = update(model, TasksFailed(model.filters, "offline"), no_emit())
  let (model, cmd) = update(model, TasksRetry, no_emit())
  assert_eq(model.tasks_error, None)
  assert_eq(model.tasks.length(), 1)
  assert_false(model.tasks_loading)
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
test "sections keep their identity when a new earlier group appears" {
  // A refresh that adds the first In review row must not reorder into the
  // existing Todo section: the sections are keyed by status.
  let todo_only = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let todo_html = queue_html(todo_only)
  assert_false(todo_html.contains("task-group-in-review"))
  let both = with_tasks(todo_only, [
    queue_task(2, "in-review", "medium", 2L),
    queue_task(1, "todo", "medium", 1L),
  ])
  let both_html = queue_html(both)
  // Both sections are present, each with its own rows under its own heading.
  assert_true(both_html.contains("task-group-in-review-heading"))
  assert_true(both_html.contains("task-group-todo-heading"))
  let review_row = match both_html.find("GILIR-2") {
    Some(index) => index
    None => abort("expected the review row")
  }
  let todo_heading = match both_html.find("task-group-todo-heading") {
    Some(index) => index
    None => abort("expected the todo heading")
  }
  assert_true(review_row < todo_heading)
}

///|
test "todo rows say whether they can be picked up" {
  let ready = queue_task(1, "todo", "medium", 1L)
  let waits = {
    ..queue_task(2, "todo", "medium", 1L),
    blocked_by: ["GILIR-1", "GILIR-3"],
  }
  let html = queue_html(served_model([ready, waits], [alpha_repo()], [alpha_project()]))
  assert_true(html.contains("class=\"substate-inline tone-ready\">Ready<"))
  assert_true(html.contains(">Waits on GILIR-1 +1<"))
  assert_true(html.contains("title=\"GILIR-1, GILIR-3\""))
}
