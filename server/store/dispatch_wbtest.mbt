///|
/// Store tests for main's dispatch operations: session linking, attempt
/// finishing, prompt claiming, scheduler triggers and worktree naming. They
/// mirror the scenarios in main's `dispatch_test.go` and `resume_test.go`,
/// asserting the port's observable behavior.

///|
/// Record a worktree for an attempt. The store never stats the directory, so the
/// path only has to be absolute and cleaned.
fn record_worktree(store : Store, attempt_id : String) -> String raise @protocol.AppError {
  store.set_task_worktree(attempt_id, "/tmp/gilir-wt/" + attempt_id)
}

///|
/// Link a session into an attempt's recorded worktree, the normal order for a
/// bootstrap.
fn link_into_worktree(
  store : Store,
  attempt_id : String,
  session_id : String,
) -> String raise @protocol.AppError {
  let worktree = record_worktree(store, attempt_id)
  store.link_session(
    attempt_id,
    session_id,
    "http://oc/session/" + session_id,
    worktree,
  )
  worktree
}

///|
test "linking a session requires a matching recorded worktree" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "L")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/link")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "session task",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 777L).unwrap()
  // No worktree is recorded yet, so there is nothing a session could run in.
  let early = try {
    store.link_session(attempt.id, "ses_early", "http://early", "/work/early")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(early)
  let worktree = record_worktree(store, attempt.id)

  // Each rejection has main's specific error kind, not merely "some error".
  let invalid : Array[() -> Unit raise @protocol.AppError] = [
    () => store.link_session("", "session", "http://session", worktree),
    () => store.link_session(attempt.id, " ", "http://session", worktree),
    () => store.link_session(attempt.id, "session", " ", worktree),
    () => store.link_session(attempt.id, "session", "http://session", " "),
    () => store.link_session(attempt.id, "session", "http://session", "rel/tree"),
  ]
  for call in invalid {
    let rejected = try {
      call()
      false
    } catch {
      @protocol.Invalid(_) => true
      _ => false
    }
    assert_true(rejected)
  }
  let unknown = try {
    store.link_session("missing", "session", "http://session", worktree)
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(unknown)
  let other_tree = try {
    store.link_session(attempt.id, "session", "http://session", "/work/other")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(other_tree)

  let session_one = "ses_gilir_" + attempt.id
  let session_two = "ses_gilir_alt_" + attempt.id
  store.link_session(
    attempt.id,
    session_one,
    "http://127.0.0.1:4096/session/one",
    worktree,
  )
  // Repeating the same link is a no-op without a second audit event.
  let cursor = store.latest_activity_id()
  store.link_session(
    attempt.id,
    session_one,
    "http://127.0.0.1:4096/session/one",
    worktree,
  )
  assert_eq(store.latest_activity_id(), cursor)
  let rewrite = try {
    store.link_session(
      attempt.id,
      session_one,
      "http://127.0.0.1:4096/session/other",
      worktree,
    )
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(rewrite)
  store.link_session(
    attempt.id,
    session_two,
    "http://127.0.0.1:4096/session/two",
    worktree,
  )

  let detail = store.show(task.id)
  assert_eq(detail.task.worktree, Some(worktree))
  let linked = detail.activity.filter(fn(entry) {
    entry.kind == "session.linked"
  })
  assert_eq(linked.length(), 2)
  let recorded = detail.activity.filter(fn(entry) {
    entry.kind == "task.worktree_recorded"
  })
  assert_eq(recorded.length(), 1)
  assert_eq(detail.sessions.map(fn(session) { session.id }), [
    session_one, session_two,
  ])
  for session in detail.sessions {
    assert_eq(session.state, "linked")
    assert_eq(session.attempt_id, attempt.id)
    assert_eq(session.worktree, Some(worktree))
  }
  let open = store.list_open_attempts()
  assert_eq(open.length(), 1)
  assert_eq(open[0].session_id, Some(session_one))
  assert_eq(open[0].worktree, Some(worktree))

  store.finish_attempt(attempt.id, Success, "all good")
  let finished = store.show(task.id)
  // A successful attempt never promotes the task to review.
  assert_eq(finished.task.status, InProgress(Starting))
  assert_eq(finished.sessions.map(fn(session) { session.state }), [
    "success", "success",
  ])
  let outcomes = finished.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  assert_eq(outcomes.length(), 1)
  assert_eq(
    outcomes[0].data,
    @json.Json::object({
      "task_id": @json.Json::string(task.id.to_string()),
      "attempt_id": @json.Json::string(attempt.id),
      "session_ids": @json.Json::array([
        @json.Json::string(session_one),
        @json.Json::string(session_two),
      ]),
      "outcome": @json.Json::string("success"),
      "detail": @json.Json::string("all good"),
    }),
  )
  // A second finish is a conflict that writes nothing.
  let cursor = store.latest_activity_id()
  let second_finish = try {
    store.finish_attempt(attempt.id, Success, "again")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(second_finish)
  assert_eq(store.latest_activity_id(), cursor)
  // A late new link is refused, but an identical relink after the finish is a
  // no-op, so a retried bootstrap never fails on its own earlier write.
  let late = try {
    store.link_session(attempt.id, "late", "http://late", worktree)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(late)
  store.link_session(
    attempt.id,
    session_one,
    "http://127.0.0.1:4096/session/one",
    worktree,
  )
  let missing = try {
    store.finish_attempt("missing", Success, "")
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing)
}

///|
test "an attempt is abandoned only when its unprompted task left the run" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "AB")
  let repo = store.register_repo_root(
    "user", Some(project.id), "/tmp/opencode/abandon",
  )
  let statuses : Array[@domain.TaskStatus] = [Backlog, Blocked(Manual)]
  for status in statuses {
    let task = store.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: "abandon at the gate",
      body: "",
      status: Some(Todo(Queued)),
      priority: None,
    })
    let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
    assert_eq(attempt.task_id, task.id)
    assert_false(store.abandon_attempt_before_prompt(attempt.id))

    // Exercise the gate's fallback with a claimed task moved by the normal
    // API and subsequently released by a failed send.
    assert_true(store.claim_prompt(attempt.id))
    match status {
      Blocked(_) => ignore(store.block("alice", task.id, "hold"))
      other =>
        ignore(store.update_task("alice", task.id, {
          title: None, body: None, priority: None, repo_id: None,
          status: Some(Leaf(other)), message: None,
        }))
    }
    assert_false(store.abandon_attempt_before_prompt(attempt.id))
    store.release_prompt(attempt.id)
    assert_true(store.abandon_attempt_before_prompt(attempt.id))
    let after = store.open_attempt_by_id(attempt.id).unwrap()
    assert_eq(after.state, AttemptState::Abandoned)
    assert_eq(after.detail, match status {
      Blocked(_) => "task was blocked before the prompt was sent"
      _ => "task moved to backlog before the prompt was sent"
    })
    assert_eq(store.show(task.id).task.status, status)
    assert_true(store.abandon_attempt_before_prompt(attempt.id))
  }
  try store.abandon_attempt_before_prompt("att-missing") catch {
    @protocol.NotFound(_) => ()
    error => raise error
  } noraise {
    _ => fail("unknown attempt must be reported")
  }
}

///|
test "recording a task worktree is write-once and normalizes the path" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "W")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/once")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "worktree",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  // Recording a worktree bumps `updated_at` even when the store clock has not
  // advanced, so the write is visible to a reader that compares timestamps.
  store.exec("UPDATE tasks SET updated_at = 12345 WHERE seq = \{task.id.value}")
  let first = store.set_task_worktree(attempt.id, "/tmp/a/../b/")
  assert_eq(first, "/tmp/b")
  assert_true(store.show(task.id).task.updated_at > 12345)
  // A repeat returns the same path without another event.
  let cursor = store.latest_activity_id()
  assert_eq(store.set_task_worktree(attempt.id, "/tmp/b"), first)
  assert_eq(store.latest_activity_id(), cursor)
  let invalid_calls : Array[() -> String raise @protocol.AppError] = [
    () => store.set_task_worktree("", first),
    () => store.set_task_worktree(attempt.id, "  "),
    () => store.set_task_worktree(attempt.id, "tree"),
  ]
  for call in invalid_calls {
    let rejected = try {
      let _ = call()
      false
    } catch {
      @protocol.Invalid(_) => true
      _ => false
    }
    assert_true(rejected)
  }
  // A different directory conflicts rather than being invalid.
  let different = try {
    let _ = store.set_task_worktree(attempt.id, "/work/other")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(different)
  store.finish_attempt(attempt.id, Abandoned, "")
  // Even the identical directory is a conflict once the attempt is finished.
  let finished = try {
    let _ = store.set_task_worktree(attempt.id, first)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(finished)
}

///|
test "prompt claims are exactly once and can be released" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "P")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/claim")
  let _task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "claim",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_true(store.claim_prompt(attempt.id))
  assert_false(store.claim_prompt(attempt.id))
  // A release lets the next attempt at the same message id claim again.
  store.release_prompt(attempt.id)
  assert_true(store.claim_prompt(attempt.id))
  // A finished attempt is never claimable, and releasing it is harmless.
  store.finish_attempt(attempt.id, Abandoned, "")
  assert_false(store.claim_prompt(attempt.id))
  store.release_prompt(attempt.id)
  let missing = try {
    let _ = store.claim_prompt("missing")
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing)
  let blank = try {
    let _ = store.claim_prompt("  ")
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(blank)
}

