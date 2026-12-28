///|
async test "project, repo and task lifecycle" {
  let dir = @fs.tmpdir(prefix="gilir-store-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Core")
  assert_eq(project.name, "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/repo")
  assert_eq(repo.project_ids.length(), 1)
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "First",
    body: "body",
    status: Some(Todo),
    priority: Some(High),
  })
  assert_eq(task.status, Todo)
  let queued = store.list_tasks()
  assert_eq(queued.length(), 1)
  let blocked = store.block("user", task.id, "needs input")
  assert_eq(blocked.status, Blocked)
  assert_eq(blocked.status_detail, "needs input")
  let unblocked = store.unblock("user", task.id, None)
  assert_eq(unblocked.status, Todo)
  let reviewing = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
    message: None,
  })
  assert_eq(reviewing.status, InReview)
  let approved = store.review("user", task.id, true, None)
  assert_eq(approved.status, Done)
}

///|
async test "dependency cycles are rejected" {
  let dir = @fs.tmpdir(prefix="gilir-dag-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/repo2")
  let a = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "a",
    body: "",
    status: Some(Todo),
    priority: None,
  })
  let b = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "b",
    body: "",
    status: Some(Todo),
    priority: None,
  })
  store.set_dependency("user", a.id, b.id, true)
  let refused = try {
    store.set_dependency("user", b.id, a.id, true)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(refused)
}

///|
async test "deleting a blocker is refused and comments are validated" {
  let dir = @fs.tmpdir(prefix="gilir-delete-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "D")
  let repo = store.register_repo_root(
    "user",
    Some(project.id),
    "/srv/delete-repo",
  )
  let blocker = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocker",
    body: "",
    status: None,
    priority: None,
  })
  let dependent = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "dependent",
    body: "",
    status: None,
    priority: None,
  })
  store.set_dependency("user", dependent.id, blocker.id, true)
  let refused = try {
    store.delete_task("user", blocker.id)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(refused)
  // The dependent still names its blocker.
  let detail = store.show(dependent.id)
  assert_eq(detail.blockers.length(), 1)

  let comment = store.comment("user", dependent.id, "hello")
  let edited = store.edit_comment(
    "user",
    dependent.id,
    comment.id,
    "hello again",
  )
  assert_eq(edited.message, "hello again")
  assert_eq(store.comments_for_task(dependent.id).length(), 1)
  store.remove_comment("user", dependent.id, comment.id)
  assert_eq(store.comments_for_task(dependent.id).length(), 0)
  // A different actor cannot edit someone else's comment: ownership is part
  // of the lookup, so it is reported as not found rather than leaking the
  // author (main's `commentProjectID`).
  let bob = try {
    let _ = store.edit_comment("bob", dependent.id, comment.id, "hijack")
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(bob)
  // Editing an already-removed comment is a conflict; an unknown one is a
  // not-found with no phantom event.
  let missing = try {
    let _ = store.edit_comment("user", dependent.id, comment.id, "again")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(missing)
  // A comment from another task cannot be edited through this one.
  let other = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "other",
    body: "",
    status: None,
    priority: None,
  })
  let foreign = store.comment("user", other.id, "foreign")
  let wrong_task = try {
    let _ = store.edit_comment("user", dependent.id, foreign.id, "hijack")
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(wrong_task)
}

///|
async test "a task with removed comments can still be deleted" {
  let dir = @fs.tmpdir(prefix="gilir-delete-comment-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "DC")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/dc-repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "doomed",
    body: "",
    status: None,
    priority: None,
  })
  let comment = store.comment("user", task.id, "temporary")
  store.remove_comment("user", task.id, comment.id)
  // The comment row must not leave a restrictive foreign key behind.
  store.delete_task("user", task.id)
  // Nobody can look the task up any more, so its event has to say where it was.
  let events = store.event_envelopes(0L, 100)
  guard events[events.length() - 1] is Object({ "data": data, .. }) else {
    fail("the last event has no data")
  }
  assert_eq(
    data,
    @json.Json::object({
      "task_id": @json.Json::string(task.id.to_string()),
      "project_id": @json.Json::number(project.id.to_double()),
      "repo_id": @json.Json::number(repo.id.to_double()),
    }),
  )
}

///|
async test "a failed repo remove leaves the repository and links intact" {
  let dir = @fs.tmpdir(prefix="gilir-repo-remove-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/repo-remove")
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "holder",
    body: "",
    status: None,
    priority: None,
  })
  let conflict = try {
    store.remove_repo("user", repo.id)
    false
  } catch {
    @protocol.Conflict(message) => {
      assert_eq(message, "repository \{repo.id} still has dependent tasks")
      true
    }
    _ => false
  }
  assert_true(conflict)
  let still_there = store.repo_by_id(repo.id)
  assert_eq(still_there.id, repo.id)
  assert_eq(still_there.project_ids, [project.id])
}

