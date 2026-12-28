///|
/// Task mutation rules: what update, block, unblock, review, claim and session
/// add accept, refuse and record. These are white-box: they call `Store` directly against a fresh database.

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
  status : @domain.TaskStatus,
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
async test "in-review moves to backlog without a message" {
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
  // Only `in-review -> todo` asks for feedback.
  let moved = store.update_task(
    "user",
    task.id,
    patch_status_only(Backlog, None),
  )
  assert_eq(moved.status, Backlog)
  let activity = store.show(task.id).activity
  let change_index = activity_index(activity, "task.status_changed").unwrap()
  match activity[change_index].data {
    @json.Json::Object(fields) =>
      assert_eq(fields.get("reason"), Some(@json.Json::string("moved")))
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
      patch_status_only(Backlog, Some("note")),
    )
  })
  assert_eq(rejected.code(), "invalid")
  assert_eq(
    rejected.message(),
    "a message is only valid when blocking, unblocking or reviewing a task",
  )
  assert_eq(store.task_by_id(task.id).status, Backlog)
}

///|
async test "a message is refused where nothing records it" {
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
    status: Some(Todo),
    priority: None,
  })
  let before = task_activity_kinds(store, task.id)
  // A message nothing would record is refused, even on a field-only edit.
  for patch in [
    patch_status_only(Done, Some("note")),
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
    assert_eq(caught.message(), "a message is only valid when blocking, unblocking or reviewing a task")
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
    let _ = store.update_task("user", task.id, patch_status_only(Todo, None))
  })
  assert_eq(missing.code(), "invalid")
  assert_eq(missing.message(), "message is required when requesting changes")
  assert_eq(store.task_by_id(task.id).status, InReview)

  let moved = store.update_task(
    "user",
    task.id,
    patch_status_only(Todo, Some("  Handle the empty case.  ")),
  )
  assert_eq(moved.status, Todo)
  let activity = store.show(task.id).activity
  assert_eq(
    first_comment_message(activity),
    Some("Handle the empty case."),
  )
  // The comment precedes the transition, as main writes it.
  let comment_index = activity_index(activity, "task.commented").unwrap()
  let change_index = activity_index(activity, "task.status_changed").unwrap()
  assert_true(comment_index < change_index)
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
    status: Some(Todo),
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
  // Neither parked nor finished work has anything to block.
  for task in [backlog, done] {
    let before = task_activity_kinds(store, task.id)
    let caught = mutation_error(fn() raise @protocol.AppError {
      let _ = store.block("user", task.id, "wait")
    })
    assert_eq(caught.code(), "conflict")
    assert_eq(
      caught.message(),
      "task \{task.id.to_string()} is \{task.status.to_string()}; only todo, in-progress and in-review tasks can be blocked",
    )
    assert_eq(task_activity_kinds(store, task.id), before)
    assert_eq(store.comments_for_task(task.id).length(), 0)
  }
  // A todo task blocks with the message as its detail and a comment first.
  let blocked = store.block("user", todo.id, "Waiting on the **ledger** migration.")
  assert_eq(blocked.status, Blocked)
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

///|
/// A store with one repo at `/srv/repo`, for tests that need no Git checkout.
fn claim_store() -> (Store, Repo) raise {
  let store = Store::open(":memory:")
  let project = store.create_project("user", "Core")
  (store, store.register_repo_root("user", Some(project.id), "/srv/repo"))
}

///|
test "update sets any status, applying the workflow step it spells" {
  let (store, repo) = claim_store()
  defer store.close()
  let task = new_task(store, repo, "moves")
  let to = fn(
    status : TaskStatus,
    message : String?,
  ) raise @protocol.AppError {
    let next = store.update_task(
      "user",
      task.id,
      patch_status_only(status, message),
    )
    (next.status, next.status_detail)
  }
  assert_eq(to(InProgress, None), (@domain.InProgress, ""))
  assert_eq(to(Blocked, Some("needs a key")), (@domain.Blocked, "needs a key"))
  // Leaving `blocked` clears the reason, whichever way it leaves.
  assert_eq(to(InReview, None), (@domain.InReview, ""))
  assert_eq(to(InProgress, None), (@domain.InProgress, ""))
  assert_eq(to(Done, None), (@domain.Done, ""))
  assert_eq(to(Todo, None), (@domain.Todo, ""))
  assert_eq(store.comments_for_task(task.id).map(fn(c) { c.message }), [
    "needs a key",
  ])
  let missing = mutation_error(fn() raise @protocol.AppError {
    let _ = to(Blocked, None)
  })
  assert_eq(missing.message(), "message is required when blocking a task")
  // Asking for the status it already has writes nothing.
  let cursor = store.latest_activity_id()
  assert_eq(to(Todo, None), (@domain.Todo, ""))
  assert_eq(store.latest_activity_id(), cursor)
}

