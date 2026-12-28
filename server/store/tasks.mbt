///|
/// Task workflows: creation, edits, status transitions, blocking, review,
/// comments, dependencies and detail views.
pub(all) struct CreateTaskParams {
  project_id : Int64?
  repo_id : Int64
  title : String
  body : String
  status : TaskStatus?
  priority : Priority?
}

///|
pub(all) struct TaskPatch {
  title : String?
  body : String?
  priority : Priority?
  repo_id : Int64?
  status : TaskStatus?
  /// The reason or feedback a requested status change carries, if it takes one.
  message : String?
}

///|
fn task_from_row(stmt : @sqlite3.Statement) -> Task raise AppError {
  {
    id: @domain.TaskId::new(column_int64(stmt, 0)).unwrap(),
    project_id: column_int64(stmt, 1),
    repo_id: column_int64(stmt, 2),
    title: column_text(stmt, 3),
    body: column_text(stmt, 4),
    status: column_status(stmt, 5),
    status_detail: column_text(stmt, 6),
    status_since: column_timestamp(stmt, 7),
    priority: column_priority(stmt, 8),
    worktree: column_opt_worktree(stmt, 9),
    created_at: column_timestamp(stmt, 10),
    updated_at: column_timestamp(stmt, 11),
  }
}

///|
pub fn Store::task_by_id(self : Store, id : TaskId) -> Task raise AppError {
  let stmt = self.prepare(
    "SELECT seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at FROM tasks WHERE seq = ?",
  )
  bind_int(stmt, 1, id.value)
  let present = try {
    stmt.step()
  } catch {
    error => {
      Store::finalize(stmt)
      raise @protocol.Internal(read_failure(error, "sqlite: task read failed"))
    }
  }
  // Convert the row after finalizing so a corrupt column (such as an unknown
  // status) raises its own specific error instead of a generic read failure.
  let result : Task? = if present {
    Some(task_from_row(stmt))
  } else {
    None
  }
  Store::finalize(stmt)
  match result {
    Some(task) => task
    None => raise @protocol.NotFound("task \{id.to_string()}")
  }
}

///|
fn Store::insert_task(self : Store, task : Task) -> Task raise AppError {
  let stmt = self.prepare(
    "INSERT INTO tasks (project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
  )
  bind_int(stmt, 1, task.project_id)
  bind_int(stmt, 2, task.repo_id)
  bind_text(stmt, 3, task.title)
  bind_text(stmt, 4, task.body)
  bind_text(stmt, 5, task.status.to_string())
  bind_text(stmt, 6, task.status_detail)
  bind_int(stmt, 7, task.status_since)
  bind_text(stmt, 8, task.priority.to_string())
  bind_opt_text(stmt, 9, task.worktree)
  bind_int(stmt, 10, task.created_at)
  bind_int(stmt, 11, task.updated_at)
  step_write(stmt, "task insert")
  let seq = self.last_insert_id()
  { ..task, id: @domain.TaskId::new(seq).unwrap(), }
}

///|
pub fn Store::create_task(
  self : Store,
  actor : String,
  params : CreateTaskParams,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  // Main validates the repository id and the title before the status, and the
  // title before it reads anything from storage.
  if params.repo_id <= 0L {
    raise @protocol.Invalid("repository must be a positive ID")
  }
  let title = @domain.trim_unicode_space(params.title)
  if title.length() == 0 {
    raise @protocol.Invalid("task title is required")
  }
  let status = match params.status {
    Some(value) =>
      if value.is_creatable() {
        value
      } else {
        raise @protocol.uncreatable_status(value.to_string())
      }
    None => Backlog
  }
  let priority = match params.priority {
    Some(value) => value
    None => Medium
  }
  // Main validates an explicit project before it reads the repository, so an
  // unknown project reports not_found even when the repository is also unknown.
  match params.project_id {
    Some(id) => {
      let _ = self.project_by_id(id)
    }
    None => ()
  }
  let repo = self.repo_by_id(params.repo_id)
  let project_id = match params.project_id {
    Some(id) => {
      if !self.repo_linked(id, params.repo_id) {
        raise @protocol.Invalid(
          "repository \{repo.id} does not belong to project \{id}",
        )
      }
      id
    }
    None =>
      match repo.project_ids.length() {
        1 => repo.project_ids[0]
        0 =>
          raise @protocol.Conflict(
            "repository \{repo.id} is not linked to any project",
          )
        _ => {
          let ids = repo.project_ids.map(fn(id) { id.to_string() }).join(" ")
          raise @protocol.Invalid(
            "project_id is required: repository \{repo.id} belongs to projects [\{ids}]",
          )
        }
      }
  }
  let now = Store::now()
  let mut task : Task = {
    id: @domain.TaskId::new(1L).unwrap(),
    project_id,
    repo_id: params.repo_id,
    title,
    body: params.body,
    status,
    status_detail: "",
    status_since: now,
    priority,
    worktree: None,
    created_at: now,
    updated_at: now,
  }
  self.with_tx(fn() raise AppError {
    task = self.insert_task(task)
    let _ = self.append_event(
      actor,
      TaskCreated(task~),
      Some(task.id),
      Some(project_id),
      now,
    )
  })
  task
}

