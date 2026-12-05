///|
async test "project, repo and task lifecycle" {
  let dir = @fs.tmpdir(prefix="gilir-store-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
test "attempt closure records one outcome for all linked sessions atomically" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "Core")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Close attempt",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:1", 1L, task.id).unwrap()
  store.link_session(attempt.id, "ses_root", "http://oc/s/root", "active")
  store.link_session(attempt.id, "ses_child", "http://oc/s/child", "active")
  let cursor = store.latest_event_id()
  assert_false(
    store.finish_attempt_leaving_task(attempt.id, Success, "finished", [Done]),
  )
  assert_eq(store.latest_event_id(), cursor)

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
    "active", "active",
  ])
  assert_eq(store.latest_event_id(), cursor)
  assert_false(
    pending.activity.any(fn(entry) { entry.kind == "session.outcome" }),
  )
  store.exec("DROP TRIGGER reject_outcome")

  store.mark_prompt_claimed(attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)
  let moved = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
    message: None,
  })
  let cursor = store.latest_event_id()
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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Close before linking",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:1", 1L, task.id).unwrap()
  let cursor = store.latest_event_id()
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
async test "reserve only claims the planned task" {
  let dir = @fs.tmpdir(prefix="gilir-reserve-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "deleting a blocker is refused and comments are validated" {
  let dir = @fs.tmpdir(prefix="gilir-delete-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "review feedback is recorded and queryable" {
  let dir = @fs.tmpdir(prefix="gilir-review-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "a task with removed comments can still be deleted" {
  let dir = @fs.tmpdir(prefix="gilir-delete-comment-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "changing a task repository clears its recorded worktree" {
  let dir = @fs.tmpdir(prefix="gilir-worktree-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "legacy event-only comments are materialized once" {
  let dir = @fs.tmpdir(prefix="gilir-backfill-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
}

///|
async test "legacy edit and removal replay to their final state" {
  let dir = @fs.tmpdir(prefix="gilir-backfill2-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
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
    prompt_delivered_at: None,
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
  let attempt = match store.reserve("http://127.0.0.1:1", 1L, task.id) {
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
    "active",
  )
  store.mark_prompt_claimed(attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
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
        status: Some(Done),
        message: None,
      })
    }
    Backlog => {
      let _ = store.update_task("user", task.id, {
        title: None,
        body: None,
        priority: None,
        repo_id: None,
        status: Some(Backlog),
        message: Some("archive it"),
      })
    }
    Todo(ChangesRequested) => {
      let _ = store.review("user", task.id, false, Some("more"))
    }
    _ => raise @protocol.Internal("unsupported target \{target.to_string()}")
  }
  (task.id, session_id)
}

///|
async test "resume_sessions re-attaches every eligible state" {
  let targets : Array[TaskStatus] = [
    InReview,
    Done,
    Backlog,
    Todo(ChangesRequested),
  ]
  for target in targets {
    let dir = @fs.tmpdir(prefix="gilir-resume-test-")
    defer @fs.rmdir(dir, recursive=true)
    let store = Store::open(dir + "/store.sqlite")
    defer store.close()
    let project = store.create_project("user", "R")
    let repo = store.add_repo(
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
      1_700_000_000_000L,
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
  let repo = store.add_repo(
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
  let open = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "open",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let open_attempt = match store.reserve("http://127.0.0.1:1", 1L, open.id) {
    Some(attempt) => attempt
    None => fail("expected a reservation")
  }
  store.link_session(
    open_attempt.id,
    "ses_open",
    "http://oc/session/ses_open",
    "active",
  )
  let resumed = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    ["ses_open", "ses_unknown"],
    0L,
  )
  assert_eq(resumed.length(), 0)
  assert_eq(store.list_open_attempts().length(), 1)
  assert_eq(store.show(blocked.id).task.status, Blocked(Manual))
}

///|
async test "resume_sessions validates its endpoint and deduplicates" {
  let dir = @fs.tmpdir(prefix="gilir-resume-validate-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let blank = try {
    let _ = store.resume_sessions("  ", 100L, ["ses_x"], 0L)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(blank)
  let zero_pid = try {
    let _ = store.resume_sessions("http://127.0.0.1:4096", 0L, ["ses_x"], 0L)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(zero_pid)
  let empty = store.resume_sessions("http://127.0.0.1:4096", 100L, [], 0L)
  assert_eq(empty.length(), 0)
}

///|
/// Two historical sessions of one task both active: the newest link wins, the
/// other keeps its old attempt, and a failure of the resumed attempt — the
/// task's latest — still fails the task.
async test "resume_sessions attaches the newest session once" {
  let dir = @fs.tmpdir(prefix="gilir-resume-newest-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.add_repo(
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
  let first = match store.reserve("http://127.0.0.1:1", 1L, task.id) {
    Some(attempt) => attempt
    None => fail("expected a reservation")
  }
  store.link_session(first.id, "ses_older", "http://oc/s/older", "active")
  store.mark_prompt_claimed(first.id)
  let _ = store.fire("system", task.id, PromptAccepted)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
    message: None,
  })
  store.finish_attempt(first.id, @domain.AttemptOutcome::Success, "ready")
  let second = match store.review("user", task.id, false, Some("again")) {
    _ => ()
  }
  let _ = second
  let second_attempt = match store.reserve("http://127.0.0.1:1", 1L, task.id) {
    Some(attempt) => attempt
    None => fail("expected a second reservation")
  }
  store.link_session(
    second_attempt.id,
    "ses_newer",
    "http://oc/s/newer",
    "active",
  )
  store.mark_prompt_claimed(second_attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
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
    0L,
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
  // resumed is older than the task's other history.
  // The watcher closes the attempt and then fails the task, as it does for any
  // failed run.
  store.finish_attempt(
    resumed[0].id,
    @domain.AttemptOutcome::Failure,
    "resumed session failed",
  )
  let _ = store.fire(
    "system",
    task.id,
    SessionFailed(Some("resumed session failed")),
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
  let dir = @fs.tmpdir(prefix="gilir-resume-slot-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.add_repo(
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
    0L,
  )
  assert_eq(resumed.length(), 1)
  let observation : @domain.OpenCodeObservation = {
    health: @domain.Available,
    attempts: [
      {
        attempt_id: resumed[0].id,
        tree_active: true,
        own_tree_active: true,
        pending_input: false,
        quiet: false,
        failed: false,
        settle_elapsed: false,
        wait_elapsed: false,
        idle_at: None,
        outcome: None,
        session_id: Some(session_id),
        session_url: None,
        prompt_delivered_at: None,
        failure_detail: None,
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
    0L,
  )
  assert_eq(again.length(), 0)
  assert_eq(store.list_open_attempts().length(), 1)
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
  let attempt = match store.reserve("http://127.0.0.1:1", 1L, task.id) {
    Some(attempt) => attempt
    None => raise @protocol.Internal("expected a reservation for " + title)
  }
  (task, attempt)
}

///|
/// Move a reserved, claimed attempt into an idle runtime state so a person's
/// move can settle it.
fn drive_idle(
  store : Store,
  task : Task,
  attempt : @domain.DispatchAttempt,
  timeout : Bool,
) -> Unit raise @protocol.AppError {
  store.mark_prompt_claimed(attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)
  let _ = store.fire("system", task.id, TreeQuiet)
  let _ = store.fire("system", task.id, SettleElapsed)
  if timeout {
    let _ = store.fire("system", task.id, WaitTimeout)
  }
}

///|
async test "blocking an unprompted start abandons its attempt and requeues" {
  let dir = @fs.tmpdir(prefix="gilir-block-settle-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "B")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/settle-repo")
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
    .reserve("http://127.0.0.1:1", 1L, task.id)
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
    "/tmp/opencode/settle-running-repo",
  )
  let (task, attempt) = settle_task(store, repo, "running")
  store.mark_prompt_claimed(attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)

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
    "/tmp/opencode/settle-move-repo",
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
      status: Some(target),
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
      assert_true(store.reserve("http://127.0.0.1:1", 1L, task.id) is Some(_))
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
    "/tmp/opencode/settle-idle-repo",
  )
  let (task, attempt) = settle_task(store, repo, "idle")
  drive_idle(store, task, attempt, false)
  assert_eq(store.task_by_id(task.id).status, Waiting(Idle))

  let reviewing = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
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
  assert_true(store.reserve("http://127.0.0.1:1", 1L, task.id) is Some(_))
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
    "/tmp/opencode/settle-running-move-repo",
  )
  let (task, attempt) = settle_task(store, repo, "running move")
  store.mark_prompt_claimed(attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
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
    "/tmp/opencode/settle-timeout-repo",
  )
  let (task, attempt) = settle_task(store, repo, "timeout idle")
  drive_idle(store, task, attempt, true)
  assert_eq(store.task_by_id(task.id).status, Blocked(Timeout(Idle)))

  let unblocked = store.unblock("user", task.id, Some("try again"))
  assert_eq(unblocked.status, Todo(Unblocked))
  let closed = store.open_attempt_by_id(attempt.id).unwrap()
  assert_eq(closed.state, @domain.AttemptState::Abandoned)
  assert_eq(closed.detail, @domain.DETAIL_ABANDONED_FOR_FRESH_ATTEMPT)
  assert_eq(store.list_open_attempts().length(), 0)
  assert_true(store.reserve("http://127.0.0.1:1", 1L, task.id) is Some(_))

  // The same timed-out state moved to done succeeds its attempt instead.
  let (done, done_attempt) = settle_task(store, repo, "timeout done")
  drive_idle(store, done, done_attempt, true)
  let _ = store.update_task("user", done.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Done),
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
    "/tmp/opencode/settle-manual-repo",
  )
  let (task, attempt) = settle_task(store, repo, "manual close")
  store.mark_prompt_claimed(attempt.id)
  let _ = store.fire("system", task.id, PromptAccepted)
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

  // Race: an unblock before the close leaves the attempt open.
  let (live, live_attempt) = settle_task(store, repo, "manual race")
  store.mark_prompt_claimed(live_attempt.id)
  let _ = store.fire("system", live.id, PromptAccepted)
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