///|
test "a claim starts a ready task and returns its whole context" {
  let (store, repo) = claim_store()
  defer store.close()
  let task = new_task(store, repo, "claim me")
  let _ = store.comment("user", task.id, "mind the edge case")
  let cursor = store.latest_activity_id()
  let detail = store.claim_task(
    "agent",
    task.id,
    session_id=Some("ses_1"),
    worktree=Some("/srv/wt/../wt/one/"),
    url=Some("http://localhost/ses_1"),
  )
  assert_eq(detail.task.status, InProgress)
  assert_eq(detail.task.worktree, Some("/srv/wt/one"))
  assert_eq(detail.repo_path, "/srv/repo")
  assert_eq(detail.comments.map(fn(c) { c.message }), ["mind the edge case"])
  assert_eq(detail.sessions.map(fn(s) { (s.id, s.url, s.worktree) }), [
    ("ses_1", Some("http://localhost/ses_1"), Some("/srv/wt/one")),
  ])
  assert_eq(
    store.activity_after(cursor, 10).map(fn(entry) { entry.kind }),
    ["task.status_changed", "task.worktree_recorded", "session.linked"],
  )
  // The loser of a race gets a conflict and records nothing.
  let cursor = store.latest_activity_id()
  let lost = mutation_error(fn() raise @protocol.AppError {
    let _ = store.claim_task(
      "other",
      task.id,
      session_id=Some("ses_2"),
      worktree=None,
      url=None,
    )
  })
  assert_eq(lost.code(), "conflict")
  assert_eq(
    lost.message(),
    "task \{task.id.to_string()} is in-progress; only todo tasks can be claimed",
  )
  assert_eq(store.latest_activity_id(), cursor)
}

///|
test "a claim waits until every blocker is done" {
  let (store, repo) = claim_store()
  defer store.close()
  let task = new_task(store, repo, "dependent")
  let blocker = new_task(store, repo, "blocker")
  store.set_dependency("user", task.id, blocker.id, true)
  let claim = fn() raise @protocol.AppError {
    let _ = store.claim_task(
      "agent",
      task.id,
      session_id=None,
      worktree=None,
      url=None,
    )
  }
  for status in [@domain.InProgress, @domain.InReview] {
    let _ = store.update_task("user", blocker.id, patch_status_only(status, None))
    let refused = mutation_error(claim)
    assert_eq(refused.code(), "conflict")
    assert_eq(
      refused.message(),
      "task \{task.id.to_string()} is blocked by unfinished \{blocker.id.to_string()}",
    )
  }
  let _ = store.review("user", blocker.id, true, None)
  claim()
  assert_eq(store.task_by_id(task.id).status, InProgress)
}

///|
test "a refused claim leaves no partial record" {
  let (store, repo) = claim_store()
  defer store.close()
  let task = new_task(store, repo, "atomic")
  let cursor = store.latest_activity_id()
  for
    (session_id, worktree, url, message) in [
      (Some("s"), Some("relative/dir"), None, "worktree must be an absolute path, not \"relative/dir\""),
      (None, None, Some("http://x"), "a session id is required to record a session URL"),
    ] {
    let refused = mutation_error(fn() raise @protocol.AppError {
      let _ = store.claim_task("agent", task.id, session_id~, worktree~, url~)
    })
    assert_eq(refused.code(), "invalid")
    assert_eq(refused.message(), message)
  }
  assert_eq(store.task_by_id(task.id).status, Todo)
  assert_eq(store.latest_activity_id(), cursor)
}

///|
test "sessions are appended once per task and die with it" {
  let (store, repo) = claim_store()
  defer store.close()
  let task = new_task(store, repo, "runs")
  let other = new_task(store, repo, "other")
  let add = fn(
    id : TaskId,
    session_id : String,
    worktree : String?,
  ) raise @protocol.AppError {
    store.add_session("agent", id, session_id~, worktree~, url=None)
  }
  let _ = add(task.id, "first", Some("/srv/wt/a"))
  let second = add(task.id, " second ", None)
  assert_eq(second.id, "second")
  assert_eq(second.url, None)
  // A session is a record: it moves the worktree, never the status.
  let _ = add(task.id, "third", Some("/srv/wt/b"))
  let detail = store.show(task.id)
  assert_eq(detail.task.status, Todo)
  assert_eq(detail.task.worktree, Some("/srv/wt/b"))
  assert_eq(detail.sessions.map(fn(s) { s.id }), ["first", "second", "third"])
  let duplicate = mutation_error(fn() raise @protocol.AppError {
    let _ = add(task.id, "first", None)
  })
  assert_eq(duplicate.code(), "conflict")
  assert_eq(
    duplicate.message(),
    "session first is already linked to task \{task.id.to_string()}",
  )
  // One session may work on several tasks.
  let _ = add(other.id, "first", None)
  let blank = mutation_error(fn() raise @protocol.AppError {
    let _ = add(task.id, "\u{00A0}", None)
  })
  assert_eq(blank.code(), "invalid")
  let audited = store.show(task.id).activity.length()
  store.delete_task("user", task.id)
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM sessions WHERE task_id = \{task.id.value}",
      "count",
    ),
    0L,
  )
  // The audit feed keeps the deleted task's history.
  assert_eq(store.activity_for_task(task.id).length(), audited + 1)
  assert_eq(store.show(other.id).sessions.length(), 1)
}

///|
test "a recorded worktree pins the task's repository" {
  let (store, repo) = claim_store()
  defer store.close()
  let second = store.register_repo_root(
    "user",
    Some(repo.project_ids[0]),
    "/srv/second",
  )
  let task = new_task(store, repo, "pinned")
  let _ = store.add_session(
    "agent",
    task.id,
    session_id="s",
    worktree=Some("/srv/wt"),
    url=None,
  )
  let refused = mutation_error(fn() raise @protocol.AppError {
    let _ = store.update_task("user", task.id, {
      title: None,
      body: None,
      priority: None,
      repo_id: Some(second.id),
      status: None,
      message: None,
    })
  })
  assert_eq(refused.code(), "conflict")
  assert_eq(
    refused.message(),
    "task \{task.id.to_string()} already has worktree /srv/wt; its repository cannot change",
  )
}
