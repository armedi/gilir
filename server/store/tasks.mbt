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
    status_since: column_timestamp(stmt, 7),
    priority: column_priority(stmt, 8),
    worktree: column_opt_text(stmt, 9),
    created_at: column_timestamp(stmt, 10),
    updated_at: column_timestamp(stmt, 11),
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
    error => {
      Store::finalize(stmt)
      raise @protocol.Internal(read_failure(error, "sqlite: task read failed"))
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
  step_write(stmt, "task insert")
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
      step_write(statement, "task history delete")
    }
    // Materialized comments belong to the task; the append-only audit log
    // keeps the history, so the rows can go with it.
    let comments = self.prepare("DELETE FROM comments WHERE task_id = ?")
    bind_int(comments, 1, id.value.to_int64())
    step_write(comments, "comment delete")
    let edges = self.prepare("DELETE FROM task_dependencies WHERE task_id = ?")
    bind_int(edges, 1, id.value.to_int64())
    step_write(edges, "dependency delete")
    let stmt = self.prepare("DELETE FROM tasks WHERE seq = ?")
    bind_int(stmt, 1, id.value.to_int64())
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
        step_write(stmt, "status update")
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
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let mut next = task
    match patch.title {
      Some(value) => {
        let title = value.trim().to_owned()
        if title.length() == 0 {
          raise @protocol.Invalid("title cannot be empty")
        }
        next = { ..next, title, }
      }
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
      step_write(stmt, "task update")
      next = { ..next, updated_at: now, }
      // main records only the fields that moved, so the feed can say which.
      let patch : @domain.TaskPatch = {
        title: if next.title != task.title {
          Some(next.title)
        } else {
          None
        },
        body: if next.body != task.body {
          Some(next.body)
        } else {
          None
        },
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
        TaskUpdated(task=next, old=task, patch~),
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
        // Only in-review -> todo needs the review message; main's
        // `updateTrigger` maps in-review -> backlog to a plain unqueue.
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
    let now = Store::now()
    // Main records the block message as a comment before the status change, so
    // the reason is visible in the activity feed and can be edited or removed
    // like any other comment.
    let _ = self.insert_comment(actor, task, message, "comment", now)
    result = self.apply_trigger(actor, task, Block(message), now)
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
    // Main writes the unblock note before the transition, tagged
    // `purpose: "unblock"` so the dispatch prompt can find it.
    let text = match message {
      Some(value) =>
        if value.trim().length() > 0 {
          Some(value.trim().to_owned())
        } else {
          None
        }
      None => None
    }
    match text {
      Some(value) => {
        let _ = self.insert_comment(actor, task, value, "unblock", now)
      }
      None => ()
    }
    result = self.apply_trigger(actor, task, Unblock(message), now)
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
    TaskCommented(
      comment~,
      purpose=if purpose == "unblock" { Some(purpose) } else { None },
    ),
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
    let task = self.task_by_id(id)
    let _ = self.require_comment(task, comment_id, actor)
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
  bind_int(stmt, 1, id.value.to_int64())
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
    let text = match message {
      Some(value) =>
        if value.trim().length() > 0 {
          Some(value.trim().to_owned())
        } else {
          None
        }
      None => None
    }
    if approve {
      // An approval note is optional but, when given, is recorded as a comment
      // exactly like a request-changes message.
      match text {
        Some(value) => {
          let _ = self.insert_comment(actor, task, value, "comment", now)
        }
        None => ()
      }
      result = self.apply_trigger(actor, task, Approve, now)
    } else {
      let text = match text {
        Some(value) => value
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
            @domain.MissingTask => raise @protocol.NotFound("task")
          }
        Ok(_) => ()
      }
      let stmt = self.prepare(
        "INSERT INTO task_dependencies (task_id, depends_on_id, project_id, created_at) VALUES (?, ?, ?, ?) ON CONFLICT(task_id, depends_on_id) DO NOTHING",
      )
      bind_int(stmt, 1, id.value.to_int64())
      bind_int(stmt, 2, depends_on.value.to_int64())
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
      bind_int(stmt, 1, id.value.to_int64())
      bind_int(stmt, 2, depends_on.value.to_int64())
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
  bind_int(stmt, 2, id.value.to_int64())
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
    error => Some(read_failure(error, "sqlite: dependency read failed"))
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
    error => Some(read_failure(error, "sqlite: task read failed"))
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
  self.read_activity(
    "SELECT id, type, actor, task_id, project_id, timestamp, data FROM activity WHERE task_id = ? ORDER BY id",
    id.value.to_int64(),
    None,
  )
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