///|
test "scheduler triggers go through the attempt and its observation time" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "T")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/trigger")
  let _task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "trigger",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  // Only the six scheduler triggers are accepted here; a human or agent trigger
  // and a reservation are not.
  for trigger in [
    @domain.Trigger::Reserve,
    SessionFailed(None),
    SessionResumed,
    Block("hold"),
  ] {
    let rejected = try {
      let _ = store.transition_attempt(attempt.id, trigger, None)
      false
    } catch {
      @protocol.Invalid(_) => true
      _ => false
    }
    assert_true(rejected)
  }
  let missing = try {
    let _ = store.transition_attempt("missing", PromptAccepted, None)
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing)
  // The observation time stamps both the status clock and the activity row.
  let observed = 1_700_000_000_000L
  let (moved, changed) = store.transition_attempt(
    attempt.id,
    PromptAccepted,
    Some(observed),
  )
  assert_true(changed)
  assert_eq(moved.status, InProgress(Running))
  assert_eq(moved.status_since, observed)
  let activity = store.show(moved.id).activity
  let last = activity[activity.length() - 1]
  assert_eq(last.timestamp, observed)
  // A repeated trigger the machine ignores writes nothing.
  let cursor = store.latest_activity_id()
  let (_, again) = store.transition_attempt(
    attempt.id,
    TreeActive,
    Some(observed),
  )
  assert_false(again)
  assert_eq(store.latest_activity_id(), cursor)
  // A human block wins over the scheduler: the trigger is refused, the block
  // stays, and the attempt is not touched.
  let _ = store.block("alice", moved.id, "needs input")
  let blocked = try {
    let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(blocked)
  assert_eq(store.show(moved.id).task.status, Blocked(Manual))
  // A finished attempt refuses every scheduler trigger.
  store.finish_attempt(attempt.id, Abandoned, "")
  let after_finish = try {
    let _ = store.transition_attempt(attempt.id, TreeActive, None)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(after_finish)
}

///|
test "a wait timeout records the explanatory comment" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "WT")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/wait")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "waiting",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let worktree = record_worktree(store, attempt.id)
  store.link_session(
    attempt.id,
    "ses_wait",
    "http://127.0.0.1:4096/session/wait",
    worktree,
  )
  let start = 1_700_000_000_000L
  let (running, _) = store.transition_attempt(
    attempt.id,
    PromptAccepted,
    Some(start),
  )
  let question = "Approve the migration?"
  let (waiting, changed) = store.transition_attempt(
    attempt.id,
    PendingInput(Some(question)),
    Some(start + 1000L),
  )
  assert_true(changed)
  assert_eq(waiting.status, Waiting(Input))
  assert_eq(waiting.status_detail, question)
  let timeout = start + 30L * 60L * 1000L
  let (blocked, changed) = store.transition_attempt(
    attempt.id,
    WaitTimeout,
    Some(timeout),
  )
  assert_true(changed)
  assert_eq(blocked.status, Blocked(Timeout(Input)))
  assert_eq(store.show(task.id).task.status, Blocked(Timeout(Input)))
  let comments = store.comments_for_task(task.id)
  assert_eq(comments.length(), 1)
  assert_eq(comments[0].actor, "system")
  assert_eq(
    comments[0].message,
    "Gilir stopped counting this task against the concurrency limit after waiting 30m0s: Approve the migration?.\n\nOpenCode session ses_wait (http://127.0.0.1:4096/session/wait) was left running and was not interrupted. Answer the pending question or permission in OpenCode and the task resumes automatically.",
  )
  // A repeated timeout is ignored, so no second comment appears.
  let (_, again) = store.transition_attempt(
    attempt.id,
    WaitTimeout,
    Some(timeout + 1000L),
  )
  assert_false(again)
  assert_eq(store.comments_for_task(task.id).length(), 1)
  let _ = running
}

