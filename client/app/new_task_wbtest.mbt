///|
fn nt_repo(id : Int64, path : String, projects : Array[Int64]) -> Repo {
  { id, path, project_ids: projects }
}

///|
fn nt_project(id : Int64, name : String) -> Project {
  { id, name }
}

///|
/// One repository, one linked project ("alpha").
fn single_project_repos() -> Array[Repo] {
  [nt_repo(1L, "/srv/alpha", [1L])]
}

///|
fn single_project_projects() -> Array[Project] {
  [nt_project(1L, "alpha")]
}

///|
/// A repository shared by two projects, plus a single-project one.
fn multi_project_repos() -> Array[Repo] {
  [nt_repo(1L, "/srv/alpha", [1L, 2L]), nt_repo(2L, "/srv/beta", [3L])]
}

///|
fn multi_project_projects() -> Array[Project] {
  [nt_project(1L, "alpha"), nt_project(2L, "beta"), nt_project(3L, "gamma")]
}

///|
test "the defaults pick the first repository, todo and medium" {
  let defaults = new_task_defaults(default_scope(), single_project_repos())
  assert_eq(defaults.repo_id, Some(1L))
  assert_eq(defaults.status, CreateTodo)
  assert_eq(defaults.priority, @domain.Medium)
  assert_eq(defaults.project_id, None)
}

///|
test "the status filter shapes a creatable default and falls back to todo" {
  let scope : NewTaskScope = {
    ..default_scope(),
    status: Some(@domain.InReview),
  }
  assert_eq(
    new_task_defaults(scope, single_project_repos()).status,
    CreateInReview,
  )
  // A runtime status is not a valid start for a new task.
  let runtime : NewTaskScope = {
    ..default_scope(),
    status: Some(@domain.Blocked(@domain.Manual)),
  }
  assert_eq(
    new_task_defaults(runtime, single_project_repos()).status,
    CreateTodo,
  )
  let scoped : NewTaskScope = { ..default_scope(), priority: Some(@domain.High) }
  assert_eq(
    new_task_defaults(scoped, single_project_repos()).priority,
    @domain.High,
  )
}

///|
test "the project scope narrows the repositories" {
  let scope : NewTaskScope = { ..default_scope(), project: Some(2L) }
  assert_eq(
    new_task_defaults(scope, multi_project_repos()).repo_id,
    Some(1L),
  )
  let only_beta : NewTaskScope = { ..default_scope(), project: Some(3L) }
  assert_eq(
    new_task_defaults(only_beta, multi_project_repos()).repo_id,
    Some(2L),
  )
}

