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
    status: Some(Leaf(Todo(Queued))),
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

///|
test "deleting a blocker is refused and comments are validated" {
  let path = "/tmp/opencode/gilir-delete-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "D")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    "/tmp/opencode/delete-repo",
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
  // A different actor cannot edit someone else's comment.
  let bob = try {
    let _ = store.edit_comment("bob", dependent.id, comment.id, "hijack")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(bob)
  // Editing a removed or unknown comment is a not-found, not a phantom event.
  let missing = try {
    let _ = store.edit_comment("user", dependent.id, comment.id, "again")
    false
  } catch {
    @protocol.NotFound(_) => true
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
  store.close()
}

///|
test "review feedback is recorded and queryable" {
  let path = "/tmp/opencode/gilir-review-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "R")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    "/tmp/opencode/review-repo",
  )
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "reviewed",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  assert_eq(store.review_feedback(task.id), None)
  let changed = store.review(
    "user",
    task.id,
    false,
    Some("add a rounding test"),
  )
  assert_eq(changed.status, Todo(ChangesRequested))
  assert_eq(store.review_feedback(task.id), Some("add a rounding test"))
  // Approving from a changes-requested state is not permitted; the feedback
  // stays available for the next dispatch.
  let approved = try {
    let _ = store.review("user", task.id, true, None)
    true
  } catch {
    _ => false
  }
  assert_eq(store.review_feedback(task.id), Some("add a rounding test"))
  assert_false(approved)
  store.close()
}

///|
test "a task with removed comments can still be deleted" {
  let path = "/tmp/opencode/gilir-delete-comment-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "DC")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/dc-repo")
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
  store.close()
}

///|
test "changing a task repository clears its recorded worktree" {
  let path = "/tmp/opencode/gilir-worktree-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "W")
  let first = store.add_repo("user", Some(project.id), "/tmp/opencode/w1")
  let second = store.add_repo("user", Some(project.id), "/tmp/opencode/w2")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: first.id,
    title: "moves",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let _ = store.reserve("http://127.0.0.1:1", 1L, task.id)
  let attempt = store.list_open_attempts()[0]
  let _ = store.set_task_worktree(attempt.id, "/tmp/opencode/w1-worktree")
  assert_eq(store.task_worktree(task.id), Some("/tmp/opencode/w1-worktree"))
  // A change while the attempt is open is refused outright.
  let refused = try {
    let _ = store.update_task("user", task.id, {
      title: None,
      body: None,
      priority: None,
      repo_id: Some(second.id),
      status: None,
      message: None,
    })
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(refused)
  // After the attempt ends, the change clears the persisted worktree too.
  store.finish_attempt(attempt.id, @domain.AttemptOutcome::Abandoned, "test")
  let moved = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: Some(second.id),
    status: None,
    message: None,
  })
  assert_eq(moved.repo_id, second.id)
  assert_eq(moved.worktree, None)
  assert_eq(store.task_worktree(task.id), None)
  store.close()
}

///|
test "legacy event-only comments are materialized once" {
  let path = "/tmp/opencode/gilir-backfill-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "B")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    "/tmp/opencode/backfill-repo",
  )
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "legacy",
    body: "",
    status: None,
    priority: None,
  })
  // Simulate an older database: an event carrying a comment and no row.
  let legacy = @json.Json::object({
    "comment": @json.Json::object({
      "id": @json.Json::number(600.0),
      "task_id": @json.Json::string(task.id.to_string()),
      "actor": @json.Json::string("agent:old"),
      "message": @json.Json::string("legacy note"),
      "created_at": @json.Json::number(1234.0),
    }),
  })
  store.insert_legacy_event("task.commented", "agent:old", legacy)
  store.backfill_comments()
  let live = store.comments_for_task(task.id)
  assert_eq(live.length(), 1)
  assert_eq(live[0].id, 600L)
  assert_eq(live[0].actor, "agent:old")
  assert_eq(live[0].message, "legacy note")
  // Idempotent: a second pass adds nothing.
  store.backfill_comments()
  assert_eq(store.comments_for_task(task.id).length(), 1)
  store.close()
}

///|
test "legacy edit and removal replay to their final state" {
  let path = "/tmp/opencode/gilir-backfill2-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "B2")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/b2-repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "legacy2",
    body: "",
    status: None,
    priority: None,
  })
  let created = @json.Json::object({
    "comment": @json.Json::object({
      "id": @json.Json::number(601.0),
      "task_id": @json.Json::string(task.id.to_string()),
      "actor": @json.Json::string("agent:original"),
      "message": @json.Json::string("original body"),
      "created_at": @json.Json::number(1000.0),
    }),
  })
  store.insert_legacy_event("task.commented", "agent:original", created)
  let edited = @json.Json::object({
    "comment": @json.Json::object({
      "id": @json.Json::number(601.0),
      "task_id": @json.Json::string(task.id.to_string()),
      "actor": @json.Json::string("agent:original"),
      "message": @json.Json::string("edited body"),
      "created_at": @json.Json::number(1000.0),
      "edited_at": @json.Json::number(2000.0),
    }),
  })
  store.insert_legacy_event("task.comment_edited", "agent:original", edited)
  let removed = @json.Json::object({
    "task_id": @json.Json::string(task.id.to_string()),
    "comment_id": @json.Json::number(601.0),
  })
  store.insert_legacy_event("task.comment_removed", "agent:original", removed)
  store.backfill_comments()
  // The removed legacy comment stays removed; the edit did not resurrect it.
  assert_eq(store.comments_for_task(task.id).length(), 0)
  store.close()
}

///|
/// `open_slot_count` is the recheck the watcher runs before reserving, so it
/// must apply the same rules as the pure planner: an unconfirmed prompt holds
/// its slot once its own session tree runs, none of it depends on sessions
/// Gilir did not dispatch, and a timed-out attempt never holds one.
test "slot counting follows the planner's rules" {
  let path = "/tmp/opencode/gilir-slot-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = test_store(path)
  let project = store.create_project("user", "S")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/slot-repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "slot",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = match store.reserve("http://127.0.0.1:1", 1L, task.id) {
    Some(attempt) => attempt
    None => fail("expected a reservation")
  }
  let observed : @domain.AttemptObservation = {
    attempt_id: attempt.id,
    tree_active: false,
    own_tree_active: false,
    pending_input: false,
    quiet: true,
    failed: false,
    settle_elapsed: false,
    wait_elapsed: false,
    idle_at: None,
    outcome: None,
    session_id: None,
    session_url: None,
    failure_detail: None,
  }
  let observation : @domain.OpenCodeObservation = {
    health: @domain.Available,
    attempts: [observed],
    server_pid: None,
  }
  // Reserved, prompt unclaimed, nothing running: a bootstrap candidate.
  assert_eq(store.open_slot_count(observation), 0)
  // Its deterministic session already runs before the link was persisted.
  let running : @domain.OpenCodeObservation = {
    ..observation,
    attempts: [{ ..observed, tree_active: true, own_tree_active: true, }],
  }
  assert_eq(store.open_slot_count(running), 1)
  // A claimed prompt may be in flight even while no tree is visible yet.
  store.mark_prompt_claimed(attempt.id)
  assert_eq(store.open_slot_count(observation), 1)
  store.close()
}
