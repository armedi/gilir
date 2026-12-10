///|
/// Write a task's status directly, as a test fixture. The store's own
/// transitions cannot reach every state the scheduler observes (a failed task
/// in particular), so the tests set it where main's `forceTaskState` does.
fn force_task_status(
  store : Store,
  id : TaskId,
  status : TaskStatus,
  detail : String,
  since : Int64,
) -> Unit raise @protocol.AppError {
  let stmt = store.prepare(
    "UPDATE tasks SET status = ?, status_detail = ?, status_since = ? WHERE seq = ?",
  )
  bind_text(stmt, 1, status.to_string())
  bind_text(stmt, 2, detail)
  bind_int(stmt, 3, since)
  bind_int(stmt, 4, id.value)
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: task fixture update failed")
    }
  }
  Store::finalize(stmt)
}

///|
/// Play the agent's side of a successful run: the prompt is accepted, the agent
/// moves the task to in-review, and the session finishes.
fn complete_attempt(store : Store, attempt : DispatchAttempt) -> Unit raise @protocol.AppError {
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.update_task("agent:ses_test", attempt.task_id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(attempt.id, @domain.AttemptOutcome::Success, "finished")
}

///|
async test "project, repo and task lifecycle" {
  let dir = @fs.tmpdir(prefix="gilir-store-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Core")
  assert_eq(project.name, "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo")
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
    status: Some(Leaf(InReview)),
    message: None,
  })
  assert_eq(reviewing.status, InReview)
  let approved = store.review("user", task.id, true, None)
  assert_eq(approved.status, Done)
}

///|
test "attempt closure records one outcome for all linked sessions atomically" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Close attempt",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:1", 1L).unwrap()
  let worktree = store.set_task_worktree(attempt.id, "/tmp/opencode/repo-wt")
  store.link_session(attempt.id, "ses_root", "http://oc/s/root", worktree)
  store.link_session(attempt.id, "ses_child", "http://oc/s/child", worktree)
  let cursor = store.latest_activity_id()
  assert_false(
    store.finish_attempt_leaving_task(attempt.id, Success, "finished", [Done]),
  )
  assert_eq(store.latest_activity_id(), cursor)

  store.exec(
    "CREATE TRIGGER reject_outcome BEFORE INSERT ON events WHEN NEW.type = 'session.outcome' BEGIN SELECT RAISE(ABORT, 'test event failure'); END",
  )
  let rejected = try {
    store.finish_attempt(attempt.id, Success, "finished")
    false
  } catch {
    @protocol.Internal(_) => true
    error => raise error
  }
  assert_true(rejected)
  let pending = store.show(task.id)
  assert_eq(pending.attempt.unwrap().id, attempt.id)
  assert_eq(pending.sessions.map(fn(session) { session.state }), [
    "linked", "linked",
  ])
  assert_eq(store.latest_activity_id(), cursor)
  assert_false(
    pending.activity.any(fn(entry) { entry.kind == "session.outcome" }),
  )
  store.exec("DROP TRIGGER reject_outcome")

  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let moved = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  let cursor = store.latest_activity_id()
  assert_true(
    store.finish_attempt_leaving_task(attempt.id, Success, "finished", [
      InReview,
    ]),
  )
  let finished = store.show(task.id)
  assert_eq(finished.task.status, moved.status)
  assert_true(finished.attempt is None)
  assert_eq(finished.sessions.map(fn(session) { session.state }), [
    "success", "success",
  ])
  let activity = finished.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  let events = store.event_envelopes(cursor, 10)
  assert_eq(activity.length(), 1)
  let payload = @json.Json::object({
    "task_id": @json.Json::string(task.id.to_string()),
    "attempt_id": @json.Json::string(attempt.id),
    "session_ids": @json.Json::array([
      @json.Json::string("ses_root"),
      @json.Json::string("ses_child"),
    ]),
    "outcome": @json.Json::string("success"),
    "detail": @json.Json::string("finished"),
  })
  assert_eq(activity[0].task_id, Some(task.id))
  assert_eq(activity[0].project_id, Some(project.id))
  assert_eq(activity[0].data, payload)
  match events {
    [{ "type": "session.outcome", "data": data, .. }] =>
      assert_eq(data, payload)
    _ => fail("expected one session.outcome event")
  }

  let rejected = try {
    store.finish_attempt(attempt.id, Failure, "duplicate")
    false
  } catch {
    @protocol.Conflict(_) => true
    error => raise error
  }
  assert_true(rejected)
  let missing = try {
    store.finish_attempt("unknown", Failure, "missing")
    false
  } catch {
    @protocol.NotFound(_) => true
    error => raise error
  }
  assert_true(missing)
  assert_eq(store.event_envelopes(cursor, 10).length(), 1)
}

///|
test "closing an attempt before linking emits an empty session list" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Close before linking",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:1", 1L).unwrap()
  let cursor = store.latest_activity_id()
  store.finish_attempt(attempt.id, Abandoned, "before linking")
  match store.event_envelopes(cursor, 10) {
    [{ "type": "session.outcome", "data": data, .. }] =>
      assert_eq(
        data,
        @json.Json::object({
          "task_id": @json.Json::string(task.id.to_string()),
          "attempt_id": @json.Json::string(attempt.id),
          "session_ids": @json.Json::array([]),
          "outcome": @json.Json::string("abandoned"),
          "detail": @json.Json::string("before linking"),
        }),
      )
    _ => fail("expected one session.outcome event")
  }
}

