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
  message : String?
}

///|
fn task_from_row(stmt : @sqlite3.Statement) -> Task raise AppError {
  {
    id: @domain.TaskId::new(column_int64(stmt, 0).to_int()).unwrap(),
    project_id: column_int64(stmt, 1),
    repo_id: column_int64(stmt, 2),
    title: column_text(stmt, 3),
    body: column_text(stmt, 4),
    status: column_status(stmt, 5),
    status_detail: column_text(stmt, 6),
    status_since: column_int64(stmt, 7),
    priority: column_priority(stmt, 8),
    worktree: column_opt_text(stmt, 9),
    created_at: column_int64(stmt, 10),
    updated_at: column_int64(stmt, 11),
  }
}

///|
pub fn Store::task_by_id(self : Store, id : TaskId) -> Task raise AppError {
  let stmt = self.prepare(
    "SELECT seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at FROM tasks WHERE seq = ?",
  )
  bind_int(stmt, 1, id.value.to_int64())
  let result : Task? = try {
    if stmt.step() {
      Some(task_from_row(stmt))
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: task read failed")
    }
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
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: task insert failed")
    }
  }
  Store::finalize(stmt)
  let seq = self.last_insert_id()
  { ..task, id: @domain.TaskId::new(seq.to_int()).unwrap(), }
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
  let title = params.title.trim().to_owned()
  if title.length() == 0 {
    raise @protocol.Invalid("title is required")
  }
  if params.repo_id <= 0L {
    raise @protocol.Invalid("repo_id must be a positive ID")
  }
  let status = match params.status {
    Some(value) =>
      match @domain.creatable_status(value) {
        Some(leaf) => leaf
        None =>
          raise @protocol.Invalid(
            "tasks may only be created in backlog, todo, in-review or done",
          )
      }
    None => Backlog
  }
  let priority = match params.priority {
    Some(value) => value
    None => Medium
  }
  // main loads an explicit project before the repository, so when both are
  // missing the error names the project.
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
        raise @protocol.Invalid("repository is not linked to project \{id}")
      }
      id
    }
    None =>
      if repo.project_ids.length() == 1 {
        repo.project_ids[0]
      } else if repo.project_ids.length() == 0 {
        raise @protocol.Conflict(
          "repository \{params.repo_id} is not linked to any project",
        )
      } else {
        raise @protocol.Invalid(
          "repository is linked to several projects; project_id is required",
        )
      }
  }
  let now = Store::now()
  let mut task : Task = {
    id: @domain.TaskId::new(1).unwrap(),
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
    bind_int(dependents, 1, id.value.to_int64())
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
    if self.has_open_attempt(id) {
      raise @protocol.Conflict(
        "task \{id.to_string()} has an open dispatch attempt; finish it first",
      )
    }
    // Settle history must not block deletion; only a live attempt does. The
    // append-only activity log keeps its rows (task_id is a plain column).
    for
      (table, column) in [
        (
          "sessions", "attempt_id IN (SELECT id FROM dispatch_attempts WHERE task_id = ?)",
        ),
        ("dispatch_attempts", "task_id = ?"),
      ] {
      let statement = self.prepare("DELETE FROM \{table} WHERE \{column}")
      bind_int(statement, 1, id.value.to_int64())
      let _ = statement.step() catch {
        _ => {
          Store::finalize(statement)
          raise @protocol.Internal("sqlite: task history delete failed")
        }
      }
      Store::finalize(statement)
    }
    // Materialized comments belong to the task; the append-only audit log
    // keeps the history, so the rows can go with it.
    let comments = self.prepare("DELETE FROM comments WHERE task_id = ?")
    bind_int(comments, 1, id.value.to_int64())
    let _ = comments.step() catch {
      _ => {
        Store::finalize(comments)
        raise @protocol.Internal("sqlite: comment delete failed")
      }
    }
    Store::finalize(comments)
    let edges = self.prepare("DELETE FROM task_dependencies WHERE task_id = ?")
    bind_int(edges, 1, id.value.to_int64())
    let _ = edges.step() catch {
      _ => {
        Store::finalize(edges)
        raise @protocol.Internal("sqlite: dependency delete failed")
      }
    }
    Store::finalize(edges)
    let stmt = self.prepare("DELETE FROM tasks WHERE seq = ?")
    bind_int(stmt, 1, id.value.to_int64())
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Conflict("task \{id.to_string()} cannot be deleted")
      }
    }
    Store::finalize(stmt)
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
fn Store::has_open_attempt(
  self : Store,
  task_id : TaskId,
) -> Bool raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM dispatch_attempts WHERE task_id = ? AND state = 'reserved'",
  )
  bind_int(stmt, 1, task_id.value.to_int64())
  let count = try {
    let _ = stmt.step()
    column_int64(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: attempt lookup failed")
    }
  }
  Store::finalize(stmt)
  count > 0L
}