///|
pub fn Store::delete_task(
  self : Store,
  actor : String,
  id : TaskId,
) -> Unit raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    // Deleting a blocker would silently release its dependents, so refuse it
    // and let the caller remove the edges first, deliberately.
    let dependents = self.prepare(
      "SELECT count(*) FROM task_dependencies WHERE depends_on_id = ?",
    )
    bind_int(dependents, 1, id.value)
    let blocked_count = try {
      let _ = dependents.step()
      column_int64(dependents, 0)
    } catch {
      _ => {
        Store::finalize(dependents)
        raise @protocol.Internal("sqlite: dependency read failed")
      }
    }
    Store::finalize(dependents)
    if blocked_count > 0L {
      raise @protocol.Conflict(
        "task \{id.to_string()} blocks other tasks; remove those dependencies first",
      )
    }
    let sessions = self.prepare("DELETE FROM sessions WHERE task_id = ?")
    bind_int(sessions, 1, id.value)
    step_write(sessions, "session delete")
    // Materialized comments belong to the task; the append-only audit log
    // keeps the history, so the rows can go with it.
    let comments = self.prepare("DELETE FROM comments WHERE task_id = ?")
    bind_int(comments, 1, id.value)
    step_write(comments, "comment delete")
    let edges = self.prepare("DELETE FROM task_dependencies WHERE task_id = ?")
    bind_int(edges, 1, id.value)
    step_write(edges, "dependency delete")
    let stmt = self.prepare("DELETE FROM tasks WHERE seq = ?")
    bind_int(stmt, 1, id.value)
    step_restricted_delete(
      stmt,
      "task delete",
      "task \{id.to_string()} cannot be deleted",
    )
    let _ = self.append_event(
      actor,
      TaskDeleted(task_id=id),
      Some(id),
      Some(task.project_id),
      Store::now(),
    )
  })
}

///|
/// Take one step of the state machine inside the current transaction: refuse it
/// with an actionable conflict, or record `note` as a comment and then the
/// status change, so the feed reads as the reason followed by its effect.
fn Store::apply_trigger(
  self : Store,
  actor : String,
  task : Task,
  trigger : Trigger,
  note : String,
  now : Int64,
) -> Task raise AppError {
  let transition = match @domain.step(task.status, trigger) {
    Some(transition) => transition
    None => raise refused_trigger(task, trigger)
  }
  if note.length() > 0 {
    let _ = self.insert_comment(actor, task, note, now)
  }
  let stmt = self.prepare(
    "UPDATE tasks SET status = ?, status_detail = ?, status_since = ?, updated_at = ? WHERE seq = ?",
  )
  bind_text(stmt, 1, transition.status.to_string())
  bind_text(stmt, 2, transition.detail)
  bind_int(stmt, 3, now)
  bind_int(stmt, 4, now)
  bind_int(stmt, 5, task.id.value)
  step_write(stmt, "status update")
  let _ = self.append_event(
    actor,
    TaskStatusChanged(
      task_id=task.id,
      old_status=task.status,
      new_status=transition.status,
      reason=transition.reason,
      detail=transition.detail,
    ),
    Some(task.id),
    Some(task.project_id),
    now,
  )
  {
    ..task,
    status: transition.status,
    status_detail: transition.detail,
    status_since: now,
    updated_at: now,
  }
}

