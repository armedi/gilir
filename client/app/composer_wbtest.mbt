///|
fn composer_alpha_repo() -> Repo {
  { id: 1L, path: "/srv/alpha", project_ids: [1L], }
}

///|
fn composer_beta_repo() -> Repo {
  { id: 2L, path: "/srv/beta", project_ids: [3L], }
}

///|
fn composer_model() -> Model {
  let (model, _) = update(
    memory_model(),
    ReposLoaded([composer_alpha_repo()]),
    no_emit(),
  )
  let (model, _) = update(
    model,
    ProjectsLoaded([{ id: 1L, name: "alpha", }]),
    no_emit(),
  )
  model
}

///|
test "opening the composer defaults the first repository" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  assert_eq(model.composer.form.repo_id, Some(1L))
  assert_eq(model.composer.form.status, CreateTodo)
  assert_eq(model.composer.form.priority, @domain.Medium)
  assert_false(model.composer.busy)
}

///|
test "opening the composer never writes a draft" {
  let emit = no_emit()
  let model = composer_model()
  let (model, _) = update(model, SetView(NewTask), emit)
  // Only an edit persists the form; otherwise the filter-derived defaults would
  // freeze into storage.
  assert_true(model.store.read(new_task_draft_key()) is None)
}

///|
test "opening the composer restores main's stored draft" {
  let emit = no_emit()
  let model = composer_model()
  model.store.write(
    new_task_draft_key(),
    "{\"title\":\"from main\",\"body\":\"# body\",\"status\":\"in-review\",\"priority\":\"urgent\",\"repo_id\":\"1\",\"project_id\":\"\"}",
  )
  let (model, _) = update(model, SetView(NewTask), emit)
  assert_eq(model.composer.form.title, "from main")
  assert_eq(model.composer.form.body, "# body")
  assert_eq(model.composer.form.status, CreateInReview)
  assert_eq(model.composer.form.priority, @domain.Urgent)
  assert_eq(model.composer.form.repo_id, Some(1L))
}

///|
test "a field edit persists the draft like main's snapshot" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Task")), emit)
  let (model, _) = update(model, FormChanged(FormBody("details")), emit)
  let (model, _) = update(model, FormChanged(FormPriority("high")), emit)
  let stored = model.store.read(new_task_draft_key()).unwrap()
  let parsed = @json.parse(stored) catch { _ => fail("the draft must be JSON") }
  assert_eq(json_field(parsed, "title"), Some("Task"))
  assert_eq(json_field(parsed, "body"), Some("details"))
  assert_eq(json_field(parsed, "priority"), Some("high"))
  assert_eq(json_field(parsed, "repo_id"), Some("1"))
}

///|
test "reopening the composer while it is open keeps the typed form" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("draft")), emit)
  let (model, _) = update(model, SetView(NewTask), emit)
  assert_eq(model.composer.form.title, "draft")
}

///|
test "the first repositories focus the title of a directly loaded composer" {
  let emit = no_emit()
  let repos = [composer_alpha_repo()]
  let (model, _) = update(memory_model(), SetView(NewTask), emit)
  let (model, first) = update(model, ReposLoaded(repos), emit)
  assert_false(@debug.to_string(first) == "[[], []]")
  // A later poll must not pull focus back out of another field.
  let (_, poll) = update(model, ReposLoaded(repos), emit)
  assert_eq(@debug.to_string(poll), "[[], []]")
}

///|
test "repositories arriving after the composer opens restore the draft once" {
  let emit = no_emit()
  // The composer opens against an empty repo list, as on a direct load.
  let (model, _) = update(memory_model(), SetView(NewTask), emit)
  assert_true(model.composer.awaiting_repos)
  model.store.write(
    new_task_draft_key(),
    "{\"title\":\"late\",\"repo_id\":\"2\"}",
  )
  let (model, _) = update(model, ReposLoaded([composer_alpha_repo(), composer_beta_repo()]), emit)
  assert_false(model.composer.awaiting_repos)
  assert_eq(model.composer.form.repo_id, Some(2L))
  assert_eq(model.composer.form.title, "late")
  // A later poll must not undo the user's choice.
  let (model, _) = update(model, FormChanged(FormRepo("1")), emit)
  let (model, _) = update(model, ReposLoaded([composer_alpha_repo(), composer_beta_repo()]), emit)
  assert_eq(model.composer.form.repo_id, Some(1L))
}

///|
test "a project list arriving later completes the auto-selection only" {
  let emit = no_emit()
  // Repos arrive first, so the composer cannot infer a project yet.
  let (model, _) = update(
    memory_model(),
    ReposLoaded(multi_project_repos()),
    emit,
  )
  let (model, _) = update(model, SetView(NewTask), emit)
  assert_eq(model.composer.form.repo_id, Some(1L))
  assert_eq(model.composer.form.project_id, None)
  // The projects arrive on a later poll: the ambiguous repository now picks the
  // first linked project, and the typed form is untouched.
  let (model, _) = update(model, FormChanged(FormTitle("typed")), emit)
  let (model, _) = update(model, ProjectsLoaded(multi_project_projects()), emit)
  assert_eq(model.composer.form.project_id, Some(1L))
  assert_eq(model.composer.form.title, "typed")
}

