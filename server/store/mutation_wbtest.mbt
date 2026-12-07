///|
/// Task mutation rules from main's store tests: update, block, unblock and
/// review accept, refuse and transition exactly as main, with its messages.
/// These are white-box: they call `Store` directly against a fresh database.

///|
/// Capture the error a failing call raises, so its class and message can be
/// asserted; `AppError` carries no equality.
fn mutation_error(body : () -> Unit raise @protocol.AppError) -> @protocol.AppError raise {
  let caught : @protocol.AppError? = try {
    body()
    None
  } catch {
    error => Some(error)
  }
  match caught {
    Some(error) => error
    None => fail("expected the call to be refused")
  }
}

///|
/// The activity kinds a task has recorded, newest last.
fn task_activity_kinds(store : Store, id : @domain.TaskId) -> Array[String] raise {
  store.show(id).activity.map(fn(entry) { entry.kind })
}

///|
/// The index of the first activity row of `kind`, or `None`.
fn activity_index(
  activity : Array[@domain.Activity],
  kind : String,
) -> Int? {
  for index = 0; index < activity.length(); index = index + 1 {
    if activity[index].kind == kind {
      return Some(index)
    }
  }
  None
}

///|
/// The message of the first comment event, whether the payload nests it under
/// `comment` (port shape) or carries it as a top-level `message` (main shape).
fn first_comment_message(
  activity : Array[@domain.Activity],
) -> String? {
  for entry in activity {
    if entry.kind != "task.commented" {
      continue
    }
    match entry.data {
      @json.Json::Object(fields) =>
        match fields.get("comment") {
          Some(@json.Json::Object(comment)) =>
            match comment.get("message") {
              Some(@json.Json::String(text)) => return Some(text)
              _ => ()
            }
          _ =>
            match fields.get("message") {
              Some(@json.Json::String(text)) => return Some(text)
              _ => ()
            }
        }
      _ => ()
    }
  }
  None
}

///|
fn patch_status_only(
  status : @domain.StatusFilter,
  message : String?,
) -> TaskPatch {
  {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(status),
    message,
  }
}

///|
async test "in-review to backlog unqueues without a message" {
  let dir = @fs.tmpdir(prefix="gilir-unqueue-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Q")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="q1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "reviewed",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  // Main treats `in-review -> backlog` as UNQUEUE: no message, no comment.
  let moved = store.update_task(
    "user",
    task.id,
    patch_status_only(Leaf(Backlog), None),
  )
  assert_eq(moved.status, Backlog)
  let activity = store.show(task.id).activity
  let change_index = activity_index(activity, "task.status_changed").unwrap()
  match activity[change_index].data {
    @json.Json::Object(fields) =>
      assert_eq(fields.get("reason"), Some(@json.Json::string("unqueued")))
    _ => fail("status changed data must be an object")
  }
  assert_false(
    store.show(task.id).activity.any(fn(entry) {
      entry.kind == "task.commented"
    }),
  )
  // A message on that move is refused and changes nothing.
  let rejected = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task(
      "user",
      task.id,
      patch_status_only(Leaf(Backlog), Some("note")),
    )
  })
  assert_eq(rejected.code(), "invalid")
  assert_eq(
    rejected.message(),
    "a message is only valid when requesting changes",
  )
  assert_eq(store.task_by_id(task.id).status, Backlog)
}

///|
async test "a message is only valid when requesting changes" {
  let dir = @fs.tmpdir(prefix="gilir-stray-message-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "M")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="m1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "queued",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let before = task_activity_kinds(store, task.id)
  // Main rejects any non-blank message on an update that is not a
  // request-changes, even on a field-only edit.
  for patch in [
    patch_status_only(Leaf(Done), Some("note")),
    {
      title: Some("renamed"),
      body: None,
      priority: None,
      repo_id: None,
      status: None,
      message: Some("note"),
    },
  ] {
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.update_task("user", task.id, patch)
    })
    assert_eq(caught.code(), "invalid")
    assert_eq(caught.message(), "a message is only valid when requesting changes")
  }
  assert_eq(task_activity_kinds(store, task.id), before)
  assert_eq(store.task_by_id(task.id).title, "queued")
}

///|
async test "request changes requires a message and records it first" {
  let dir = @fs.tmpdir(prefix="gilir-request-changes-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "C")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="c1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "reviewed",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  let missing = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task("user", task.id, patch_status_only(Group(Todo(Queued)), None))
  })
  assert_eq(missing.code(), "invalid")
  assert_eq(missing.message(), "a message is required when requesting changes")
  assert_eq(store.task_by_id(task.id).status, InReview)

  let moved = store.update_task(
    "user",
    task.id,
    patch_status_only(Group(Todo(Queued)), Some("  Handle the empty case.  ")),
  )
  assert_eq(moved.status, Todo(ChangesRequested))
  let activity = store.show(task.id).activity
  assert_eq(
    first_comment_message(activity),
    Some("Handle the empty case."),
  )
  // The comment precedes the transition, as main writes it.
  let comment_index = activity_index(activity, "task.commented").unwrap()
  let change_index = activity_index(activity, "task.status_changed").unwrap()
  assert_true(comment_index < change_index)
  assert_eq(store.review_feedback(task.id), Some("Handle the empty case."))
}

