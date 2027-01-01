///|
/// The management screen's rules: the add-repository and new-project forms, the
/// repo and project rows, the first-run onboarding, and the project filter the
/// metrics button sets. Every test drives `update` directly and asserts on the
/// model or the rendered HTML, so it holds without a browser.

///|
fn manage_repo(id : Int64, path : String, project_ids : Array[Int64]) -> Repo {
  { id, path, project_ids }
}

///|
fn manage_project(id : Int64, name : String) -> Project {
  { id, name }
}

///|
///|
/// A queue row for the metric counts. The projects screen counts the
/// unfiltered `task.list`, which decodes into this lenient shape.
fn manage_task(id : Int32, project_id : Int64) -> QueueTask {
  {
    id: "GILIR-" + id.to_string(),
    project_id: Some(project_id),
    repo_id: Some(1L),
    title: "Task " + id.to_string(),
    status: "todo",
    status_detail: "",
    status_since: Some(0L),
    depends_on: [],
    blocked_by: [],
    priority: "medium",
    updated_at: Some(0L),
    worktree: None,
  }
}

///|
/// A model whose drafts live in a captured map, so a test can seed and inspect
/// exactly what the browser's `localStorage` would hold.
fn manage_model() -> Model {
  initial_with(DraftStore::memory())
}

///|
fn manage_loaded(
  model : Model,
  repos : Array[Repo],
  projects : Array[Project],
) -> Model {
  let (model, _) = update(model, ReposLoaded(repos), no_emit())
  let (model, _) = update(model, ProjectsLoaded(projects), no_emit())
  model
}

///|
fn manage_render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
fn index_of(html : String, needle : String) -> Int raise {
  match html.find(needle) {
    Some(index) => index
    None => fail("expected to find " + needle + " in the rendered page")
  }
}

///|
/// First run shows the "Connect your first repository" form instead of an empty
/// graph.
test "first run shows the onboarding form instead of the graph" {
  let (model, _) = update(manage_model(), ReposLoaded([]), no_emit())
  let (model, _) = update(
    model,
    TasksLoaded(model.filters, []),
    no_emit(),
  )
  let html = manage_render(model)
  assert_true(html.contains("Connect your first repository"))
  assert_true(
    html.contains(
      "Add a local Git repository to queue tasks for it.",
    ),
  )
  assert_true(html.contains("href=\"/projects/repos/new\""))
  assert_true(html.contains("Repository path"))
  assert_true(html.contains("Auto-create from repository name"))
  // The first-run form has nowhere to go back to, so main renders no Cancel.
  assert_false(html.contains(">Cancel<"))
  assert_false(html.contains("Queue is clear"))
  assert_false(html.contains("aria-label=\"Task graph\""))
}

///|
/// Until the repository list arrives the port cannot tell "none" from "not
/// loaded", so it must not claim the workspace is empty.
test "no onboarding before the repo list arrives" {
  let html = manage_render(manage_model())
  assert_false(html.contains("Connect your first repository"))
  assert_false(html.contains("No repositories connected"))
}

///|
test "a repo list failure is remembered and still shows a notice" {
  let (model, _) = update(
    manage_model(),
    ReposFailed({ code: "network_error", message: "Cannot reach the Gilir API.", status: 0 }),
    no_emit(),
  )
  assert_eq(model.repos_load, Failed)
  assert_true(manage_render(model).contains("Cannot reach the Gilir API."))
}

///|
test "one repository restores the graph" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let html = manage_render(model)
  assert_true(html.contains("aria-label=\"Task graph\""))
  assert_false(html.contains("Connect your first repository"))
}

///|
/// main stores the add-repository draft untrimmed and clears it only when both
/// fields are empty, so an abandoned form restores exactly as it was left.
test "add-repo edits persist the draft and an empty form clears it" {
  let (model, _) = update(manage_model(), AddRepo(PathChanged("/srv/alpha")), no_emit())
  assert_eq(
    model.store.read(add_repo_draft_key()).unwrap(),
    "{\"path\":\"/srv/alpha\",\"project_id\":\"\"}",
  )
  let (model, _) = update(model, AddRepo(ProjectChanged("2")), no_emit())
  assert_eq(
    model.store.read(add_repo_draft_key()).unwrap(),
    "{\"path\":\"/srv/alpha\",\"project_id\":\"2\"}",
  )
  let (model, _) = update(model, AddRepo(PathChanged("")), no_emit())
  assert_true(model.store.read(add_repo_draft_key()) is Some(_))
  let (_model, _) = update(model, AddRepo(ProjectChanged("")), no_emit())
  assert_true(model.store.read(add_repo_draft_key()) is None)
}

///|
test "a corrupt add-repo draft restores as an empty form" {
  let store = DraftStore::memory()
  store.write(add_repo_draft_key(), "{not json")
  let model = initial_with(store)
  assert_eq(model.add_repo.path, "")
  assert_eq(model.add_repo.project, "")
}

///|
test "entering /projects/repos/new restores the draft and resets the error" {
  // An error from a rejected submit does not survive leaving and returning.
  let (model, _) = update(manage_model(), AddRepo(Submitted), no_emit())
  assert_eq(model.add_repo.error, ADD_REPO_PATH_REQUIRED)
  let (model, _) = update(model, UrlChanged("/projects/repos/new"), no_emit())
  assert_eq(model.add_repo.error, "")
  assert_eq(model.add_repo.path, "")
}

///|
/// main trims the path and refuses a blank one without a request.
test "a blank path is rejected without a request" {
  let (model, _) = update(manage_model(), AddRepo(Submitted), no_emit())
  assert_eq(model.add_repo.error, "Enter a local repository path.")
  assert_false(model.add_repo.busy)
  let (model, _) = update(model, AddRepo(PathChanged("   ")), no_emit())
  let (model, _) = update(model, AddRepo(Submitted), no_emit())
  assert_eq(model.add_repo.error, "Enter a local repository path.")
  assert_false(model.add_repo.busy)
}

///|
/// A second submit while the first is in flight must not send a second request.
test "submit while busy is ignored" {
  let (model, _) = update(manage_model(), AddRepo(PathChanged("/srv/alpha")), no_emit())
  let (model, _) = update(model, AddRepo(Submitted), no_emit())
  assert_true(model.add_repo.busy)
  let (busy, _) = update(model, AddRepo(Submitted), no_emit())
  assert_eq(busy.add_repo.busy, true)
  assert_eq(busy.add_repo.path, model.add_repo.path)
}