///|
/// Apply one state-machine trigger inside the current transaction.
fn Store::apply_trigger(
  self : Store,
  actor : String,
  task : Task,
  trigger : Trigger,
  now : Int64,
) -> Task raise AppError {
  let context : StepContext = {
    has_open_attempt: self.has_open_attempt(task.id),
  }
  let outcome = @domain.step(context, task.status, task.status_detail, trigger)
  match outcome {
    @domain.Changed(transition) =>
      if transition.status == task.status &&
        transition.detail == task.status_detail {
        task
      } else {
        let stmt = self.prepare(
          "UPDATE tasks SET status = ?, status_detail = ?, status_since = ?, updated_at = ? WHERE seq = ?",
        )
        bind_text(stmt, 1, transition.status.to_string())
        bind_text(stmt, 2, transition.detail)
        let since = match transition.clock {
          @domain.Keep => task.status_since
          @domain.Restart => now
        }
        bind_int(stmt, 3, since)
        bind_int(stmt, 4, now)
        bind_int(stmt, 5, task.id.value.to_int64())
        let _ = stmt.step() catch {
          _ => {
            Store::finalize(stmt)
            raise @protocol.Internal("sqlite: status update failed")
          }
        }
        Store::finalize(stmt)
        let next : Task = {
          ..task,
          status: transition.status,
          status_detail: transition.detail,
          status_since: since,
          updated_at: now,
        }
        let _ = self.append_event(
          actor,
          TaskStatusChanged(
            task_id=task.id,
            old_status=task.status,
            new_status=next.status,
            reason=transition.reason,
            detail=next.status_detail,
          ),
          Some(task.id),
          Some(task.project_id),
          now,
        )
        next
      }
    @domain.Ignored => task
    @domain.NotPermitted =>
      raise @protocol.Conflict(
        "\{trigger.reason()} is not permitted while the task is \{task.status.to_string()}",
      )
  }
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
  // main validates the patch fields before loading the task, so a bad title or
  // repository on a missing task is `invalid`, not `not_found`.
  let title = match patch.title {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        raise @protocol.Invalid("title cannot be empty")
      }
      Some(trimmed)
    }
    None => None
  }
  match patch.repo_id {
    Some(repo_id) =>
      if repo_id <= 0L {
        raise @protocol.Invalid("repo_id must be a positive ID")
      }
    None => ()
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    // A message is only meaningful for a request-changes move (in-review to
    // todo, or todo.queued). Anything else rejects it, so a stray `message`
    // cannot be silently dropped. In-review to backlog is an unqueue, which
    // main accepts without a message.
    let request_changes = match patch.status {
      Some(requested) =>
        task.status == InReview && requested == Todo(Queued)
      None => false
    }
    if !request_changes {
      match patch.message {
        Some(value) =>
          if value.trim().length() > 0 {
            raise @protocol.Invalid(
              "a message is only valid when requesting changes",
            )
          }
        None => ()
      }
    }
    let mut next = task
    match title {
      Some(title) => next = { ..next, title, }
      None => ()
    }
    match patch.body {
      Some(value) => next = { ..next, body: value, }
      None => ()
    }
    match patch.priority {
      Some(value) => next = { ..next, priority: value, }
      None => ()
    }
    match patch.repo_id {
      Some(repo_id) => {
        // An open attempt is bound to the checkout it bootstrapped, so a
        // repository change mid-flight would dispatch into the wrong tree.
        if self.has_open_attempt(id) {
          raise @protocol.Conflict(
            "cannot change the repository while an attempt is open",
          )
        }
        if !self.repo_linked(next.project_id, repo_id) {
          raise @protocol.Invalid(
            "repository is not linked to this task's project",
          )
        }
        // A worktree belongs to the checkout it was created from, so a new
        // repository invalidates it; the next dispatch reserves a fresh one.
        if next.repo_id != repo_id {
          next = { ..next, repo_id, worktree: None, }
        } else {
          next = { ..next, repo_id, }
        }
      }
      None => ()
    }
    if next.title != task.title ||
      next.body != task.body ||
      next.priority != task.priority ||
      next.repo_id != task.repo_id {
      let now = Store::now()
      let stmt = self.prepare(
        "UPDATE tasks SET title = ?, body = ?, priority = ?, repo_id = ?, worktree = ?, updated_at = ? WHERE seq = ?",
      )
      bind_text(stmt, 1, next.title)
      bind_text(stmt, 2, next.body)
      bind_text(stmt, 3, next.priority.to_string())
      bind_int(stmt, 4, next.repo_id)
      bind_opt_text(stmt, 5, next.worktree)
      bind_int(stmt, 6, now)
      bind_int(stmt, 7, id.value.to_int64())
      let _ = stmt.step() catch {
        _ => {
          Store::finalize(stmt)
          raise @protocol.Internal("sqlite: task update failed")
        }
      }
      Store::finalize(stmt)
      next = { ..next, updated_at: now, }
      let _ = self.append_event(
        actor,
        TaskUpdated(task=next),
        Some(id),
        Some(next.project_id),
        now,
      )
    }
    match patch.status {
      Some(requested) => {
        let now = Store::now()
        if requested == next.status {
          result = next
          return
        }
        match requested {
          Todo(ChangesRequested) | Todo(Unblocked) =>
            raise @protocol.Invalid("use task review to request changes")
          _ => ()
        }
        let trigger = match
          @domain.trigger_for_requested_status(next.status, requested) {
          Some(value) => value
          None =>
            raise @protocol.Invalid(
              "status \{requested.to_string()} is owned by the scheduler",
            )
        }
        if next.status == InReview && requested == Todo(Queued) {
          let message = match patch.message {
            Some(value) =>
              if value.trim().length() > 0 {
                value.trim().to_owned()
              } else {
                raise @protocol.Invalid(
                  "message is required when requesting changes",
                )
              }
            None =>
              raise @protocol.Invalid(
                "message is required when requesting changes",
              )
          }
          let _ = self.insert_comment(
            actor, next, message, "review_comment", now,
          )
          next = self.apply_trigger(actor, next, RequestChanges(message), now)
        } else {
          next = self.apply_trigger(actor, next, trigger, now)
        }
        result = next
      }
      None => result = next
    }
  })
  result
}