///|
test "a wait timeout without a session names the session generically" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "WT2")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/wait2")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "idle waiting",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let start = 1_700_000_000_000L
  let _ = store.transition_attempt(attempt.id, PromptAccepted, Some(start))
  let _ = store.transition_attempt(
    attempt.id,
    TreeQuiet,
    Some(start + 1000L),
  )
  let (_, changed) = store.transition_attempt(
    attempt.id,
    SettleElapsed,
    Some(start + 20_000L),
  )
  assert_true(changed)
  let timeout = start + 900_000L
  let _ = store.transition_attempt(attempt.id, WaitTimeout, Some(timeout))
  let comments = store.comments_for_task(task.id)
  assert_eq(comments.length(), 1)
  assert_true(
    comments[0].message.has_prefix(
      "Gilir stopped counting this task against the concurrency limit after waiting 15m0s:",
    ),
  )
  assert_true(
    comments[0].message.contains("Its OpenCode session was left running"),
  )
}

///|
/// Rounding and formatting of the waited duration matches Go's
/// `Duration.Round(time.Minute).String()`.
test "wait timeout rounds the waited duration to whole minutes" {
  assert_eq(format_rounded_duration(0L), "0s")
  assert_eq(format_rounded_duration(29_000L), "0s")
  assert_eq(format_rounded_duration(30_000L), "1m0s")
  assert_eq(format_rounded_duration(30L * 60_000L), "30m0s")
  assert_eq(format_rounded_duration(125L * 60_000L), "2h5m0s")
  assert_eq(format_rounded_duration(-30L * 60_000L), "-30m0s")
}

