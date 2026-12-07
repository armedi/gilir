///|
/// The activity history main records. Every case asserts the recorded events,
/// or their deliberate absence for a no-op write, and the payload fields a
/// reader (activity feed, hooks, task show) depends on.

///|
fn activity_error_of(
  f : () -> Unit raise @protocol.AppError,
) -> @protocol.AppError? {
  f() catch {
    error => return Some(error)
  }
  None
}

///|
/// Event types after `cursor`, in write order.
fn kinds_after(store : Store, cursor : Int64) -> Array[String] raise @protocol.AppError {
  store.activity_after(cursor, 100).map(fn(item) { item.kind })
}

///|
/// The message carried by a `task.commented` payload. The port wraps each
/// comment in `{comment: {...}}`; main writes `{message}`. Either way the text
/// is what a reader sees.
fn comment_message(data : @json.Json) -> String {
  let field = fn(value : @json.Json, name : String) -> String {
    match value {
      @json.Json::Object(fields) =>
        match fields.get(name) {
          Some(@json.Json::String(text)) => text
          _ => ""
        }
      _ => ""
    }
  }
  match data {
    @json.Json::Object(fields) =>
      match fields.get("comment") {
        Some(inner) => field(inner, "message")
        None => field(data, "message")
      }
    _ => ""
  }
}

///|
/// A string field of a `task.commented` payload's envelope, for the metadata
/// that sits beside `comment`.
fn nested_text(data : @json.Json, name : String) -> String {
  match data {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
/// A project, a repo linked only to it, and one queued task.
fn activity_seed(
  store : Store,
  project_name : String,
  repo_path : String,
) -> (Project, Repo, Task) raise @protocol.AppError {
  let project = store.create_project("user", project_name)
  let repo = store.register_repo_root("user", Some(project.id), repo_path)
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "task",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  (project, repo, task)
}

///|
/// Block, unblock and approval messages are recorded as `task.commented`
/// exactly where main records them (U16 / S12).
async test "block, unblock and approval messages are recorded as comments" {
  let dir = @fs.tmpdir(prefix="gilir-activity-messages-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let (_project, repo, task) = activity_seed(
    store,
    "Messages",
    "/tmp/opencode/messages",
  )
  let cursor = store.latest_activity_id()

  // A block records the message as a comment, then the status change.
  let blocked = store.block("user", task.id, "needs a decision")
  assert_eq(blocked.status, Blocked(Manual))
  assert_eq(blocked.status_detail, "needs a decision")
  assert_eq(kinds_after(store, cursor), [
    "task.commented", "task.status_changed",
  ])
  let events = store.activity_after(cursor, 100)
  assert_eq(comment_message(events[0].data), "needs a decision")
  // A block message is an ordinary comment: no purpose tag.
  assert_eq(nested_text(events[0].data, "purpose"), "")
  assert_eq(store.comments_for_task(task.id).map(fn(c) { c.message }), [
    "needs a decision",
  ])

  // Unblocking with a note records it with `purpose: "unblock"` before the
  // status change, so the dispatch prompt can find it.
  let cursor = store.latest_activity_id()
  let unblocked = store.unblock("user", task.id, Some("decision made"))
  assert_eq(unblocked.status, Todo(Unblocked))
  assert_eq(kinds_after(store, cursor), [
    "task.commented", "task.status_changed",
  ])
  let events = store.activity_after(cursor, 100)
  assert_eq(comment_message(events[0].data), "decision made")
  // The unblock purpose rides in the payload too, as it does on main, so the
  // dispatch prompt can find the note without reading the comments table.
  assert_eq(nested_text(events[0].data, "purpose"), "unblock")
  assert_eq(store.comments_for_task(task.id).map(fn(c) { c.message }), [
    "needs a decision", "decision made",
  ])

  // Unblocking without a note records only the status change.
  let _ = store.block("user", task.id, "again")
  let cursor = store.latest_activity_id()
  let _ = store.unblock("user", task.id, None)
  assert_eq(kinds_after(store, cursor), ["task.status_changed"])

  // A non-blank approval message is a comment; a blank one is not.
  let review = store.update_task("user", task.id, {
    title: None,
    body: None,
    priority: None,
    repo_id: None,
    status: Some(Leaf(InReview)),
    message: None,
  })
  assert_eq(review.status, InReview)
  let cursor = store.latest_activity_id()
  let approved = store.review("user", task.id, true, Some("looks right"))
  assert_eq(approved.status, Done)
  assert_eq(kinds_after(store, cursor), [
    "task.commented", "task.status_changed",
  ])
  let approval = store.activity_after(cursor, 100)
  assert_eq(comment_message(approval[0].data), "looks right")
  // An approval note is an ordinary comment, not an unblock note.
  assert_eq(nested_text(approval[0].data, "purpose"), "")

  let second = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "second",
    body: "",
    status: Some(InReview),
    priority: None,
  })
  let cursor = store.latest_activity_id()
  let _ = store.review("user", second.id, true, Some("   "))
  assert_eq(kinds_after(store, cursor), ["task.status_changed"])
  assert_eq(store.comments_for_task(second.id).length(), 0)
  assert_eq(store.comments_for_task(task.id).map(fn(c) { c.message }), [
    "needs a decision", "decision made", "again", "looks right",
  ])
}