///|
/// Why the state machine refused `trigger`, phrased so the caller knows what to
/// do instead.
fn refused_trigger(task : Task, trigger : Trigger) -> AppError {
  let id = task.id.to_string()
  let status = task.status.to_string()
  @protocol.Conflict(
    match trigger {
      Block(_) if task.status == Blocked =>
        "task \{id} is already blocked; add an ordinary comment instead"
      Block(_) =>
        "task \{id} is \{status}; only todo, in-progress and in-review tasks can be blocked"
      Unblock => "task \{id} is not blocked"
      Approve | RequestChanges(_) => "task \{id} is not in review"
      Claim(_) if task.status != Todo =>
        "task \{id} is \{status}; only todo tasks can be claimed"
      Claim(_) => "task \{id} has unfinished blockers"
      Move(next) => "task \{id} cannot move from \{status} to \{next.to_string()}"
    },
  )
}

///|
/// The message a trigger records as a comment, checked against what that
/// trigger takes: blocking and requesting changes require one, unblocking and
/// approving accept one, and nothing else does.
fn check_message(trigger : Trigger?, message : String) -> Unit raise AppError {
  let blank = message.length() == 0
  match trigger {
    Some(Block(_)) =>
      if blank {
        raise @protocol.Invalid("message is required when blocking a task")
      }
    Some(RequestChanges(_)) =>
      if blank {
        raise @protocol.Invalid("message is required when requesting changes")
      }
    Some(Unblock | Approve) => ()
    _ =>
      if !blank {
        raise @protocol.Invalid(
          "a message is only valid when blocking, unblocking or reviewing a task",
        )
      }
  }
}

///|
/// Run one workflow step in its own transaction.
fn Store::step_task(
  self : Store,
  actor : String,
  id : TaskId,
  trigger : Trigger,
  message : String,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let note = @domain.trim_unicode_space(message)
  check_message(Some(trigger), note)
  let mut result : Task? = None
  self.with_tx(fn() raise AppError {
    result = Some(
      self.apply_trigger(
        actor,
        self.task_by_id(id),
        trigger,
        note,
        Store::now(),
      ),
    )
  })
  result.unwrap()
}

