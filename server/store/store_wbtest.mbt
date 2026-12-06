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
      // in-review -> backlog is an unqueue, which main accepts without a
      // message (a message is only valid when requesting changes).
      let _ = store.update_task("user", task.id, {
        title: None,
        body: None,
        priority: None,
        repo_id: None,
        status: Some(Backlog),
        message: None,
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
async test "a failed repo remove leaves the repository and links intact" {
  let dir = @fs.tmpdir(prefix="gilir-repo-remove-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo-remove")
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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo-unlink")

  // The link to `other` does not exist yet: unlinking is a no-op that leaves no
  // audit event.
  let before = store.latest_event_id()
  let unchanged = store.unlink_repo("user", repo.id, other.id)
  assert_eq(unchanged.project_ids, [project.id])
  assert_eq(store.latest_event_id(), before)

  // Relinking an already-linked pair is likewise a no-op.
  let _ = store.link_repo("user", repo.id, other.id)
  let after_link = store.latest_event_id()
  let _ = store.link_repo("user", repo.id, other.id)
  assert_eq(store.latest_event_id(), after_link)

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
  let repo = store.add_repo("user", Some(first.id), "/tmp/opencode/repo-unlink-tasks")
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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo-missing")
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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo-create")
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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo-stray")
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
    status: Some(Todo(Queued)),
    message: Some("   "),
  })
  assert_eq(blank.status, Todo(Queued))
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(InReview),
    message: None,
  })
  let changes = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Todo(Queued)),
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
  let repo = store.add_repo(actor, Some(project.id), "/tmp/opencode/repo-actor")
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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/repo-unqueue")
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
    status: Some(Backlog), message: None,
  })
  assert_eq(unqueued.status, Backlog)
  // in-review -> backlog with a message is rejected.
  let b = make(InReview)
  let refused = try {
    let _ = store.update_task("user", b.id, {
      title: None, body: None, priority: None, repo_id: None,
      status: Some(Backlog), message: Some("now"),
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
      status: Some(Todo(Queued)), message: None,
    })
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(missing)
  let changes = store.update_task("user", c.id, {
    title: None, body: None, priority: None, repo_id: None,
    status: Some(Todo(Queued)), message: Some("fix"),
  })
  assert_eq(changes.status, Todo(ChangesRequested))
}