///|
/// After a successful add the fields clear but the form stays busy until the
/// list reload lands, so the removed/added row cannot flash.
test "a successful add clears the draft and stays busy until settled" {
  let (model, _) = update(manage_model(), AddRepo(PathChanged("/srv/alpha")), no_emit())
  let (model, _) = update(model, AddRepo(Submitted), no_emit())
  let (model, _) = update(model, AddRepo(Added), no_emit())
  assert_eq(model.add_repo.path, "")
  assert_eq(model.add_repo.project, "")
  // Still busy until the reloaded list arrives.
  assert_true(model.add_repo.busy)
  assert_true(model.store.read(add_repo_draft_key()) is None)
  let (model, _) = update(model, ReposLoaded([manage_repo(1L, "/srv/alpha", [1L])]), no_emit())
  assert_false(model.add_repo.busy)
}

///|
test "a failed add keeps the input and shows the error" {
  let (model, _) = update(manage_model(), UrlChanged("/projects/repos/new"), no_emit())
  let (model, _) = update(model, AddRepo(PathChanged("/srv/alpha")), no_emit())
  let (model, _) = update(model, AddRepo(Submitted), no_emit())
  let (model, _) = update(
    model,
    AddRepo(AddFailed("repository \"/srv/alpha\" already exists")),
    no_emit(),
  )
  assert_eq(model.add_repo.path, "/srv/alpha")
  assert_false(model.add_repo.busy)
  assert_eq(model.add_repo.error, "repository \"/srv/alpha\" already exists")
  // The form stays open and renders the message in an alert.
  let html = manage_render(model)
  assert_true(html.contains("role=\"alert\""))
  assert_true(html.contains("already exists"))
}

///|
/// The add-repository URL is a real route, so a direct load opens the form
/// inside the management screen.
test "a direct load of /projects/repos/new shows the form open" {
  let (model, _) = update(manage_model(), UrlChanged("/projects/repos/new"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("aria-label=\"Projects and repositories\""))
  assert_true(html.contains("Close form"))
  assert_true(html.contains("aria-expanded=\"true\""))
  assert_true(html.contains(">Cancel<"))
}

///|
/// main's `.center-meta` holds two separate spans with a CSS gap, not one
/// string joined by a middle dot.
test "the projects page header carries both counts and puts repositories first" {
  let model = manage_loaded(
    manage_model(),
    [
      manage_repo(1L, "/srv/alpha", [1L]),
      manage_repo(2L, "/srv/beta", [2L]),
    ],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  // Counts are separate spans, not one string joined by a middle dot.
  assert_true(html.contains(">2 repositories</span><span>1 project</span>"))
  assert_true(html.contains("Projects &amp; Repos"))
  assert_true(
    html.contains(
      "Local Git repositories linked to the projects whose tasks run inside them.",
    ),
  )
  assert_true(html.contains("Projects organize tasks and can share repositories many-to-many."))
  assert_true(index_of(html, ">Repositories<") < index_of(html, ">Projects<"))
  // The port used to print the raw id and a bare project list.
  assert_false(html.contains("ID 1"))
  assert_false(html.contains("Projects 1"))
}

///|
/// A repository with a single project cannot lose that link, so main disables
/// the chip's × and explains why in its labels.
test "a sole project disables unlink and explains why" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("Link another project before unlinking this one."))
  assert_true(
    html.contains(
      "alpha is the only project for alpha; a repository must stay linked to at least one project",
    ),
  )
  assert_true(html.contains("A repository must stay linked to at least one project."))
  // The link picker offers only the project it is not on yet.
  assert_true(html.contains("Link to project…"))
}

///|
/// With nowhere else to link, main swaps the hint rather than telling the user
/// to link first.
test "a sole project with nowhere to link shows the must-stay hint" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("Must stay linked to at least one project."))
  assert_false(html.contains("Link another project before unlinking this one."))
  assert_false(html.contains("Link to project…"))
}

///|
test "a repo on every project says so instead of offering a link" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L, 2L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("Linked to all projects"))
  assert_false(html.contains("Link to project…"))
}

///|
/// The link choice is per row, and a poll that makes it invalid clears only that
/// row: main's `createEffect` resets a choice that is no longer on offer.
test "a link choice is keyed per repo and cleared when it is no longer available" {
  let model = manage_loaded(
    manage_model(),
    [
      manage_repo(1L, "/srv/alpha", [1L]),
      manage_repo(2L, "/srv/beta", [1L]),
    ],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, RepoRow(1L, LinkChoiceChanged("2")), no_emit())
  let (model, _) = update(model, RepoRow(2L, LinkChoiceChanged("2")), no_emit())
  assert_eq(model.repo_row(1L).link_choice, "2")
  assert_eq(model.repo_row(2L).link_choice, "2")
  // Repo 1 is now linked to beta, so "2" is no longer available for it.
  let (model, _) = update(
    model,
    ReposLoaded([
      manage_repo(1L, "/srv/alpha", [1L, 2L]),
      manage_repo(2L, "/srv/beta", [1L]),
    ]),
    no_emit(),
  )
  assert_eq(model.repo_row(1L).link_choice, "")
  assert_eq(model.repo_row(2L).link_choice, "2")
}

///|
test "rows of removed repos and projects are pruned" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, RepoRow(2L, RemoveAsked), no_emit())
  let (model, _) = update(model, ProjectRow(2L, RemoveAsked), no_emit())
  assert_true(model.repo_rows.get(2L) is Some(_))
  assert_true(model.project_rows.get(2L) is Some(_))
  let (model, _) = update(model, ReposLoaded([manage_repo(1L, "/srv/alpha", [1L])]), no_emit())
  let (model, _) = update(model, ProjectsLoaded([manage_project(1L, "alpha")]), no_emit())
  assert_true(model.repo_rows.get(2L) is None)
  assert_true(model.project_rows.get(2L) is None)
}