///|
pub fn Store::update_task(
  self : Store,
  actor : String,
  id : TaskId,
  patch : TaskPatch,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  // Main validates the patch before it reads the task: a blank title, priority,
  // status and a message are all reported even for a missing task.
  let title = match patch.title {
    Some(value) => {
      let title = @domain.trim_unicode_space(value)
      if title.length() == 0 {
        raise @protocol.Invalid("task title is required")
      }
      Some(title)
    }
    None => None
  }
  let message = match patch.message {
    Some(value) => @domain.trim_unicode_space(value)
    None => ""
  }
  // Main validates the repository id in the same pre-flight block, after the
  // title, before it reads the task, so a non-positive id is reported even for
  // a missing task.
  match patch.repo_id {
    Some(repo_id) =>
      if repo_id <= 0L {
        raise @protocol.Invalid("repository must be a positive ID")
      }
    None => ()
  }
  let mut result : Task? = None
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let trigger = match patch.status {
      Some(requested) =>
        @domain.update_trigger(task.status, requested, message)
      None => None
    }
    check_message(trigger, message)
    let next_title = title.unwrap_or(task.title)
    let next_body = match patch.body {
      Some(value) => value
      None => task.body
    }
    let next_priority = match patch.priority {
      Some(value) => value
      None => task.priority
    }
    let next_repo = match patch.repo_id {
      Some(value) => value
      None => task.repo_id
    }
    let repo_changed = next_repo != task.repo_id
    if repo_changed {
      // The worktree is a checkout of the old repository.
      match task.worktree {
        Some(worktree) =>
          raise @protocol.Conflict(
            "task \{id.to_string()} already has worktree \{worktree}; its repository cannot change",
          )
        None => ()
      }
      if !self.repo_linked(task.project_id, next_repo) {
        raise @protocol.Invalid(
          "repository \{next_repo} does not belong to project \{task.project_id}",
        )
      }
    }
    let fields_changed = next_title != task.title ||
      next_body != task.body ||
      next_priority != task.priority ||
      repo_changed
    if trigger is None && !fields_changed {
      // Nothing to do: no event and no clock bump, matching main.
      result = Some(task)
      return
    }
    let now = Store::now()
    let mut next = task
    if fields_changed {
      let stmt = self.prepare(
        "UPDATE tasks SET title = ?, body = ?, priority = ?, repo_id = ?, updated_at = ? WHERE seq = ?",
      )
      bind_text(stmt, 1, next_title)
      bind_text(stmt, 2, next_body)
      bind_text(stmt, 3, next_priority.to_string())
      bind_int(stmt, 4, next_repo)
      bind_int(stmt, 5, now)
      bind_int(stmt, 6, id.value)
      step_write(stmt, "task update")
      next = {
        ..next,
        title: next_title,
        body: next_body,
        priority: next_priority,
        repo_id: next_repo,
        updated_at: now,
      }
      // main records only the fields that moved, so the feed can say which.
      let moved : @domain.TaskPatch = {
        title: if next.title != task.title { Some(next.title) } else { None },
        body: if next.body != task.body { Some(next.body) } else { None },
        priority: if next.priority != task.priority {
          Some(next.priority)
        } else {
          None
        },
        repo_id: if next.repo_id != task.repo_id {
          Some(next.repo_id)
        } else {
          None
        },
      }
      let _ = self.append_event(
        actor,
        TaskUpdated(task=next, old=task, patch=moved),
        Some(id),
        Some(next.project_id),
        now,
      )
    }
    match trigger {
      Some(trigger) =>
        next = self.apply_trigger(actor, next, trigger, message, now)
      None => ()
    }
    result = Some(next)
  })
  result.unwrap()
}

///|
pub fn Store::block(
  self : Store,
  actor : String,
  id : TaskId,
  message : String,
) -> Task raise AppError {
  self.step_task(actor, id, Block(message), message)
}

///|
pub fn Store::unblock(
  self : Store,
  actor : String,
  id : TaskId,
  message : String?,
) -> Task raise AppError {
  self.step_task(actor, id, Unblock, message.unwrap_or(""))
}

///|
/// Finish a review: approve it, or return it to `todo` with the feedback.
pub fn Store::review(
  self : Store,
  actor : String,
  id : TaskId,
  approve : Bool,
  message : String?,
) -> Task raise AppError {
  let message = message.unwrap_or("")
  let trigger = if approve {
    @domain.Approve
  } else {
    @domain.RequestChanges(message)
  }
  self.step_task(actor, id, trigger, message)
}

///|
/// Atomically start a ready task and return everything needed to work on it.
/// Of two concurrent claims exactly one succeeds; the other is a conflict, as
/// is a task that is not `todo` or has a blocker that is not `done`.
pub fn Store::claim_task(
  self : Store,
  actor : String,
  id : TaskId,
  session_id~ : String?,
  worktree~ : String?,
  url~ : String?,
) -> TaskDetail raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  if session_id is None && url is Some(_) {
    raise @protocol.Invalid("a session id is required to record a session URL")
  }
  let mut detail : TaskDetail? = None
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let unresolved = self.unresolved_blockers_of(task)
    if task.status == Todo && !unresolved.is_empty() {
      let names = unresolved.map(fn(blocker) { blocker.to_string() }).join(", ")
      raise @protocol.Conflict(
        "task \{id.to_string()} is blocked by unfinished \{names}",
      )
    }
    let now = Store::now()
    let task = self.apply_trigger(
      actor,
      task,
      Claim(blockers_done=unresolved.is_empty()),
      "",
      now,
    )
    match session_id {
      Some(session_id) => {
        let _ = self.link_session(actor, task, session_id, worktree, url, now)
      }
      None => self.record_worktree(actor, task, worktree, now)
    }
    detail = Some(self.show(id))
  })
  detail.unwrap()
}

