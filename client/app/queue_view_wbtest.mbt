///|
/// The graph toolbar, the canvas's loading, error and empty states and its cards,
/// as the dashboard renders them.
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
test "the toolbar carries its accessible name and sr-only labels" {
  let html = queue_html(initial())
  assert_true(html.contains("aria-label=\"Graph filters\""))
  for (label, id) in [
    ("Project", "graph-filter-project"),
    ("Repository", "graph-filter-repo"),
    ("Priority", "graph-filter-priority"),
    ("Search tasks", "graph-search"),
  ] {
    assert_true(html.contains("for=\"" + id + "\""))
    assert_true(html.contains(">" + label + "</label>"))
  }
}

///|
/// The status pill whose label is `name`, from its tag to its count.
fn pill(html : String, name : String) -> String {
  for piece in html.split("<button") {
    if piece.contains("status-pill ") && piece.contains(">" + name + " <") {
      return piece.to_owned()
    }
  }
  abort("expected a pill for " + name)
}

///|
test "status pills show exact counts and toggle without a request" {
  let model = served_model(
    [
      queue_task(1, "todo", "medium", 1L),
      queue_task(2, "todo", "medium", 1L),
      queue_task(3, "done", "medium", 1L),
    ],
    [alpha_repo()],
    [alpha_project()],
  )
  let html = queue_html(model)
  assert_true(pill(html, "Todo").contains("aria-pressed=\"true\""))
  assert_true(pill(html, "Todo").contains("status-pill-count\">2<"))
  // Done is off by default, and its count still says what it would add.
  assert_true(pill(html, "Done").contains("aria-pressed=\"false\""))
  assert_true(pill(html, "Done").contains("status-pill-count\">1<"))
  assert_false(html.contains("GILIR-3"))
  let (model, _) = update(model, ToggleStatus("done"), no_emit())
  assert_false(model.tasks_pending)
  assert_true(queue_html(model).contains("GILIR-3"))
  let (model, _) = update(model, SoloStatus("done"), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("GILIR-3"))
  assert_false(html.contains("GILIR-1"))
}

///|
test "Reset filters reserves its slot next to zoom and activates on any change of view" {
  let model = served_model(
    [queue_task(1, "todo", "medium", 1L)],
    [alpha_repo()],
    [alpha_project()],
  )
  let clean_html = queue_html(model)
  // Always mounted inside `.toolbar-camera` before the zoom controls so
  // toggling a status never shifts the toolbar.
  assert_true(
    clean_html.find("toolbar-camera").unwrap() <
    clean_html.find("toolbar-reset").unwrap(),
  )
  assert_true(
    clean_html.find("toolbar-reset").unwrap() <
    clean_html.find("aria-label=\"Zoom out\"").unwrap(),
  )
  let idle_reset = tag_for(clean_html, "toolbar-reset")
  assert_true(idle_reset.contains("is-idle"))
  assert_true(idle_reset.contains("disabled"))
  assert_true(idle_reset.contains("aria-hidden=\"true\""))
  for msg in [ToggleStatus("done"), SearchChanged("first"), SetFilter(Priority, "low")] {
    let (changed, _) = update(model, msg, no_emit())
    let active_reset = tag_for(queue_html(changed), "toolbar-reset")
    assert_false(active_reset.contains("is-idle"))
    assert_false(active_reset.contains("disabled"))
    assert_false(active_reset.contains("aria-hidden"))
    let (reset, _) = update(changed, ClearFilters, no_emit())
    assert_false(reset.view_changed())
  }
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
  let html = queue_html(model)
  let repo = select_tag(html, "graph-filter-repo")
  // A selected project yields a flat list: no optgroups, only its own repos.
  assert_false(html.contains("<optgroup"))
  assert_true(repo.contains("value=\"1\""))
  assert_false(repo.contains("value=\"2\""))
}

///|
test "with no project the repository filter groups repos by project" {
  let model =
    served_model([], [alpha_repo(), beta_repo()], [alpha_project(), beta_project()])
  let html = queue_html(model)
  assert_true(html.contains("<optgroup label=\"alpha\""))
  assert_true(html.contains("<optgroup label=\"beta\""))
  assert_true(html.contains("title=\"/srv/alpha\""))
}