///|
async test "a superstate the task already holds is a silent no-op" {
  let dir = @fs.tmpdir(prefix="gilir-noop-status-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "N")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="n1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "changes",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  let _ = store.review("user", task.id, false, Some("rework"))
  // Pin an unmistakably old timestamp so a same-millisecond write cannot hide:
  // a real write would move it forward.
  store.exec(
    "UPDATE tasks SET updated_at = 1000 WHERE seq = \{task.id.value}",
  )
  let before = task_activity_kinds(store, task.id)
  let updated_at = store.task_by_id(task.id).updated_at
  assert_eq(updated_at, 1000L)
  // The task is todo.changes_requested; `todo` names its whole group, so the
  // request is a no-op with no event and no clock bump.
  let same = store.update_task(
    "user",
    task.id,
    patch_status_only(Group(Todo(Queued)), None),
  )
  assert_eq(same.status, Todo(ChangesRequested))
  assert_eq(task_activity_kinds(store, task.id), before)
  assert_eq(store.task_by_id(task.id).updated_at, updated_at)
  // The exact leaf `todo.queued` is a real move, refused from a different leaf.
  let refused = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task(
      "user",
      task.id,
      patch_status_only(Leaf(Todo(Queued)), None),
    )
  })
  assert_eq(refused.code(), "conflict")
  assert_eq(
    refused.message(),
    "task \{task.id.to_string()} cannot move from todo.changes_requested to todo.queued",
  )
}

///|
async test "blocked and scheduler statuses are refused on update" {
  let dir = @fs.tmpdir(prefix="gilir-refused-status-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "R")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="r1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "queued",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  // `blocked` and every blocked leaf point at `gilir block`.
  for status in [@domain.Leaf(Blocked(Manual)), @domain.Group(Blocked(Manual)), @domain.Leaf(Blocked(Timeout(Idle)))] {
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.update_task("user", task.id, patch_status_only(status, None))
    })
    assert_eq(caught.code(), "invalid")
    assert_eq(caught.message(), "use `gilir block` to block a task")
  }
  // Every other runtime state is scheduler-owned.
  for status in [@domain.Leaf(InProgress(Running)), @domain.Group(InProgress(Starting)), @domain.Leaf(Waiting(Input)), @domain.Leaf(Failed)] {
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.update_task("user", task.id, patch_status_only(status, None))
    })
    assert_eq(caught.code(), "invalid")
    assert_eq(
      caught.message(),
      "status \{status.to_string()} is managed by the scheduler and cannot be set directly",
    )
  }
}

///|
async test "a blocked task cannot move before it is unblocked" {
  let dir = @fs.tmpdir(prefix="gilir-blocked-move-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "B")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="b1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "guard",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let _ = store.block("user", task.id, "hold")
  for status in [@domain.Leaf(InReview), @domain.Leaf(Done), @domain.Leaf(Backlog), @domain.Group(Todo(Queued))] {
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.update_task("user", task.id, patch_status_only(status, None))
    })
    assert_eq(caught.code(), "conflict")
    assert_eq(
      caught.message(),
      "task \{task.id.to_string()} is blocked; unblock it before moving it to \{status.to_string()}",
    )
  }
  assert_eq(store.task_by_id(task.id).status, Blocked(Manual))
}

///|
async test "a timed-out input refuses moves and names its session" {
  let dir = @fs.tmpdir(prefix="gilir-timeout-hint-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "T")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="t1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "waiting",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:1", 1L).unwrap()
  let worktree = store.set_task_worktree(attempt.id, dir + "/wt-wait")
  store.link_session(
    attempt.id,
    "ses_wait_" + attempt.id,
    "http://oc/session/ses_wait_" + attempt.id,
    worktree,
  )
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let _ = store.transition_attempt(attempt.id, PendingInput(Some("Waiting on permission: bash")), None)
  let _ = store.transition_attempt(attempt.id, WaitTimeout, None)
  assert_eq(store.task_by_id(task.id).status, Blocked(Timeout(Input)))

  let expected = "task \{task.id.to_string()} cannot move to in-review: session ses_wait_\{attempt.id} is still waiting for input; answer it in OpenCode (http://oc/session/ses_wait_\{attempt.id}) or stop that session first"
  let caught = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task("user", task.id, patch_status_only(Leaf(InReview), None))
  })
  assert_eq(caught.code(), "conflict")
  assert_eq(caught.message(), expected)
  // A timed-out input cannot be unblocked either, with the same hint.
  let unblocked = mutation_error(fn() raise @protocol.AppError {
    let _ = store.unblock("user", task.id, None)
  })
  assert_eq(unblocked.code(), "conflict")
  assert_eq(
    unblocked.message(),
    "task \{task.id.to_string()} cannot be unblocked: session ses_wait_\{attempt.id} is still waiting for input; answer it in OpenCode (http://oc/session/ses_wait_\{attempt.id}) or stop that session first",
  )
  assert_eq(store.task_by_id(task.id).status, Blocked(Timeout(Input)))
}