///|
async test "dependency cycles are rejected" {
  let dir = @fs.tmpdir(prefix="gilir-dag-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo2")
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
}

///|
async test "queue settings and events are durable" {
  let dir = @fs.tmpdir(prefix="gilir-queue-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "a no-op queue update writes nothing" {
  let dir = @fs.tmpdir(prefix="gilir-queue-noop-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let first = store.update_queue_settings("user", Some(true), Some(2))
  let cursor = store.latest_activity_id()
  // Repeating the same settings returns the existing record: `updated_at`
  // does not move and no queue event is appended, as main does.
  let again = store.update_queue_settings("user", Some(true), Some(2))
  assert_eq(again.updated_at, first.updated_at)
  assert_eq(again.paused, first.paused)
  assert_eq(again.max_concurrency, first.max_concurrency)
  assert_eq(store.latest_activity_id(), cursor)
  // A real change still writes and moves the timestamp.
  let changed = store.update_queue_settings("user", None, Some(5))
  assert_eq(changed.max_concurrency, 5)
  assert_true(store.latest_activity_id() > cursor)
}

///|
/// The store chooses the task itself, in main's order: urgent first, then the
/// changes-requested/unblocked bonus, then fewer in-review blockers, then the
/// task order. A task with an open attempt is never reserved twice.
test "reserve picks the best task inside its transaction" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root(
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
  let medium = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "medium",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  let medium_changes = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "medium changes",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  force_task_status(
    store,
    medium_changes.id,
    Todo(ChangesRequested),
    "",
    Store::now(),
  )
  let high_changes = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "high changes",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(High),
  })
  force_task_status(
    store,
    high_changes.id,
    Todo(Unblocked),
    "",
    Store::now(),
  )
  let urgent = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "urgent",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Urgent),
  })
  let want = [urgent.id, high_changes.id, medium_changes.id, medium.id, low.id]
  let attempt_ids : Array[String] = []
  for index, want_task in want {
    let attempt = match store.reserve("http://127.0.0.1:4096", 1000L + index.to_int64()) {
      Some(attempt) => attempt
      None => fail("expected a reservation for \{want_task.to_string()}")
    }
    assert_eq(attempt.task_id, want_task)
    assert_eq(attempt.state, @domain.AttemptState::Reserved)
    assert_eq(attempt.repo_path, "/tmp/opencode/reserve-repo")
    assert_eq(attempt.server_url, "http://127.0.0.1:4096")
    assert_eq(attempt.server_pid, 1000L + index.to_int64())
    assert_eq(attempt.session_id, None)
    assert_eq(attempt.prompt_claimed, false)
    // The attempt just reserved is the only open one; each is closed below.
    assert_eq(store.list_open_attempts().length(), 1)
    attempt_ids.push(attempt.id)
    store.finish_attempt(attempt.id, Success, "")
  }
  assert_eq(store.list_open_attempts().length(), 0)
  // Distinct ids: each reservation gets its own random attempt id.
  for index, id in attempt_ids {
    for other in attempt_ids[index + 1:] {
      assert_true(id != other)
    }
  }
  // A successful attempt never promotes a task to review by itself.
  for task_id in want {
    assert_eq(store.show(task_id).task.status, InProgress(Starting))
  }
}

///|
/// With equal priority and no changes/unblocked bonus, the task with fewer
/// blockers currently in review wins, and task order breaks the remaining tie.
test "reserve prefers fewer in-review blockers then task order" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/blockers")
  let blocker = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocker",
    body: "",
    status: Some(InReview),
    priority: Some(Low),
  })
  let blocked = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocked but eligible",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  store.set_dependency("alice", blocked.id, blocker.id, true)
  let plain = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "plain",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  let first = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(first.task_id, plain.id)
  store.finish_attempt(first.id, Success, "")
  let second = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(second.task_id, blocked.id)
  store.finish_attempt(second.id, Success, "")

  // Fill with backlog tasks so numeric and lexical id order disagree.
  for _ in 0..<5 {
    let _ = store.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: "non-candidate",
      body: "",
      status: Some(Backlog),
      priority: None,
    })
  }
  let older = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "older",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Low),
  })
  let newer = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "newer",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Low),
  })
  assert_eq(older.id, @domain.TaskId::new(9L).unwrap())
  assert_eq(newer.id, @domain.TaskId::new(10L).unwrap())
  let third = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(third.task_id, older.id)
}