///|
/// A failing attempt fails the task only when it is the latest one and the task
/// is still scheduler-owned.
test "finishing a failure fails the latest scheduler-owned task" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "F")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/fail")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "rework",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  force_task_status(store, task.id, Todo(ChangesRequested), "", Store::now())
  let first = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let _ = store.transition_attempt(first.id, PromptAccepted, None)
  store.finish_attempt(first.id, Failure, "tests failed")
  let failed = store.show(task.id)
  assert_eq(failed.task.status, Failed)
  assert_eq(failed.task.status_detail, "tests failed")
  let outcomes = failed.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  assert_eq(outcomes.length(), 1)
  let second_finish = try {
    store.finish_attempt(first.id, Failure, "again")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(second_finish)
  // A failed task is not dispatchable.
  assert_true(store.reserve("http://127.0.0.1:4096", 100L) is None)

  let _ = store.update_task("alice", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Todo(Queued))),
    message: None,
  })
  let second = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(second.task_id, task.id)
  complete_attempt(store, second)
  let changes = store.review("user", task.id, false, Some("more coverage"))
  assert_eq(changes.status, Todo(ChangesRequested))
  let third = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(third.task_id, task.id)
  complete_attempt(store, third)
  let done = store.review("carol", task.id, true, None)
  assert_eq(done.status, Done)
  let ended = store.show(task.id)
  assert_eq(
    ended.activity.filter(fn(entry) { entry.kind == "task.claimed" }).length(),
    3,
  )
  assert_eq(
    ended.activity.filter(fn(entry) {
      entry.kind == "session.outcome"
    }).length(),
    3,
  )
  let outcomes = ended.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  let outcome_names = outcomes.map(fn(entry) {
    match entry.data {
      @json.Json::Object(fields) =>
        match fields.get("outcome") {
          Some(@json.Json::String(name)) => name
          _ => ""
        }
      _ => ""
    }
  })
  assert_true(outcome_names.contains("failure"))
  assert_true(outcome_names.contains("success"))
}

///|
/// A late failure leaves a task a person already moved alone, but still audits
/// the outcome, and a manual block survives a failure.
test "a late failure respects the task's decided state" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "LF")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/late")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "manual edits",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.update_task("alice", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(attempt.id, Failure, "late failure")
  let after = store.show(task.id)
  assert_eq(after.task.status, InReview)
  let outcome = after.activity.filter(fn(entry) {
    match entry.data {
      @json.Json::Object(fields) =>
        entry.kind == "session.outcome" &&
        fields.get("detail") == Some(@json.Json::string("late failure"))
      _ => false
    }
  })
  assert_eq(outcome.length(), 1)
  assert_eq(store.list_open_attempts().length(), 0)

  // A manual block is human-owned: a failed run never lifts it.
  let blocked_task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocked",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let blocked_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let _ = store.transition_attempt(blocked_attempt.id, PromptAccepted, None)
  let _ = store.block("alice", blocked_task.id, "hold")
  store.finish_attempt(blocked_attempt.id, Failure, "session died")
  let blocked = store.show(blocked_task.id)
  assert_eq(blocked.task.status, Blocked(Manual))
  assert_eq(blocked.task.status_detail, "hold")
}

///|
/// A failure of an attempt that is not the task's latest does not fail the task.
test "a failure of a superseded attempt leaves the task running" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "S")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/superseded")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "superseded",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  // A later attempt row for the same task makes the first one historical. Only
  // a direct writer can create this shape; the store's own paths cannot.
  store.exec(
    "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, outcome, detail, created_at, finished_at) VALUES ('later', \{task.id.value}, '/tmp/opencode/superseded', 'http://127.0.0.1:4096', 100, 'abandoned', 'abandoned', '', 1, 1)",
  )
  store.finish_attempt(attempt.id, Failure, "stale failure")
  let after = store.show(task.id)
  assert_eq(after.task.status, InProgress(Running))
  assert_eq(store.list_open_attempts().length(), 0)
}

///|
/// A supervisor restart on an unprompted attempt fails the task with a detail a
/// person can act on, rather than leaving it starting forever.
test "a resumed attempt starts with its prompt claimed" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "RA")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/resumed-claim")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "resumed",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let worktree = link_into_worktree(store, attempt.id, "ses_hist")
  let _ = worktree
  let claimed = store.claim_prompt(attempt.id)
  assert_true(claimed)
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.update_task("alice", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(attempt.id, Success, "ready")
  let resumed = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    ["ses_hist"],
    None,
  )
  assert_eq(resumed.length(), 1)
  assert_true(resumed[0].prompt_claimed)
  // The resumed attempt cannot claim a prompt of its own.
  assert_false(store.claim_prompt(resumed[0].id))
  let _ = store.transition_attempt(resumed[0].id, PromptAccepted, None)
}