///|
async test "a scheduler-owned task refuses a human move with main's hint" {
  let dir = @fs.tmpdir(prefix="gilir-owned-hint-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "S")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="s1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "running",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let attempt = store.reserve("http://127.0.0.1:1", 1L).unwrap()
  assert_true(store.claim_prompt(attempt.id))
  let _ = store.transition_attempt(attempt.id, PromptAccepted, None)
  let caught = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task(
      "user",
      task.id,
      patch_status_only(Group(Todo(Queued)), None),
    )
  })
  assert_eq(caught.code(), "conflict")
  assert_eq(
    caught.message(),
    "task \{task.id.to_string()} is in-progress.running; the scheduler owns it until its OpenCode session settles (block it to take it back)",
  )
  // A status with no scheduled path is the generic move error.
  // A failed latest attempt fails its scheduler-owned task.
  let _ = store.finish_attempt(attempt.id, Failure, "boom")
  let generic = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task(
      "user",
      task.id,
      patch_status_only(Leaf(InReview), None),
    )
  })
  assert_eq(generic.code(), "conflict")
  assert_eq(
    generic.message(),
    "task \{task.id.to_string()} cannot move from failed to in-review",
  )
}

///|
async test "block refuses disallowed states and records its message first" {
  let dir = @fs.tmpdir(prefix="gilir-block-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "K")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="k1"))
  let todo = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "todo",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  let backlog = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "backlog",
    body: "",
    status: None,
    priority: None,
  })
  let review = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "review",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  let done = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "done",
    body: "",
    status: Some(Done),
    priority: None,
  })
  // A blank message is invalid before any state check.
  let blank = mutation_error(fn() raise @protocol.AppError {
    let _ = store.block("user", todo.id, "   ")
  })
  assert_eq(blank.code(), "invalid")
  assert_eq(blank.message(), "message is required when blocking a task")
  // backlog is not queued, so there is nothing to block; neither review nor
  // done is a blockable state.
  for task in [backlog, review, done] {
    let before = task_activity_kinds(store, task.id)
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.block("user", task.id, "wait")
    })
    assert_eq(caught.code(), "conflict")
    assert_eq(
      caught.message(),
      "task \{task.id.to_string()} is \{task.status.to_string()}; only todo, in-progress and waiting tasks can be blocked",
    )
    assert_eq(task_activity_kinds(store, task.id), before)
    assert_eq(store.comments_for_task(task.id).length(), 0)
  }
  // A todo task blocks with the message as its detail and a comment first.
  let blocked = store.block("user", todo.id, "Waiting on the **ledger** migration.")
  assert_eq(blocked.status, Blocked(Manual))
  assert_eq(blocked.status_detail, "Waiting on the **ledger** migration.")
  let activity = store.show(todo.id).activity
  let comment_index = activity_index(activity, "task.commented").unwrap()
  let change_index = activity_index(activity, "task.status_changed").unwrap()
  assert_true(comment_index < change_index)
  // A second block is a conflict that points at an ordinary comment.
  let again = mutation_error(fn() raise @protocol.AppError {
    let _ = store.block("user", todo.id, "again")
  })
  assert_eq(again.code(), "conflict")
  assert_eq(
    again.message(),
    "task \{todo.id.to_string()} is already blocked; add an ordinary comment instead",
  )
}

///|
async test "block is refused from both timed-out leaves" {
  let dir = @fs.tmpdir(prefix="gilir-block-timeout-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "X")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="x1"))
  for leaf in ["blocked.timeout_input", "blocked.timeout_idle"] {
    let task = store.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: leaf,
      body: "",
      status: Some(Todo(Queued)),
      priority: None,
    })
    store.exec(
      "UPDATE tasks SET status = '\{leaf}', status_detail = 'waiting' WHERE seq = \{task.id.value}",
    )
    let before = task_activity_kinds(store, task.id)
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.block("user", task.id, "hold")
    })
    assert_eq(caught.code(), "conflict")
    assert_eq(
      caught.message(),
      "task \{task.id.to_string()} is already blocked; add an ordinary comment instead",
    )
    assert_eq(store.task_by_id(task.id).status.to_string(), leaf)
    assert_eq(task_activity_kinds(store, task.id), before)
    assert_eq(store.comments_for_task(task.id).length(), 0)
  }
}

