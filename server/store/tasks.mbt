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
  /// A group name stays a `StatusFilter` so an already-held superstate is a
  /// silent no-op, as in main's `updateTrigger`.
  status : StatusFilter?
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
  // Convert the row after finalizing so a corrupt column (such as a non-leaf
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
      match @domain.creatable_status(value) {
        Some(leaf) => leaf
        // A store caller that skips the protocol still gets main's message.
        None =>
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
      bind_int(statement, 1, id.value)
      step_write(statement, "task history delete")
    }
    // Materialized comments belong to the task; the append-only audit log
    // keeps the history, so the rows can go with it.
    let comments = self.prepare("DELETE FROM comments WHERE task_id = ?")
    bind_int(comments, 1, id.value)
    step_write(comments, "comment delete")
    let edges = self.prepare("DELETE FROM task_dependencies WHERE task_id = ?")
    bind_int(edges, 1, id.value)
    step_write(edges, "dependency delete")
    // A deleted task releases its reserved worktree name; nothing will record a
    // directory for it.
    self.clear_worktree_name(id)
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
fn Store::has_open_attempt(
  self : Store,
  task_id : TaskId,
) -> Bool raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM dispatch_attempts WHERE task_id = ? AND state = 'reserved'",
  )
  bind_int(stmt, 1, task_id.value)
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
        bind_int(stmt, 5, task.id.value)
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
/// Apply the attempt side effects of a human status change inside the caller's
/// transaction. The decision itself is pure (`@domain.settle_after_move`); this
/// only closes the open attempt when that move ends it.
fn Store::settle_attempt_after_move(
  self : Store,
  before : TaskStatus,
  after : TaskStatus,
  open : DispatchAttempt?,
  now : Int64,
) -> Unit raise AppError {
  match open {
    None => ()
    Some(attempt) =>
      match @domain.settle_after_move(before, after, attempt.prompt_claimed) {
        Some((outcome, detail)) =>
          self.finish_attempt_tx(attempt, outcome, detail, now)
        None => ()
      }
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
    // Resolve the requested status to one trigger, exactly as main's
    // updateTrigger: already-held states are a silent no-op, blocked statuses
    // point at `gilir block`, and runtime states are scheduler-owned.
    let trigger : Trigger? = match patch.status {
      None => None
      Some(requested) =>
        match @domain.resolve_status_request(task.status, requested, message) {
          @domain.AlreadyThere => None
          @domain.Move(trigger) => Some(trigger)
          @domain.NeedsBlock =>
            raise @protocol.Invalid("use `gilir block` to block a task")
          @domain.SchedulerManaged =>
            raise @protocol.Invalid(
              "status \{requested.to_string()} is managed by the scheduler and cannot be set directly",
            )
        }
    }
    // Main validates the message against the resolved trigger, not the raw
    // request: only a real request-changes may carry one.
    match trigger {
      Some(@domain.RequestChanges(_)) =>
        if message.length() == 0 {
          raise @protocol.Invalid("a message is required when requesting changes")
        }
      _ =>
        if message.length() > 0 {
          raise @protocol.Invalid(
            "a message is only valid when requesting changes",
          )
        }
    }
    let context : @domain.StepContext = {
      has_open_attempt: self.has_open_attempt(id),
    }
    match trigger {
      Some(trigger) =>
        match patch.status {
          Some(requested) =>
            if !@domain.can_fire(context, task.status, trigger) {
              raise self.refused_update(task, requested)
            }
          None => ()
        }
      None => ()
    }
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
      // Main pins the repository in this order: a recorded worktree first, then
      // a live dispatch attempt, then project linkage.
      match task.worktree {
        Some(worktree) =>
          raise @protocol.Conflict(
            "task \{id.to_string()} already has worktree \{worktree}; its repository cannot change",
          )
        None => ()
      }
      if context.has_open_attempt {
        raise @protocol.Conflict(
          "task \{id.to_string()} has an outstanding dispatch attempt",
        )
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
        "UPDATE tasks SET title = ?, body = ?, priority = ?, repo_id = ?, worktree = ?, updated_at = ? WHERE seq = ?",
      )
      bind_text(stmt, 1, next_title)
      bind_text(stmt, 2, next_body)
      bind_text(stmt, 3, next_priority.to_string())
      bind_int(stmt, 4, next_repo)
      // A repository change requires no recorded worktree, so the column is
      // written back unchanged.
      bind_opt_text(stmt, 5, task.worktree)
      bind_int(stmt, 6, now)
      bind_int(stmt, 7, id.value)
      step_write(stmt, "task update")
      if repo_changed {
        // A reserved worktree name belongs to the old repository's checkout;
        // the next dispatch reserves a fresh one.
        self.clear_worktree_name(id)
      }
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
    // Read the open attempt before the move so the same transaction can settle
    // it (main's `settleAttemptAfterMove`).
    let open = self.open_attempt_for_task(id)
    match trigger {
      Some(@domain.RequestChanges(text)) => {
        // Main records the request-changes comment before the status change.
        let _ = self.insert_comment(actor, next, text, "review_comment", now)
        next = self.apply_trigger(
          actor,
          next,
          @domain.RequestChanges(text),
          now,
        )
      }
      Some(trigger) => next = self.apply_trigger(actor, next, trigger, now)
      None => ()
    }
    self.settle_attempt_after_move(task.status, next.status, open, now)
    result = Some(next)
  })
  result.unwrap()
}