///|
/// The planner's chosen task and the store's reservation agree across a whole
/// queue, so the pure order and the selection query cannot drift.
test "the planner and the store choose the same task" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "A")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/agree")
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
    title: "blocked",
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
  let changes = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "changes",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Medium),
  })
  force_task_status(store, changes.id, Todo(ChangesRequested), "", Store::now())
  let urgent = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "urgent",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(Urgent),
  })
  let seen : Array[@domain.TaskId] = []
  let mut round = 0
  while round < 8 {
    round = round + 1
    let attempts = store.list_open_attempts()
    let snapshot : @domain.StoreSnapshot = {
      tasks: store.list_tasks({
        project_id: None,
        repo_id: None,
        status: None,
        priority: None,
      }),
      attempts,
      dependencies: store.all_dependencies(),
      queue: store.queue_settings(),
      in_review_blockers: [],
    }
    let observation : @domain.OpenCodeObservation = {
      health: @domain.Available,
      attempts: [],
      server_pid: Some(100L),
    }
    let plan = @domain.reconcile(snapshot, observation, 0L)
    match plan.reserve_task {
      None => break
      Some(planned) => {
        let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
        assert_eq(attempt.task_id, planned)
        seen.push(planned)
        // Move the task to review so the next round considers another one.
        complete_attempt(store, attempt)
      }
    }
  }
  // Every eligible task was planned and reserved exactly once, in the same
  // order on both sides.
  assert_eq(seen.length(), 4)
  assert_eq(seen[0], urgent.id)
  assert_eq(seen[1], changes.id)
  assert_eq(seen[2], plain.id)
  assert_eq(seen[3], blocked.id)
}

///|
/// Main's `worktreeSlug`, including its cap and fallback, so a task's directory
/// reads like its title.
test "worktree names come from the title slug" {
  let repeat = fn(text : String, times : Int32) {
    let out = StringBuilder()
    for _ in 0..<times {
      out.write_string(text)
    }
    out.to_string()
  }
  let forty_seven = repeat("a", 47)
  let forty_eight = repeat("a", 48)
  let cases : Array[(String, String)] = [
    ("", "task"),
    ("   ", "task"),
    ("!!!", "task"),
    ("日本語", "task"),
    ("..", "task"),
    ("  --Leading and trailing--  ", "leading-and-trailing"),
    ("Café au lait", "caf-au-lait"),
    ("GILIR-12: do x", "gilir-12-do-x"),
    ("a/b", "a-b"),
    ("Fix Bug", "fix-bug"),
    // The two non-ASCII runes whose lowercase form is ASCII.
    ("KELVIN \u212A", "kelvin-k"),
    ("İstanbul", "istanbul"),
    // 48 characters pass; a 49th is cut on a word boundary or hard-cut.
    ("a" + forty_seven, forty_eight),
    (forty_eight + "b", forty_eight),
    (forty_seven + " b", forty_seven),
    (forty_seven + " bc", forty_seven),
    (forty_eight + " b", forty_eight),
    ("a " + repeat("b", 60), "a"),
  ]
  for (title, want) in cases {
    assert_eq(worktree_slug(title), want)
  }
}

///|
/// A task keeps the first name chosen for it, and a collision inside one
/// OpenCode project gets a numeric suffix. Another project is independent.
test "worktree names are reserved once per task and project" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "N")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/names")
  let first = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Fix Bug",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let second = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Fix Bug",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let first_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(first_attempt.task_id, first.id)
  let (first_name, existing) = store.reserve_worktree_name(
    first_attempt.id,
    "prj_one",
    ["/tmp/opencode/repo", "/tmp/opencode/other"],
  )
  assert_eq(first_name, "fix-bug")
  assert_false(existing)
  // A repeat returns the same name so a crashed bootstrap cannot ask for a
  // second worktree.
  let (again, again_existing) = store.reserve_worktree_name(
    first_attempt.id,
    "prj_one",
    [],
  )
  assert_eq(again, first_name)
  assert_true(again_existing)
  // The same title in the same project takes a suffix.
  store.finish_attempt(first_attempt.id, Abandoned, "")
  let second_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(second_attempt.task_id, second.id)
  let (second_name, second_existing) = store.reserve_worktree_name(
    second_attempt.id,
    "prj_one",
    [],
  )
  assert_eq(second_name, "fix-bug-2")
  assert_false(second_existing)
  // A directory already in the project also blocks the bare slug.
  let third = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Fix Bug",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  store.finish_attempt(second_attempt.id, Abandoned, "")
  let third_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(third_attempt.task_id, third.id)
  let (third_name, _) = store.reserve_worktree_name(
    third_attempt.id,
    "prj_one",
    ["/tmp/opencode/fix-bug-3"],
  )
  assert_eq(third_name, "fix-bug-4")
  // A different project has its own name space.
  let (other_project_name, other_existing) = store.reserve_worktree_name(
    third_attempt.id,
    "prj_two",
    [],
  )
  assert_eq(other_project_name, "fix-bug")
  assert_false(other_existing)
  // Recording the directory releases every reservation for the task.
  let _ = store.set_task_worktree(third_attempt.id, "/tmp/opencode/fix-bug-4")
  let _third = third
}