///|
test "a repo remove confirms inline and can be cancelled" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let (ask, _) = update(model, RepoRow(1L, RemoveAsked), no_emit())
  let html = manage_render(ask)
  assert_true(html.contains("Remove?"))
  assert_true(html.contains("Confirm remove"))
  assert_true(html.contains("aria-label=\"Confirm removal of repository alpha\""))
  let (back, _) = update(ask, RepoRow(1L, RemoveCancelled), no_emit())
  let idle_html = manage_render(back)
  assert_true(idle_html.contains("aria-label=\"Remove repository alpha\""))
  assert_false(idle_html.contains("Remove?"))
  // Back to the idle state means the key is gone, not a stored idle struct.
  assert_true(back.repo_rows.get(1L) is None)
}

///|
/// A busy row ignores every action, matching main's `if (busy() !== null)`
/// guards, so a double click cannot unlink twice or open a second confirm.
test "a busy row ignores further actions" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L, 2L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, RepoRow(1L, LinkChoiceChanged("3")), no_emit())
  let (model, _) = update(model, RepoRow(1L, LinkSubmitted), no_emit())
  assert_eq(model.repo_row(1L).busy, Some(Linking))
  let (model, _) = update(model, RepoRow(1L, UnlinkRequested(1L)), no_emit())
  assert_eq(model.repo_row(1L).busy, Some(Linking))
  let (model, _) = update(model, RepoRow(1L, RemoveAsked), no_emit())
  assert_false(model.repo_row(1L).confirming)
}

///|
test "settling clears the link choice after a link and the confirm after a remove" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (linked, _) = update(model, RepoRow(2L, LinkChoiceChanged("2")), no_emit())
  let (linked, _) = update(linked, RepoRow(2L, LinkSubmitted), no_emit())
  let (linked, _) = update(linked, RepoRow(2L, Done), no_emit())
  // Still busy until the reloaded list arrives.
  assert_eq(linked.repo_row(2L).busy, Some(Linking))
  let (linked, _) = update(
    linked,
    ReposLoaded([manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [1L, 2L])]),
    no_emit(),
  )
  assert_eq(linked.repo_row(2L).busy, None)
  assert_eq(linked.repo_row(2L).link_choice, "")
  let (removing, _) = update(model, RepoRow(2L, RemoveAsked), no_emit())
  let (removing, _) = update(removing, RepoRow(2L, RemoveConfirmed), no_emit())
  assert_eq(removing.repo_row(2L).busy, Some(Removing))
  let (removing, _) = update(removing, ReposLoaded([manage_repo(1L, "/srv/alpha", [1L])]), no_emit())
  assert_false(removing.repo_row(2L).confirming)
}

///|
/// A settle that arrives after the row was pruned must not recreate it.
test "a late settle for a pruned row does not resurrect it" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, RepoRow(2L, RemoveConfirmed), no_emit())
  // The reloaded list no longer has the repo; settling every surviving row must
  // not reintroduce the pruned key.
  let (model, _) = update(model, ReposLoaded([manage_repo(1L, "/srv/alpha", [1L])]), no_emit())
  assert_true(model.repo_rows.get(2L) is None)
}

///|
test "a row error renders in an alert and the row keeps its confirm strip" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L, 2L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let (model, _) = update(model, RepoRow(1L, RemoveAsked), no_emit())
  let (model, _) = update(
    model,
    RepoRow(1L, RowFailed("repository 1 still has dependent tasks")),
    no_emit(),
  )
  let html = manage_render(model)
  assert_true(html.contains("role=\"alert\""))
  assert_true(html.contains("still has dependent tasks"))
  assert_true(model.repo_row(1L).confirming)
  assert_eq(model.repo_row(1L).busy, None)
}

///|
test "rename starts from the current name and cancelling resets it" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let (editing, _) = update(model, ProjectRow(1L, RenameStarted), no_emit())
  assert_true(editing.project_row(1L).editing)
  assert_eq(editing.project_row(1L).draft, "alpha")
  let html = manage_render(editing)
  assert_true(html.contains("aria-label=\"Rename project alpha\""))
  assert_true(html.contains("Saving…") == false)
  assert_true(html.contains("Save"))
  let (back, _) = update(editing, ProjectRow(1L, RenameCancelled), no_emit())
  assert_false(back.project_row(1L).editing)
  assert_eq(back.project_row(1L).draft, "")
  assert_true(back.project_row(1L) == idle_project_row())
}

///|
/// main cancels instead of sending a rename to the same name, and rejects a
/// blank one with its own message.
test "renaming to the same name just closes and a blank name is rejected" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (editing, _) = update(model, ProjectRow(1L, RenameStarted), no_emit())
  let (same, _) = update(editing, ProjectRow(1L, RenameSubmitted), no_emit())
  assert_false(same.project_row(1L).editing)
  assert_eq(same.project_row(1L).busy, None)
  let (blank, _) = update(editing, ProjectRow(1L, DraftChanged("  ")), no_emit())
  let (blank, _) = update(blank, ProjectRow(1L, RenameSubmitted), no_emit())
  assert_true(blank.project_row(1L).editing)
  assert_eq(blank.project_row(1L).error, "Enter a project name.")
  assert_eq(blank.project_row(1L).busy, None)
}

///|
test "starting a remove closes the rename editor" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (editing, _) = update(model, ProjectRow(1L, RenameStarted), no_emit())
  let (removing, _) = update(editing, ProjectRow(1L, RemoveAsked), no_emit())
  assert_false(removing.project_row(1L).editing)
  assert_eq(removing.project_row(1L).draft, "")
  assert_true(removing.project_row(1L).confirming)
}

///|
test "the new-project draft is a bare string and success closes the form" {
  let (model, _) = update(manage_model(), NewProject(Toggled(true)), no_emit())
  assert_true(model.new_project.open)
  let (model, _) = update(model, NewProject(NameChanged("Payments")), no_emit())
  assert_eq(model.store.read(new_project_draft_key()).unwrap(), "\"Payments\"")
  // A background poll must not close the form while the user is typing.
  let (model, _) = update(model, ProjectsLoaded([manage_project(2L, "alpha")]), no_emit())
  assert_true(model.new_project.open)
  assert_eq(model.new_project.name, "Payments")
  let (model, _) = update(model, NewProject(Submitted), no_emit())
  assert_true(model.new_project.busy)
  let (model, _) = update(model, NewProject(CreateOk), no_emit())
  assert_eq(model.store.read(new_project_draft_key()), None)
  assert_eq(model.new_project.name, "")
  // The reloaded project list closes the form and drops the busy state.
  let (model, _) = update(model, ProjectsLoaded([manage_project(1L, "Payments")]), no_emit())
  assert_false(model.new_project.open)
  assert_false(model.new_project.busy)
}