///|
/// Append a session some harness ran for a task. It is a record only: the
/// task's status does not change.
pub fn Store::add_session(
  self : Store,
  actor : String,
  id : TaskId,
  session_id~ : String,
  worktree~ : String?,
  url~ : String?,
) -> Session raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let mut session : Session? = None
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let now = Store::now()
    session = Some(
      self.link_session(actor, task, session_id, worktree, url, now),
    )
    self.touch_task(id, now)
  })
  session.unwrap()
}

///|
/// Insert one session row, and the worktree it runs in, inside the caller's
/// transaction. A session is linked to a task once.
fn Store::link_session(
  self : Store,
  actor : String,
  task : Task,
  session_id : String,
  worktree : String?,
  url : String?,
  now : Int64,
) -> Session raise AppError {
  let session_id = @domain.trim_unicode_space(session_id)
  if session_id.length() == 0 {
    raise @protocol.Invalid("session_id is required")
  }
  self.record_worktree(actor, task, worktree, now)
  let session : Session = {
    id: session_id,
    url: optional_text(url),
    worktree: normalize_worktree(worktree),
    created_at: now,
  }
  let stmt = self.prepare(
    "INSERT INTO sessions (task_id, id, url, worktree, created_at) VALUES (?, ?, ?, ?, ?)",
  )
  bind_int(stmt, 1, task.id.value)
  bind_text(stmt, 2, session.id)
  bind_text(stmt, 3, session.url.unwrap_or(""))
  bind_opt_text(stmt, 4, session.worktree)
  bind_int(stmt, 5, now)
  step_write(
    stmt,
    "session insert",
    duplicate="session \{session_id} is already linked to task \{task.id.to_string()}",
  )
  let _ = self.append_event(
    actor,
    SessionLinked(task_id=task.id, session~),
    Some(task.id),
    Some(task.project_id),
    now,
  )
  session
}

///|
/// Point the task at the checkout its work is in. `None` and the directory it
/// already has change nothing.
fn Store::record_worktree(
  self : Store,
  actor : String,
  task : Task,
  worktree : String?,
  now : Int64,
) -> Unit raise AppError {
  let worktree = match normalize_worktree(worktree) {
    Some(path) if task.worktree != Some(path) => path
    _ => return
  }
  let stmt = self.prepare(
    "UPDATE tasks SET worktree = ?, updated_at = ? WHERE seq = ?",
  )
  bind_text(stmt, 1, worktree)
  bind_int(stmt, 2, now)
  bind_int(stmt, 3, task.id.value)
  step_write(stmt, "worktree update")
  let _ = self.append_event(
    actor,
    TaskWorktreeRecorded(task_id=task.id, worktree~),
    Some(task.id),
    Some(task.project_id),
    now,
  )
}

///|
/// Trimmed optional text, with blank as absent.
fn optional_text(value : String?) -> String? {
  match value {
    Some(text) if !@domain.is_blank(text) =>
      Some(@domain.trim_unicode_space(text))
    _ => None
  }
}

///|
/// A worktree path in canonical spelling. The service cannot know the caller's
/// directory, so a relative path is refused.
fn normalize_worktree(worktree : String?) -> String? raise AppError {
  match optional_text(worktree) {
    None => None
    Some(path) =>
      if path.has_prefix("/") {
        Some(clean_path(path))
      } else {
        raise @protocol.Invalid(
          "worktree must be an absolute path, not \{@protocol.quote(path)}",
        )
      }
  }
}