///|
/// A paused queue or an ineligible-only queue reserves nothing and changes no
/// task; blank endpoint values are rejected.
test "reserve refuses a paused queue and validates the endpoint" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/paused")
  assert_true(store.reserve("http://127.0.0.1:4096", 100L) is None)
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "backlog urgent",
    body: "",
    status: Some(Backlog),
    priority: Some(Urgent),
  })
  assert_true(store.reserve("http://127.0.0.1:4096", 100L) is None)
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "todo",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let _ = store.update_queue_settings("alice", Some(true), None)
  assert_true(store.reserve("http://127.0.0.1:4096", 100L) is None)
  assert_eq(store.show(task.id).task.status, Todo(Queued))
  assert_eq(store.list_open_attempts().length(), 0)
  let blank = try {
    let _ = store.reserve("  ", 100L)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(blank)
  let zero_pid = try {
    let _ = store.reserve("http://127.0.0.1:4096", 0L)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(zero_pid)
  let _ = store.update_queue_settings("bob", Some(false), None)
  let resumed = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(resumed.task_id, task.id)
  let updates = store.event_envelopes(0L, 200).filter(fn(event) {
    match event {
      { "type": "queue.updated", .. } => true
      _ => false
    }
  })
  assert_eq(updates.length(), 2)
}

///|
/// A dependency keeps a higher-priority task out of the queue until its blocker
/// reaches in-review, and re-blocks it when the blocker returns to todo.
test "reserve honours dependencies and re-blocks" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/deps")
  let blocker = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocker",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Low),
  })
  let dependent = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "high dependent",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(High),
  })
  let normal = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "normal",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  store.set_dependency("alice", dependent.id, blocker.id, true)
  let first = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(first.task_id, normal.id)
  store.finish_attempt(first.id, Success, "")
  let _ = store.update_task("alice", blocker.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  let second = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(second.task_id, dependent.id)
  store.finish_attempt(second.id, Success, "")
  let dependent2 = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "second high dependent",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(High),
  })
  let normal2 = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "second normal",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  store.set_dependency("alice", dependent2.id, blocker.id, true)
  let _ = store.update_task("alice", blocker.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Todo(Queued))),
    message: Some("rework requested"),
  })
  let third = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(third.task_id, normal2.id)
  store.finish_attempt(third.id, Success, "")
  let fourth = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(fourth.task_id, blocker.id)
  complete_attempt(store, fourth)
  let approved = store.review("alice", blocker.id, true, None)
  assert_eq(approved.status, Done)
  let fifth = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(fifth.task_id, dependent2.id)
}

///|
/// A reservation records one `task.claimed` and one status change from the
/// todo leaf to `in-progress.starting`, and a repository edit is refused while
/// the attempt is open.
test "reserve records the claim and guards the repository" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/claim")
  let other_repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/other")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "claim me",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  force_task_status(store, task.id, Todo(ChangesRequested), "", Store::now())
  let attempt = store.reserve("http://127.0.0.1:4096", 4242L).unwrap()
  assert_eq(attempt.task_id, task.id)
  assert_eq(attempt.server_pid, 4242L)
  assert_eq(attempt.task_status, InProgress(Starting))
  let detail = store.show(task.id)
  assert_eq(detail.task.status, InProgress(Starting))
  let claimed = detail.activity.filter(fn(entry) {
    entry.kind == "task.claimed"
  })
  assert_eq(claimed.length(), 1)
  assert_eq(claimed[0].actor, "system")
  assert_eq(
    claimed[0].data,
    @json.Json::object({
      "task_id": @json.Json::string(task.id.to_string()),
      "attempt_id": @json.Json::string(attempt.id),
      "repo_path": @json.Json::string("/tmp/opencode/claim"),
    }),
  )
  let last = detail.activity[detail.activity.length() - 1]
  assert_eq(last.kind, "task.status_changed")
  assert_eq(
    last.data,
    @json.Json::object({
      "task_id": @json.Json::string(task.id.to_string()),
      "old": @json.Json::string("todo.changes_requested"),
      "new": @json.Json::string("in-progress.starting"),
      "reason": @json.Json::string("reserve"),
      "detail": @json.Json::string(""),
    }),
  )
  let refused = try {
    let _ = store.update_task("alice", task.id, {
      title: None,
      body: None,
      priority: None,
      repo_id: Some(other_repo.id),
      status: None,
      message: None,
    })
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(refused)
  let _ = store.update_task("alice", task.id, {
    title: Some("edited while running"),
    body: None,
    priority: None,
    repo_id: None,
    status: None,
    message: None,
  })
  let open = store.list_open_attempts()
  assert_eq(open.length(), 1)
  assert_eq(open[0].id, attempt.id)
  assert_eq(open[0].session_id, None)
  store.finish_attempt(attempt.id, Success, "done")
  let _ = store.update_task("alice", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: Some(other_repo.id),
    status: None,
    message: None,
  })
}

