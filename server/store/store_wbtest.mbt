///|
fn test_store(path : String) -> Store raise @protocol.AppError {
  Store::open(path)
}

///|
test "project, repo and task lifecycle" {
  let path = "/tmp/opencode/gilir-store-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "Core")
  assert_eq(project.name, "Core")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo")
  assert_eq(repo.project_ids.length(), 1)
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "First",
    body: "body",
    status: Some(Todo(Queued)),
    priority: Some(High),
  })
  assert_eq(task.status, Todo(Queued))
  let queued = store.list_tasks({
    project_id: None,
    repo_id: None,
    status: Some(Todo(Queued)),
    priority: None,
  })
  assert_eq(queued.length(), 1)
  let blocked = store.block("user", task.id, "needs input")
  assert_eq(blocked.status, Blocked(Manual))
  assert_eq(blocked.status_detail, "needs input")
  let unblocked = store.unblock("user", task.id, None)
  assert_eq(unblocked.status, Todo(Unblocked))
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
  store.close()
}

///|
test "dependency cycles are rejected" {
  let path = "/tmp/opencode/gilir-dag-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "Core")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo2")
  let a = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "a",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let b = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "b",
    body: "",
    status: Some(Todo(Queued)),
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
  store.close()
}

///|
test "queue settings and events are durable" {
  let path = "/tmp/opencode/gilir-queue-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let settings = store.update_queue_settings("user", Some(true), Some(3))
  assert_true(settings.paused)
  assert_eq(settings.max_concurrency, 3)
  assert_eq(store.queue_settings().max_concurrency, 3)
  let events = store.event_envelopes(0L, 100)
  assert_true(events.length() > 0)
  let _ = store.save_hook_cursor("hook", 1L)
  let (cursor, initialized) = store.hook_cursor("hook")
  assert_true(initialized)
  assert_eq(cursor, 1L)
  store.close()
}

///|
test "reserve only claims the planned task" {
  let path = "/tmp/opencode/gilir-reserve-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "R")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    "/tmp/opencode/reserve-repo",
  )
  let low = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "low",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Low),
  })
  let urgent = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "urgent",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Urgent),
  })
  // The planner chose the low task explicitly for this tick.
  let attempt = store.reserve("http://127.0.0.1:1", 1L, low.id)
  match attempt {
    Some(attempt) => assert_eq(attempt.task_id, low.id)
    None => fail("expected a reservation for the planned task")
  }
  // A second reservation for the same task is refused, not redirected.
  match store.reserve("http://127.0.0.1:1", 1L, low.id) {
    None => ()
    Some(_) => fail("the same task must not be reserved twice")
  }
  match store.reserve("http://127.0.0.1:1", 1L, urgent.id) {
    Some(attempt) => assert_eq(attempt.task_id, urgent.id)
    None => fail("expected the urgent task to be reservable")
  }
  store.close()
}