///|
/// The sessions recorded for a task, oldest first.
fn Store::sessions_for_task(
  self : Store,
  id : TaskId,
) -> Array[Session] raise AppError {
  let stmt = self.prepare(
    "SELECT id, url, worktree, created_at FROM sessions WHERE task_id = ? ORDER BY seq",
  )
  bind_int(stmt, 1, id.value)
  let items : Array[Session] = []
  let failure = try {
    while stmt.step() {
      items.push({
        id: column_text(stmt, 0),
        url: optional_text(Some(column_text(stmt, 1))),
        worktree: column_opt_worktree(stmt, 2),
        created_at: column_timestamp(stmt, 3),
      })
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: session read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
fn Store::insert_comment(
  self : Store,
  actor : String,
  task : Task,
  message : String,
  now : Int64,
) -> Comment raise AppError {
  let stmt = self.prepare(
    "INSERT INTO comments (task_id, actor, message, created_at) VALUES (?, ?, ?, ?)",
  )
  bind_int(stmt, 1, task.id.value)
  bind_text(stmt, 2, actor)
  bind_text(stmt, 3, message)
  bind_int(stmt, 4, now)
  step_write(stmt, "comment insert")
  let comment_id = self.last_insert_id()
  let comment : Comment = {
    id: comment_id,
    task_id: task.id,
    actor,
    message,
    created_at: now,
    edited_at: None,
  }
  let _ = self.append_event(
    actor,
    TaskCommented(comment~),
    Some(task.id),
    Some(task.project_id),
    now,
  )
  comment
}

///|
/// Look up a live comment of this task that `actor` wrote. Ownership is part of
/// the lookup, as in main's `commentProjectID`, so another actor's comment is
/// reported as not found rather than leaking its author. Returns the row so
/// callers can reject unknown, foreign or already-removed comments before
/// appending an audit event.
fn Store::require_comment(
  self : Store,
  task_id : Int64,
  comment_id : Int64,
  actor : String,
) -> Comment raise AppError {
  let stmt = self.prepare(
    "SELECT id, actor, message, created_at, edited_at, removed_at FROM comments WHERE id = ? AND task_id = ? AND actor = ?",
  )
  bind_int(stmt, 1, comment_id)
  bind_int(stmt, 2, task_id)
  bind_text(stmt, 3, actor)
  let result : (Comment, Bool)? = try {
    if stmt.step() {
      Some(
        (
          {
            id: column_int64(stmt, 0),
            task_id: @domain.TaskId::new(task_id).unwrap(),
            actor: column_text(stmt, 1),
            message: column_text(stmt, 2),
            created_at: column_timestamp(stmt, 3),
            edited_at: column_opt_timestamp(stmt, 4),
          },
          column_opt_timestamp(stmt, 5) != None,
        ),
      )
    } else {
      None
    }
  } catch {
    error => {
      Store::finalize(stmt)
      raise @protocol.Internal(
        read_failure(error, "sqlite: comment read failed"),
      )
    }
  }
  Store::finalize(stmt)
  match result {
    Some((_, true)) =>
      raise @protocol.Conflict("comment \{comment_id} has been removed")
    Some((comment, false)) => comment
    None => raise @protocol.NotFound("comment \{comment_id}")
  }
}

///|
pub fn Store::comment(
  self : Store,
  actor : String,
  id : TaskId,
  message : String,
) -> Comment raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let message = @domain.trim_unicode_space(message)
  if message.length() == 0 {
    raise @protocol.Invalid("message is required")
  }
  let mut comment : Comment = {
    id: 0L,
    task_id: id,
    actor,
    message,
    created_at: 0L,
    edited_at: None,
  }
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    comment = self.insert_comment(actor, task, message, Store::now())
  })
  comment
}

///|
pub fn Store::edit_comment(
  self : Store,
  actor : String,
  id : TaskId,
  comment_id : Int64,
  message : String,
) -> Comment raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let message = @domain.trim_unicode_space(message)
  if message.length() == 0 {
    raise @protocol.Invalid("message is required")
  }
  let mut comment : Comment = {
    id: comment_id,
    task_id: id,
    actor,
    message,
    created_at: 0L,
    edited_at: None,
  }
  self.with_tx(fn() raise AppError {
    // Ownership is part of the lookup and comes before the task read: an
    // unknown comment on a missing task reports the comment, as main does.
    let existing = self.require_comment(id.value, comment_id, actor)
    let task = self.task_by_id(id)
    let now = Store::now()
    let stmt = self.prepare(
      "UPDATE comments SET message = ?, edited_at = ? WHERE id = ? AND removed_at IS NULL",
    )
    bind_text(stmt, 1, message)
    bind_int(stmt, 2, now)
    bind_int(stmt, 3, comment_id)
    step_write(stmt, "comment update")
    comment = { ..existing, message, edited_at: Some(now), }
    let _ = self.append_event(
      actor,
      TaskCommentEdited(comment~),
      Some(id),
      Some(task.project_id),
      now,
    )
  })
  comment
}

