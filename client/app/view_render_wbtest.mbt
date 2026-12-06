///|
/// The not-found pages and route-driven links, from main's `NotFoundPage` and
/// `TaskPage`/`QueuePage`/`Header`.
fn render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
/// Move the model to a route without touching the network.
fn at(model : Model, path : String) -> Model {
  update(model, UrlChanged(path), no_emit()).0
}

///|
/// Mark a task missing the way a `not_found` reply does.
fn missing(model : Model, key : String) -> Model {
  model.forget_task(key) |> at("/tasks/\{key}")
}

///|
test "an unknown task shows the not-found page with the id" {
  let html = render(missing(initial(), "GILIR-9"))
  assert_true(html.contains("Task not found"))
  assert_true(html.contains("GILIR-9 does not exist or was deleted."))
  assert_true(html.contains("Back to queue"))
  assert_true(html.contains("mobile-back-bar"))
  assert_true(html.contains("aria-label=\"Task not found\""))
}

///|
test "an unknown address shows the page not found view" {
  let html = render(at(initial(), "/nope"))
  assert_true(html.contains("Page not found"))
  assert_true(html.contains("That address is not part of the Gilir dashboard."))
  assert_true(html.contains("aria-label=\"Page not found\""))
}

///|
test "task rows and the queue CTA are real links" {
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
  let (model, _) = update(initial(), TasksLoaded([task]), no_emit())
  let html = render(model)
  assert_true(html.contains("href=\"/projects\""))
  assert_true(html.contains("href=\"/tasks/GILIR-1\""))
  assert_true(html.contains("href=\"/tasks/new\""))
}

///|
test "the projects footer link is active and links back to the queue" {
  let html = render(at(initial(), "/projects"))
  assert_true(html.contains("panel-foot-link active"))
  // An active footer points back at the queue.
  assert_true(html.contains("href=\"/\""))
}

///|
test "opening a task while Projects is shown renders the task view" {
  let (model, _) = update(initial(), UrlChanged("/projects"), no_emit())
  let projects_html = render(model)
  assert_true(projects_html.contains("Manage projects and their linked repositories"))
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  let task_html = render(model)
  assert_false(task_html.contains("Manage projects and their linked repositories"))
  assert_true(task_html.contains("Loading task…"))
  // On mobile the center pane becomes the destination once a task is open.
  assert_true(task_html.contains("mobile-center-open"))
}

///|
test "the header CTA follows the repository state" {
  let header_of = fn(model : Model) -> String {
    view_header(model, no_emit()).render_to_string()
  }
  let no_repos = header_of(initial())
  assert_true(no_repos.contains("href=\"/projects/repos/new\""))
  assert_true(no_repos.contains("Add repository"))
  let repo : @domain.Repo = {
    id: 1L,
    path: "/tmp/opencode/repo",
    project_ids: [],
  }
  let (model, _) = update(initial(), ReposLoaded([repo]), no_emit())
  let with_repo = header_of(model)
  assert_true(with_repo.contains("href=\"/tasks/new\""))
  assert_true(with_repo.contains("New task"))
}

///|
test "the new-task Write toggle cannot submit the form" {
  let (model, _) = update(initial(), UrlChanged("/tasks/new"), no_emit())
  let html = render(model)
  // Create is the only submit button; the Write toggle is an inert button.
  assert_true(html.contains("type=\"submit\""))
  let write = match html.find("Write") {
    Some(index) => index
    None => fail("expected a Write toggle")
  }
  let before = html[:write]
  let last_button = match before.rev_find("<button") {
    Some(index) => index
    None => fail("expected a button before Write")
  }
  // The opening tag up to its ">" must carry type="button".
  let tag_end = match before[last_button:].find(">") {
    Some(index) => last_button + index
    None => fail("unterminated button tag")
  }
  let button_tag = before[last_button:tag_end]
  assert_true(button_tag.contains("type=\"button\""))
}
