///|
/// Repository and project parity: canonical Git roots, duplicate registration,
/// auto-project naming, many-to-many links, deletion invariants, list order,
/// and main's error messages. Scenarios follow main's `repos_test.go` and
/// `store_test.go`, asserting observable outcomes.

///|
/// A fresh Git work tree at `<parent>/<name>` containing `sub/deep`, like
/// main's `newGitRepo`. Returns the symlink-resolved root, which is exactly
/// what `add_repo` stores when handed any path inside it.
async fn git_repo(parent : String, name? : String = "repo") -> String raise {
  let root = parent + "/" + name
  @fs.mkdir(root + "/sub/deep", permission=0o755, recursive=true, allow_exist=true)
  let (code, output) = @process.collect_output_merged("git", [
    "init", "-q", root,
  ]) catch {
    _ => fail("cannot run git init for \{root}")
  }
  if code != 0 {
    fail("git init \{root} exited \{code}: \{output.text()}")
  }
  @fs.realpath(root)
}

///|
/// `add_repo`'s error, or `None` when it succeeds.
async fn add_error(
  store : Store,
  project_id : Int64?,
  path : String,
  actor? : String = "alice",
) -> @protocol.AppError? {
  let _ = store.add_repo(actor, project_id, path) catch {
    error => return Some(error)
  }
  None
}

///|
/// The number of activity rows of one kind after the beginning of the feed.
fn kind_count(store : Store, kind : String) -> Int raise @protocol.AppError {
  let mut total = 0
  for item in store.activity_after(0L, 1000) {
    if item.kind == kind {
      total = total + 1
    }
  }
  total
}

///|
/// Find a project's name by id from the listing.
fn project_named(store : Store, id : Int64) -> String raise @protocol.AppError {
  for project in store.list_projects() {
    if project.id == id {
      return project.name
    }
  }
  raise @protocol.Internal("project \{id} is missing from the listing")
}