///|
test "a project with no linked repos disables the repository select" {
  let model = served_model([], [beta_repo()], [alpha_project(), beta_project()])
  let (model, _) = update(model, SetFilter(Project, "1"), no_emit())
  let html = queue_html(model)
  let repo = select_tag(html, "graph-filter-repo")
  assert_true(repo.contains("disabled"))
  assert_true(repo.contains("title=\"No repositories match this project\""))
}

///|
test "a filter change reloads and clears rows, then a reply fills them" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (model, cmd) = update(model, SetFilter(Priority, "high"), no_emit())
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
  let (model, _) = update(model, SetFilter(Priority, "low"), no_emit())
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
  // No repositories: the graph behind a drawer asks for one.
  let (model, _) = update(served_model([], [], []), UrlChanged("/tasks/GILIR-1"), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("No repositories connected"))
  assert_true(html.contains("href=\"/projects/repos/new\""))
  // Repositories, no filters, nothing queued.
  let model = served_model([], [alpha_repo()], [alpha_project()])
  let html = queue_html(model)
  assert_true(html.contains("Queue is clear"))
  assert_true(html.contains("href=\"/tasks/new\""))
  // Repositories and filters, but nothing matches.
  let (model, _) = update(model, SetFilter(Priority, "low"), no_emit())
  let (model, _) = update(model, TasksLoaded(model.filters, []), no_emit())
  let html = queue_html(model)
  assert_true(html.contains("No matching tasks"))
  assert_true(html.contains("Nothing passes the current filters, search and statuses."))
  assert_true(html.contains(">Reset filters</button>"))
  // Tasks that only rest in Backlog or Done are pointed at, not reset to.
  let resting = served_model(
    [queue_task(1, "done", "medium", 1L)],
    [alpha_repo()],
    [alpha_project()],
  )
  let html = queue_html(resting)
  assert_true(html.contains("Queue is clear"))
  assert_true(html.contains("Switch on Backlog or Done"))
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
  assert_true(html.contains("aria-label=\"Task graph\""))
}

///|
test "a card shows the repo only when it differs from the project name" {
  // The alpha repo and alpha project share a name, so the card leaves it out.
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let html = queue_html(model)
  let row_start = match html.find("class=\"graph-card ") {
    Some(index) => index
    None => abort("expected a card")
  }
  let row = html[row_start:]
  let row_end = match row.find("</a>") {
    Some(index) => index
    None => fail("unterminated card")
  }
  let row = row[:row_end]
  assert_false(row.contains("task-repo-mono"))
}