///|
/// `repo add` without `--project` auto-creates a project and records
/// `project.created` before `repo.added`, as main does (N44).
async test "repo add with an auto-created project records project.created" {
  let dir = @fs.tmpdir(prefix="gilir-activity-autoproject-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let alpha = git_repo(dir, name="alpha")
  let cursor = store.latest_activity_id()
  let repo = store.add_repo("user", None, alpha)
  assert_eq(repo.project_ids.length(), 1)
  let events = store.activity_after(cursor, 100)
  assert_eq(events.map(fn(item) { item.kind }), [
    "project.created", "repo.added",
  ])
  // Both rows carry the new project, so hooks can associate them.
  assert_eq(events[0].project_id, Some(repo.project_ids[0]))
  assert_eq(events[1].project_id, Some(repo.project_ids[0]))
  assert_eq(events[0].data, @json.Json::object({
    "id": @json.Json::number(repo.project_ids[0].to_double()),
    "name": @json.Json::string("alpha"),
  }))
  // The repo row records the canonical root and its one link.
  assert_eq(repo.path, alpha)
  assert_eq(events[1].data, @json.Json::object({
    "id": @json.Json::number(repo.id.to_double()),
    "path": @json.Json::string(alpha),
    "project_ids": @json.Json::array([
      @json.Json::number(repo.project_ids[0].to_double()),
    ]),
  }))

  // A repo added to an existing project records only its own event.
  let beta = git_repo(dir, name="beta")
  let cursor = store.latest_activity_id()
  let _ = store.add_repo("user", Some(repo.project_ids[0]), beta)
  assert_eq(kinds_after(store, cursor), ["repo.added"])

  // Re-adding an already-registered path is a conflict: no project is
  // created, nothing is linked, and the feed does not move.
  let cursor = store.latest_activity_id()
  let again = add_error(store, None, alpha)
  let expected = "repository \"" + alpha + "\" is already registered as repo " +
    repo.id.to_string()
  assert_true(again is Some(@protocol.Conflict(message)) && message == expected)
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.list_projects().length(), 1)
}