///|
/// A task with an unresolved attempt is never reserved twice, even if a direct
/// writer puts it back into todo; abandoning the attempt keeps the task's
/// status and lets a later reservation take it with a new id.
test "reserve skips a task with an unresolved attempt" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/twice")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "task",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let first = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  // The partial unique index refuses a second reserved attempt for one task.
  let second_insert = try {
    store.exec(
      "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, detail, created_at) VALUES ('manual-reserved', \{task.id.value}, '/tmp/opencode/twice', 'http://127.0.0.1:4096', 55, 'reserved', '', 1)",
    )
    false
  } catch {
    _ => true
  }
  assert_true(second_insert)
  // Even a task somehow back in todo is not reserved twice.
  force_task_status(store, task.id, Todo(Queued), "", Store::now())
  assert_true(store.reserve("http://127.0.0.1:4096", 100L) is None)
  let open = store.list_open_attempts()
  assert_eq(open.length(), 1)
  assert_eq(open[0].id, first.id)
  store.finish_attempt(first.id, Abandoned, "manual transition")
  let after_abandon = store.show(task.id)
  assert_eq(after_abandon.task.status, Todo(Queued))
  let outcomes = after_abandon.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  assert_eq(outcomes.length(), 1)
  assert_eq(store.list_open_attempts().length(), 0)
  let third = store.reserve("http://127.0.0.1:4096", 101L).unwrap()
  assert_true(third.id != first.id)
  assert_eq(third.task_id, task.id)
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
async test "review feedback is recorded and queryable" {
  let dir = @fs.tmpdir(prefix="gilir-review-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root(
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
}

///|
async test "a task with removed comments can still be deleted" {
  let dir = @fs.tmpdir(prefix="gilir-delete-comment-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "DC")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/dc-repo")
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
}

///|
/// Main refuses a repository change once a task has recorded a worktree: the
/// checkout pins the repository, permanently. Even after the attempt ends, the
/// change stays a conflict and the recorded worktree and repo are unchanged.
async test "a recorded worktree pins the task's repository" {
  let dir = @fs.tmpdir(prefix="gilir-worktree-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "W")
  let first = store.register_repo_root("user", Some(project.id), "/tmp/opencode/w1")
  let second = store.register_repo_root("user", Some(project.id), "/tmp/opencode/w2")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: first.id,
    title: "moves",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let _ = store.reserve("http://127.0.0.1:1", 1L)
  let attempt = store.list_open_attempts()[0]
  let _ = store.set_task_worktree(attempt.id, "/tmp/opencode/w1-worktree")
  assert_eq(store.task_worktree(task.id), Some("/tmp/opencode/w1-worktree"))
  let repo_change : () -> Unit raise @protocol.AppError = fn() raise @protocol.AppError {
    let _ = store.update_task("user", task.id, {
      title: None,
      body: None,
      priority: None,
      repo_id: Some(second.id),
      status: None,
      message: None,
    })
  }
  // A recorded worktree refuses the change before the open-attempt check.
  let recorded = try {
    let _ = repo_change()
    ""
  } catch {
    @protocol.Conflict(message) => message
    _ => "other"
  }
  assert_eq(
    recorded,
    "task \{task.id.to_string()} already has worktree /tmp/opencode/w1-worktree; its repository cannot change",
  )
  // The worktree keeps pinning the repository after the attempt ends.
  store.finish_attempt(attempt.id, @domain.AttemptOutcome::Abandoned, "test")
  let still = try {
    let _ = repo_change()
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(still)
  let after = store.task_by_id(task.id)
  assert_eq(after.repo_id, first.id)
  assert_eq(after.worktree, Some("/tmp/opencode/w1-worktree"))
}

///|
/// `open_slot_count` is the recheck the watcher runs before reserving, so it
/// must apply the same rules as the pure planner: an unconfirmed prompt holds
/// its slot once its own session tree runs, none of it depends on sessions
/// Gilir did not dispatch, and a timed-out attempt never holds one.
async test "slot counting follows the planner's rules" {
  let dir = @fs.tmpdir(prefix="gilir-slot-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "S")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/slot-repo")
  let _task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "slot",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = match store.reserve("http://127.0.0.1:1", 1L) {
    Some(attempt) => attempt
    None => fail("expected a reservation")
  }
  let observed : @domain.AttemptObservation = @domain.AttemptObservation::new(
    attempt.id,
  )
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
    attempts: [{ ..observed, active: true, busy: true, own_tree_active: true, }],
  }
  assert_eq(store.open_slot_count(running), 1)
  // A claimed prompt may be in flight even while no tree is visible yet.
  assert_true(store.claim_prompt(attempt.id))
  assert_eq(store.open_slot_count(observation), 1)
}

///|
/// Build a task whose last attempt is closed but whose session row is still
/// linked, then move the task to `target` through the store's own transitions.
/// Returns the task id and its historical session id.
fn closed_session_task(
  store : Store,
  _project : Project,
  repo : Repo,
  target : TaskStatus,
) -> (TaskId, String) raise @protocol.AppError {
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "resume " + target.to_string(),
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = match store.reserve("http://127.0.0.1:1", 1L) {
    Some(attempt) => attempt
    None => raise @protocol.Internal("expected a reservation")
  }
  let worktree = store.set_task_worktree(
    attempt.id,
    "/tmp/opencode/resume-worktree",
  )
  let session_id = "ses_history_" + attempt.id
  store.link_session(
    attempt.id,
    session_id,
    "http://oc/session/" + session_id,
    worktree,
  )
  let claimed = store.claim_prompt(attempt.id)
  if !claimed {
    raise @protocol.Internal("expected to claim the setup attempt's prompt")
  }
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(attempt.id, @domain.AttemptOutcome::Success, "ready")
  let _ = worktree
  match target {
    InReview => ()
    Done => {
      let _ = store.update_task("user", task.id, {
        title: None,
        body: None,
        priority: None,
        repo_id: None,
        status: Some(Leaf(Done)),
        message: None,
      })
    }
    Failed => force_task_status(store, task.id, Failed, "previous failure", 1L)
    Backlog => force_task_status(store, task.id, Backlog, "", 1L)
    Todo(Queued) => {
      let _ = store.review("user", task.id, false, Some("more"))
      force_task_status(store, task.id, Todo(Queued), "", 1L)
    }
    Todo(ChangesRequested) => {
      let _ = store.review("user", task.id, false, Some("more"))
    }
    Todo(Unblocked) => {
      let _ = store.review("user", task.id, false, Some("more"))
      force_task_status(store, task.id, Todo(Unblocked), "", 1L)
    }
    _ => raise @protocol.Internal("unsupported target \{target.to_string()}")
  }
  (task.id, session_id)
}

///|
async test "resume_sessions re-attaches every eligible state" {
  let targets : Array[TaskStatus] = [
    Backlog,
    Todo(Queued),
    Todo(ChangesRequested),
    Todo(Unblocked),
    Failed,
    InReview,
    Done,
  ]
  for target in targets {
    let dir = @fs.tmpdir(prefix="gilir-resume-test-")
    defer @fs.rmdir(dir, recursive=true)
    let store = Store::open(dir + "/store.sqlite")
    defer store.close()
    let project = store.create_project("user", "R")
    let repo = store.register_repo_root(
      "user",
      Some(project.id),
      "/tmp/opencode/resume-repo-" + target.to_string(),
    )
    let (task_id, session_id) = closed_session_task(
      store, project, repo, target,
    ) catch {
      (error : @protocol.AppError) =>
        fail("setup " + target.to_string() + " failed: " + error.message())
    }
    let before = store.show(task_id)
    assert_eq(before.sessions.length(), 1)

    let resumed = store.resume_sessions(
      "http://127.0.0.1:4096",
      100L,
      [session_id],
      Some(1_700_000_000_000L),
    ) catch {
      (error : @protocol.AppError) => fail("resume failed: " + error.message())
    }
    assert_eq(resumed.length(), 1)
    let attempt = resumed[0]
    assert_eq(attempt.task_id, task_id)
    assert_eq(attempt.session_id, Some(session_id))
    assert_true(attempt.prompt_claimed)
    assert_eq(attempt.state, @domain.AttemptState::Reserved)
    assert_eq(attempt.task_status, InProgress(Running))
    assert_eq(attempt.task_status_detail, "")

    let after = store.show(task_id)
    assert_eq(after.task.status, InProgress(Running))
    assert_eq(after.task.status_detail, "")
    assert_eq(after.task.status_since, 1_700_000_000_000L)
    match after.attempt {
      Some(open) => assert_eq(open.id, attempt.id)
      None => fail("resumed task has no open attempt")
    }
    // The same session row is re-pointed, so show never lists a duplicate.
    assert_eq(after.sessions.length(), 1)
    assert_eq(after.sessions[0].id, session_id)
    assert_eq(after.sessions[0].attempt_id, attempt.id)
    // The prior attempt is immutable.
    let all = store.list_open_attempts()
    assert_eq(all.length(), 1)
    let history = store.sessions_for_task(task_id)
    assert_eq(history.length(), 1)

    let last = after.activity[after.activity.length() - 1]
    assert_eq(last.kind, "task.status_changed")
    let resumed_events = after.activity.filter(fn(item) {
      match item.data {
        @json.Json::Object(fields) =>
          match fields.get("reason") {
            Some(@json.Json::String(reason)) => reason == "session_resumed"
            _ => false
          }
        _ => false
      }
    })
    assert_eq(resumed_events.length(), 1)
  }
}

///|
async test "resume_sessions skips manual blocks, open attempts and unknown sessions" {
  let dir = @fs.tmpdir(prefix="gilir-resume-skip-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root(
    "user",
    Some(project.id),
    "/tmp/opencode/resume-skip-repo",
  )
  let blocked = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocked",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let blocked = store.block("user", blocked.id, "hold")
  assert_eq(blocked.status, Blocked(Manual))

  // A task with an open attempt is not re-attached.
  let _open = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "open",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let open_attempt = match store.reserve("http://127.0.0.1:1", 1L) {
    Some(attempt) => attempt
    None => fail("expected a reservation")
  }
  let worktree = store.set_task_worktree(
    open_attempt.id,
    "/tmp/opencode/resume-skip-worktree",
  )
  store.link_session(
    open_attempt.id,
    "ses_open",
    "http://oc/session/ses_open",
    worktree,
  )
  let resumed = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    ["ses_open", "ses_unknown"],
    None,
  )
  assert_eq(resumed.length(), 0)
  assert_eq(store.list_open_attempts().length(), 1)
  assert_eq(store.show(blocked.id).task.status, Blocked(Manual))
}

///|
async test "resume_sessions validates its endpoint and deduplicates" {
  let store = Store::open(":memory:")
  defer store.close()
  let blank = try {
    let _ = store.resume_sessions("  ", 100L, ["ses_x"], None)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(blank)
  let zero_pid = try {
    let _ = store.resume_sessions("http://127.0.0.1:4096", 0L, ["ses_x"], None)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(zero_pid)
  let empty = store.resume_sessions("http://127.0.0.1:4096", 100L, [], None)
  assert_eq(empty.length(), 0)
}

///|
/// Two historical sessions of one task both active: the newest link wins, the
/// other keeps its old attempt, and a failure of the resumed attempt — the
/// task's latest — still fails the task.
async test "resume_sessions attaches the newest session once" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root(
    "user",
    Some(project.id),
    "/tmp/opencode/resume-newest-repo",
  )
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "two sessions",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let first = match store.reserve("http://127.0.0.1:1", 1L) {
    Some(attempt) => attempt
    None => fail("expected a reservation")
  }
  let worktree = store.set_task_worktree(first.id, "/tmp/opencode/newest-wt")
  store.link_session(first.id, "ses_older", "http://oc/s/older", worktree)
  assert_true(store.claim_prompt(first.id))
  let _ = store.transition_attempt(first.id, PromptAccepted, None)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(first.id, @domain.AttemptOutcome::Success, "ready")
  let _ = store.review("user", task.id, false, Some("again"))
  let second_attempt = match store.reserve("http://127.0.0.1:1", 1L) {
    Some(attempt) => attempt
    None => fail("expected a second reservation")
  }
  store.link_session(
    second_attempt.id,
    "ses_newer",
    "http://oc/s/newer",
    worktree,
  )
  assert_true(store.claim_prompt(second_attempt.id))
  let _ = store.transition_attempt(second_attempt.id, PromptAccepted, None)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(
    second_attempt.id,
    @domain.AttemptOutcome::Success,
    "ready again",
  )

  let resumed = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    ["ses_older", "ses_newer"],
    None,
  )
  assert_eq(resumed.length(), 1)
  assert_eq(resumed[0].session_id, Some("ses_newer"))
  let after = store.show(task.id)
  assert_eq(after.sessions.length(), 2)
  let links : Map[String, String] = Map([])
  for session in after.sessions {
    links[session.id] = session.attempt_id
  }
  assert_eq(links["ses_older"], first.id)
  assert_eq(links["ses_newer"], resumed[0].id)

  // A failure of the resumed attempt fails the task even though the session it
  // resumed is older than the task's other history. The store fails the task
  // itself, because this attempt is the task's latest.
  store.finish_attempt(
    resumed[0].id,
    @domain.AttemptOutcome::Failure,
    "resumed session failed",
  )
  let failed = store.show(task.id)
  assert_eq(failed.task.status, Failed)
  assert_eq(failed.task.status_detail, "resumed session failed")
  assert_true(failed.attempt is None)
  assert_eq(failed.sessions.map(fn(session) { session.state }), [
    "success", "failure",
  ])
}

///|
/// A resumed attempt counts as an open slot, and a person moving the task to
/// done while it is open closes it on the next settle rather than attaching a
/// second one.
async test "resume_sessions counts the slot and never doubles the attempt" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root(
    "user",
    Some(project.id),
    "/tmp/opencode/resume-slot-repo",
  )
  let (_task_id, session_id) = closed_session_task(
    store,
    project,
    repo,
    InReview,
  )
  let resumed = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    [session_id],
    None,
  )
  assert_eq(resumed.length(), 1)
  let observation : @domain.OpenCodeObservation = {
    health: @domain.Available,
    attempts: [
      {
        ..@domain.AttemptObservation::new(resumed[0].id),
        link: @domain.Resumed,
        active: true,
        busy: true,
        own_tree_active: true,
      },
    ],
    server_pid: None,
  }
  assert_eq(store.open_slot_count(observation), 1)

  // The session is now owned by an open attempt, so a second resume is a no-op.
  let again = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    [session_id],
    None,
  )
  assert_eq(again.length(), 0)
  assert_eq(store.list_open_attempts().length(), 1)
}