///|
async test "review refuses a task that is not in review" {
  let dir = @fs.tmpdir(prefix="gilir-review-refusal-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "V")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="v1"))
  let backlog = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "backlog",
    body: "",
    status: None,
    priority: None,
  })
  let before = task_activity_kinds(store, backlog.id)
  let refused = mutation_error(fn() raise @protocol.AppError {
    let _ = store.review("user", backlog.id, true, None)
  })
  assert_eq(refused.code(), "conflict")
  assert_eq(
    refused.message(),
    "task \{backlog.id.to_string()} is not in review",
  )
  assert_eq(task_activity_kinds(store, backlog.id), before)
  // A blank request-changes message is invalid before the task lookup, as main
  // validates it first. A missing task proves the order: the message wins.
  let missing = @domain.TaskId::new(99999L).unwrap()
  let blank = mutation_error(fn() raise @protocol.AppError {
    let _ = store.review("user", missing, false, Some("  "))
  })
  assert_eq(blank.code(), "invalid")
  assert_eq(blank.message(), "message is required when requesting changes")
  // Unicode whitespace is blank too; a non-breaking space must not slip
  // through the guard and create an empty-looking comment.
  let nbsp = mutation_error(fn() raise @protocol.AppError {
    let _ = store.review("user", missing, false, Some("\u{00a0}"))
  })
  assert_eq(nbsp.code(), "invalid")
  assert_eq(nbsp.message(), "message is required when requesting changes")
  // An approval with a message records a comment and one status change.
  let review = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "ship it",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  let approved = store.review("user", review.id, true, Some("LGTM"))
  assert_eq(approved.status, Done)
  let kinds = task_activity_kinds(store, review.id)
  assert_eq(
    kinds.filter(fn(kind) { kind == "task.status_changed" }).length(),
    1,
  )
  assert_eq(kinds.filter(fn(kind) { kind == "task.commented" }).length(), 1)
}

///|
async test "update validates a non-positive repository id before the task" {
  let dir = @fs.tmpdir(prefix="gilir-repo-id-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "I")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="i1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "id check",
    body: "",
    status: None,
    priority: None,
  })
  // Main validates the id before it reads the task, so even a missing id
  // reports the repository error first.
  for target in [task.id, @domain.TaskId::new(99999L).unwrap()] {
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.update_task("user", target, {
        title: None,
        body: None,
        priority: None,
        repo_id: Some(0L),
        status: None,
        message: None,
      })
    })
    assert_eq(caught.code(), "invalid")
    assert_eq(caught.message(), "repository must be a positive ID")
  }
  assert_eq(store.task_by_id(task.id).repo_id, repo.id)
}

///|
/// A comment mutation reports the comment, not the task, whether the owner
/// mismatch, the removal or a missing task makes it unknown: main looks the
/// `(comment, task, actor)` tuple up before anything else.
async test "comment mutations report the comment before the task" {
  let dir = @fs.tmpdir(prefix="gilir-comment-lookup-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "L")
  let repo = store.add_repo("user", Some(project.id), git_repo(dir, name="l1"))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "commented",
    body: "",
    status: None,
    priority: None,
  })
  let missing_task = @domain.TaskId::new(99999L).unwrap()
  // Editing or removing an unknown comment on a missing task names the comment.
  for call in [
    fn() raise @protocol.AppError {
      let _ = store.edit_comment("user", missing_task, 4242L, "x")
    },
    fn() raise @protocol.AppError {
      store.remove_comment("user", missing_task, 4242L)
    },
  ] {
    let caught = mutation_error(call)
    assert_eq(caught.code(), "not_found")
    assert_eq(caught.message(), "comment 4242")
  }
  // A foreign actor is reported exactly as an unknown comment, in both verbs.
  let comment = store.comment("user", task.id, "mine")
  for call in [
    fn() raise @protocol.AppError {
      let _ = store.edit_comment("bob", task.id, comment.id, "hijack")
    },
    fn() raise @protocol.AppError {
      store.remove_comment("bob", task.id, comment.id)
    },
  ] {
    let caught = mutation_error(call)
    assert_eq(caught.code(), "not_found")
    assert_eq(caught.message(), "comment \{comment.id}")
  }
  // A removed comment is a conflict, from the owner.
  store.remove_comment("user", task.id, comment.id)
  for call in [
    fn() raise @protocol.AppError {
      let _ = store.edit_comment("user", task.id, comment.id, "again")
    },
    fn() raise @protocol.AppError {
      store.remove_comment("user", task.id, comment.id)
    },
  ] {
    let caught = mutation_error(call)
    assert_eq(caught.code(), "conflict")
    assert_eq(caught.message(), "comment \{comment.id} has been removed")
  }
}