///|
test "a main-written draft restores every field" {
  let stored = NewTaskDraft::from_json(@json.parse(
    "{\"title\":\"T\",\"body\":\"b\",\"status\":\"in-review\",\"priority\":\"high\",\"repo_id\":\"2\",\"project_id\":\"3\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  let form = restore_new_task_form(
    stored,
    new_task_defaults(default_scope(), multi_project_repos()),
    multi_project_repos(),
    multi_project_projects(),
    None,
  )
  assert_eq(form.title, "T")
  assert_eq(form.body, "b")
  assert_eq(form.status, CreateInReview)
  assert_eq(form.priority, @domain.High)
  assert_eq(form.repo_id, Some(2L))
  // Repository 2 links only gamma, so the project is inferred and no stored
  // project is kept.
  assert_eq(form.project_id, Some(3L))
}

///|
test "a numeric id from main's snapshot restores" {
  let stored = NewTaskDraft::from_json(@json.parse(
    "{\"repo_id\":2,\"project_id\":3}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  let form = restore_new_task_form(
    stored,
    new_task_defaults(default_scope(), multi_project_repos()),
    multi_project_repos(),
    multi_project_projects(),
    None,
  )
  assert_eq(form.repo_id, Some(2L))
}

///|
test "corrupt and stale drafts fall back to the defaults" {
  let repos = single_project_repos()
  let projects = single_project_projects()
  let defaults = new_task_defaults(default_scope(), repos)
  // The whole draft is junk.
  assert_true(
    NewTaskDraft::from_json(@json.parse("\"nope\"") catch {
      _ => fail("the fixture must parse")
    }) is None,
  )
  // An unknown status/priority and a deleted repository leave the defaults.
  let stale = NewTaskDraft::from_json(@json.parse(
    "{\"title\":\"kept\",\"status\":\"in-progress\",\"priority\":\"critical\",\"repo_id\":\"99\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  let form = restore_new_task_form(stale, defaults, repos, projects, None)
  assert_eq(form.title, "kept")
  assert_eq(form.status, CreateTodo)
  assert_eq(form.priority, @domain.Medium)
  assert_eq(form.repo_id, Some(1L))
  // Main compares id strings, so "03" must not alias repository 3.
  let repos3 = [nt_repo(3L, "/srv/three", [1L])]
  let padded = NewTaskDraft::from_json(@json.parse(
    "{\"repo_id\":\"03\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  assert_eq(
    restore_new_task_form(
      padded,
      new_task_defaults(default_scope(), repos3),
      repos3,
      projects,
      None,
    ).repo_id,
    Some(3L),
  )
}

///|
test "the draft restores a project only when the repository links it" {
  let repos = multi_project_repos()
  let projects = multi_project_projects()
  let stored = NewTaskDraft::from_json(@json.parse(
    "{\"repo_id\":\"2\",\"project_id\":\"1\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  // Repository 2 links only project 3, so project 1 is dropped. A single
  // linked project is inferred in the view, not stored in the form.
  let form = restore_new_task_form(
    stored,
    new_task_defaults(default_scope(), repos),
    repos,
    projects,
    None,
  )
  assert_eq(form.project_id, None)
  assert_eq(
    inferred_project(repos, projects, form.repo_id).unwrap().name,
    "gamma",
  )
}

///|
test "an ambiguous repository auto-selects the preferred or first project" {
  let repos = multi_project_repos()
  let projects = multi_project_projects()
  let defaults = new_task_defaults(default_scope(), repos)
  // No preference and no stored project: the first linked project wins.
  let form = restore_new_task_form(None, defaults, repos, projects, None)
  assert_eq(form.repo_id, Some(1L))
  assert_eq(form.project_id, Some(1L))
  // The queue's project filter becomes the preferred project.
  let preferred = restore_new_task_form(None, defaults, repos, projects, Some(2L))
  assert_eq(preferred.project_id, Some(2L))
  // An unlinked preference falls back to the first.
  let unlinked = restore_new_task_form(None, defaults, repos, projects, Some(3L))
  assert_eq(unlinked.project_id, Some(1L))
  // A single-project repository never needs a choice.
  let single = restore_new_task_form(
    None,
    new_task_defaults(default_scope(), single_project_repos()),
    single_project_repos(),
    single_project_projects(),
    None,
  )
  assert_eq(single.project_id, None)
  assert_eq(
    inferred_project(
      single_project_repos(),
      single_project_projects(),
      single.repo_id,
    ).unwrap().name,
    "alpha",
  )
}

///|
test "changing the repository clears an unlinked project and re-infers" {
  let repos = multi_project_repos()
  let projects = multi_project_projects()
  let form : NewTaskForm = {
    ..empty_new_task_form(),
    repo_id: Some(1L),
    project_id: Some(1L),
  }
  // Repository 1 links alpha and beta; moving to 2 (gamma only) must clear
  // alpha and keep nothing, because a single linked project is inferred.
  let moved = apply_form_field(form, FormRepo("2"), repos, projects, None)
  assert_eq(moved.repo_id, Some(2L))
  assert_eq(moved.project_id, None)
  // Moving back re-auto-selects the first linked project.
  let back = apply_form_field(moved, FormRepo("1"), repos, projects, None)
  assert_eq(back.project_id, Some(1L))
  // An unknown select value leaves the form on the current repository.
  let junk = apply_form_field(form, FormRepo("99"), repos, projects, None)
  assert_eq(junk.repo_id, None)
  assert_eq(junk.project_id, None)
}

///|
test "unknown select options leave status and priority alone" {
  let form = empty_new_task_form()
  assert_eq(
    apply_form_field(form, FormStatus("in-progress"), [], [], None).status,
    CreateTodo,
  )
  assert_eq(
    apply_form_field(form, FormStatus("done"), [], [], None).status,
    CreateDone,
  )
  assert_eq(
    apply_form_field(form, FormPriority("critical"), [], [], None).priority,
    @domain.Medium,
  )
  assert_eq(
    apply_form_field(form, FormPriority("urgent"), [], [], None).priority,
    @domain.Urgent,
  )
}

///|
test "the submission validates in main's order" {
  let repos = single_project_repos()
  let projects = single_project_projects()
  let blank = empty_new_task_form()
  match blank.submission(repos, projects) {
    Err(message) => assert_eq(message, "Enter a task title.")
    Ok(_) => fail("a blank title must be rejected")
  }
  // Whitespace-only titles count as blank.
  let spaces : NewTaskForm = { ..blank, title: "   " }
  match spaces.submission(repos, projects) {
    Err(message) => assert_eq(message, "Enter a task title.")
    Ok(_) => fail("a whitespace title must be rejected")
  }
  let no_repo : NewTaskForm = { ..blank, title: "T" }
  match no_repo.submission(repos, projects) {
    Err(message) => assert_eq(message, "Choose a repository.")
    Ok(_) => fail("a missing repository must be rejected")
  }
  // A repository that no longer exists is reported the same way.
  let gone : NewTaskForm = { ..no_repo, repo_id: Some(99L) }
  match gone.submission(repos, projects) {
    Err(message) => assert_eq(message, "Choose a repository.")
    Ok(_) => fail("a deleted repository must be rejected")
  }
  // An ambiguous repository requires a project.
  let ambiguous : NewTaskForm = {
    ..empty_new_task_form(),
    title: "T",
    repo_id: Some(1L),
  }
  match ambiguous.submission(multi_project_repos(), multi_project_projects()) {
    Err(message) => assert_eq(message, "Choose a project for this repository.")
    Ok(_) => fail("an ambiguous repository must be rejected")
  }
}

///|
test "the submission sends main's arguments" {
  let repos = single_project_repos()
  let projects = single_project_projects()
  let form : NewTaskForm = {
    ..empty_new_task_form(),
    title: "  Ship it  ",
    body: "# details\n",
    repo_id: Some(1L),
  }
  let args = match form.submission(repos, projects) {
    Ok(value) => value
    Err(message) => fail("the form must submit: " + message)
  }
  assert_eq(json_field(args, "title"), Some("Ship it"))
  assert_eq(json_field(args, "repo_id"), Some("1"))
  assert_eq(json_field(args, "status"), Some("todo"))
  assert_eq(json_field(args, "priority"), Some("medium"))
  assert_eq(json_field(args, "body"), Some("# details\n"))
  // A single-project repository never needs a project argument.
  assert_false(json_has(args, "project_id"))
  // A blank body is omitted, exactly like `if (form.body.trim()) args.body`.
  let no_body : NewTaskForm = { ..form, body: "   " }
  match no_body.submission(repos, projects) {
    Ok(value) => assert_false(json_has(value, "body"))
    Err(message) => fail("the form must submit: " + message)
  }
  // An ambiguous repository sends an explicit project.
  let ambiguous : NewTaskForm = {
    title: "T",
    body: "",
    status: CreateTodo,
    priority: @domain.Medium,
    repo_id: Some(1L),
    project_id: Some(2L),
  }
  match ambiguous.submission(multi_project_repos(), multi_project_projects()) {
    Ok(value) => assert_eq(json_field(value, "project_id"), Some("2"))
    Err(message) => fail("the form must submit: " + message)
  }
}

///|
/// A JSON field rendered as text, so an assertion checks the value rather than
/// the object's key order.
fn json_field(value : @json.Json, name : String) -> String? {
  match value {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::String(text)) => Some(text)
        Some(@json.Json::Number(number, ..)) => Some(number.to_int64().to_string())
        _ => None
      }
    _ => None
  }
}

///|
fn json_has(value : @json.Json, name : String) -> Bool {
  match value {
    @json.Json::Object(fields) => fields.get(name) is Some(_)
    _ => false
  }
}

///|
test "each creatable status and priority submits its wire value" {
  let repos = single_project_repos()
  let projects = single_project_projects()
  for status in creatable_statuses() {
    for priority in creatable_priorities() {
      let form : NewTaskForm = {
        ..empty_new_task_form(),
        title: "T",
        repo_id: Some(1L),
        status,
        priority,
      }
      match form.submission(repos, projects) {
        Ok(value) => {
          assert_eq(json_field(value, "status"), Some(status.wire()))
          assert_eq(json_field(value, "priority"), Some(priority.to_string()))
        }
        Err(message) => fail("the form must submit: " + message)
      }
    }
  }
}

///|
test "the draft snapshot is the form with string ids" {
  let form : NewTaskForm = {
    title: "T",
    body: "b",
    status: CreateInReview,
    priority: @domain.High,
    repo_id: Some(2L),
    project_id: None,
  }
  let payload = encode_new_task_draft(form).to_json()
  assert_eq(json_field(payload, "title"), Some("T"))
  assert_eq(json_field(payload, "body"), Some("b"))
  assert_eq(json_field(payload, "status"), Some("in-review"))
  assert_eq(json_field(payload, "priority"), Some("high"))
  assert_eq(json_field(payload, "repo_id"), Some("2"))
  assert_eq(json_field(payload, "project_id"), Some(""))
}

///|
test "the repository fallback runs before the stored project is claimed" {
  // The draft names a deleted repository and project 2. The fallback repository
  // links projects 1 and 2, so project 2 must survive: main falls back to the
  // first repository before it checks whether the stored project is linked.
  let repos = multi_project_repos()
  let projects = multi_project_projects()
  let stored = NewTaskDraft::from_json(@json.parse(
    "{\"repo_id\":\"99\",\"project_id\":\"2\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  let form = restore_new_task_form(
    stored,
    new_task_defaults(default_scope(), repos),
    repos,
    projects,
    None,
  )
  assert_eq(form.repo_id, Some(1L))
  assert_eq(form.project_id, Some(2L))
}

///|
test "a stored project the fallback repository does not link is cleared" {
  let repos = [nt_repo(1L, "/srv/alpha", [1L]), nt_repo(2L, "/srv/beta", [3L])]
  let projects = multi_project_projects()
  let stored = NewTaskDraft::from_json(@json.parse(
    "{\"repo_id\":\"99\",\"project_id\":\"2\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  let form = restore_new_task_form(
    stored,
    new_task_defaults(default_scope(), repos),
    repos,
    projects,
    None,
  )
  assert_eq(form.repo_id, Some(1L))
  // Repository 1 links only project 1, so project 2 is dropped and inferred.
  assert_eq(form.project_id, None)
  assert_eq(
    inferred_project(repos, projects, form.repo_id).unwrap().name,
    "alpha",
  )
}

///|
test "the draft status must be one of the four exact values" {
  let repos = single_project_repos()
  let projects = single_project_projects()
  let defaults = new_task_defaults(default_scope(), repos)
  // `todo.queued` is a leaf but not a creatable option, so main's
  // `includes(stored.status)` rejects it.
  let stored = NewTaskDraft::from_json(@json.parse(
    "{\"status\":\"todo.queued\"}",
  ) catch {
    _ => fail("the fixture must parse")
  })
  assert_eq(
    restore_new_task_form(stored, defaults, repos, projects, None).status,
    CreateTodo,
  )
  // The other three creatable values restore.
  for status in creatable_statuses() {
    let stored = NewTaskDraft::from_json(@json.parse(
      "{\"status\":\"" + status.wire() + "\"}",
    ) catch {
      _ => fail("the fixture must parse")
    })
    assert_eq(
      restore_new_task_form(stored, defaults, repos, projects, None).status,
      status,
    )
  }
}

///|
test "the submission trims exactly like JavaScript" {
  let repos = single_project_repos()
  let projects = single_project_projects()
  // JavaScript's trim strips NBSP and the BOM; MoonBit's `trim` follows
  // Unicode `White_Space`, which misses the BOM (and would keep NBSP in some
  // implementations). A title of only those characters is blank in main.
  let nbsp : NewTaskForm = {
    ..empty_new_task_form(),
    title: "\u{00A0}",
    repo_id: Some(1L),
  }
  match nbsp.submission(repos, projects) {
    Err(message) => assert_eq(message, "Enter a task title.")
    Ok(_) => fail("an NBSP-only title is blank in JavaScript")
  }
  let bom : NewTaskForm = { ..nbsp, title: "\u{FEFF}" }
  match bom.submission(repos, projects) {
    Err(message) => assert_eq(message, "Enter a task title.")
    Ok(_) => fail("a BOM-only title must be rejected")
  }
  // The same applies to the body: whitespace-only is omitted, while a real
  // body is sent untrimmed.
  let blank_body : NewTaskForm = { ..nbsp, title: "T", body: "\u{FEFF}  \u{00A0}" }
  match blank_body.submission(repos, projects) {
    Ok(args) => assert_false(json_has(args, "body"))
    Err(message) => fail("the form must submit: " + message)
  }
  let body : NewTaskForm = { ..blank_body, body: "\u{00A0}real" }
  match body.submission(repos, projects) {
    Ok(args) => assert_eq(json_field(args, "body"), Some("\u{00A0}real"))
    Err(message) => fail("the form must submit: " + message)
  }
}