///|
test "a blank project name is rejected and the draft clears when emptied" {
  let (model, _) = update(manage_model(), NewProject(Toggled(true)), no_emit())
  let (model, _) = update(model, NewProject(NameChanged("   ")), no_emit())
  let (model, _) = update(model, NewProject(Submitted), no_emit())
  assert_eq(model.new_project.error, "Enter a project name.")
  assert_false(model.new_project.busy)
  let (model, _) = update(model, NewProject(NameChanged("")), no_emit())
  assert_true(model.store.read(new_project_draft_key()) is None)
}

///|
/// The Projects card's metric reads "1 repo · 3 tasks": each half is its own
/// element, singular or plural, and the two halves are both visible.
test "project metrics count repos and tasks with main's singular forms" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(
    model,
    ProjectTasksLoaded([
      manage_task(1, 1L),
      manage_task(2, 1L),
      manage_task(3, 1L),
      manage_task(4, 2L),
    ]),
    no_emit(),
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("3<span class=\"project-metric-label\">tasks</span>"))
  // beta has one task and no repositories.
  assert_true(html.contains("0<span class=\"project-metric-label\">repos</span>"))
  assert_true(html.contains("1<span class=\"project-metric-label\">task</span>"))
  assert_true(html.contains("View tasks in project alpha: 1 repository, 3 tasks"))
}

///|
test "metrics are disabled when a project has neither repos nor tasks" {
  let model = manage_loaded(manage_model(), [], [manage_project(1L, "alpha")])
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("No repositories or tasks in this project yet"))
  assert_true(html.contains("View tasks in project alpha: 0 repositories, 0 tasks"))
}

///|
/// The empty states only appear once the list has arrived, without a load
/// failure, and with the form closed.
test "the empty states wait for the list and the closed form" {
  let (model, _) = update(manage_model(), ProjectsLoaded([]), no_emit())
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  assert_true(manage_render(model).contains("No projects yet."))
  let (open, _) = update(model, NewProject(Toggled(true)), no_emit())
  assert_false(manage_render(open).contains("No projects yet."))
  let (failed, _) = update(
    model,
    ProjectsFailed({ code: "network_error", message: "Cannot reach the Gilir API.", status: 0 }),
    no_emit(),
  )
  assert_false(manage_render(failed).contains("No projects yet."))
}

///|
/// The metrics button scopes the queue to that project, and the project select
/// is the way back: without it the queue would stay filtered with no escape.
test "the metrics button scopes the queue and the project select clears it" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [2L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(
    model,
    ProjectTasksLoaded([manage_task(1, 1L), manage_task(2, 2L)]),
    no_emit(),
  )
  // Before the jump the queue shows both rows; the metrics button then scopes
  // the queue to beta, and the project select is the way back.
  let (model, _) = update(
    model,
    TasksLoaded(model.filters, [manage_task(1, 1L), manage_task(2, 2L)]),
    no_emit(),
  )
  assert_true(manage_render(model).contains(">beta</option>"))
  let (jumped, _) = update(model, ViewProjectTasks(2L), no_emit())
  assert_eq(jumped.filters.project, "2")
  // The filtered list is what the server returns for the new query.
  let (jumped, _) = update(
    jumped,
    TasksLoaded(jumped.filters, [manage_task(2, 2L)]),
    no_emit(),
  )
  let html = manage_render(jumped)
  // The beta task stays, the alpha task is out of scope.
  assert_true(html.contains("Task 2"))
  assert_false(html.contains("Task 1<"))
  let (cleared, _) = update(jumped, ProjectFilterChanged(None), no_emit())
  assert_eq(cleared.filters.project, "")
  let (cleared, _) = update(
    cleared,
    TasksLoaded(cleared.filters, [manage_task(1, 1L), manage_task(2, 2L)]),
    no_emit(),
  )
  assert_true(manage_render(cleared).contains("Task 1"))
}

///|
/// The management screen's URL is its own page: the header marks it
/// and links back to the graph.
test "the management page links back to the queue" {
  let (model, _) = update(manage_model(), UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(tag_for(html, ">Projects &amp; Repos<").contains("nav-link active"))
  assert_false(tag_for(html, ">Tasks<").contains("active"))
}

///|
/// A row stays busy until its reload reports back, and the reload's `done` is
/// queued only after the list payload. A `custom_cmd` that ran `Immediately`
/// beside the request would settle the row against the old list, and a removed
/// repository would flash back as removable. This drives the settle path
/// directly: the payload arrives, then `RepoRowSettled` clears the busy state.
test "a busy row keeps its state until the reload lands, then settles" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (asked, _) = update(model, RepoRow(2L, RemoveAsked), no_emit())
  let (busy, _) = update(asked, RepoRow(2L, RemoveConfirmed), no_emit())
  assert_eq(busy.repo_row(2L).busy, Some(Removing))
  // The command finished, but the row is not settled by `Done`: the reload it
  // started is what clears it, so the row cannot be re-clicked against stale
  // data in between. Repo 1 is still listed and settles on the same payload.
  let (busy, _) = update(busy, RepoRow(2L, Done), no_emit())
  assert_eq(busy.repo_row(2L).busy, Some(Removing))
  assert_true(busy.repo_row(2L).confirming)
  let (reloaded, _) = update(busy, ReposLoaded([manage_repo(1L, "/srv/alpha", [1L])]), no_emit())
  assert_true(reloaded.repo_rows.get(2L) is None)
  assert_eq(reloaded.repo_row(1L).busy, None)
}

///|
/// The chip's × must be visible: main draws an SVG path. An empty span would
/// render as a blank box, so assert the button carries the path.
test "the unlink button draws main's close icon" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L, 2L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("class=\"token-remove\""))
  assert_true(html.contains("M3 3L9 9M9 3L3 9"))
  assert_true(html.contains("<svg"))
}