///|
/// main maps in-review -> backlog to a plain unqueue, so no review message is
/// required (only in-review -> todo asks for one).
async test "in-review can move to backlog without a review message" {
  let dir = @fs.tmpdir(prefix="gilir-store-unqueue-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Unqueue")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="unqueue"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "reviewed",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let review = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  assert_eq(review.status, InReview)
  // No message: this must unqueue, not fail as a request-changes.
  let backlog = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Backlog)),
    message: None,
  })
  assert_eq(backlog.status, Backlog)
  // in-review -> todo still requires the message.
  let review_again = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  assert_eq(review_again.status, InReview)
  let refused = activity_error_of(() => {
    let _ = store.update_task("user", task.id, {
      title: None,
      body: None,
      priority: None,
      repo_id: None,
      status: Some(Leaf(Todo(Queued))),
      message: None,
    })
  })
  match refused {
    Some(@protocol.Invalid(message)) =>
      assert_true(message.contains("message is required"))
    _ => fail("expected a message-required refusal")
  }
}

///|
/// Seed one task and reserve it, returning the task and its open attempt.
fn settle_task(
  store : Store,
  repo : Repo,
  title : String,
) -> (Task, @domain.DispatchAttempt) raise @protocol.AppError {
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title,
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = match store.reserve("http://127.0.0.1:1", 1L) {
    Some(attempt) if attempt.task_id == task.id => attempt
    Some(_) => raise @protocol.Internal("reserve picked another task than " + title)
    None => raise @protocol.Internal("expected a reservation for " + title)
  }
  (task, attempt)
}