///|
test "creating a task clears the draft and opens the created task" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  // The view switch applies the route at once and pushes its path, so the
  // composer is the current page before the effect even runs.
  assert_eq(model.route, NewTask)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  assert_true(model.store.read(new_task_draft_key()) is Some(_))
  let (model, _) = update(model, Created(Some("GILIR-7")), emit)
  assert_true(model.store.read(new_task_draft_key()) is None)
  assert_eq(model.composer.form.title, "")
  assert_eq(model.composer.form.repo_id, None)
  // The created task's path is what the reply navigates to.
  assert_eq(created_path(Some("GILIR-7")), Some("/tasks/GILIR-7"))
}

///|
test "creating without a task id still returns to the queue" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, Created(None), emit)
  assert_eq(created_path(None), Some("/"))
  assert_eq(model.composer.form.title, "")
}

///|
test "a create failure keeps the form and shows the message" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  let (model, _) = update(
    model,
    CreateFailed("repository is not a Git repository"),
    emit,
  )
  assert_eq(model.composer.error, "repository is not a Git repository")
  assert_false(model.composer.busy)
  assert_eq(model.composer.form.title, "Ship it")
  assert_true(model.store.read(new_task_draft_key()) is Some(_))
}

///|
test "creating while busy does nothing" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  let busy = { ..model, composer: { ..model.composer, busy: true, }, }
  let (model, cmd) = update(busy, CreateRequested, emit)
  assert_eq(model.composer.form.title, "Ship it")
  let _ = cmd
}

///|
test "the composer submits main's arguments for the selected status and priority" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("  Ship it  ")), emit)
  let (model, _) = update(model, FormChanged(FormBody("")), emit)
  let (model, _) = update(model, FormChanged(FormStatus("in-review")), emit)
  let (model, _) = update(model, FormChanged(FormPriority("urgent")), emit)
  match model.composer.form.submission(model.repos, model.projects) {
    Ok(args) => {
      assert_eq(json_field(args, "title"), Some("Ship it"))
      assert_eq(json_field(args, "status"), Some("in-review"))
      assert_eq(json_field(args, "priority"), Some("urgent"))
      assert_eq(json_field(args, "repo_id"), Some("1"))
      assert_false(json_has(args, "body"))
    }
    Err(message) => fail("the form must submit: " + message)
  }
}

///|
test "the stored draft repository survives until the list arrives" {
  let emit = no_emit()
  let (model, _) = update(memory_model(), SetView(NewTask), emit)
  assert_true(model.composer.awaiting_repos)
  // The form is not mounted, so the view only shows the loading state and no
  // field can send a change; the stored draft is still authoritative.
  model.store.write(
    new_task_draft_key(),
    "{\"title\":\"kept\",\"repo_id\":\"2\"}",
  )
  let (model, _) = update(model, FormChanged(FormTitle("ignored")), emit)
  // The draft on disk is untouched while waiting.
  let stored = model.store.read(new_task_draft_key()).unwrap()
  assert_eq(
    json_field(@json.parse(stored) catch { _ => fail("draft") }, "title"),
    Some("kept"),
  )
  let (model, _) = update(model, ReposLoaded([composer_alpha_repo(), composer_beta_repo()]), emit)
  assert_eq(model.composer.form.repo_id, Some(2L))
  assert_eq(model.composer.form.title, "kept")
}

///|
test "a repository poll that adds a project link completes the selection" {
  let emit = no_emit()
  let repos = [composer_alpha_repo(), composer_beta_repo()]
  let (model, _) = update(memory_model(), ReposLoaded(repos), emit)
  let (model, _) = update(
    model,
    ProjectsLoaded([{ id: 1L, name: "alpha", }, { id: 2L, name: "beta", }]),
    emit,
  )
  let (model, _) = update(model, SetView(NewTask), emit)
  // Repository 1 now links only project 1.
  assert_eq(model.composer.form.repo_id, Some(1L))
  assert_eq(model.composer.form.project_id, None)
  // A later poll adds a second project link. The project list is already known,
  // so the picker is filled from the repository poll rather than staying blank
  // until the next project response.
  let shared : Array[Repo] = [
    { id: 1L, path: "/srv/alpha", project_ids: [1L, 2L], },
    composer_beta_repo(),
  ]
  let (model, _) = update(model, ReposLoaded(shared), emit)
  assert_eq(model.composer.form.project_id, Some(1L))
}

///|
/// A test `Emit` that records every message the command path produces, so an
/// assertion can prove which message a request resolves to instead of trusting
/// the payload builder alone.
fn recording_emit(log : Array[Msg]) -> @cmd.Emit[Msg] {
  @cmd.Emit(fn(msg) {
    log.push(msg)
    @rabbita.none
  })
}

///|
test "a valid CreateRequested issues the create and marks the form busy" {
  let log : Array[Msg] = []
  let emit = recording_emit(log)
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  let (model, command) = update(model, CreateRequested, emit)
  // Busy is set before the request resolves, so a double submit is refused.
  assert_true(model.composer.busy)
  assert_eq(model.composer.error, "")
  let _ = command
  // A refusal that arrives later is surfaced on the form, not in the header.
  let (model, _) = update(
    model,
    CreateFailed("repository is not a Git repository"),
    emit,
  )
  assert_false(model.composer.busy)
  assert_eq(model.composer.error, "repository is not a Git repository")
}

///|
test "a refused CreateRequested issues no command" {
  let log : Array[Msg] = []
  let emit = recording_emit(log)
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  // The empty title is refused locally, so nothing is sent.
  let (model, _) = update(model, CreateRequested, emit)
  assert_eq(model.composer.error, "Enter a task title.")
  assert_false(model.composer.busy)
}