///|
/// The sole-project × is disabled, and the disabled attribute is what actually
/// stops the click, so assert it rather than just the label.
test "a sole project renders a disabled unlink button" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  let at = index_of(html, "class=\"token-remove\"")
  let tag_start = match html[:at].rev_find("<button") {
    Some(index) => index
    None => fail("expected a token-remove button")
  }
  let tag_end = match html[tag_start:].find(">") {
    Some(index) => tag_start + index
    None => fail("unterminated button tag")
  }
  assert_true(html[tag_start:tag_end].contains("disabled"))
}

///|
/// The unlink guard is authoritative in `update`, not just in the markup: a
/// sole project must not send `repo.unlink` even if the event arrives.
test "a sole project ignores an unlink request" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, RepoRow(1L, UnlinkRequested(1L)), no_emit())
  assert_eq(model.repo_row(1L).busy, None)
}

///|
/// A project with no tasks marks the task metric empty, which main styles
/// differently from a real zero.
test "a zero task count carries the is-empty class" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let html = manage_render(model)
  assert_true(html.contains("project-metric is-empty"))
}

///|
/// Removing the project the queue was scoped to must clear the scope, or the
/// queue stays filtered with no matching option selected.
test "removing the scoped project clears the project filter" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [2L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (scoped, _) = update(model, ViewProjectTasks(2L), no_emit())
  assert_eq(scoped.filters.project, "2")
  let (gone, _) = update(scoped, ProjectsLoaded([manage_project(1L, "alpha")]), no_emit())
  assert_eq(gone.filters.project, "")
}

///|
/// A project that survives keeps the scope it was given.
test "a still-present project keeps the queue scope" {
  let model = manage_loaded(manage_model(), [], [manage_project(1L, "alpha")])
  let (scoped, _) = update(model, ViewProjectTasks(1L), no_emit())
  let (still, _) = update(scoped, ProjectsLoaded([manage_project(1L, "alpha")]), no_emit())
  assert_eq(still.filters.project, "1")
}

///|
/// Each in-flight action shows main's own label, so a slow request is visibly
/// in progress rather than silently ignoring clicks.
test "busy rows and forms show main's progress labels" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L]), manage_repo(2L, "/srv/beta", [1L])],
    [manage_project(1L, "alpha"), manage_project(2L, "beta")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  // Linking…
  let (linked, _) = update(model, RepoRow(2L, LinkChoiceChanged("2")), no_emit())
  let (linked, _) = update(linked, RepoRow(2L, LinkSubmitted), no_emit())
  assert_true(manage_render(linked).contains("Linking…"))
  // Removing…
  let (removing, _) = update(model, RepoRow(2L, RemoveAsked), no_emit())
  let (removing, _) = update(removing, RepoRow(2L, RemoveConfirmed), no_emit())
  assert_true(manage_render(removing).contains("Removing…"))
  // Saving…
  let (editing, _) = update(model, ProjectRow(1L, RenameStarted), no_emit())
  let (editing, _) = update(editing, ProjectRow(1L, DraftChanged("alpha-2")), no_emit())
  let (editing, _) = update(editing, ProjectRow(1L, RenameSubmitted), no_emit())
  assert_true(manage_render(editing).contains("Saving…"))
  // Adding… (the form only renders on its route) / Creating…
  let (on_form, _) = update(model, UrlChanged("/projects/repos/new"), no_emit())
  let (adding, _) = update(on_form, AddRepo(PathChanged("/srv/gamma")), no_emit())
  let (adding, _) = update(adding, AddRepo(Submitted), no_emit())
  assert_true(manage_render(adding).contains("Adding…"))
  let (creating, _) = update(model, NewProject(Toggled(true)), no_emit())
  let (creating, _) = update(creating, NewProject(NameChanged("gamma")), no_emit())
  let (creating, _) = update(creating, NewProject(Submitted), no_emit())
  assert_true(manage_render(creating).contains("Creating…"))
}

///|
/// The form's open state is the route, not a local flag, so a Back/Forward move
/// between `/projects` and `/projects/repos/new` opens and closes it. (The
/// pop-vs-replace history choice itself is browser state and is exercised by the
/// route tests and end to end; `Cmd` is opaque to a white-box test.)
test "the add-repository form follows the route" {
  let (open, _) = update(manage_model(), UrlChanged("/projects/repos/new"), no_emit())
  assert_eq(open.route, AddRepo)
  assert_true(manage_render(open).contains("Close form"))
  let (closed, _) = update(open, UrlChanged("/projects"), no_emit())
  assert_eq(closed.route, Projects)
  assert_false(manage_render(closed).contains("Close form"))
  assert_true(manage_render(closed).contains("aria-expanded=\"false\""))
}

///|
/// A busy add form ignores edits, so `Added` cannot wipe text the user never
/// saw submitted.
test "a busy add form ignores path edits" {
  let (model, _) = update(manage_model(), AddRepo(PathChanged("/srv/alpha")), no_emit())
  let (model, _) = update(model, AddRepo(Submitted), no_emit())
  assert_true(model.add_repo.busy)
  let (model, _) = update(model, AddRepo(PathChanged("/srv/other")), no_emit())
  assert_eq(model.add_repo.path, "/srv/alpha")
}