///|
async test "add_repo auto-creates projects and disambiguates names" {
  let dir = @fs.tmpdir(prefix="gilir-repos-auto-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()

  let first_root = git_repo(dir, name="p1/repo")
  let first = store.add_repo("alice", None, first_root + "/sub")
  assert_eq(first.path, first_root)
  assert_eq(first.project_ids.length(), 1)
  assert_eq(project_named(store, first.project_ids[0]), "repo")
  let listed = store.list_repos(Some(first.project_ids[0]))
  assert_eq(listed.length(), 1)
  assert_eq(listed[0].id, first.id)

  let second = store.add_repo("alice", None, git_repo(dir, name="p2/repo"))
  let second_name = project_named(store, second.project_ids[0])
  assert_eq(second_name, "p2/repo")
  assert_true(first.project_ids[0] != second.project_ids[0])

  // Pre-claim the parent-qualified name so the numeric fallback is used.
  let _ = store.create_project("alice", "p3/repo")
  let third = store.add_repo("alice", None, git_repo(dir, name="p3/repo"))
  assert_eq(project_named(store, third.project_ids[0]), "repo-2")

  let _ = store.create_project("alice", "p4/repo")
  let fourth = store.add_repo("alice", None, git_repo(dir, name="p4/repo"))
  assert_eq(project_named(store, fourth.project_ids[0]), "repo-3")

  let projects_before = store.list_projects().length()
  let duplicate = add_error(store, None, first_root)
  let expected = "repository \"" + first_root +
    "\" is already registered as repo " + first.id.to_string()
  assert_true(
    duplicate is Some(@protocol.Conflict(message)) && message == expected,
  )
  assert_eq(store.list_projects().length(), projects_before)
  assert_eq(kind_count(store, "repo.added"), 4)
}

///|
async test "add_repo canonicalizes the path" {
  let dir = @fs.tmpdir(prefix="gilir-repos-canonical-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("alice", "Canonical")

  // A subdirectory resolves to the work-tree root.
  let root = git_repo(dir, name="sub-root")
  let from_sub = store.add_repo("alice", Some(project.id), root + "/sub/deep")
  assert_eq(from_sub.path, root)

  // A symlink resolves to its target's root.
  let linked_root = git_repo(dir, name="linked")
  @fs.symlink(target=linked_root + "/sub", dir + "/link")
  let from_link = store.add_repo("alice", Some(project.id), dir + "/link/deep")
  assert_eq(from_link.path, linked_root)

  // Re-adding the same root through the symlink, under the original project
  // and under a different explicit one, is the same conflict and writes
  // nothing.
  let other_project = store.create_project("alice", "Other")
  let cursor = store.latest_activity_id()
  let duplicate_here = add_error(store, Some(project.id), dir + "/link")
  let duplicate_there = add_error(store, Some(other_project.id), dir + "/link/deep")
  for duplicate in [duplicate_here, duplicate_there] {
    let expected = "repository \"" + linked_root +
      "\" is already registered as repo " + from_link.id.to_string()
    assert_true(
      duplicate is Some(@protocol.Conflict(message)) && message == expected,
    )
  }
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.list_repos(Some(other_project.id)).length(), 0)
  assert_eq(store.repo_by_id(from_link.id).project_ids, [project.id])

  // A path with a `..` through a component that does not exist still cleans
  // lexically before resolution.
  let lexical_root = git_repo(dir, name="lexical")

  // A relative path resolves against the process working directory.
  let relative_root = git_repo(dir, name="relative")
  let cwd = @env.current_dir().unwrap()
  let depth = cwd.split("/").filter(fn(part) { part.length() > 0 }).count()
  let mut prefix = ""
  let mut step = 0
  while step < depth {
    prefix = prefix + "../"
    step = step + 1
  }
  let from_relative = store.add_repo(
    "alice", Some(project.id), prefix + relative_root[1:].to_owned(),
  )
  assert_eq(from_relative.path, relative_root)

  // A plain directory is not a work tree.
  let plain = dir + "/plain"
  @fs.mkdir(plain, permission=0o755, recursive=true, allow_exist=true)
  let non_git = add_error(store, Some(project.id), plain)
  match non_git {
    Some(@protocol.Invalid(message)) => {
      assert_true(message.has_prefix("\{plain.escape()} is not inside a Git work tree: "))
      assert_true(message.contains("not a git repository"))
    }
    other => fail("plain directory error = " + message_of(other))
  }

  // A file inside a work tree is not a directory.
  @fs.write_file(root + "/README", "notes")
  let file = add_error(store, Some(project.id), root + "/README")
  assert_true(file is Some(@protocol.Invalid("repository path is not a directory")))

  // A missing path cannot be resolved.
  let missing = add_error(store, Some(project.id), dir + "/absent")
  match missing {
    Some(@protocol.Invalid(message)) =>
      assert_true(message.has_prefix("resolve repository path: "))
    other => fail("missing path error = " + message_of(other))
  }

  // The `.git` directory and a bare repository both refuse `--show-toplevel`.
  let dot_git = add_error(store, Some(project.id), root + "/.git")
  match dot_git {
    Some(@protocol.Invalid(message)) =>
      assert_true(message.contains("must be run in a work tree"))
    other => fail(".git error = " + message_of(other))
  }
  let bare = dir + "/bare.git"
  @fs.mkdir(bare, permission=0o755, recursive=true, allow_exist=true)
  let _ = @process.collect_output_merged("git", ["init", "-q", "--bare", bare])
  let bare_error = add_error(store, Some(project.id), bare)
  match bare_error {
    Some(@protocol.Invalid(message)) =>
      assert_true(message.contains("must be run in a work tree"))
    other => fail("bare repository error = " + message_of(other))
  }

  // A blank path is refused before any filesystem work.
  let blank = add_error(store, Some(project.id), "   ")
  assert_true(blank is Some(@protocol.Invalid("repository path is required")))

  // Lexical cleaning happens before symlink resolution, as on main: a `..`
  // through a component that does not exist still resolves to the cleaned
  // path, while `link/..` cleans to the directory containing the link (which
  // is not a work tree).
  let dotted = store.add_repo(
    "alice", Some(project.id), dir + "/missing/../lexical",
  )
  assert_eq(dotted.path, lexical_root)
  let via_link_parent = add_error(store, Some(project.id), dir + "/link/..")
  match via_link_parent {
    Some(@protocol.Invalid(message)) =>
      assert_true(message.contains("is not inside a Git work tree"))
    other => fail("link/.. error = " + message_of(other))
  }

  // An embedded NUL is refused before it reaches the OS as a C string, so it
  // cannot silently truncate to a real path.
  let nul = add_error(store, Some(project.id), "nul\u{00}bad")
  match nul {
    Some(@protocol.Invalid(message)) =>
      assert_true(message.contains("invalid argument"))
    other => fail("NUL path error = " + message_of(other))
  }

  // Only the five canonical successes were registered, and no failed attempt
  // wrote a row.
  assert_eq(store.list_repos(None).map(fn(repo) { repo.path }), [
    root, linked_root, relative_root, lexical_root,
  ])
}

///|
async test "add_repo validates the project before writing" {
  let dir = @fs.tmpdir(prefix="gilir-repos-project-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let root = git_repo(dir, name="valid")

  // A negative project is refused before the path is inspected.
  let negative = add_error(store, Some(-1L), dir + "/not-a-repo")
  assert_true(
    negative is Some(@protocol.Invalid("project must be a non-negative ID")),
  )

  let cursor = store.latest_activity_id()
  let missing = add_error(store, Some(99999L), root)
  assert_true(missing is Some(@protocol.NotFound("project 99999")))
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.list_repos(None).length(), 0)

  // A zero project means "choose one", exactly like an absent project.
  let auto = store.add_repo("alice", Some(0L), root)
  assert_eq(auto.project_ids.length(), 1)
  assert_eq(project_named(store, auto.project_ids[0]), "valid")

  let blank_actor = add_error(store, None, root, actor="  ")
  assert_true(
    blank_actor is Some(@protocol.Invalid("actor must be non-empty")),
  )
}

///|
/// A valid Unicode name ending in a supplementary character must be stored,
/// not abort the process: `trim_unicode_space` walks UTF-16 units and cannot
/// decode the trailing low surrogate.
async test "unicode names survive trimming" {
  let dir = @fs.tmpdir(prefix="gilir-repos-unicode-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("alice", "core\u{1FAB6}")
  assert_eq(project.name, "core\u{1FAB6}")
  let repo = store.add_repo(
    "alice", Some(project.id), git_repo(dir, name="feather\u{1FAB6}"),
  )
  assert_eq(path_base(repo.path), "feather\u{1FAB6}")
  // Leading and trailing ordinary white space still trims around it.
  let trimmed = store.create_project("alice", "  care\u{1FAB6}  ")
  assert_eq(trimmed.name, "care\u{1FAB6}")
}

///|
async test "link and unlink are many-to-many" {
  let dir = @fs.tmpdir(prefix="gilir-repos-links-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project_a = store.create_project("alice", "A")
  let project_b = store.create_project("alice", "B")
  let repo = store.add_repo("alice", Some(project_a.id), git_repo(dir))
  assert_eq(repo.project_ids, [project_a.id])

  let linked = store.link_repo("alice", repo.id, project_b.id)
  assert_eq(linked.project_ids, [project_a.id, project_b.id])
  assert_eq(linked.path, repo.path)
  assert_eq(kind_count(store, "repo.linked"), 1)
  // A duplicate link is a silent no-op.
  let again = store.link_repo("alice", repo.id, project_b.id)
  assert_eq(again.project_ids, [project_a.id, project_b.id])
  assert_eq(kind_count(store, "repo.linked"), 1)

  for project_id in [project_a.id, project_b.id] {
    let scoped = store.list_repos(Some(project_id))
    assert_eq(scoped.length(), 1)
    assert_eq(scoped[0].id, repo.id)
    assert_eq(scoped[0].project_ids, [project_a.id, project_b.id])
  }
  let global = store.list_repos(None)
  assert_eq(global.length(), 1)
  assert_eq(global[0].id, repo.id)
  assert_eq(global[0].project_ids, [project_a.id, project_b.id])

  let unlinked = store.unlink_repo("alice", repo.id, project_b.id)
  assert_eq(unlinked.project_ids, [project_a.id])
  assert_eq(kind_count(store, "repo.unlinked"), 1)
  // Unlinking an absent pair is a silent no-op.
  let again = store.unlink_repo("alice", repo.id, project_b.id)
  assert_eq(again.project_ids, [project_a.id])
  assert_eq(kind_count(store, "repo.unlinked"), 1)

  // The last link may not be removed.
  let last = try {
    let _ = store.unlink_repo("alice", repo.id, project_a.id)
    None
  } catch {
    error => Some(error)
  }
  let expected_last = "repository " + repo.id.to_string() +
    " must remain linked to at least one project"
  assert_true(
    last is Some(@protocol.Conflict(message)) && message == expected_last,
  )
  let remaining = store.list_repos(None)
  assert_eq(remaining.length(), 1)
  assert_eq(remaining[0].id, repo.id)
  assert_eq(remaining[0].project_ids, [project_a.id])

  // Validation keeps main's per-field order and messages.
  let blank_actor = try {
    let _ = store.link_repo(" ", repo.id, project_b.id)
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    blank_actor is Some(@protocol.Invalid("actor must be non-empty")),
  )
  let missing_repo = try {
    let _ = store.link_repo("alice", 99999L, project_b.id)
    None
  } catch {
    error => Some(error)
  }
  assert_true(missing_repo is Some(@protocol.NotFound("repository 99999")))
  let missing_project = try {
    let _ = store.link_repo("alice", repo.id, 99999L)
    None
  } catch {
    error => Some(error)
  }
  assert_true(missing_project is Some(@protocol.NotFound("project 99999")))
  // The repository is reported first when both are missing.
  let both_missing = try {
    let _ = store.unlink_repo("alice", 99999L, 99999L)
    None
  } catch {
    error => Some(error)
  }
  assert_true(both_missing is Some(@protocol.NotFound("repository 99999")))
  let zero_repo = try {
    let _ = store.link_repo("alice", 0L, project_b.id)
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    zero_repo is Some(@protocol.Invalid("repository must be a positive ID")),
  )
  let zero_project = try {
    let _ = store.unlink_repo("alice", repo.id, 0L)
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    zero_project is Some(@protocol.Invalid("project must be a positive ID")),
  )
}

///|
async test "deleting a project keeps repositories linked elsewhere" {
  let dir = @fs.tmpdir(prefix="gilir-repos-delete-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project_a = store.create_project("alice", "A")
  let project_b = store.create_project("alice", "B")
  let project_c = store.create_project("alice", "C")
  let repo = store.add_repo("alice", Some(project_a.id), git_repo(dir))
  let _ = store.link_repo("alice", repo.id, project_b.id)

  // A shares the repository with B, so deleting A drops only A's link row.
  store.delete_project("alice", project_a.id)
  let repos = store.list_repos(None)
  assert_eq(repos.length(), 1)
  assert_eq(repos[0].id, repo.id)
  assert_eq(repos[0].project_ids, [project_b.id])
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM project_repos WHERE project_id = " +
      project_a.id.to_string(),
      "orphan check",
    ),
    0L,
  )

  // Deleting B would orphan the repository, and a refusal writes nothing.
  let refused_cursor = store.latest_activity_id()
  let orphan = try {
    store.delete_project("alice", project_b.id)
    None
  } catch {
    error => Some(error)
  }
  assert_eq(store.latest_activity_id(), refused_cursor)
  let expected_orphan = "project " + project_b.id.to_string() +
    " owns the only link for 1 repositories"
  assert_true(
    orphan is Some(@protocol.Conflict(message)) && message == expected_orphan,
  )
  assert_eq(store.list_repos(Some(project_b.id)).length(), 1)

  // With a third link, B is deletable.
  let _ = store.link_repo("alice", repo.id, project_c.id)
  store.delete_project("alice", project_b.id)
  assert_eq(store.list_repos(None)[0].project_ids, [project_c.id])

  // C now owns the only link: neither an unlink nor a delete may remove it.
  let unlink_last = try {
    let _ = store.unlink_repo("alice", repo.id, project_c.id)
    None
  } catch {
    error => Some(error)
  }
  assert_true(unlink_last is Some(@protocol.Conflict(_)))
  let delete_last = try {
    store.delete_project("alice", project_c.id)
    None
  } catch {
    error => Some(error)
  }
  assert_true(delete_last is Some(@protocol.Conflict(_)))

  // Removing the repository clears both project views.
  store.remove_repo("alice", repo.id)
  assert_eq(store.list_repos(None).length(), 0)
  assert_eq(store.list_repos(Some(project_c.id)).length(), 0)
  assert_eq(kind_count(store, "repo.removed"), 1)
  store.delete_project("alice", project_c.id)

  // Each deleted project recorded exactly its own id and project.
  let deleted = store.activity_after(0L, 100).filter(fn(item) {
    item.kind == "project.deleted"
  })
  assert_eq(
    deleted.map(fn(item) { item.project_id.unwrap() }),
    [project_a.id, project_b.id, project_c.id],
  )
  for item in deleted {
    let id = item.project_id.unwrap()
    assert_eq(item.data, @json.Json::object({
      "id": @json.Json::number(id.to_double()),
    }))
  }
}

///|
async test "tasks block unlink, removal and project deletion" {
  let dir = @fs.tmpdir(prefix="gilir-repos-tasks-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project_a = store.create_project("alice", "A")
  let project_b = store.create_project("alice", "B")
  let repo = store.add_repo("alice", Some(project_a.id), git_repo(dir))
  let _ = store.link_repo("alice", repo.id, project_b.id)
  let _ = store.create_task("alice", {
    project_id: Some(project_a.id),
    repo_id: repo.id,
    title: "uses repo",
    body: "",
    status: None,
    priority: None,
  })

  // The task blocks unlinking A from the repository.
  let blocked_unlink = try {
    let _ = store.unlink_repo("alice", repo.id, project_a.id)
    None
  } catch {
    error => Some(error)
  }
  let expected_unlink = "repository " + repo.id.to_string() +
    " still has tasks in project " + project_a.id.to_string()
  assert_true(
    blocked_unlink
    is Some(@protocol.Conflict(message)) && message == expected_unlink,
  )
  let repos = store.list_repos(None)
  assert_eq(repos.length(), 1)
  assert_eq(repos[0].project_ids, [project_a.id, project_b.id])

  // B has no tasks, so its link can go.
  let unlinked = store.unlink_repo("alice", repo.id, project_b.id)
  assert_eq(unlinked.project_ids, [project_a.id])

  let blocked_remove = try {
    store.remove_repo("alice", repo.id)
    None
  } catch {
    error => Some(error)
  }
  let expected_remove = "repository " + repo.id.to_string() +
    " still has dependent tasks"
  assert_true(
    blocked_remove
    is Some(@protocol.Conflict(message)) && message == expected_remove,
  )
  let blocked_delete = try {
    store.delete_project("alice", project_a.id)
    None
  } catch {
    error => Some(error)
  }
  let expected_delete = "project " + project_a.id.to_string() +
    " still has dependent tasks"
  assert_true(
    blocked_delete
    is Some(@protocol.Conflict(message)) && message == expected_delete,
  )

  // A single-link repository with no tasks may be removed, but not unlinked.
  let single = store.add_repo("alice", Some(project_a.id), git_repo(dir, name="single"))
  let unlink_single = try {
    let _ = store.unlink_repo("alice", single.id, project_a.id)
    None
  } catch {
    error => Some(error)
  }
  assert_true(unlink_single is Some(@protocol.Conflict(_)))
  let found = store.list_repos(Some(project_a.id)).filter(fn(candidate) {
    candidate.id == single.id
  })
  assert_eq(found.length(), 1)
  assert_eq(found[0].project_ids, [project_a.id])
  store.remove_repo("alice", single.id)
}

///|
async test "lists follow registration order" {
  let dir = @fs.tmpdir(prefix="gilir-repos-order-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()

  // Projects list by id even when the names sort differently.
  let project_b = store.create_project("alice", "b")
  let project_a = store.create_project("alice", "a")
  let project_c = store.create_project("alice", "c")
  assert_eq(store.list_projects().map(fn(p) { p.name }), ["b", "a", "c"])

  // Repos list by id even when the paths sort differently.
  let zed = store.add_repo("alice", Some(project_b.id), git_repo(dir, name="z/repo"))
  let mid = store.add_repo("alice", Some(project_b.id), git_repo(dir, name="m/repo"))
  let first = store.add_repo("alice", Some(project_a.id), git_repo(dir, name="a/repo"))
  let _ = store.link_repo("alice", first.id, project_b.id)

  let global = store.list_repos(None)
  assert_eq(global.map(fn(repo) { repo.id }), [zed.id, mid.id, first.id])
  let scoped_a = store.list_repos(Some(project_a.id))
  assert_eq(scoped_a.map(fn(repo) { repo.id }), [first.id])
  let scoped_b = store.list_repos(Some(project_b.id))
  assert_eq(scoped_b.map(fn(repo) { repo.id }), [zed.id, mid.id, first.id])
  assert_eq(store.list_repos(Some(project_c.id)).length(), 0)
  assert_eq(
    store.list_repos(Some(0L)).map(fn(repo) { repo.id }),
    global.map(fn(repo) { repo.id }),
  )
  let negative = try {
    let _ = store.list_repos(Some(-1L))
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    negative is Some(@protocol.Invalid("project must be a non-negative ID")),
  )
}

///|
test "project names and ids use main's messages" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("alice", "Core")

  let duplicate = try {
    let _ = store.create_project("alice", "  Core  ")
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    duplicate
    is Some(@protocol.Conflict("project name \"Core\" is already in use")),
  )
  let other = store.create_project("alice", "Other")
  let rename_taken = try {
    let _ = store.rename_project("alice", other.id, "Core")
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    rename_taken
    is Some(@protocol.Conflict("project name \"Core\" is already in use")),
  )
  let blank_create = try {
    let _ = store.create_project("alice", "   ")
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    blank_create is Some(@protocol.Invalid("project name is required")),
  )
  let blank_rename = try {
    let _ = store.rename_project("alice", project.id, "   ")
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    blank_rename is Some(@protocol.Invalid("project name is required")),
  )
  let zero_rename = try {
    let _ = store.rename_project("alice", 0L, "Next")
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    zero_rename is Some(@protocol.Invalid("project must be a positive ID")),
  )
  let zero_delete = try {
    store.delete_project("alice", 0L)
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    zero_delete is Some(@protocol.Invalid("project must be a positive ID")),
  )
  let zero_remove = try {
    store.remove_repo("alice", 0L)
    None
  } catch {
    error => Some(error)
  }
  assert_true(
    zero_remove is Some(@protocol.Invalid("repository must be a positive ID")),
  )
  // A rename to the current name stays a silent no-op.
  let cursor = store.latest_activity_id()
  let same = store.rename_project("alice", project.id, "Core")
  assert_eq(same.name, "Core")
  assert_eq(store.latest_activity_id(), cursor)
}

///|
test "path helpers follow filepath.Base and Dir" {
  assert_eq(path_base("/a/b"), "b")
  assert_eq(path_base("/a/b/"), "b")
  assert_eq(path_base("/"), "/")
  assert_eq(path_base(""), ".")
  assert_eq(path_base("a"), "a")
  assert_eq(path_dir("/a/b"), "/a")
  // A trailing separator belongs to the last element, so Go keeps `b`.
  assert_eq(path_dir("/a/b/"), "/a/b")
  assert_eq(path_dir("/a"), "/")
  assert_eq(path_dir("/"), "/")
  assert_eq(path_dir(""), ".")
  assert_eq(path_dir("a"), ".")
  // Lexical cleaning matches `filepath.Clean`.
  assert_eq(clean_path("/a//b"), "/a/b")
  assert_eq(clean_path("a/./b"), "a/b")
  assert_eq(clean_path("a/../b"), "b")
  assert_eq(clean_path("/.."), "/")
  assert_eq(clean_path("../a"), "../a")
  assert_eq(clean_path(""), ".")
  assert_eq(clean_path("/"), "/")
  assert_eq(clean_path("/a/b/"), "/a/b")
  // `filepath.Join` cleans, so `.` folds away instead of forming `p2/.`.
  assert_eq(join_path("p2", "."), "p2")
  assert_eq(join_path("p2", ".."), ".")
  // Go's `%q` quoting, which the duplicate messages use.
  assert_eq(quote_text("/tmp/repo"), "\"/tmp/repo\"")
  assert_eq(quote_text("a\tb"), "\"a\\tb\"")
  assert_eq(quote_text("bell\u{07}"), "\"bell\\a\"")
  assert_eq(quote_text("del\u{7F}"), "\"del\\x7f\"")
}

///|
/// `task.list` returns creation order, as main's `ORDER BY seq`; the dashboard
/// applies its own display sort on top. Mixed priorities must not reorder the
/// result.
async test "task listing follows creation order" {
  let dir = @fs.tmpdir(prefix="gilir-repos-task-order-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("alice", "Queue")
  let repo = store.add_repo("alice", Some(project.id), git_repo(dir))
  let created : Array[@domain.TaskId] = []
  for (title, priority) in [
    ("first", @domain.Low),
    ("second", @domain.Urgent),
    ("third", @domain.Medium),
    ("fourth", @domain.High),
  ] {
    let task = store.create_task("alice", {
      project_id: None,
      repo_id: repo.id,
      title,
      body: "",
      status: None,
      priority: Some(priority),
    })
    created.push(task.id)
  }
  let listed = store.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  assert_eq(listed.map(fn(task) { task.id }), created)
}

///|
test "absolute paths are cleaned like filepath.Abs" {
  assert_eq(absolute_path("/a//b/./c") catch { _ => "err" }, "/a/b/c")
  assert_eq(absolute_path("/a/b/../c") catch { _ => "err" }, "/a/c")
  // A relative path is joined to the working directory and cleaned.
  let cwd = @env.current_dir().unwrap()
  assert_eq(absolute_path("a/../b") catch { _ => "err" }, cwd + "/b")
  assert_eq(absolute_path(".") catch { _ => "err" }, cwd)
}