///|
pub fn Store::remove_comment(
  self : Store,
  actor : String,
  id : TaskId,
  comment_id : Int64,
) -> Unit raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  self.with_tx(fn() raise AppError {
    // Ownership is part of the lookup and comes before the task read, so an
    // unknown comment on a missing task reports the comment, as main does.
    let _ = self.require_comment(id.value, comment_id, actor)
    let task = self.task_by_id(id)
    let now = Store::now()
    let stmt = self.prepare(
      "UPDATE comments SET removed_at = ? WHERE id = ? AND removed_at IS NULL",
    )
    bind_int(stmt, 1, now)
    bind_int(stmt, 2, comment_id)
    step_write(stmt, "comment removal")
    let _ = self.append_event(
      actor,
      TaskCommentRemoved(task_id=id, comment_id~),
      Some(id),
      Some(task.project_id),
      now,
    )
  })
}

///|
/// Comments attached to a task, in write order, excluding removed ones.
pub fn Store::comments_for_task(
  self : Store,
  id : TaskId,
) -> Array[Comment] raise AppError {
  let stmt = self.prepare(
    "SELECT id, actor, message, created_at, edited_at FROM comments WHERE task_id = ? AND removed_at IS NULL ORDER BY id",
  )
  bind_int(stmt, 1, id.value)
  let items : Array[Comment] = []
  let failure = try {
    while stmt.step() {
      items.push({
        id: column_int64(stmt, 0),
        task_id: id,
        actor: column_text(stmt, 1),
        message: column_text(stmt, 2),
        created_at: column_timestamp(stmt, 3),
        edited_at: column_opt_timestamp(stmt, 4),
      })
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: comment read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
pub fn Store::set_dependency(
  self : Store,
  actor : String,
  id : TaskId,
  depends_on : TaskId,
  present : Bool,
) -> Unit raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  // A self-edge is invalid whichever direction the caller asked for, and it is
  // checked before the task lookup: `undepend X X` must not report success and
  // log a bogus removal, even when X is unknown.
  if id == depends_on {
    raise @protocol.Invalid("a task cannot depend on itself")
  }
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let blocker = self.task_by_id(depends_on)
    if task.project_id != blocker.project_id {
      raise @protocol.Invalid("dependencies must stay inside one project")
    }
    let edges = self.load_dependencies_for_project(task.project_id)
    let exists = @domain.dependency_exists(edges, id, depends_on)
    let now = Store::now()
    if present {
      if exists {
        // Main treats a duplicate add as a no-op: no event, no updated_at.
        return
      }
      match @domain.add_dependency(edges, id, depends_on) {
        Err(error) =>
          match error {
            @domain.SelfDependency =>
              raise @protocol.Invalid("a task cannot depend on itself")
            @domain.Cycle =>
              raise @protocol.Conflict("dependency would create a cycle")
          }
        Ok(_) => ()
      }
      let stmt = self.prepare(
        "INSERT INTO task_dependencies (task_id, depends_on_id, project_id, created_at) VALUES (?, ?, ?, ?) ON CONFLICT(task_id, depends_on_id) DO NOTHING",
      )
      bind_int(stmt, 1, id.value)
      bind_int(stmt, 2, depends_on.value)
      bind_int(stmt, 3, task.project_id)
      bind_int(stmt, 4, now)
      step_write(stmt, "dependency insert")
      self.touch_task(id, now)
      let _ = self.append_event(
        actor,
        DependencyAdded(task_id=id, depends_on~),
        Some(id),
        Some(task.project_id),
        now,
      )
    } else {
      if !exists {
        // Main treats an absent removal as a no-op: no event, no updated_at.
        return
      }
      let stmt = self.prepare(
        "DELETE FROM task_dependencies WHERE task_id = ? AND depends_on_id = ?",
      )
      bind_int(stmt, 1, id.value)
      bind_int(stmt, 2, depends_on.value)
      step_write(stmt, "dependency delete")
      self.touch_task(id, now)
      let _ = self.append_event(
        actor,
        DependencyRemoved(task_id=id, depends_on~),
        Some(id),
        Some(task.project_id),
        now,
      )
    }
  })
}