///|
/// A duplicate dependency add, an absent removal and a self-edge write nothing
/// and leave `updated_at` alone; a real change records one event and bumps it
/// (N45 / S7 / S8).
async test "duplicate and absent dependency writes are no-ops" {
  let dir = @fs.tmpdir(prefix="gilir-activity-deps-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let (_project, repo, blocker) = activity_seed(store, "Deps", "/tmp/opencode/deps")
  let dependent = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "dependent",
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
  // Pin a known-old timestamp so a real bump is unambiguous even when the
  // whole test runs inside one millisecond.
  store.exec(
    "UPDATE tasks SET updated_at = 1 WHERE seq = " +
    dependent.id.value.to_string(),
  )
  let cursor = store.latest_activity_id()

  // A real add records one event and bumps updated_at.
  store.set_dependency("user", dependent.id, blocker.id, true)
  assert_eq(kinds_after(store, cursor), ["dependency.added"])
  let after_add = store.task_by_id(dependent.id).updated_at
  assert_true(after_add > 1L)
  let event = store.activity_after(cursor, 100)[0]
  assert_eq(event.data, @json.Json::object({
    "task_id": @json.Json::string(dependent.id.to_string()),
    "depends_on": @json.Json::string(blocker.id.to_string()),
  }))

  // A duplicate add writes nothing and does not touch the timestamp.
  let cursor = store.latest_activity_id()
  store.set_dependency("user", dependent.id, blocker.id, true)
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.task_by_id(dependent.id).updated_at, after_add)
  assert_eq(kinds_after(store, cursor), [])

  // A real remove records one event and bumps updated_at again.
  store.exec(
    "UPDATE tasks SET updated_at = 1 WHERE seq = " +
    dependent.id.value.to_string(),
  )
  store.set_dependency("user", dependent.id, blocker.id, false)
  assert_eq(kinds_after(store, cursor), ["dependency.removed"])
  let after_remove = store.task_by_id(dependent.id).updated_at
  assert_true(after_remove > 1L)

  // A repeated remove writes nothing.
  let cursor = store.latest_activity_id()
  store.set_dependency("user", dependent.id, blocker.id, false)
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.task_by_id(dependent.id).updated_at, after_remove)

  // A self-edge is refused in both directions and writes nothing.
  let cursor = store.latest_activity_id()
  let add_self = activity_error_of(() => {
    store.set_dependency("user", dependent.id, dependent.id, true)
  })
  assert_true(add_self is Some(@protocol.Invalid("a task cannot depend on itself")))
  let remove_self = activity_error_of(() => {
    store.set_dependency("user", dependent.id, dependent.id, false)
  })
  assert_true(remove_self is Some(@protocol.Invalid("a task cannot depend on itself")))
  assert_eq(store.latest_activity_id(), cursor)
}

///|
/// Duplicate links, an absent unlink, a same-name rename and an empty queue
/// patch write nothing; the real forms record one event each (N45 / S8).
async test "no-op repo, project and queue writes record nothing" {
  let dir = @fs.tmpdir(prefix="gilir-activity-noop-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let (project, repo, _task) = activity_seed(store, "Noop", "/tmp/opencode/noop")

  // A duplicate link is a silent no-op.
  let cursor = store.latest_activity_id()
  let _ = store.link_repo("user", repo.id, project.id)
  assert_eq(store.latest_activity_id(), cursor)

  // Unlinking an absent pair is a no-op, even for a single-link repository:
  // only the link that exists may trip the "must stay linked" rule.
  let absent = store.create_project("user", "Absent")
  let cursor = store.latest_activity_id()
  let _ = store.unlink_repo("user", repo.id, absent.id)
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.repo_by_id(repo.id).project_ids, [project.id])

  // An absent unlink with several links is silent too.
  let other = store.create_project("user", "Other")
  let _ = store.link_repo("user", repo.id, other.id)
  assert_eq(kinds_after(store, cursor), ["project.created", "repo.linked"])
  let third = store.create_project("user", "Third")
  let cursor = store.latest_activity_id()
  let _ = store.unlink_repo("user", repo.id, third.id)
  assert_eq(store.latest_activity_id(), cursor)

  // A real unlink records one event; then unlinking the last link is refused
  // and writes nothing.
  let _ = store.unlink_repo("user", repo.id, other.id)
  assert_eq(kinds_after(store, cursor), ["repo.unlinked"])
  assert_eq(store.repo_by_id(repo.id).project_ids, [project.id])
  let cursor = store.latest_activity_id()
  let orphan = activity_error_of(() => {
    let _ = store.unlink_repo("user", repo.id, project.id)
  })
  assert_true(orphan is Some(@protocol.Conflict(_)))
  assert_eq(store.latest_activity_id(), cursor)

  // Renaming to the current name writes nothing.
  let cursor = store.latest_activity_id()
  let renamed = store.rename_project("user", project.id, "Noop")
  assert_eq(renamed.name, "Noop")
  assert_eq(store.latest_activity_id(), cursor)

  // A real rename records the old and new names.
  let renamed = store.rename_project("user", project.id, "Renamed")
  assert_eq(renamed.name, "Renamed")
  let events = store.activity_after(cursor, 100)
  assert_eq(events.map(fn(item) { item.kind }), ["project.renamed"])
  assert_eq(events[0].data, @json.Json::object({
    "id": @json.Json::number(project.id.to_double()),
    "old": @json.Json::object({ "name": @json.Json::string("Noop") }),
    "new": @json.Json::object({ "name": @json.Json::string("Renamed") }),
  }))

  // An empty queue-settings patch writes nothing and keeps updated_at.
  let settings = store.update_queue_settings("user", None, None)
  let cursor = store.latest_activity_id()
  let again = store.update_queue_settings("user", Some(settings.paused), Some(settings.max_concurrency))
  assert_eq(again.updated_at, settings.updated_at)
  assert_eq(store.latest_activity_id(), cursor)

  // A real change records one event and moves updated_at.
  let changed = store.update_queue_settings("user", Some(true), Some(2))
  assert_true(changed.paused)
  assert_eq(changed.max_concurrency, 2)
  assert_eq(kinds_after(store, cursor), ["queue.updated"])
}