///|
/// Move a reserved, claimed attempt into an idle runtime state so a person's
/// move can settle it.
fn drive_idle(
  store : Store,
  attempt : @domain.DispatchAttempt,
  timeout : Bool,
) -> Unit raise @protocol.AppError {
  let _ = store.claim_prompt(attempt.id)
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.transition_attempt(attempt.id, TreeQuiet, None)
  let _ = store.transition_attempt(attempt.id, SettleElapsed, None)
  if timeout {
    let _ = store.transition_attempt(attempt.id, WaitTimeout, None)
  }
}

///|
async test "blocking an unprompted start abandons its attempt and requeues" {
  let dir = @fs.tmpdir(prefix="gilir-block-settle-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "B")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="settle-repo"))
  let (task, attempt) = settle_task(store, repo, "starting")

  let blocked = store.block("user", task.id, "hold")
  assert_eq(blocked.status, Blocked(Manual))
  assert_eq(blocked.status_detail, "hold")
  let closed = store.open_attempt_by_id(attempt.id).unwrap()
  assert_eq(closed.state, @domain.AttemptState::Abandoned)
  assert_eq(closed.outcome, Some("abandoned"))
  assert_eq(
    closed.detail,
    "task moved to blocked.manual before the prompt was accepted",
  )
  assert_true(closed.finished_at is Some(_))
  assert_eq(store.list_open_attempts().length(), 0)
  let quiet : @domain.OpenCodeObservation = {
    health: @domain.Available,
    attempts: [],
    server_pid: None,
  }
  assert_eq(store.open_slot_count(quiet), 0)
  // The block writes exactly one outcome audit, not a silent close.
  let outcomes = store
    .show(task.id)
    .activity
    .filter(fn(entry) { entry.kind == "session.outcome" })
  assert_eq(outcomes.length(), 1)

  // Unblocking re-queues instead of resuming a dead session.
  let unblocked = store.unblock("user", task.id, None)
  assert_eq(unblocked.status, Todo(Unblocked))
  let again = store
    .reserve("http://127.0.0.1:1", 1L)
    .unwrap()
  assert_true(again.id != attempt.id)
  assert_eq(store.task_by_id(task.id).status, InProgress(Starting))
}

///|
async test "blocking a running session keeps the attempt and resumes it" {
  let dir = @fs.tmpdir(prefix="gilir-block-running-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "B")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    git_repo(dir, name="settle-running-repo"),
  )
  let (task, attempt) = settle_task(store, repo, "running")
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)

  let blocked = store.block("user", task.id, "hold")
  assert_eq(blocked.status, Blocked(Manual))
  // The prompt may be on the wire: only the watcher may end this attempt.
  assert_eq(store.open_attempt_for_task(task.id).unwrap().id, attempt.id)
  let unblocked = store.unblock("user", task.id, None)
  assert_eq(unblocked.status, InProgress(Running))
  assert_eq(store.open_attempt_for_task(task.id).unwrap().id, attempt.id)
}