///|
/// Bump a task's `updated_at` after a change that is not a field edit or a
/// status change, as main does for a dependency add or remove.
fn Store::touch_task(
  self : Store,
  id : TaskId,
  now : Int64,
) -> Unit raise AppError {
  let stmt = self.prepare("UPDATE tasks SET updated_at = ? WHERE seq = ?")
  bind_int(stmt, 1, now)
  bind_int(stmt, 2, id.value)
  step_write(stmt, "task touch")
}

///|
fn Store::load_dependencies_for_project(
  self : Store,
  project_id : Int64,
) -> Array[Dependency] raise AppError {
  let stmt = self.prepare(
    "SELECT task_id, depends_on_id FROM task_dependencies WHERE project_id = ?",
  )
  bind_int(stmt, 1, project_id)
  read_dependencies(stmt)
}

///|
/// Read `(task_id, depends_on_id)` rows and finalize the statement.
fn read_dependencies(
  stmt : @sqlite3.Statement,
) -> Array[Dependency] raise AppError {
  let edges : Array[Dependency] = []
  let failure = try {
    while stmt.step() {
      edges.push({
        task_id: @domain.TaskId::new(column_int64(stmt, 0)).unwrap(),
        depends_on: @domain.TaskId::new(column_int64(stmt, 1)).unwrap(),
      })
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: dependency read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => edges
  }
}

///|
/// Every dependency edge, across projects.
fn Store::all_dependencies(
  self : Store,
) -> Array[Dependency] raise AppError {
  read_dependencies(
    self.prepare("SELECT task_id, depends_on_id FROM task_dependencies"),
  )
}

///|
/// The direct blockers of a task that are not done.
fn Store::unresolved_blockers_of(
  self : Store,
  task : Task,
) -> Array[TaskId] raise AppError {
  let edges = self
    .load_dependencies_for_project(task.project_id)
    .filter(fn(edge) { edge.task_id == task.id })
  let blockers = edges.map(fn(edge) raise AppError {
    self.task_by_id(edge.depends_on)
  })
  @domain.unresolved_blockers(blockers, edges).get(task.id.value).unwrap_or([])
}

///|
/// Every task, in creation order.
pub fn Store::list_tasks(self : Store) -> Array[Task] raise AppError {
  let stmt = self.prepare(
    "SELECT seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at FROM tasks ORDER BY seq",
  )
  let items : Array[Task] = []
  let failure = try {
    while stmt.step() {
      items.push(task_from_row(stmt))
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: task read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
/// The compact `task.list` page: filter, search, order and cap the full task
/// snapshot.
pub fn Store::list_task_summaries(
  self : Store,
  query : TaskListQuery,
) -> TaskListPage raise AppError {
  @domain.build_task_list_page(
    self.list_tasks(),
    self.list_projects(),
    self.list_repos(None),
    self.all_dependencies(),
    query,
  )
}

///|
pub fn Store::show(self : Store, id : TaskId) -> TaskDetail raise AppError {
  let task = self.task_by_id(id)
  let blockers : Array[TaskId] = []
  for edge in self.load_dependencies_for_project(task.project_id) {
    if edge.task_id == id {
      blockers.push(edge.depends_on)
    }
  }
  let repo_path = self.repo_by_id(task.repo_id).path
  let sessions = self.sessions_for_task(id)
  let activity = self.activity_for_task(id)
  let comments = self.comments_for_task(id)
  { task, repo_path, blockers, sessions, activity, comments, }
}

///|
fn Store::activity_for_task(
  self : Store,
  id : TaskId,
) -> Array[Activity] raise AppError {
  self.read_activity(
    "SELECT id, type, actor, task_id, project_id, timestamp, data FROM activity WHERE task_id = ? ORDER BY id",
    id.value,
    None,
  )
}