///|
/// Minimal DOM shim for mounting `projects_view` via `@rabbita.elmish` and
/// dispatching plain `input`/`submit` events in Node tests.
extern "js" fn js_install_fake_dom() -> Unit =
  #|() => {
  #|  const keys = ['window', 'document', 'Element', 'HTMLElement', 'HTMLInputElement', 'InputEvent']
  #|  globalThis.__gilirSavedDom = Object.fromEntries(keys.map((k) => [k, globalThis[k]]))
  #|  class FakeNode {
  #|    constructor(tag) {
  #|      this.tagName = tag ? tag.toUpperCase() : ''
  #|      this.childNodes = []
  #|      this.parentNode = null
  #|      this.listeners = new Map()
  #|      this.style = {}
  #|      this.value = ''
  #|    }
  #|    appendChild(child) { return this.insertBefore(child, null) }
  #|    insertBefore(child, ref) {
  #|      if (child.tagName === '#FRAGMENT') {
  #|        for (const c of [...child.childNodes]) this.insertBefore(c, ref)
  #|        return child
  #|      }
  #|      child.parentNode = this
  #|      const i = ref ? this.childNodes.indexOf(ref) : -1
  #|      if (i < 0) this.childNodes.push(child)
  #|      else this.childNodes.splice(i, 0, child)
  #|      return child
  #|    }
  #|    setAttribute(name, value) { if (name === 'id') this.id = String(value) }
  #|    addEventListener(type, fn) {
  #|      if (!this.listeners.has(type)) this.listeners.set(type, [])
  #|      this.listeners.get(type).push(fn)
  #|    }
  #|    dispatch(type, event) {
  #|      event.target = this
  #|      event.currentTarget = this
  #|      for (const fn of [...(this.listeners.get(type) || [])]) fn(event)
  #|    }
  #|  }
  #|  class FakeElement extends FakeNode {}
  #|  class FakeInput extends FakeElement {}
  #|  class FakeInputEvent {}
  #|  const root = new FakeElement('div')
  #|  root.id = 'root'
  #|  const makeNode = (tag) => String(tag).toLowerCase() === 'input' ? new FakeInput(tag) : new FakeElement(tag)
  #|  const findById = (node, id) => {
  #|    if (node.id === id) return node
  #|    for (const c of node.childNodes) { const hit = findById(c, id); if (hit) return hit }
  #|    return null
  #|  }
  #|  globalThis.Element = FakeElement
  #|  globalThis.HTMLElement = FakeElement
  #|  globalThis.HTMLInputElement = FakeInput
  #|  globalThis.InputEvent = FakeInputEvent
  #|  globalThis.document = {
  #|    getElementById: (id) => findById(root, id),
  #|    createElement: makeNode,
  #|    createElementNS: (_ns, tag) => makeNode(tag),
  #|    createTextNode: () => new FakeNode('#TEXT'),
  #|    createComment: () => new FakeNode('#COMMENT'),
  #|    createDocumentFragment: () => new FakeNode('#FRAGMENT'),
  #|  }
  #|  globalThis.window = {
  #|    location: { href: 'http://127.0.0.1/projects' },
  #|    queueMicrotask: (fn) => fn(),
  #|    requestAnimationFrame: () => 0,
  #|  }
  #|}

///|
extern "js" fn js_restore_fake_dom() -> Unit =
  #|() => {
  #|  const saved = globalThis.__gilirSavedDom
  #|  if (!saved) return
  #|  for (const [k, v] of Object.entries(saved)) globalThis[k] = v
  #|  delete globalThis.__gilirSavedDom
  #|}

///|
/// Set `value` on `#id`, fire a plain `input` event (not `InputEvent`), then
/// submit its enclosing `<form>`. Returns whether `preventDefault()` ran.
extern "js" fn js_input_and_submit(id : String, value : String) -> Bool =
  #|(id, value) => {
  #|  const el = globalThis.document.getElementById(id)
  #|  if (!el) throw new Error('missing input #' + id)
  #|  el.value = value
  #|  el.dispatch('input', { defaultPrevented: false, preventDefault() { this.defaultPrevented = true } })
  #|  let form = el
  #|  while (form && form.tagName !== 'FORM') form = form.parentNode
  #|  if (!form) throw new Error('missing form for #' + id)
  #|  const submit = { defaultPrevented: false, preventDefault() { this.defaultPrevented = true } }
  #|  form.dispatch('submit', submit)
  #|  return submit.defaultPrevented
  #|}

///|
/// Every management form must handle plain `input` events without crashing and
/// intercept `submit` with `preventDefault()` to emit its submitted message.
test "management forms handle plain input and prevent default submit" {
  js_install_fake_dom()
  defer js_restore_fake_dom()
  let received : Array[String] = []
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects/repos/new"), no_emit())
  let (model, _) = update(model, NewProject(Toggled(true)), no_emit())
  let (model, _) = update(model, ProjectRow(1L, RenameStarted), no_emit())
  @rabbita.elmish(
    model~,
    view=fn(m, emit) { projects_view(m, emit) },
    update=fn(m, msg, _emit) {
      match msg {
        AddRepo(PathChanged(v)) => received.push("repo:path:" + v)
        AddRepo(Submitted) => received.push("repo:submit")
        NewProject(NameChanged(v)) => received.push("project:name:" + v)
        NewProject(Submitted) => received.push("project:submit")
        ProjectRow(1L, DraftChanged(v)) => received.push("rename:draft:" + v)
        ProjectRow(1L, RenameSubmitted) => received.push("rename:submit")
        _ => ()
      }
      (m, @rabbita.none)
    },
  ).mount("root")
  assert_true(js_input_and_submit("add-repo-path", "/srv/beta"))
  assert_true(js_input_and_submit("new-project-name", "Payments"))
  assert_true(js_input_and_submit("rename-1", "alpha-2"))
  assert_eq(received, [
    "repo:path:/srv/beta",
    "repo:submit",
    "project:name:Payments",
    "project:submit",
    "rename:draft:alpha-2",
    "rename:submit",
  ])
}

///|
fn settings_sample() -> RepoSettings {
  {
    repo_id: 1L,
    setup: "make dev",
    cpu: Some(2.0),
    memory: Some(4.5),
    disk: None,
    env_files: [
      { path: ".env", content: "A=1\n" },
      { path: "apps/api/.env", content: "PORT=3000\n" },
    ],
  }
}

///|
fn settings_loaded_model() -> Model {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let (model, _) = update(model, RepoSettings(Open(1L)), no_emit())
  let seq = match model.settings_editor {
    Some(editor) => editor.seq
    None => panic()
  }
  let (model, _) = update(
    model,
    RepoSettings(Loaded(1L, seq, settings_sample())),
    no_emit(),
  )
  model
}

///|
fn settings_editor_of(model : Model) -> RepoSettingsEditor raise {
  match model.settings_editor {
    Some(editor) => editor
    None => fail("expected an open settings editor")
  }
}

///|
fn args_field(args : @json.Json, key : String) -> @json.Json raise {
  match args {
    @json.Json::Object(fields) =>
      match fields.get(key) {
        Some(value) => value
        None => fail("missing field " + key)
      }
    _ => fail("args must be an object")
  }
}