///|
/// Recording a worktree, deleting the task or changing its repository releases
/// the reserved name, so a reused task does not keep a stale reservation.
test "recording or moving a task releases its reserved worktree name" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "RN")
  let first_repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/rn1")
  let second_repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/rn2")
  let _task = store.create_task("user", {
    project_id: None,
    repo_id: first_repo.id,
    title: "Release Me",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let (name, _) = store.reserve_worktree_name(attempt.id, "prj", [])
  assert_eq(name, "release-me")
  let _ = store.set_task_worktree(attempt.id, "/tmp/opencode/release-me")
  store.finish_attempt(attempt.id, Abandoned, "")
  // The reservation is gone, so a new task with the same title can take it.
  let sibling = store.create_task("user", {
    project_id: None,
    repo_id: first_repo.id,
    title: "Release Me",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let sibling_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(sibling_attempt.task_id, sibling.id)
  let (sibling_name, sibling_existing) = store.reserve_worktree_name(
    sibling_attempt.id,
    "prj",
    [],
  )
  assert_eq(sibling_name, "release-me")
  assert_false(sibling_existing)
  // Changing the repository releases the reservation too.
  store.finish_attempt(sibling_attempt.id, Abandoned, "")
  let moved = store.create_task("user", {
    project_id: None,
    repo_id: first_repo.id,
    title: "Moves Repo",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let moved_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let _ = store.reserve_worktree_name(moved_attempt.id, "prj", [])
  store.finish_attempt(moved_attempt.id, Abandoned, "")
  // An abandoned attempt leaves the task starting; put it back in the queue as
  // a person would, then move it to another checkout.
  force_task_status(store, moved.id, Todo(Queued), "", Store::now())
  let _ = store.update_task("user", moved.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: Some(second_repo.id),
    status: None,
    message: None,
  })
  let moved_attempt2 = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(moved_attempt2.task_id, moved.id)
  let (moved_name, moved_existing) = store.reserve_worktree_name(
    moved_attempt2.id,
    "prj",
    [],
  )
  assert_eq(moved_name, "moves-repo")
  assert_false(moved_existing)
}

///|
/// A reserved name belongs to an open attempt: a finished attempt cannot
/// reserve one, and an unknown id is a not-found.
test "worktree name reservation validates the attempt" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "NV")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/nv")
  let _task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Validate",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  store.finish_attempt(attempt.id, Abandoned, "")
  let finished = try {
    let _ = store.reserve_worktree_name(attempt.id, "prj", [])
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(finished)
  let missing = try {
    let _ = store.reserve_worktree_name("missing", "prj", [])
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing)
}

///|
/// Deleting a task releases its reserved worktree name, so a new task reusing
/// the title is not pushed onto a `-2` suffix for a directory nobody will
/// record.
test "deleting a task releases its reserved worktree name" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "D")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/delname")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Doomed",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let (name, _) = store.reserve_worktree_name(attempt.id, "prj", [])
  assert_eq(name, "doomed")
  // The delete is refused while the attempt is open.
  let refused = try {
    store.delete_task("user", task.id)
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(refused)
  // Once the attempt is finished and the task deleted, the name is free.
  store.finish_attempt(attempt.id, Abandoned, "")
  store.delete_task("user", task.id)
  let sibling = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Doomed",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let sibling_attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(sibling_attempt.task_id, sibling.id)
  let (sibling_name, existing) = store.reserve_worktree_name(
    sibling_attempt.id,
    "prj",
    [],
  )
  assert_eq(sibling_name, "doomed")
  assert_false(existing)
}

///|
/// Two stores on one database file: each reservation reads the other's
/// committed attempts inside its own write transaction, so a task is never
/// reserved twice and every worker sees the same queue.
async test "two connections never reserve the same task" {
  let dir = @fs.tmpdir(prefix="gilir-dispatch-two-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/dispatch.sqlite"
  let writer = Store::open(path)
  defer writer.close()
  let project = writer.create_project("user", "C")
  let repo = writer.add_repo("user", Some(project.id), git_repo(dir, name="two"))
  for index in 0..<3 {
    let _ = writer.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: "concurrent " + index.to_string(),
      body: "",
      status: Some(Todo(Queued)),
      priority: None,
    })
  }
  let reader = Store::open(path)
  defer reader.close()
  let reserved : Array[@domain.TaskId] = []
  let mut round = 0
  while round < 8 {
    round = round + 1
    // Alternate connections so neither can rely on its own in-memory view.
    let store = if round % 2 == 0 { reader } else { writer }
    match store.reserve("http://127.0.0.1:4096", 2000L + round.to_int64()) {
      Some(attempt) => reserved.push(attempt.task_id)
      None => break
    }
  }
  assert_eq(reserved.length(), 3)
  // Distinct tasks, and the other connection sees all three open attempts.
  let seen : Map[String, Bool] = Map([])
  for task_id in reserved {
    let key = task_id.to_string()
    assert_false(seen.contains(key))
    seen[key] = true
  }
  assert_eq(writer.list_open_attempts().length(), 3)
  assert_eq(reader.list_open_attempts().length(), 3)
}

///|
/// Resuming only the older of a task's two historical sessions still opens the
/// task's newest attempt, keeps the newer link where it was, and a failure of
/// the resumed attempt fails the task.
test "resuming an older session keeps newer history intact" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "O")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/older")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "two sessions",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let first = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let worktree = link_into_worktree(store, first.id, "ses_older")
  let _ = store.claim_prompt(first.id)
  let _ = store.transition_attempt(first.id, PromptAccepted, None)
  let _ = store.update_task("alice", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(first.id, Success, "ready")
  let _ = store.review("alice", task.id, false, Some("again"))
  let second = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  store.link_session(second.id, "ses_newer", "http://oc/s/newer", worktree)
  let _ = store.claim_prompt(second.id)
  let _ = store.transition_attempt(second.id, PromptAccepted, None)
  let _ = store.update_task("alice", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  store.finish_attempt(second.id, Success, "ready again")

  let resumed = store.resume_sessions(
    "http://127.0.0.1:4096",
    100L,
    ["ses_older"],
    None,
  )
  assert_eq(resumed.length(), 1)
  assert_eq(resumed[0].session_id, Some("ses_older"))
  let after = store.show(task.id)
  assert_eq(after.sessions.length(), 2)
  let links : Map[String, String] = Map([])
  for session in after.sessions {
    links[session.id] = session.attempt_id
  }
  assert_eq(links["ses_older"], resumed[0].id)
  assert_eq(links["ses_newer"], second.id)
  // The prior attempt rows keep their own outcome.
  store.finish_attempt(resumed[0].id, Failure, "resumed session failed")
  let failed = store.show(task.id)
  assert_eq(failed.task.status, Failed)
  assert_eq(failed.task.status_detail, "resumed session failed")
  assert_true(failed.attempt is None)
}

///|
/// A scheduler trigger keeps working after task 1 is deleted: the transition
/// reads only its own attempt and task inside the transaction.
test "a transition works after task one was deleted" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "DEL")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/deleted")
  let doomed = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "doomed",
    body: "",
    status: None,
    priority: None,
  })
  assert_eq(doomed.id, @domain.TaskId::new(1L).unwrap())
  store.delete_task("user", doomed.id)
  let survivor = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "survivor",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(attempt.task_id, survivor.id)
  let (moved, changed) = store.transition_attempt(
    attempt.id,
    PromptAccepted,
    None,
  )
  assert_true(changed)
  assert_eq(moved.id, survivor.id)
  assert_eq(moved.status, InProgress(Running))
  // A missing attempt still names the attempt it was asked about.
  let missing = try {
    let _ = store.transition_attempt("missing", TreeActive, None)
    false
  } catch {
    @protocol.NotFound(message) => message.contains("missing")
    _ => false
  }
  assert_true(missing)
}