///|
async test "repo unlink treats an absent link as a no-op and refuses the last one" {
  let dir = @fs.tmpdir(prefix="gilir-repo-unlink-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "U1")
  let other = store.create_project("user", "U2")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/repo-unlink")

  // The link to `other` does not exist yet: unlinking is a no-op that leaves no
  // audit event.
  let before = store.latest_activity_id()
  let unchanged = store.unlink_repo("user", repo.id, other.id)
  assert_eq(unchanged.project_ids, [project.id])
  assert_eq(store.latest_activity_id(), before)

  // Relinking an already-linked pair is likewise a no-op.
  let _ = store.link_repo("user", repo.id, other.id)
  let after_link = store.latest_activity_id()
  let _ = store.link_repo("user", repo.id, other.id)
  assert_eq(store.latest_activity_id(), after_link)

  // The last remaining link cannot be removed.
  let _ = store.unlink_repo("user", repo.id, other.id)
  let last = try {
    let _ = store.unlink_repo("user", repo.id, project.id)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(last)
}

///|
async test "repo unlink is refused while tasks in the project use the repo" {
  let dir = @fs.tmpdir(prefix="gilir-repo-unlink-tasks-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let first = store.create_project("user", "P1")
  let second = store.create_project("user", "P2")
  let repo = store.register_repo_root("user", Some(first.id), "/srv/repo-unlink-tasks")
  let _ = store.link_repo("user", repo.id, second.id)
  let _ = store.create_task("user", {
    project_id: Some(first.id),
    repo_id: repo.id,
    title: "uses it",
    body: "",
    status: None,
    priority: None,
  })
  let refused = try {
    let _ = store.unlink_repo("user", repo.id, first.id)
    false
  } catch {
    @protocol.Conflict(message) => {
      assert_true(message.contains("still has tasks"))
      true
    }
    _ => false
  }
  assert_true(refused)
  // The other project has no tasks, so its link can go.
  let unlinked = store.unlink_repo("user", repo.id, second.id)
  assert_eq(unlinked.project_ids, [first.id])
}

///|
async test "link and unlink report a missing repo or project" {
  let dir = @fs.tmpdir(prefix="gilir-repo-missing-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "M")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/repo-missing")
  let missing_repo = try {
    let _ = store.link_repo("user", 999L, project.id)
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing_repo)
  let missing_project = try {
    let _ = store.unlink_repo("user", repo.id, 999L)
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing_project)
}

///|
async test "creating a task under an unknown project is not found" {
  let dir = @fs.tmpdir(prefix="gilir-create-project-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "C")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/repo-create")
  let missing = try {
    let _ = store.create_task("user", {
      project_id: Some(999L),
      repo_id: repo.id,
      title: "x",
      body: "",
      status: None,
      priority: None,
    })
    false
  } catch {
    @protocol.NotFound(message) => {
      assert_eq(message, "project 999")
      true
    }
    _ => false
  }
  assert_true(missing)
}

///|
async test "a long actor is stored verbatim" {
  let dir = @fs.tmpdir(prefix="gilir-long-actor-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let actor = "agent:" + "x".repeat(180)
  let project = store.create_project(actor, "L")
  assert_eq(project.name, "L")
  let repo = store.register_repo_root(actor, Some(project.id), "/srv/repo-actor")
  let task = store.create_task(actor, {
    project_id: None,
    repo_id: repo.id,
    title: "t",
    body: "",
    status: None,
    priority: None,
  })
  assert_eq(task.id.value > 0, true)
  // The actor is persisted verbatim, not truncated: the created event keeps it.
  let detail = store.show(task.id)
  let mut saw_actor = false
  for item in detail.activity {
    if item.kind == "task.created" {
      assert_eq(item.actor, actor)
      saw_actor = true
    }
  }
  assert_true(saw_actor)
}

///|
/// Task ids are 64-bit end to end. A sequence value beyond Int32 must be
/// created, shown by its canonical `GILIR-<n>` spelling, and encoded as an
/// exact JSON integer.
async test "task ids above Int32 round trip through the store" {
  let dir = @fs.tmpdir(prefix="gilir-bigid-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Big")
  let repo = store.register_repo_root("user", Some(project.id), "/srv/big")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "big",
    body: "",
    status: Some(Todo),
    priority: None,
  })
  // Jump the task sequence past Int32 so the next insert lands in 64-bit
  // territory, mirroring a long-lived database.
  let next = 4294967296L
  store.exec(
    "UPDATE sqlite_sequence SET seq = " +
    (next - 1L).to_string() +
    " WHERE name = 'tasks'",
  )
  let big = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "large",
    body: "",
    status: Some(Todo),
    priority: None,
  })
  assert_eq(big.id.value, next)
  assert_eq(big.id.to_string(), "GILIR-4294967296")
  // The id parses back from its canonical spelling and finds the same row.
  let parsed = @domain.TaskId::parse("GILIR-4294967296").unwrap()
  assert_eq(store.task_by_id(parsed).title, "large")
  // Dependencies hold 64-bit ids too.
  store.set_dependency("user", big.id, task.id, true)
  let detail = store.show(big.id)
  assert_eq(detail.blockers.length(), 1)
  assert_eq(detail.blockers[0], task.id)
  // JSON encoding keeps every digit.
  assert_true(
    @domain.task_json(big).stringify().contains("\"id\":\"GILIR-4294967296\""),
  )
}
