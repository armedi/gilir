///|
/// Task creation rules from main's `CreateTask`: validation order, the codes,
/// and the exact messages for an unknown project, a repository that is not
/// linked, a zero-link repository and an un-creatable status.

///|
async test "create validates project, repo linkage and status like main" {
  let dir = @fs.tmpdir(prefix="gilir-create-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Core")
  let other = store.create_project("user", "Other")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="create-repo"))

  let create = fn(params : CreateTaskParams) raise @protocol.AppError {
    let _ = store.create_task("user", params)
  }
  // A blank title is main's "task title is required".
  let blank = mutation_error(fn() raise @protocol.AppError {
    create({
      project_id: Some(project.id),
      repo_id: repo.id,
      title: "  \t ",
      body: "",
      status: None,
      priority: None,
    })
  })
  assert_eq(blank.code(), "invalid")
  assert_eq(blank.message(), "task title is required")
  // An unknown project is not found, and it is checked before the repository.
  let missing_project = mutation_error(fn() raise @protocol.AppError {
    create({
      project_id: Some(99999L),
      repo_id: 4242L,
      title: "missing project",
      body: "",
      status: None,
      priority: None,
    })
  })
  assert_eq(missing_project.code(), "not_found")
  assert_eq(missing_project.message(), "project 99999")
  // A repository not linked to the project is invalid, naming both.
  let unlinked = mutation_error(fn() raise @protocol.AppError {
    create({
      project_id: Some(other.id),
      repo_id: repo.id,
      title: "wrong project",
      body: "",
      status: None,
      priority: None,
    })
  })
  assert_eq(unlinked.code(), "invalid")
  assert_eq(
    unlinked.message(),
    "repository \{repo.id} does not belong to project \{other.id}",
  )
  // An un-creatable status echoes what the caller asked for.
  for requested in [@domain.InProgress(@domain.Running), @domain.Waiting(@domain.Idle), @domain.Blocked(@domain.Manual), @domain.Todo(@domain.ChangesRequested)] {
    let caught = mutation_error(fn() raise @protocol.AppError {
      create({
        project_id: Some(project.id),
        repo_id: repo.id,
        title: "bad status",
        body: "",
        status: Some(requested),
        priority: None,
      })
    })
    assert_eq(caught.code(), "invalid")
    assert_eq(
      caught.message(),
      "a task cannot be created as \{@protocol.quote(requested.to_string())}; use backlog, todo, in-review or done",
    )
  }
}

///|
async test "a repo in several projects must be named, one with none is a conflict" {
  let dir = @fs.tmpdir(prefix="gilir-create-links-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  let first = store.create_project("user", "First")
  let second = store.create_project("user", "Second")
  let repo = store.add_repo("user", Some(first.id), git_repo(dir, name="shared-repo"))
  let _ = store.link_repo("user", repo.id, second.id)
  // Without a project, a repo linked twice lists every project, as main's %v.
  let ambiguous = mutation_error(fn() raise @protocol.AppError {
    let _ = store.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: "ambiguous",
      body: "",
      status: None,
      priority: None,
    })
  })
  assert_eq(ambiguous.code(), "invalid")
  assert_eq(
    ambiguous.message(),
    "project_id is required: repository \{repo.id} belongs to projects [\{first.id} \{second.id}]",
  )

  // A repo linked to zero projects is a conflict, not the several-project error.
  let lonely = store.add_repo("user", Some(first.id), git_repo(dir, name="lonely-repo"))
  store.exec(
    "DELETE FROM project_repos WHERE repo_id = \{lonely.id}",
  )
  let no_link = mutation_error(fn() raise @protocol.AppError {
    let _ = store.create_task("user", {
      project_id: None,
      repo_id: lonely.id,
      title: "lonely",
      body: "",
      status: None,
      priority: None,
    })
  })
  assert_eq(no_link.code(), "conflict")
  assert_eq(
    no_link.message(),
    "repository \{lonely.id} is not linked to any project",
  )
  store.close()
}