///|
test "a card shows the repo when its name differs from the project name" {
  let repos : Array[Repo] = [{ id: 1L, path: "/srv/other", project_ids: [1L] }]
  let model = served_model([queue_task(1, "todo", "medium", 1L)], repos, [
    alpha_project(),
  ])
  let html = queue_html(model)
  let row_start = match html.find("class=\"graph-card ") {
    Some(index) => index
    None => abort("expected a card")
  }
  let row = html[row_start:]
  assert_true(row.contains("task-repo-mono"))
  assert_true(row.contains(">other</span>"))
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
test "the open task's card is marked as the current page" {
  let model = served_model([queue_task(1, "todo", "medium", 1L)], [alpha_repo()], [
    alpha_project(),
  ])
  let (open, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  let card = tag_for(queue_html(open), "data-task-card=\"GILIR-1\"")
  assert_true(card.contains("aria-current=\"page\""))
  assert_true(card.contains("is-selected"))
  let card = tag_for(queue_html(model), "data-task-card=\"GILIR-1\"")
  assert_false(card.contains("aria-current"))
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
test "cards say what state their task is in" {
  let ready = queue_task(1, "todo", "medium", 1L)
  let waits = {
    ..queue_task(2, "todo", "medium", 1L),
    blocked_by: ["GILIR-1", "GILIR-3"],
  }
  let blocked = {
    ..queue_task(4, "blocked", "medium", 1L),
    status_detail: "Needs a key",
  }
  let html = queue_html(
    served_model([ready, waits, blocked], [alpha_repo()], [alpha_project()]),
  )
  assert_true(html.contains("card-badge tone-ready"))
  assert_true(html.contains(">Waits on GILIR-1 +1<"))
  assert_true(html.contains("title=\"GILIR-1, GILIR-3\""))
  assert_true(html.contains(">Needs a key</span>"))
}

///|
test "hovering a card lights its lineage and dims the rest" {
  let first = queue_task(1, "todo", "medium", 1L)
  let second = {
    ..queue_task(2, "todo", "medium", 1L),
    depends_on: ["GILIR-1"],
    blocked_by: ["GILIR-1"],
  }
  let other = queue_task(3, "todo", "medium", 1L)
  let model = served_model([first, second, other], [alpha_repo()], [
    alpha_project(),
  ])
  assert_false(queue_html(model).contains("is-dim"))
  let (hovered, _) = update(model, CardEntered("GILIR-2"), no_emit())
  let html = queue_html(hovered)
  assert_true(tag_for(html, "class=\"graph-world\"").contains("data-lineage=\"hover\""))
  assert_true(tag_for(html, "data-task-card=\"GILIR-1\"").contains("is-lit"))
  assert_true(tag_for(html, "data-task-card=\"GILIR-3\"").contains("is-dim"))
  // Leaving a card the pointer has already swapped for another changes nothing.
  let (still, _) = update(hovered, CardLeft("GILIR-1"), no_emit())
  assert_eq(still.hovered, Some("GILIR-2"))
  // Ending a pan or wheel gesture clears transient hover so it cannot linger.
  let (panned, _) = update(
    hovered,
    CameraMoved({ x: 20.0, y: 10.0, scale: 1.0 }),
    no_emit(),
  )
  assert_eq(panned.hovered, None)
  let (left, _) = update(hovered, CardLeft("GILIR-2"), no_emit())
  assert_false(queue_html(left).contains("is-dim"))
}

///|
fn edge_count(html : String, marker : String) -> Int {
  html.split(marker).count() - 1
}

///|
test "done tasks keep their edges, satisfy them, and stay out of auto-pull" {
  let done_first = queue_task(1, "done", "medium", 1L)
  let done_second = {
    ..queue_task(2, "done", "medium", 2L),
    depends_on: ["GILIR-1"],
  }
  let todo_third = {
    ..queue_task(3, "todo", "medium", 3L),
    depends_on: ["GILIR-2"],
  }
  let todo_fourth = {
    ..queue_task(4, "todo", "medium", 4L),
    depends_on: ["GILIR-3"],
    blocked_by: ["GILIR-3"],
  }
  let rows = [done_first, done_second, todo_third, todo_fourth]
  let model = served_model(rows, [alpha_repo()], [alpha_project()])
  // With Done off the done chain stays off the canvas: it is never auto-pulled.
  let html = queue_html(model)
  assert_false(html.contains("GILIR-1"))
  assert_false(html.contains("GILIR-2"))
  assert_eq(edge_count(html, "class=\"graph-edge is-satisfied"), 0)
  assert_eq(edge_count(html, "graph-edge-line"), 1)
  // Toggling Done on brings the chain back with its satisfied and active edges.
  let (shown, _) = update(model, ToggleStatus("done"), no_emit())
  let html = queue_html(shown)
  assert_true(html.contains("GILIR-1"))
  assert_true(html.contains("GILIR-2"))
  assert_eq(edge_count(html, "class=\"graph-edge is-satisfied"), 2)
  assert_eq(edge_count(html, "graph-edge-line"), 3)
  // Soloing Done keeps the done-to-done edge.
  let (solo, _) = update(model, SoloStatus("done"), no_emit())
  let html = queue_html(solo)
  assert_true(html.contains("GILIR-1"))
  assert_true(html.contains("GILIR-2"))
  assert_false(html.contains("GILIR-3"))
  assert_eq(edge_count(html, "class=\"graph-edge is-satisfied\""), 1)
  assert_eq(edge_count(html, "graph-edge-line"), 1)
  // Hovering the active tail lights the full lineage through both done tasks.
  let (hovered, _) = update(shown, CardEntered("GILIR-4"), no_emit())
  let html = queue_html(hovered)
  assert_eq(edge_count(html, "class=\"graph-edge is-satisfied is-lit\""), 2)
  assert_eq(edge_count(html, "class=\"graph-edge is-lit\""), 1)
  assert_true(tag_for(html, "data-task-card=\"GILIR-1\"").contains("is-lit"))
  assert_true(tag_for(html, "data-task-card=\"GILIR-2\"").contains("is-lit"))
}