///|
test "repo settings opens on demand, loads, renders and closes" {
  let model = manage_loaded(
    manage_model(),
    [manage_repo(1L, "/srv/alpha", [1L])],
    [manage_project(1L, "alpha")],
  )
  let (model, _) = update(model, UrlChanged("/projects"), no_emit())
  let (opening, _) = update(model, RepoSettings(Open(1L)), no_emit())
  let editor = settings_editor_of(opening)
  assert_true(editor.loading)
  assert_false(editor.loaded)
  assert_true(manage_render(opening).contains("Loading settings…"))

  let (loaded, _) = update(
    opening,
    RepoSettings(Loaded(1L, editor.seq, settings_sample())),
    no_emit(),
  )
  let editor = settings_editor_of(loaded)
  assert_false(editor.loading)
  assert_true(editor.loaded)
  assert_eq(editor.setup, "make dev")
  assert_eq(editor.cpu, "2")
  assert_eq(editor.memory, "4.5")
  assert_eq(editor.disk, "")
  assert_eq(editor.env_files.length(), 2)
  assert_eq(editor.loaded_env_files, editor.env_files)
  let html = manage_render(loaded)
  assert_true(html.contains("data-repo-settings-panel=\"1\""))
  assert_true(html.contains("Settings for repository alpha"))
  assert_true(html.contains("Setup command"))
  assert_true(html.contains("CPU (cores)"))
  assert_true(html.contains("Memory (GB)"))
  assert_true(html.contains("Disk (GB)"))
  assert_true(html.contains("make dev"))
  assert_true(html.contains("PORT=3000"))
  assert_true(html.contains("Add env file"))
  assert_true(html.contains("Save settings"))

  // Closing drops the editor; a stale reply cannot reopen it.
  let (closed, _) = update(loaded, RepoSettings(Close), no_emit())
  assert_eq(closed.settings_editor, None)
  let (still_closed, _) = update(
    closed,
    RepoSettings(Loaded(1L, editor.seq, settings_sample())),
    no_emit(),
  )
  assert_eq(still_closed.settings_editor, None)

  // A load failure shows the error and Retry instead of the form.
  let (failed, _) = update(
    opening,
    RepoSettings(LoadFailed(1L, editor.seq, "Cannot reach the Gilir API.")),
    no_emit(),
  )
  let html = manage_render(failed)
  assert_true(html.contains("Cannot reach the Gilir API."))
  assert_true(html.contains(">Retry<"))
  assert_false(html.contains("Save settings"))
}

///|
test "repo settings editor edits every field and builds set, replace and clear patches" {
  let model = settings_loaded_model()
  let (edited, _) = update(
    model,
    RepoSettings(SetupChanged("make test")),
    no_emit(),
  )
  let (edited, _) = update(
    edited,
    RepoSettings(MinimumChanged(Cpu, "1.5")),
    no_emit(),
  )
  let (edited, _) = update(
    edited,
    RepoSettings(MinimumChanged(Memory, "")),
    no_emit(),
  )
  let (edited, _) = update(
    edited,
    RepoSettings(MinimumChanged(Disk, "20")),
    no_emit(),
  )
  let (edited, _) = update(
    edited,
    RepoSettings(FileContentChanged(0, "A=2\n")),
    no_emit(),
  )
  let (edited, _) = update(edited, RepoSettings(FileAdded), no_emit())
  let (edited, _) = update(
    edited,
    RepoSettings(FilePathChanged(2, "apps/web/.env")),
    no_emit(),
  )
  let (edited, _) = update(
    edited,
    RepoSettings(FileContentChanged(2, "WEB=1\n")),
    no_emit(),
  )
  let editor = settings_editor_of(edited)
  assert_eq(editor.setup, "make test")
  assert_eq(editor.env_files.length(), 3)
  assert_eq(editor.env_files[2].path, "apps/web/.env")
  let args = match build_repo_settings_args(editor) {
    Ok(value) => value
    Err(message) => fail("valid settings rejected: " + message)
  }
  assert_eq(args_field(args, "setup"), @json.Json::string("make test"))
  assert_eq(args_field(args, "cpu"), @json.Json::number(1.5))
  assert_eq(args_field(args, "memory"), @json.null)
  assert_eq(args_field(args, "disk"), @json.Json::number(20.0))
  let files = match args_field(args, "env_files") {
    @json.Json::Array(items) => items
    _ => fail("env_files must be an array")
  }
  // The untouched env file is not sent.
  assert_eq(files.length(), 2)
  assert_true(files[0].stringify().contains("A=2"))
  assert_true(files[1].stringify().contains("apps/web/.env"))
  assert_false(args.stringify().contains("remove_env_files"))

  // Renaming a saved path sends the new upsert and removes the old path.
  let (renamed, _) = update(
    model,
    RepoSettings(FilePathChanged(0, "./.env.local")),
    no_emit(),
  )
  let args = match build_repo_settings_args(settings_editor_of(renamed)) {
    Ok(value) => value
    Err(message) => fail("valid rename rejected: " + message)
  }
  assert_true(args_field(args, "env_files").stringify().contains(".env.local"))
  assert_eq(
    args_field(args, "remove_env_files").stringify(),
    @json.Json::array([@json.Json::string(".env")]).stringify(),
  )

  // Clearing every set field sends explicit nulls and removes all saved env
  // files; disk was never set, so it is not sent.
  let (cleared, _) = update(model, RepoSettings(SetupChanged("")), no_emit())
  let (cleared, _) = update(
    cleared,
    RepoSettings(MinimumChanged(Cpu, "")),
    no_emit(),
  )
  let (cleared, _) = update(
    cleared,
    RepoSettings(MinimumChanged(Memory, "")),
    no_emit(),
  )
  let (cleared, _) = update(
    cleared,
    RepoSettings(MinimumChanged(Disk, "")),
    no_emit(),
  )
  let (cleared, _) = update(cleared, RepoSettings(FileRemoved(0)), no_emit())
  let (cleared, _) = update(cleared, RepoSettings(FileRemoved(0)), no_emit())
  let args = match build_repo_settings_args(settings_editor_of(cleared)) {
    Ok(value) => value
    Err(message) => fail("valid clear rejected: " + message)
  }
  assert_eq(args_field(args, "setup"), @json.null)
  assert_eq(args_field(args, "cpu"), @json.null)
  assert_eq(args_field(args, "memory"), @json.null)
  assert_false(args.stringify().contains("\"disk\""))
  assert_false(args.stringify().contains("\"env_files\""))
  assert_eq(
    args_field(args, "remove_env_files").stringify(),
    @json.Json::array([
      @json.Json::string(".env"),
      @json.Json::string("apps/api/.env"),
    ]).stringify(),
  )
}