///|
/// Activity rows keep the task and project association main's Activity
/// columns carry, including on the hook feed (S15).
async test "activity rows keep their project association" {
  let dir = @fs.tmpdir(prefix="gilir-activity-assoc-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let (project, _repo, task) = activity_seed(store, "Assoc", "/tmp/opencode/assoc")
  let cursor = store.latest_activity_id()
  let _ = store.comment("user", task.id, "context")
  let events = store.activity_after(cursor, 100)
  assert_eq(events.length(), 1)
  assert_eq(events[0].task_id, Some(task.id))
  assert_eq(events[0].project_id, Some(project.id))
  // The payload and the envelope keep the association hooks deliver.
  let envelopes = store.event_envelopes(cursor, 100)
  assert_eq(envelopes.length(), 1)
}

///|
/// `task.created` carries the status and priority main's feed summarises, and
/// `task.updated` carries main's `{old, new}` delta beside the whole task.
async test "created and updated tasks carry the fields the feed summarises" {
  let dir = @fs.tmpdir(prefix="gilir-activity-summary-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let (project, repo, _task) = activity_seed(store, "Summary", "/tmp/opencode/summary")
  let cursor = store.latest_activity_id()
  let created = store.create_task("user", {
    project_id: Some(project.id),
    repo_id: repo.id,
    title: "summarised",
    body: "",
    status: Some(Todo(Queued)),
    priority: Some(High),
  })
  let events = store.activity_after(cursor, 100)
  assert_eq(events.length(), 1)
  assert_eq(events[0].kind, "task.created")
  // main's summary reads `status` and `priority`; the port also keeps `task`.
  assert_eq(nested_text(events[0].data, "status"), "todo.queued")
  assert_eq(nested_text(events[0].data, "priority"), "high")
  match events[0].data {
    @json.Json::Object(fields) => assert_true(fields.get("task") is Some(_))
    _ => fail("expected an object payload")
  }
  // A priority change records only that field in the delta.
  let before = store.latest_activity_id()
  let _ = store.update_task("user", created.id, {
    title: None,
    body: None,
    priority: Some(Urgent),
    repo_id: None,
    status: None,
    message: None,
  })
  let updated = store.activity_after(before, 100)
  assert_eq(updated.length(), 1)
  assert_eq(updated[0].kind, "task.updated")
  match updated[0].data {
    @json.Json::Object(fields) => {
      let new_fields = match fields.get("new") {
        Some(@json.Json::Object(inner)) => inner
        _ => {
          fail("expected a new delta")
          Map([])
        }
      }
      assert_true(new_fields.get("priority") is Some(_))
      assert_false(new_fields.get("title") is Some(_))
      assert_false(new_fields.get("repo_id") is Some(_))
      // `old` carries the previous value of the same field.
      let old_fields = match fields.get("old") {
        Some(@json.Json::Object(inner)) => inner
        _ => {
          fail("expected an old delta")
          Map([])
        }
      }
      let old_priority = match old_fields.get("priority") {
        Some(@json.Json::String(value)) => value
        _ => ""
      }
      assert_eq(old_priority, "high")
    }
    _ => fail("expected an object payload")
  }
}