///|
/// A refused status change, phrased as the hint main's `explainRefusedUpdate`
/// gives so the caller knows what to do instead.
fn Store::refused_update(
  self : Store,
  task : Task,
  requested : StatusFilter,
) -> AppError raise AppError {
  let id = task.id.to_string()
  let target = requested.to_string()
  match task.status {
    Blocked(Timeout(Input)) =>
      @protocol.Conflict(
        "task \{id} cannot move to \{target}: \{self.waiting_for_input_hint(task.id)}",
      )
    Blocked(Manual) =>
      @protocol.Conflict(
        "task \{id} is blocked; unblock it before moving it to \{target}",
      )
    InProgress(_) | Waiting(_) | Blocked(Timeout(_)) =>
      @protocol.Conflict(
        "task \{id} is \{task.status.to_string()}; the scheduler owns it until its OpenCode session settles (block it to take it back)",
      )
    _ =>
      @protocol.Conflict(
        "task \{id} cannot move from \{task.status.to_string()} to \{target}",
      )
  }
}

///|
/// Main's `waitingForInputHint`: name the OpenCode session a timed-out task
/// still waits on and where to answer it.
fn Store::waiting_for_input_hint(
  self : Store,
  id : TaskId,
) -> String raise AppError {
  let mut session_id = ""
  let mut session_url = ""
  match self.open_attempt_for_task(id) {
    Some(open) =>
      // The first linked session of the open attempt is main's `min(seq)`.
      for item in self.sessions_for_task(id) {
        if item.attempt_id == open.id {
          session_id = item.id
          session_url = item.url
          break
        }
      }
    None => ()
  }
  if session_id.length() == 0 {
    "its OpenCode session is still waiting for input; answer it in OpenCode or stop that session first"
  } else {
    let link = if session_url.length() > 0 {
      " (\{session_url})"
    } else {
      ""
    }
    "session \{session_id} is still waiting for input; answer it in OpenCode\{link} or stop that session first"
  }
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
  let message = @domain.trim_unicode_space(message)
  if message.length() == 0 {
    raise @protocol.Invalid("message is required when blocking a task")
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    let context : @domain.StepContext = {
      has_open_attempt: self.has_open_attempt(id),
    }
    // Main refuses a block the machine cannot accept, with an actionable
    // message, before it records anything. Both blocked timeouts land here
    // because a blockable state is exactly todo*, in-progress.* and waiting.*.
    if !@domain.can_fire(context, task.status, Block(message)) {
      if task.status.is_within(Blocked(Manual)) {
        raise @protocol.Conflict(
          "task \{id.to_string()} is already blocked; add an ordinary comment instead",
        )
      }
      raise @protocol.Conflict(
        "task \{id.to_string()} is \{task.status.to_string()}; only todo, in-progress and waiting tasks can be blocked",
      )
    }
    let now = Store::now()
    // Main records the block message as a comment before the status change, so
    // the reason is visible in the activity feed and can be edited or removed
    // like any other comment.
    let open = self.open_attempt_for_task(id)
    let _ = self.insert_comment(actor, task, message, "comment", now)
    let next = self.apply_trigger(actor, task, Block(message), now)
    self.settle_attempt_after_move(task.status, next.status, open, now)
    result = next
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
    let context : @domain.StepContext = {
      has_open_attempt: self.has_open_attempt(id),
    }
    // Main refuses an unblock the machine cannot accept: a timed-out input
    // still waits on its session, and anything else is simply not blocked.
    if !@domain.can_fire(context, task.status, Unblock(message)) {
      match task.status {
        Blocked(Timeout(Input)) =>
          raise @protocol.Conflict(
            "task \{id.to_string()} cannot be unblocked: \{self.waiting_for_input_hint(id)}",
          )
        _ =>
          raise @protocol.Conflict("task \{id.to_string()} is not blocked")
      }
    }
    let now = Store::now()
    // Main writes the unblock note before the transition, tagged
    // `purpose: "unblock"` so the dispatch prompt can find it.
    let text = match message {
      Some(value) =>
        if !@domain.is_blank(value) {
          Some(@domain.trim_unicode_space(value))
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
    let open = self.open_attempt_for_task(id)
    let next = self.apply_trigger(actor, task, Unblock(message), now)
    self.settle_attempt_after_move(task.status, next.status, open, now)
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
  bind_int(stmt, 1, task.id.value)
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
    purpose,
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
    "SELECT id, actor, message, created_at, edited_at, removed_at, purpose FROM comments WHERE id = ? AND task_id = ? AND actor = ?",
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
            purpose: column_text(stmt, 6),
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
    purpose: "comment",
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
    purpose: "comment",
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
    "SELECT id, actor, message, created_at, edited_at, purpose FROM comments WHERE task_id = ? AND removed_at IS NULL ORDER BY id",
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
        purpose: column_text(stmt, 5),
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
  let text = match message {
    Some(value) =>
      if !@domain.is_blank(value) {
        Some(@domain.trim_unicode_space(value))
      } else {
        None
      }
    None => None
  }
  // Main resolves the decision and validates a request-changes message before
  // it reads the task, so a blank message is invalid even for a missing id.
  let trigger = if approve {
    @domain.Approve
  } else {
    match text {
      Some(value) => @domain.RequestChanges(value)
      None =>
        raise @protocol.Invalid("message is required when requesting changes")
    }
  }
  let mut result = self.task_by_id(id)
  self.with_tx(fn() raise AppError {
    let task = self.task_by_id(id)
    // Only a task in review can be reviewed; main reports that as a conflict
    // before it records the decision comment.
    let context : @domain.StepContext = {
      has_open_attempt: self.has_open_attempt(id),
    }
    if !@domain.can_fire(context, task.status, trigger) {
      raise @protocol.Conflict(
        "task \{id.to_string()} is not in review",
      )
    }
    let now = Store::now()
    if approve {
      // An approval note is optional but, when given, is recorded as a comment
      // exactly like a request-changes message.
      match text {
        Some(value) => {
          let _ = self.insert_comment(actor, task, value, "comment", now)
        }
        None => ()
      }
    } else {
      match trigger {
        @domain.RequestChanges(value) => {
          let _ = self.insert_comment(
            actor, task, value, "review_comment", now,
          )
        }
        _ => ()
      }
    }
    result = self.apply_trigger(actor, task, trigger, now)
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
pub fn Store::list_tasks(
  self : Store,
  filter : TaskFilter,
) -> Array[Task] raise AppError {
  let stmt = self.prepare(
    "SELECT seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at FROM tasks ORDER BY seq",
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
    // Creation order, as main's `ORDER BY seq`. The dashboard applies its own
    // display sort (priority, then most recently updated) on top.
    None => items
  }
}

///|
/// The compact `task.list` page: filter, search, order and cap the full task
/// snapshot. The older `list_tasks` above stays intact for the watcher and
/// callers that need complete `Task` records.
pub fn Store::list_task_summaries(
  self : Store,
  query : TaskListQuery,
) -> TaskListPage raise AppError {
  let tasks = self.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  let projects = self.list_projects()
  let repos = self.list_repos(None)
  let dependencies = self.load_all_dependencies()
  @domain.build_task_list_page(tasks, projects, repos, dependencies, query)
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
    id.value,
    None,
  )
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
  bind_int(stmt, 1, id.value)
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