///|
/// A supplied observation time stamps the transition as given instead of the
/// store clock. (Zero itself is refused as corrupt by the integrity rules.)
test "an explicit observation time is used verbatim" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "E")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/epoch")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "epoch",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let (moved, changed) = store.transition_attempt(
    attempt.id,
    PromptAccepted,
    Some(1L),
  )
  assert_true(changed)
  assert_eq(moved.status_since, 1L)
  assert_eq(store.show(task.id).task.status_since, 1L)
  let last = store.show(task.id).activity
  assert_eq(last[last.length() - 1].timestamp, 1L)
}

///|
/// A vacuum can make the store's own clock read the same millisecond for two
/// writes; the wait comment still derives its duration from the observed times,
/// not from a clock sampled at the write.
test "the wait comment duration comes from the observed times" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "WD")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/waitdur")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "duration",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let start = 1_000_000L
  let _ = store.transition_attempt(attempt.id, PromptAccepted, Some(start))
  let _ = store.transition_attempt(
    attempt.id,
    PendingInput(Some("Pick a name")),
    Some(start + 1_000L),
  )
  // 125 minutes later: the comment says 2h5m0s, from the observation times.
  let _ = store.transition_attempt(
    attempt.id,
    WaitTimeout,
    Some(start + 125L * 60L * 1000L),
  )
  let comments = store.comments_for_task(task.id)
  assert_eq(comments.length(), 1)
  assert_true(comments[0].message.contains("after waiting 2h5m0s:"))
}

///|
/// A supplementary character in the title or a directory name must not split a
/// UTF-16 surrogate pair; both are pure string processing here.
test "worktree names handle supplementary characters" {
  assert_eq(worktree_slug("Fix 🚀 the build"), "fix-the-build")
  assert_eq(worktree_slug("Ship 🚀"), "ship")
  assert_eq(path_basename("/tmp/opencode/🚀"), "🚀")
  assert_eq(path_basename("/tmp/opencode/repo/"), "repo")
  assert_eq(path_basename(""), ".")
  assert_eq(path_basename("/"), "/")
}