///|
async test "moving a starting task out of the run abandons its attempt" {
  let dir = @fs.tmpdir(prefix="gilir-move-starting-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "M")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    git_repo(dir, name="settle-move-repo"),
  )
  let targets : Array[TaskStatus] = [Backlog, Todo(Queued)]
  for target in targets {
    let (task, attempt) = settle_task(
      store, repo, "starting to " + target.to_string(),
    )
    let _ = store.update_task("user", task.id, {
      title: None,
      body: None,
      priority: None,
      repo_id: None,
      status: Some(Leaf(target)),
      message: None,
    })
    let closed = store.open_attempt_by_id(attempt.id).unwrap()
    assert_eq(closed.state, @domain.AttemptState::Abandoned)
    assert_eq(
      closed.detail,
      "task moved to \{target.to_string()} before the prompt was accepted",
    )
    assert_eq(store.list_open_attempts().length(), 0)
    if target == Todo(Queued) {
      // Freed: the dispatcher can reserve the task again.
      assert_true(store.reserve("http://127.0.0.1:1", 1L) is Some(_))
    }
  }
}

///|
async test "moving an idle task to review succeeds its attempt" {
  let dir = @fs.tmpdir(prefix="gilir-move-idle-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "M")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    git_repo(dir, name="settle-idle-repo"),
  )
  let (task, attempt) = settle_task(store, repo, "idle")
  drive_idle(store, attempt, false)
  assert_eq(store.task_by_id(task.id).status, Waiting(Idle))

  let reviewing = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  assert_eq(reviewing.status, InReview)
  let closed = store.open_attempt_by_id(attempt.id).unwrap()
  assert_eq(closed.state, @domain.AttemptState::Success)
  assert_eq(
    closed.detail,
    "task moved to in-review while the OpenCode session was idle",
  )
  assert_eq(store.list_open_attempts().length(), 0)

  // Requesting changes re-queues it, and the dispatcher can reserve again.
  let rerun = store.review("user", task.id, false, Some("more"))
  assert_eq(rerun.status, Todo(ChangesRequested))
  assert_true(store.reserve("http://127.0.0.1:1", 1L) is Some(_))
}

///|
async test "moving a running task to review leaves its attempt open" {
  let dir = @fs.tmpdir(prefix="gilir-move-running-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "M")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    git_repo(dir, name="settle-running-move-repo"),
  )
  let (task, attempt) = settle_task(store, repo, "running move")
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  // Live work stays with the watcher; closing it here would cut it off.
  assert_eq(store.open_attempt_for_task(task.id).unwrap().id, attempt.id)
}

///|
async test "unblocking a timed-out idle attempt abandons it for a fresh run" {
  let dir = @fs.tmpdir(prefix="gilir-timeout-settle-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "T")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    git_repo(dir, name="settle-timeout-repo"),
  )
  let (task, attempt) = settle_task(store, repo, "timeout idle")
  drive_idle(store, attempt, true)
  assert_eq(store.task_by_id(task.id).status, Blocked(Timeout(Idle)))

  let unblocked = store.unblock("user", task.id, Some("try again"))
  assert_eq(unblocked.status, Todo(Unblocked))
  let closed = store.open_attempt_by_id(attempt.id).unwrap()
  assert_eq(closed.state, @domain.AttemptState::Abandoned)
  assert_eq(closed.detail, @domain.DETAIL_ABANDONED_FOR_FRESH_ATTEMPT)
  assert_eq(store.list_open_attempts().length(), 0)
  assert_true(store.reserve("http://127.0.0.1:1", 1L) is Some(_))

  // The same timed-out state moved to done succeeds its attempt instead.
  let (done, done_attempt) = settle_task(store, repo, "timeout done")
  drive_idle(store, done_attempt, true)
  let _ = store.update_task("user", done.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Done)),
    message: None,
  })
  let closed = store.open_attempt_by_id(done_attempt.id).unwrap()
  assert_eq(closed.state, @domain.AttemptState::Success)
}