///|
test "repo settings save sends only what changed since loading" {
  let (edited, _) = update(
    settings_loaded_model(),
    RepoSettings(MinimumChanged(Memory, "8")),
    no_emit(),
  )
  let args = match build_repo_settings_args(settings_editor_of(edited)) {
    Ok(value) => value
    Err(message) => fail("valid settings rejected: " + message)
  }
  assert_eq(
    args,
    @json.Json::object({
      "repo_id": @json.Json::number(1.0),
      "memory": @json.Json::number(8.0),
    }),
  )
}

///|
test "repo settings rejects invalid paths and minimums before saving" {
  let model = settings_loaded_model()
  for path in ["../outside.env", "/etc/passwd", "a/../../x", "C:/env", "."] {
    let (edited, _) = update(
      model,
      RepoSettings(FilePathChanged(0, path)),
      no_emit(),
    )
    match build_repo_settings_args(settings_editor_of(edited)) {
      Err(message) =>
        assert_true(message.contains("relative to the repository root"))
      Ok(_) => fail("expected path to be rejected: " + path)
    }
  }
  let (duplicated, _) = update(
    model,
    RepoSettings(FilePathChanged(1, "./.env")),
    no_emit(),
  )
  match build_repo_settings_args(settings_editor_of(duplicated)) {
    Err(message) => assert_true(message.contains("Duplicate env file path"))
    Ok(_) => fail("expected duplicate path to be rejected")
  }
  for (field, value) in [(Cpu, "0"), (Memory, "-2"), (Disk, "abc")] {
    let (edited, _) = update(
      model,
      RepoSettings(MinimumChanged(field, value)),
      no_emit(),
    )
    assert_true(build_repo_settings_args(settings_editor_of(edited)) is Err(_))
  }
  // A rejected Save leaves the editor idle with the error, not busy.
  let (bad, _) = update(
    model,
    RepoSettings(MinimumChanged(Cpu, "0")),
    no_emit(),
  )
  let (bad, _) = update(bad, RepoSettings(Save), no_emit())
  let editor = settings_editor_of(bad)
  assert_false(editor.saving)
  assert_true(editor.error.contains("CPU must be a positive number"))
}

///|
test "repo settings save keeps its state across list refreshes and refreshes after save" {
  let model = settings_loaded_model()
  let (saving, _) = update(
    model,
    RepoSettings(SetupChanged("make test")),
    no_emit(),
  )
  let seq = settings_editor_of(saving).seq
  let (saving, _) = update(saving, RepoSettings(Save), no_emit())
  let editor = settings_editor_of(saving)
  assert_true(editor.saving)
  assert_eq(editor.error, "")
  // A list refresh settles repo rows, never the settings editor.
  let (refreshed, _) = update(
    saving,
    ReposLoaded([manage_repo(1L, "/srv/alpha", [1L])]),
    no_emit(),
  )
  let editor = settings_editor_of(refreshed)
  assert_true(editor.saving)
  assert_eq(editor.setup, "make test")

  // Save acknowledgement refreshes through repo.settings, so contents still
  // come only from the read command.
  let (reloading, _) = update(
    refreshed,
    RepoSettings(Saved(1L, seq)),
    no_emit(),
  )
  let editor = settings_editor_of(reloading)
  assert_false(editor.saving)
  assert_true(editor.loading)
  assert_true(editor.seq != seq)
  let (reloaded, _) = update(
    reloading,
    RepoSettings(Loaded(1L, editor.seq, settings_sample())),
    no_emit(),
  )
  let editor = settings_editor_of(reloaded)
  assert_false(editor.loading)
  assert_eq(editor.setup, "make dev")

  // A failed save keeps the draft and reports the error, without offering the
  // reload Retry that would discard the unsaved draft.
  let (saving, _) = update(model, RepoSettings(Save), no_emit())
  let seq = settings_editor_of(saving).seq
  let (failed, _) = update(
    saving,
    RepoSettings(SaveFailed(1L, seq, "invalid env file path")),
    no_emit(),
  )
  let editor = settings_editor_of(failed)
  assert_false(editor.saving)
  assert_eq(editor.error, "invalid env file path")
  let html = manage_render(failed)
  assert_true(html.contains("invalid env file path"))
  assert_false(html.contains(">Retry<"))
}

///|
test "a failed post-save refresh keeps the saved env path set" {
  let model = settings_loaded_model()
  let (edited, _) = update(
    model,
    RepoSettings(FileAdded),
    no_emit(),
  )
  let (edited, _) = update(
    edited,
    RepoSettings(FilePathChanged(2, "new.env")),
    no_emit(),
  )
  let (saving, _) = update(edited, RepoSettings(Save), no_emit())
  let seq = settings_editor_of(saving).seq
  let (reloading, _) = update(
    saving,
    RepoSettings(Saved(1L, seq)),
    no_emit(),
  )
  let refresh_seq = settings_editor_of(reloading).seq
  let (failed, _) = update(
    reloading,
    RepoSettings(LoadFailed(1L, refresh_seq, "network down")),
    no_emit(),
  )
  let (removed, _) = update(
    failed,
    RepoSettings(FileRemoved(2)),
    no_emit(),
  )
  let args = match build_repo_settings_args(settings_editor_of(removed)) {
    Ok(value) => value
    Err(message) => fail("valid removal rejected: " + message)
  }
  assert_true(
    args_field(args, "remove_env_files").stringify().contains("new.env"),
  )
}

///|
test "removing the repository closes its settings editor" {
  let model = settings_loaded_model()
  let (gone, _) = update(
    model,
    ReposLoaded([manage_repo(2L, "/srv/beta", [1L])]),
    no_emit(),
  )
  assert_eq(gone.settings_editor, None)
}