///|
/// A session prompt is claimed only while the task is still starting: a person
/// who blocks or moves the task while the worktree and session are being
/// created wins, and no prompt is sent into a run the task no longer owns.
test "claiming a prompt for starting rechecks task ownership" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "CS")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/claim-start")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "claim start",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  // A task still starting can claim.
  assert_true(store.claim_prompt_for_starting(attempt.id))
  // A claimed attempt cannot claim again.
  assert_false(store.claim_prompt_for_starting(attempt.id))

  // A blocked task never claims: the person's decision wins over the bootstrap.
  let blocked_task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blocked start",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  store.finish_attempt(attempt.id, Abandoned, "")
  let second = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(second.task_id, blocked_task.id)
  let _ = store.block("alice", blocked_task.id, "stop")
  assert_false(store.claim_prompt_for_starting(second.id))
  let missing = try {
    let _ = store.claim_prompt_for_starting("missing")
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing)
  let _task = task
}

///|
/// Whitespace validation matches Go's `TrimSpace`: a value made only of a
/// non-breaking space is empty, not a valid session URL or attempt ID.
test "whitespace validation covers unicode spaces" {
  assert_eq(trim_space("\u00A0\t x \u3000"), "x")
  assert_eq(trim_space("\u00A0"), "")
  assert_eq(trim_space("  "), "")
  let store = Store::open(":memory:")
  defer store.close()
  let blank = try {
    let _ = store.claim_prompt("\u00A0")
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(blank)
}


///|
/// A task with no recorded worktree cannot satisfy a session link.
test "an absent worktree refuses a session link" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "BW")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/blankwt")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "blank worktree",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  // The schema refuses a blank worktree outright; an unrecorded one is absent.
  assert_eq(store.task_worktree(task.id), None)
  let refused = try {
    store.link_session(attempt.id, "ses_x", "http://oc/s/x", "/tmp/x")
    false
  } catch {
    @protocol.Conflict(_) => true
    _ => false
  }
  assert_true(refused)
}

///|
/// `finish_attempt_leaving_task` closes only while the task is still in the one
/// status the watcher observed. A task that moved again between the observation
/// and the write keeps its attempt open, so a person's Unblock is not stranded.
test "leaving-task finish requires the single observed status" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "L")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/leaving")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "leaving",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  let worktree = record_worktree(store, attempt.id)
  store.link_session(attempt.id, "ses_leaving", "http://oc/s", worktree)
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  // The observed status is in-review; a person then moves it to done.
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  let cursor = store.latest_activity_id()
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Done)),
    message: None,
  })
  let moved_cursor = store.latest_activity_id()
  // Observed in-review, now done: no close, no outcome event.
  assert_false(
    store.finish_attempt_leaving_task(attempt.id, Success, "finished", [
      InReview,
    ]),
  )
  assert_eq(store.latest_activity_id(), moved_cursor)
  assert_true(store.show(task.id).attempt is Some(_))
  // Observed done, still done: it closes.
  assert_true(
    store.finish_attempt_leaving_task(attempt.id, Success, "finished", [Done]),
  )
  let closed = store.show(task.id)
  assert_true(closed.attempt is None)
  let outcomes = closed.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  assert_eq(outcomes.length(), 1)
  assert_true(moved_cursor > cursor)
}

///|
/// A reservation whose task left the run before its prompt was sent is
/// abandoned; one whose task is still runtime-owned, or whose prompt was
/// claimed, is kept for retry.
test "an unprompted reservation is abandoned only when the task moved" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "A")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/abandon")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "abandon",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  // Still in-progress.starting: the attempt is kept so the dropped prompt can
  // be resent with the same message id.
  assert_false(store.abandon_attempt_before_prompt(attempt.id))
  assert_eq(store.list_open_attempts().length(), 1)
  // A claimed prompt may already be on the wire: kept for observation.
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Backlog)),
    message: None,
  })
  assert_false(store.abandon_attempt_before_prompt(attempt.id))
  assert_eq(store.list_open_attempts().length(), 1)

  // A second task with no claim, moved to backlog, is abandoned.
  let other = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "other",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let second = store.reserve("http://127.0.0.1:4096", 100L).unwrap()
  assert_eq(second.task_id, other.id)
  let cursor = store.latest_activity_id()
  // The move itself abandons the unclaimed attempt in its own transaction
  // (main's `settleAttemptAfterMove`); the watcher's call then finds it closed.
  let _ = store.update_task("user", other.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(Backlog)),
    message: None,
  })
  assert_true(store.abandon_attempt_before_prompt(second.id))
  let detail = store.show(other.id)
  assert_eq(detail.task.status, Backlog)
  assert_true(detail.attempt is None)
  let outcomes = detail.activity.filter(fn(entry) {
    entry.kind == "session.outcome"
  })
  assert_eq(outcomes.length(), 1)
  match outcomes[0].data {
    { "outcome": @json.Json::String(value), .. } => assert_eq(value, "abandoned")
    _ => fail("the abandonment must be audited")
  }
  assert_true(store.latest_activity_id() > cursor)
  // Abandoning again is harmless and reports the attempt already closed.
  assert_true(store.abandon_attempt_before_prompt(second.id))
  // A missing attempt is a clear error, not a silent no-op.
  let missing = try {
    let _ = store.abandon_attempt_before_prompt("att-missing")
    false
  } catch {
    @protocol.NotFound(_) => true
    _ => false
  }
  assert_true(missing)
}