///|
async test "a quiet manual block closes only at its observed status" {
  let dir = @fs.tmpdir(prefix="gilir-manual-close-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Q")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    git_repo(dir, name="settle-manual-repo"),
  )
  let (task, attempt) = settle_task(store, repo, "manual close")
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let blocked = store.block("user", task.id, "stop after this run")
  assert_eq(blocked.status, Blocked(Manual))

  // The watcher closes it as a success once the run has ended.
  assert_true(
    store.finish_attempt_leaving_task(
      attempt.id,
      @domain.AttemptOutcome::Success,
      "OpenCode session finished",
      [Blocked(Manual)],
    ),
  )
  let after = store.show(task.id)
  assert_eq(after.task.status, Blocked(Manual))
  assert_eq(after.task.status_detail, "stop after this run")
  assert_true(after.attempt is None)
  // With no attempt left, unblocking re-queues instead of resuming.
  assert_eq(store.unblock("user", task.id, None).status, Todo(Unblocked))
  // Park it so the dispatcher's next pick is the race task below.
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Backlog)),
    message: None,
  })

  // Race: an unblock before the close leaves the attempt open.
  let (live, live_attempt) = settle_task(store, repo, "manual race")
  assert_true(store.claim_prompt(live_attempt.id))
  let _ = store.transition_attempt(live_attempt.id, PromptAccepted, None)
  let _ = store.block("user", live.id, "hold")
  let resumed = store.unblock("user", live.id, None)
  assert_eq(resumed.status, InProgress(Running))
  assert_false(
    store.finish_attempt_leaving_task(
      live_attempt.id,
      @domain.AttemptOutcome::Success,
      "OpenCode session finished",
      [Blocked(Manual)],
    ),
  )
  assert_eq(store.open_attempt_for_task(live.id).unwrap().id, live_attempt.id)
}

///|
async test "a failed repo remove leaves the repository and links intact" {
  let dir = @fs.tmpdir(prefix="gilir-repo-remove-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo-remove")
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
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo-unlink")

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
  let repo = store.register_repo_root("user", Some(first.id), "/tmp/opencode/repo-unlink-tasks")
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
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo-missing")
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
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo-create")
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
async test "task.update rejects a stray message and rolls back" {
  let dir = @fs.tmpdir(prefix="gilir-stray-message-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "S")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo-stray")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "original",
    body: "",
    status: None,
    priority: None,
  })
  let refused = try {
    let _ = store.update_task("user", task.id, {
      title: Some("renamed"),
      body: None,
      priority: None,
      repo_id: None,
      status: None,
      message: Some("note"),
    })
    false
  } catch {
    @protocol.Invalid(message) => {
      assert_eq(message, "a message is only valid when requesting changes")
      true
    }
    _ => false
  }
  assert_true(refused)
  // The refused update must not have applied its other fields.
  assert_eq(store.task_by_id(task.id).title, "original")

  // A blank message is treated as absent, and a genuine request-changes works.
  let blank = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Todo(Queued))),
    message: Some("   "),
  })
  assert_eq(blank.status, Todo(Queued))
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  let changes = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Todo(Queued))),
    message: Some("please fix"),
  })
  assert_eq(changes.status, Todo(ChangesRequested))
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
  let repo = store.register_repo_root(actor, Some(project.id), "/tmp/opencode/repo-actor")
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
/// in-review -> backlog is an unqueue, so it needs no message; in-review -> todo
/// is a request-changes move, so it requires one. A message on any other move is
/// rejected.
async test "task.update distinguishes unqueue from request-changes" {
  let dir = @fs.tmpdir(prefix="gilir-unqueue-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Q")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/repo-unqueue")
  let make = fn(status : @domain.TaskStatus) raise @protocol.AppError {
    store.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: "q",
      body: "",
      status: Some(status),
      priority: None,
    })
  }
  // in-review -> backlog: unqueue, no message.
  let a = make(InReview)
  let unqueued = store.update_task("user", a.id, {
    title: None, body: None, priority: None, repo_id: None,
    status: Some(Leaf(Backlog)), message: None,
  })
  assert_eq(unqueued.status, Backlog)
  // in-review -> backlog with a message is rejected.
  let b = make(InReview)
  let refused = try {
    let _ = store.update_task("user", b.id, {
      title: None, body: None, priority: None, repo_id: None,
      status: Some(Leaf(Backlog)), message: Some("now"),
    })
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(refused)
  // in-review -> todo requires a message and records it.
  let c = make(InReview)
  let missing = try {
    let _ = store.update_task("user", c.id, {
      title: None, body: None, priority: None, repo_id: None,
      status: Some(Leaf(Todo(Queued))), message: None,
    })
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(missing)
  let changes = store.update_task("user", c.id, {
    title: None, body: None, priority: None, repo_id: None,
    status: Some(Leaf(Todo(Queued))), message: Some("fix"),
  })
  assert_eq(changes.status, Todo(ChangesRequested))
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
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/big")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "big",
    body: "",
    status: Some(Todo(Queued)),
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
    status: Some(Todo(Queued)),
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