///|
pub fn Store::block(
  self : Store,
  actor : String,
  id : TaskId,
  message : String,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let message = message.trim().to_owned()
  if message.length() == 0 {
    raise @protocol.Invalid("message is required when blocking a task")
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    result = self.apply_trigger(actor, task, Block(message), Store::now())
  })
  result
}

///|
pub fn Store::unblock(
  self : Store,
  actor : String,
  id : TaskId,
  message : String?,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let now = Store::now()
    let next = self.apply_trigger(actor, task, Unblock(message), now)
    match message {
      Some(text) =>
        if text.trim().length() > 0 {
          let _ = self.insert_comment(
            actor,
            next,
            text.trim().to_owned(),
            "unblock",
            now,
          )
        }
      None => ()
    }
    result = next
  })
  result
}

///|
fn Store::insert_comment(
  self : Store,
  actor : String,
  task : Task,
  message : String,
  purpose : String,
  now : Int64,
) -> Comment raise AppError {
  let stmt = self.prepare(
    "INSERT INTO comments (task_id, actor, message, purpose, created_at) VALUES (?, ?, ?, ?, ?)",
  )
  bind_int(stmt, 1, task.id.value.to_int64())
  bind_text(stmt, 2, actor)
  bind_text(stmt, 3, message)
  bind_text(stmt, 4, purpose)
  bind_int(stmt, 5, now)
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: comment insert failed")
    }
  }
  Store::finalize(stmt)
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
/// Look up a live comment and verify it belongs to the task. Returns the row
/// so callers can reject unknown, foreign or already-removed comments before
/// appending an audit event.
fn Store::require_comment(
  self : Store,
  task : Task,
  comment_id : Int64,
  actor : String,
) -> Comment raise AppError {
  let stmt = self.prepare(
    "SELECT id, actor, message, created_at, edited_at, removed_at FROM comments WHERE id = ? AND task_id = ?",
  )
  bind_int(stmt, 1, comment_id)
  bind_int(stmt, 2, task.id.value.to_int64())
  let result : (Comment, Bool)? = try {
    if stmt.step() {
      Some(
        (
          {
            id: column_int64(stmt, 0),
            task_id: task.id,
            actor: column_text(stmt, 1),
            message: column_text(stmt, 2),
            created_at: column_int64(stmt, 3),
            edited_at: column_opt_int64(stmt, 4),
          },
          column_opt_int64(stmt, 5) != None,
        ),
      )
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: comment read failed")
    }
  }
  Store::finalize(stmt)
  match result {
    Some((comment, true)) =>
      // Ownership is checked before existence so a non-author learns nothing
      // about another actor's removed comment.
      if comment.actor != actor {
        raise @protocol.Conflict(
          "comment \{comment_id} was written by \{comment.actor}",
        )
      } else {
        raise @protocol.NotFound(
          "comment \{comment_id} on \{task.id.to_string()}",
        )
      }
    Some((comment, false)) =>
      if comment.actor != actor {
        raise @protocol.Conflict(
          "comment \{comment_id} was written by \{comment.actor}",
        )
      } else {
        comment
      }
    None =>
      raise @protocol.NotFound(
        "comment \{comment_id} on \{task.id.to_string()}",
      )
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
  let message = message.trim().to_owned()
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
    comment = self.insert_comment(actor, task, message, "comment", Store::now())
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
  let message = message.trim().to_owned()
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
    let task = self.task_by_id(id)
    let existing = self.require_comment(task, comment_id, actor)
    let now = Store::now()
    let stmt = self.prepare(
      "UPDATE comments SET message = ?, edited_at = ? WHERE id = ? AND removed_at IS NULL",
    )
    bind_text(stmt, 1, message)
    bind_int(stmt, 2, now)
    bind_int(stmt, 3, comment_id)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: comment update failed")
      }
    }
    Store::finalize(stmt)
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
    let task = self.task_by_id(id)
    let _ = self.require_comment(task, comment_id, actor)
    let now = Store::now()
    let stmt = self.prepare(
      "UPDATE comments SET removed_at = ? WHERE id = ? AND removed_at IS NULL",
    )
    bind_int(stmt, 1, now)
    bind_int(stmt, 2, comment_id)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: comment removal failed")
      }
    }
    Store::finalize(stmt)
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
  bind_int(stmt, 1, id.value.to_int64())
  let items : Array[Comment] = []
  let failure = try {
    while stmt.step() {
      items.push({
        id: column_int64(stmt, 0),
        task_id: id,
        actor: column_text(stmt, 1),
        message: column_text(stmt, 2),
        created_at: column_int64(stmt, 3),
        edited_at: column_opt_int64(stmt, 4),
      })
    }
    None
  } catch {
    _ => Some("sqlite: comment read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
pub fn Store::review(
  self : Store,
  actor : String,
  id : TaskId,
  approve : Bool,
  message : String?,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let now = Store::now()
    if approve {
      result = self.apply_trigger(actor, task, Approve, now)
    } else {
      let text = match message {
        Some(value) =>
          if value.trim().length() > 0 {
            value.trim().to_owned()
          } else {
            raise @protocol.Invalid(
              "message is required when requesting changes",
            )
          }
        None =>
          raise @protocol.Invalid("message is required when requesting changes")
      }
      let _ = self.insert_comment(actor, task, text, "review_comment", now)
      result = self.apply_trigger(actor, task, RequestChanges(text), now)
    }
  })
  result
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
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let blocker = self.task_by_id(depends_on)
    if task.project_id != blocker.project_id {
      raise @protocol.Invalid("dependencies must stay inside one project")
    }
    let now = Store::now()
    if present {
      let edges = self.load_dependencies_for_project(task.project_id)
      match @domain.add_dependency(edges, id, depends_on) {
        Err(error) =>
          match error {
            @domain.SelfDependency =>
              raise @protocol.Invalid("a task cannot depend on itself")
            @domain.Cycle =>
              raise @protocol.Conflict("dependency would create a cycle")
            @domain.MissingTask => raise @protocol.NotFound("task")
          }
        Ok(_) => ()
      }
      let stmt = self.prepare(
        "INSERT OR IGNORE INTO task_dependencies (task_id, depends_on_id, project_id, created_at) VALUES (?, ?, ?, ?)",
      )
      bind_int(stmt, 1, id.value.to_int64())
      bind_int(stmt, 2, depends_on.value.to_int64())
      bind_int(stmt, 3, task.project_id)
      bind_int(stmt, 4, now)
      let _ = stmt.step() catch {
        _ => {
          Store::finalize(stmt)
          raise @protocol.Internal("sqlite: dependency insert failed")
        }
      }
      Store::finalize(stmt)
      let _ = self.append_event(
        actor,
        DependencyAdded(task_id=id, depends_on~),
        Some(id),
        Some(task.project_id),
        now,
      )
    } else {
      let stmt = self.prepare(
        "DELETE FROM task_dependencies WHERE task_id = ? AND depends_on_id = ?",
      )
      bind_int(stmt, 1, id.value.to_int64())
      bind_int(stmt, 2, depends_on.value.to_int64())
      let _ = stmt.step() catch {
        _ => {
          Store::finalize(stmt)
          raise @protocol.Internal("sqlite: dependency delete failed")
        }
      }
      Store::finalize(stmt)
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
fn Store::load_dependencies_for_project(
  self : Store,
  project_id : Int64,
) -> Array[Dependency] raise AppError {
  let stmt = self.prepare(
    "SELECT task_id, depends_on_id FROM task_dependencies WHERE project_id = ?",
  )
  bind_int(stmt, 1, project_id)
  let edges : Array[Dependency] = []
  let failure = try {
    while stmt.step() {
      edges.push({
        task_id: @domain.TaskId::new(column_int64(stmt, 0).to_int()).unwrap(),
        depends_on: @domain.TaskId::new(column_int64(stmt, 1).to_int()).unwrap(),
      })
    }
    None
  } catch {
    _ => Some("sqlite: dependency read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => edges
  }
}

///|
pub fn Store::list_tasks(
  self : Store,
  filter : TaskFilter,
) -> Array[Task] raise AppError {
  let stmt = self.prepare(
    "SELECT seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at FROM tasks",
  )
  let items : Array[Task] = []
  let failure = try {
    while stmt.step() {
      let task = task_from_row(stmt)
      let project_ok = match filter.project_id {
        Some(id) => task.project_id == id
        None => true
      }
      let repo_ok = match filter.repo_id {
        Some(id) => task.repo_id == id
        None => true
      }
      let status_ok = match filter.status {
        Some(status) => status.matches(task.status)
        None => true
      }
      let priority_ok = match filter.priority {
        Some(priority) => task.priority == priority
        None => true
      }
      if project_ok && repo_ok && status_ok && priority_ok {
        items.push(task)
      }
    }
    None
  } catch {
    _ => Some("sqlite: task read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => {
      items.sort_by(fn(left, right) {
        let priority = left.priority.rank() - right.priority.rank()
        if priority != 0 {
          priority
        } else {
          left.id.value - right.id.value
        }
      })
      items
    }
  }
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
  let sessions = self.sessions_for_task(id)
  let attempt = self.open_attempt_for_task(id)
  let activity = self.activity_for_task(id)
  let comments = self.comments_for_task(id)
  { task, blockers, sessions, attempt, activity, comments, }
}

///|
fn Store::activity_for_task(
  self : Store,
  id : TaskId,
) -> Array[Activity] raise AppError {
  let stmt = self.prepare(
    "SELECT id, type, actor, task_id, project_id, timestamp, data FROM activity WHERE task_id = ? ORDER BY id",
  )
  bind_int(stmt, 1, id.value.to_int64())
  let items : Array[Activity] = []
  let failure = try {
    while stmt.step() {
      let data_text = column_text(stmt, 6)
      let data = @json.parse(data_text) catch { _ => @json.null }
      items.push({
        id: column_int64(stmt, 0),
        kind: column_text(stmt, 1),
        actor: column_text(stmt, 2),
        task_id: Some(id),
        project_id: column_opt_int64(stmt, 4),
        timestamp: column_int64(stmt, 5),
        data,
      })
    }
    None
  } catch {
    _ => Some("sqlite: activity read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
/// Fire a watcher trigger against a task in its own transaction.
pub fn Store::fire(
  self : Store,
  actor : String,
  id : TaskId,
  trigger : Trigger,
) -> Task raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    result = self.apply_trigger(actor, task, trigger, Store::now())
  })
  result
}

///|
pub fn Store::all_dependencies(
  self : Store,
) -> Array[Dependency] raise AppError {
  self.load_all_dependencies()
}

///|
/// The latest review comment recorded for a task, if any. A re-dispatched
/// changes-requested task carries it into the next brief.
pub fn Store::review_feedback(
  self : Store,
  id : TaskId,
) -> String? raise AppError {
  let stmt = self.prepare(
    "SELECT message FROM comments WHERE task_id = ? AND purpose = 'review_comment' AND removed_at IS NULL ORDER BY id DESC LIMIT 1",
  )
  bind_int(stmt, 1, id.value.to_int64())
  let result : String? = try {
    if stmt.step() {
      Some(column_text(stmt, 0))
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: review feedback read failed")
    }
  }
  Store::finalize(stmt)
  result
}

///|
/// Materialize comments that only exist as `task.commented` events.
///
/// Older databases (and any database written before the comments table) stored
/// a comment as an event and nothing else. Without this backfill those comments
/// are invisible, uneditable and undeletable through the live API. The backfill
/// is idempotent: it only inserts ids the table does not already hold, and it
/// preserves the original id, author and timestamp.
pub fn Store::backfill_comments(self : Store) -> Unit raise AppError {
  let stmt = self.prepare(
    "SELECT id, timestamp, actor, type, data FROM events WHERE type IN ('task.commented', 'task.comment_edited', 'task.comment_removed') ORDER BY id",
  )
  let rows : Array[(Int64, String, @json.Json)] = []
  let failure = try {
    while stmt.step() {
      rows.push(
        (
          column_int64(stmt, 1),
          column_text(stmt, 3),
          @json.parse(column_text(stmt, 4)) catch {
            _ => @json.null
          },
        ),
      )
    }
    None
  } catch {
    _ => Some("sqlite: comment backfill read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => ()
  }
  if rows.length() == 0 {
    return
  }
  self.with_tx(fn() raise AppError {
    for row in rows {
      let (timestamp, kind, data) = row
      // The payload of a comment event is `{"comment": {...}}` for creation and
      // edits; a removal carries only `{task_id, comment_id}`.
      match field_of(data, "comment") {
        Some(comment) => {
          let id = match int_of(comment, "id") {
            Some(id) => id
            None => continue
          }
          let task_seq = match task_seq_of(comment) {
            Some(seq) => seq
            None => continue
          }
          match kind {
            "task.commented" => {
              let insert = self.prepare(
                "INSERT OR IGNORE INTO comments (id, task_id, actor, message, purpose, created_at, edited_at, removed_at) SELECT ?, ?, ?, ?, 'comment', ?, ?, NULL WHERE EXISTS (SELECT 1 FROM tasks WHERE seq = ?)",
              )
              bind_int(insert, 1, id)
              bind_int(insert, 2, task_seq)
              bind_text(insert, 3, string_of(comment, "actor").unwrap_or(""))
              bind_text(insert, 4, string_of(comment, "message").unwrap_or(""))
              bind_int(
                insert,
                5,
                int_of(comment, "created_at").unwrap_or(timestamp),
              )
              bind_opt_int(insert, 6, int_of(comment, "edited_at"))
              bind_int(insert, 7, task_seq)
              exec_prepared(
                self, insert, "sqlite: comment backfill insert failed",
              )
            }
            "task.comment_edited" => {
              let update = self.prepare(
                "UPDATE comments SET message = ?, edited_at = ? WHERE id = ?",
              )
              bind_text(update, 1, string_of(comment, "message").unwrap_or(""))
              bind_int(
                update,
                2,
                int_of(comment, "edited_at").unwrap_or(timestamp),
              )
              bind_int(update, 3, id)
              exec_prepared(
                self, update, "sqlite: comment backfill edit failed",
              )
            }
            _ => ()
          }
        }
        None => {
          // A removal is a tombstone, never a resurrection.
          let id = match int_of(data, "comment_id") {
            Some(id) => id
            None => continue
          }
          let update = self.prepare(
            "UPDATE comments SET removed_at = ? WHERE id = ? AND removed_at IS NULL",
          )
          bind_int(update, 1, timestamp)
          bind_int(update, 2, id)
          exec_prepared(self, update, "sqlite: comment backfill removal failed")
        }
      }
    }
  })
}

///|
fn exec_prepared(
  _store : Store,
  stmt : @sqlite3.Statement,
  message : String,
) -> Unit raise AppError {
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal(message)
    }
  }
  Store::finalize(stmt)
}

///|
fn field_of(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
fn string_of(value : @json.Json, name : String) -> String? {
  match field_of(value, name) {
    Some(@json.Json::String(text)) => Some(text)
    _ => None
  }
}

///|
fn int_of(value : @json.Json, name : String) -> Int64? {
  match field_of(value, name) {
    Some(@json.Json::Number(number, ..)) => Some(number.to_int64())
    _ => None
  }
}

///|
/// A legacy comment payload identifies its task as `GILIR-<n>`.
fn task_seq_of(comment : @json.Json) -> Int64? {
  match string_of(comment, "task_id") {
    Some(text) =>
      match @domain.TaskId::parse(text) {
        Some(id) => Some(id.value.to_int64())
        None => None
      }
    None => None
  }
}
