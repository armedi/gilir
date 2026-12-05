///|
/// Durable dispatch reservations, sessions and worktree bookkeeping.
fn attempt_from_row(
  stmt : @sqlite3.Statement,
) -> DispatchAttempt raise AppError {
  let outcome = column_opt_text(stmt, 7)
  {
    id: column_text(stmt, 0),
    task_id: @domain.TaskId::new(column_int64(stmt, 1).to_int()).unwrap(),
    repo_path: column_text(stmt, 2),
    worktree: column_opt_text(stmt, 3),
    server_url: column_text(stmt, 4),
    server_pid: column_int64(stmt, 5),
    state: match column_text(stmt, 6) {
      "reserved" => AttemptState::Reserved
      "success" => AttemptState::Success
      "failure" => AttemptState::Failure
      _ => AttemptState::Abandoned
    },
    outcome,
    detail: column_text(stmt, 8),
    created_at: column_int64(stmt, 9),
    finished_at: column_opt_int64(stmt, 10),
    prompt_claimed: column_opt_int64(stmt, 11) != None,
    session_id: column_opt_text(stmt, 12),
    task_status: column_status(stmt, 13),
    task_status_detail: column_text(stmt, 14),
    task_status_since: column_int64(stmt, 15),
  }
}

///|
pub fn Store::list_open_attempts(
  self : Store,
) -> Array[DispatchAttempt] raise AppError {
  let stmt = self.prepare(
    "SELECT a.id, a.task_id, a.repo_path, t.worktree, a.server_url, a.server_pid, a.state, a.outcome, a.detail, a.created_at, a.finished_at, a.prompt_claimed_at, (SELECT s.id FROM sessions s WHERE s.attempt_id = a.id ORDER BY s.seq LIMIT 1), t.status, t.status_detail, t.status_since FROM dispatch_attempts a JOIN tasks t ON t.seq = a.task_id WHERE a.state = 'reserved' ORDER BY a.seq",
  )
  let items : Array[DispatchAttempt] = []
  let failure = try {
    while stmt.step() {
      items.push(attempt_from_row(stmt))
    }
    None
  } catch {
    _ => Some("sqlite: attempt read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
/// One linked session the watcher saw active again, read with the attempt that
/// links it and that attempt's task. Every field comes from the store so the
/// pure selection rules see exactly what the transaction will act on.
pub(all) struct ResumeRow {
  session_id : String
  session_seq : Int64
  session_url : String
  task : Task
}

///|
/// A resume is looked up in batches well under SQLite's bound-parameter limit,
/// so a large active set cannot fail the whole tick.
let resume_session_batch : Int32 = 400

///|
/// Re-attach tasks whose linked OpenCode sessions a person continued by hand.
///
/// A person continuing any historical session of a task means the work runs
/// again: the task moves to `in-progress.running` and the session is re-pointed
/// at a fresh reserved attempt, so it occupies a dispatch slot and follows the
/// normal scheduler lifecycle. Everything happens in one transaction.
///
/// The selection rule lives in `@domain.select_reattach`: a task with an open
/// attempt is skipped (an agent's wrap-up turn must not bounce a task it just
/// moved to review), a manual block and the runtime states are skipped, and
/// when several sessions of one task are active the newest link wins.
///
/// Keeping the session row preserves its ID and order and leaves the prior
/// attempt immutable; the new attempt is the task's latest, so finishing it
/// still fails the task correctly.
pub fn Store::resume_sessions(
  self : Store,
  server_url : String,
  server_pid : Int64,
  session_ids : Array[String],
  observed_at : Int64,
) -> Array[DispatchAttempt] raise AppError {
  let server_url = server_url.trim().to_owned()
  if server_url.length() == 0 {
    raise @protocol.Invalid("OpenCode server URL is required")
  }
  if server_pid <= 0L {
    raise @protocol.Invalid("OpenCode server PID must be positive")
  }
  let seen : Map[String, Bool] = Map([])
  let ids : Array[String] = []
  for raw in session_ids {
    let id = raw.trim().to_owned()
    if id.length() == 0 || seen.contains(id) {
      continue
    }
    seen[id] = true
    ids.push(id)
  }
  if ids.length() == 0 {
    return []
  }
  let now = if observed_at > 0L {
    observed_at
  } else {
    Store::now()
  }
  let resumed : Array[DispatchAttempt] = []
  self.with_tx(fn() raise AppError {
    let rows = self.resume_rows(ids)
    let open_tasks : Array[TaskId] = []
    for attempt in self.list_open_attempts() {
      open_tasks.push(attempt.task_id)
    }
    let candidates : Array[@domain.ResumeCandidate] = []
    for row in rows {
      candidates.push({
        session_id: row.session_id,
        session_seq: row.session_seq,
        task_id: row.task.id,
        task_status: row.task.status,
      })
    }
    let selected = @domain.select_reattach(candidates, open_tasks)
    for candidate in selected {
      let mut row : ResumeRow? = None
      for item in rows {
        if item.session_id == candidate.session_id {
          row = Some(item)
          break
        }
      }
      match row {
        None => ()
        Some(item) => {
          let repo = self.repo_by_id(item.task.repo_id)
          let attempt_id = self.allocate_attempt_id(item.task.id, now)
          let insert = self.prepare(
            "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, detail, created_at, prompt_claimed_at) VALUES (?, ?, ?, ?, ?, 'reserved', '', ?, ?)",
          )
          bind_text(insert, 1, attempt_id)
          bind_int(insert, 2, item.task.id.value.to_int64())
          bind_text(insert, 3, repo.path)
          bind_text(insert, 4, server_url)
          bind_int(insert, 5, server_pid)
          bind_int(insert, 6, now)
          bind_int(insert, 7, now)
          let inserted = try {
            let _ = insert.step()
            None
          } catch {
            _ => Some("sqlite: resume attempt insert failed")
          }
          Store::finalize(insert)
          match inserted {
            Some(message) => raise @protocol.Internal(message)
            None => ()
          }
          let relink = self.prepare(
            "UPDATE sessions SET attempt_id = ?, state = 'active' WHERE id = ?",
          )
          bind_text(relink, 1, attempt_id)
          bind_text(relink, 2, item.session_id)
          let relinked = try {
            let _ = relink.step()
            None
          } catch {
            _ => Some("sqlite: session re-link failed")
          }
          Store::finalize(relink)
          match relinked {
            Some(message) => raise @protocol.Internal(message)
            None => ()
          }
          // The same session now belongs to the new attempt; a linked event
          // records that without pretending the session was created again.
          let _ = self.append_event(
            "system",
            SessionLinked(
              task_id=item.task.id,
              session_id=item.session_id,
              url=item.session_url,
              attempt_id~,
            ),
            Some(item.task.id),
            Some(item.task.project_id),
            now,
          )
          let moved = self.apply_trigger(
            "system",
            item.task,
            SessionResumed,
            now,
          )
          if moved.status != InProgress(Running) {
            raise @protocol.Conflict(
              "task \{item.task.id.to_string()} did not move to in-progress.running on session resume",
            )
          }
          resumed.push({
            id: attempt_id,
            task_id: item.task.id,
            repo_path: repo.path,
            worktree: item.task.worktree,
            server_url,
            server_pid,
            state: AttemptState::Reserved,
            outcome: None,
            detail: "",
            session_id: Some(item.session_id),
            created_at: now,
            finished_at: None,
            // The session was already prompted by the attempt that created it;
            // this attempt must never send a bootstrap prompt of its own.
            prompt_claimed: true,
            task_status: moved.status,
            task_status_detail: moved.status_detail,
            task_status_since: moved.status_since,
          })
        }
      }
    }
  })
  resumed
}

///|
/// Read the session rows named by `ids` with their attempt and task, in bounded
/// batches. A session the table does not know is ignored.
fn Store::resume_rows(
  self : Store,
  ids : Array[String],
) -> Array[ResumeRow] raise AppError {
  let rows : Array[ResumeRow] = []
  let mut start = 0
  while start < ids.length() {
    let end = if start + resume_session_batch < ids.length() {
      start + resume_session_batch
    } else {
      ids.length()
    }
    let placeholders = StringBuilder()
    for i = start; i < end; i = i + 1 {
      if i > start {
        placeholders.write_string(", ")
      }
      placeholders.write_char('?')
    }
    let sql = "SELECT s.id, s.seq, s.url, s.attempt_id, a.task_id, a.repo_path, t.seq, t.project_id, t.repo_id, t.title, t.body, t.status, t.status_detail, t.status_since, t.priority, t.worktree, t.created_at, t.updated_at FROM sessions s JOIN dispatch_attempts a ON a.id = s.attempt_id JOIN tasks t ON t.seq = a.task_id WHERE s.id IN (" + placeholders.to_string() + ")"
    let stmt = self.prepare(sql)
    for i = start; i < end; i = i + 1 {
      bind_text(stmt, i - start + 1, ids[i])
    }
    let failure = try {
      while stmt.step() {
        let session_id = column_text(stmt, 0)
        let session_seq = column_int64(stmt, 1)
        let session_url = column_text(stmt, 2)
        let task : Task = {
          id: @domain.TaskId::new(column_int64(stmt, 6).to_int()).unwrap(),
          project_id: column_int64(stmt, 7),
          repo_id: column_int64(stmt, 8),
          title: column_text(stmt, 9),
          body: column_text(stmt, 10),
          status: column_status(stmt, 11),
          status_detail: column_text(stmt, 12),
          status_since: column_int64(stmt, 13),
          priority: column_priority(stmt, 14),
          worktree: column_opt_text(stmt, 15),
          created_at: column_int64(stmt, 16),
          updated_at: column_int64(stmt, 17),
        }
        rows.push({ session_id, session_seq, session_url, task, })
      }
      None
    } catch {
      _ => Some("sqlite: resume session read failed")
    }
    Store::finalize(stmt)
    match failure {
      Some(message) => raise @protocol.Internal(message)
      None => ()
    }
    start = end
  }
  rows
}

///|
/// A fresh attempt id. The store's own counter keeps ids unique within the
/// process; the task id keeps them readable. The unique primary key is the real
/// guard, and `resume_sessions` runs inside one transaction.
fn Store::allocate_attempt_id(
  self : Store,
  task_id : TaskId,
  now : Int64,
) -> String {
  self.attempt_counter = self.attempt_counter + 1
  "att-" +
  now.to_string() +
  "-" +
  self.attempt_counter.to_string() +
  "-" +
  task_id.value.to_string()
}

///|
pub fn Store::open_attempt_for_task(
  self : Store,
  id : TaskId,
) -> DispatchAttempt? raise AppError {
  let stmt = self.prepare(
    "SELECT a.id, a.task_id, a.repo_path, t.worktree, a.server_url, a.server_pid, a.state, a.outcome, a.detail, a.created_at, a.finished_at, a.prompt_claimed_at, (SELECT s.id FROM sessions s WHERE s.attempt_id = a.id ORDER BY s.seq LIMIT 1), t.status, t.status_detail, t.status_since FROM dispatch_attempts a JOIN tasks t ON t.seq = a.task_id WHERE a.task_id = ? AND a.state = 'reserved' ORDER BY a.seq LIMIT 1",
  )
  bind_int(stmt, 1, id.value.to_int64())
  let result : DispatchAttempt? = try {
    if stmt.step() {
      Some(attempt_from_row(stmt))
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: attempt read failed")
    }
  }
  Store::finalize(stmt)
  result
}

///|
pub fn Store::sessions_for_task(
  self : Store,
  id : TaskId,
) -> Array[Session] raise AppError {
  let stmt = self.prepare(
    "SELECT s.id, s.url, s.state, s.attempt_id, s.worktree, s.created_at FROM sessions s JOIN dispatch_attempts a ON a.id = s.attempt_id WHERE a.task_id = ? ORDER BY s.seq",
  )
  bind_int(stmt, 1, id.value.to_int64())
  let items : Array[Session] = []
  let failure = try {
    while stmt.step() {
      items.push({
        id: column_text(stmt, 0),
        url: column_text(stmt, 1),
        state: column_text(stmt, 2),
        attempt_id: column_text(stmt, 3),
        worktree: column_opt_text(stmt, 4),
        created_at: column_int64(stmt, 5),
      })
    }
    None
  } catch {
    _ => Some("sqlite: session read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
/// Reserve the best eligible task. Returns `None` when the queue is paused or
/// no task is eligible.
/// Reserve one specific task the planner already chose. The store re-checks
/// eligibility under the write transaction so a stale plan cannot claim a task
/// that became ineligible, but the ordering decision stays with the pure
/// planner instead of being re-derived here with a different tie-break.
pub fn Store::reserve(
  self : Store,
  server_url : String,
  server_pid : Int64,
  task_id : TaskId,
) -> DispatchAttempt? raise AppError {
  if server_url.trim().length() == 0 {
    raise @protocol.Invalid("OpenCode server URL is required")
  }
  if server_pid <= 0L {
    raise @protocol.Invalid("OpenCode server PID must be positive")
  }
  let settings = self.queue_settings()
  if settings.paused {
    return None
  }
  let open = self.list_open_attempts()
  let open_ids : Array[TaskId] = []
  for attempt in open {
    open_ids.push(attempt.task_id)
  }
  let statuses : Array[(TaskId, TaskStatus)] = []
  let tasks = self.list_tasks({
    project_id: None,
    repo_id: None,
    status: None,
    priority: None,
  })
  for task in tasks {
    statuses.push((task.id, task.status))
  }
  let dependencies = self.load_all_dependencies()
  let mut candidate : Task? = None
  for task in tasks {
    if task.id == task_id &&
      @domain.dispatch_eligible(dependencies, statuses, task, open_ids) {
      candidate = Some(task)
      break
    }
  }
  match candidate {
    None => None
    Some(task) => {
      let now = Store::now()
      let attempt_id = self.allocate_attempt_id(task.id, now)
      let repo = self.repo_by_id(task.repo_id)
      let mut attempt : DispatchAttempt? = None
      self.with_tx(fn() raise AppError {
        let insert = self.prepare(
          "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, detail, created_at) VALUES (?, ?, ?, ?, ?, 'reserved', '', ?)",
        )
        bind_text(insert, 1, attempt_id)
        bind_int(insert, 2, task.id.value.to_int64())
        bind_text(insert, 3, repo.path)
        bind_text(insert, 4, server_url)
        bind_int(insert, 5, server_pid)
        bind_int(insert, 6, now)
        let _ = insert.step() catch {
          _ => {
            Store::finalize(insert)
            raise @protocol.Conflict("task already has an open attempt")
          }
        }
        Store::finalize(insert)
        let _ = self.append_event(
          "system",
          TaskClaimed(task_id=task.id, attempt_id~, repo_path=repo.path),
          Some(task.id),
          Some(task.project_id),
          now,
        )
        let next = self.apply_trigger("system", task, Reserve, now)
        attempt = Some({
          id: attempt_id,
          task_id: task.id,
          repo_path: repo.path,
          worktree: task.worktree,
          server_url,
          server_pid,
          state: AttemptState::Reserved,
          outcome: None,
          detail: "",
          session_id: None,
          created_at: now,
          finished_at: None,
          prompt_claimed: false,
          task_status: next.status,
          task_status_detail: next.status_detail,
          task_status_since: next.status_since,
        })
      })
      attempt
    }
  }
}

///|
fn Store::load_all_dependencies(
  self : Store,
) -> Array[Dependency] raise AppError {
  let stmt = self.prepare(
    "SELECT task_id, depends_on_id FROM task_dependencies",
  )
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
pub fn Store::set_task_worktree(
  self : Store,
  attempt_id : String,
  directory : String,
) -> String raise AppError {
  let directory = directory.trim().to_owned()
  if directory.length() == 0 {
    raise @protocol.Invalid("worktree directory is required")
  }
  let mut recorded = directory
  self.with_tx(fn() raise AppError {
    let stmt = self.prepare(
      "SELECT a.task_id, t.worktree FROM dispatch_attempts a JOIN tasks t ON t.seq = a.task_id WHERE a.id = ? AND a.state = 'reserved'",
    )
    bind_text(stmt, 1, attempt_id)
    let row : (Int64, String?)? = try {
      if stmt.step() {
        Some((column_int64(stmt, 0), column_opt_text(stmt, 1)))
      } else {
        None
      }
    } catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: worktree lookup failed")
      }
    }
    Store::finalize(stmt)
    match row {
      None => raise @protocol.NotFound("dispatch attempt \{attempt_id}")
      Some((task_seq, existing)) =>
        match existing {
          Some(current) =>
            if current != directory {
              raise @protocol.Conflict("task already uses worktree \{current}")
            } else {
              recorded = current
            }
          None => {
            let update = self.prepare(
              "UPDATE tasks SET worktree = ? WHERE seq = ?",
            )
            bind_text(update, 1, directory)
            bind_int(update, 2, task_seq)
            let _ = update.step() catch {
              _ => {
                Store::finalize(update)
                raise @protocol.Internal("sqlite: worktree update failed")
              }
            }
            Store::finalize(update)
            let task_id = @domain.TaskId::new(task_seq.to_int()).unwrap()
            let _ = self.append_event(
              "system",
              TaskWorktreeRecorded(task_id~, worktree=directory),
              Some(task_id),
              None,
              Store::now(),
            )
          }
        }
    }
  })
  recorded
}

///|
pub fn Store::mark_prompt_claimed(
  self : Store,
  attempt_id : String,
) -> Unit raise AppError {
  let stmt = self.prepare(
    "UPDATE dispatch_attempts SET prompt_claimed_at = ? WHERE id = ? AND state = 'reserved'",
  )
  bind_int(stmt, 1, Store::now())
  bind_text(stmt, 2, attempt_id)
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: attempt update failed")
    }
  }
  Store::finalize(stmt)
}

///|
pub fn Store::link_session(
  self : Store,
  attempt_id : String,
  session_id : String,
  url : String,
  state : String,
) -> Unit raise AppError {
  self.with_tx(fn() raise AppError {
    let stmt = self.prepare(
      "INSERT OR IGNORE INTO sessions (id, url, state, attempt_id, worktree, created_at) SELECT ?, ?, ?, ?, t.worktree, ? FROM dispatch_attempts a JOIN tasks t ON t.seq = a.task_id WHERE a.id = ?",
    )
    bind_text(stmt, 1, session_id)
    bind_text(stmt, 2, url)
    bind_text(stmt, 3, state)
    bind_text(stmt, 4, attempt_id)
    bind_int(stmt, 5, Store::now())
    bind_text(stmt, 6, attempt_id)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: session link failed")
      }
    }
    Store::finalize(stmt)
    let lookup = self.prepare(
      "SELECT a.task_id, t.project_id FROM dispatch_attempts a JOIN tasks t ON t.seq = a.task_id WHERE a.id = ?",
    )
    bind_text(lookup, 1, attempt_id)
    let row : (TaskId, Int64)? = try {
      if lookup.step() {
        Some(
          (
            @domain.TaskId::new(column_int64(lookup, 0).to_int()).unwrap(),
            column_int64(lookup, 1),
          ),
        )
      } else {
        None
      }
    } catch {
      _ => {
        Store::finalize(lookup)
        raise @protocol.Internal("sqlite: session lookup failed")
      }
    }
    Store::finalize(lookup)
    match row {
      Some((task_id, project_id)) => {
        let _ = self.append_event(
          "system",
          SessionLinked(task_id~, session_id~, url~, attempt_id~),
          Some(task_id),
          Some(project_id),
          Store::now(),
        )
      }
      None => ()
    }
  })
}

///|
pub fn Store::finish_attempt(
  self : Store,
  attempt_id : String,
  outcome : AttemptOutcome,
  detail : String,
) -> Unit raise AppError {
  self.with_tx(fn() raise AppError {
    let attempt = self.require_reserved_attempt(attempt_id)
    self.finish_attempt_tx(attempt, outcome, detail, Store::now())
  })
}

///|
/// Close an attempt only while its task is still in one of `expected` states,
/// the state the scheduler decided on when it observed the session settle. It
/// reports false, changing nothing, when the task has since moved on: a person
/// can Unblock a quiet task back into a running state between the observation
/// and this write, and closing the attempt then would strand a running task with
/// no attempt to reconcile.
pub fn Store::finish_attempt_leaving_task(
  self : Store,
  attempt_id : String,
  outcome : AttemptOutcome,
  detail : String,
  expected : Array[TaskStatus],
) -> Bool raise AppError {
  let mut closed = false
  self.with_tx(fn() raise AppError {
    let attempt = self.require_reserved_attempt(attempt_id)
    if expected.contains(attempt.task_status) {
      self.finish_attempt_tx(attempt, outcome, detail, Store::now())
      closed = true
    }
  })
  closed
}

///|
fn Store::require_reserved_attempt(
  self : Store,
  attempt_id : String,
) -> DispatchAttempt raise AppError {
  match self.open_attempt_by_id(attempt_id) {
    Some(attempt) if attempt.state is Reserved => attempt
    Some(_) =>
      raise @protocol.Conflict("attempt \{attempt_id} is already finished")
    None => raise @protocol.NotFound("dispatch attempt \{attempt_id}")
  }
}

///|
/// Close a reserved attempt and its sessions and record one outcome in the caller's
/// write transaction.
fn Store::finish_attempt_tx(
  self : Store,
  attempt : DispatchAttempt,
  outcome : AttemptOutcome,
  detail : String,
  now : Int64,
) -> Unit raise AppError {
  let state = match outcome {
    AttemptOutcome::Success => "success"
    AttemptOutcome::Failure => "failure"
    AttemptOutcome::Abandoned => "abandoned"
  }
  let stmt = self.prepare(
    "UPDATE dispatch_attempts SET state = ?, outcome = ?, detail = ?, finished_at = ? WHERE id = ? AND state = 'reserved'",
  )
  defer Store::finalize(stmt)
  bind_text(stmt, 1, state)
  bind_text(stmt, 2, state)
  bind_text(stmt, 3, detail)
  bind_int(stmt, 4, now)
  bind_text(stmt, 5, attempt.id)
  let _ = stmt.step() catch {
    _ => raise @protocol.Internal("sqlite: attempt finish failed")
  }

  let update = self.prepare(
    "UPDATE sessions SET state = ? WHERE attempt_id = ?",
  )
  defer Store::finalize(update)
  bind_text(update, 1, state)
  bind_text(update, 2, attempt.id)
  let _ = update.step() catch {
    _ => raise @protocol.Internal("sqlite: session state update failed")
  }

  let sessions = self.prepare(
    "SELECT id FROM sessions WHERE attempt_id = ? ORDER BY seq",
  )
  defer Store::finalize(sessions)
  bind_text(sessions, 1, attempt.id)
  let session_ids = []
  try {
    while sessions.step() {
      session_ids.push(column_text(sessions, 0))
    }
  } catch {
    _ => raise @protocol.Internal("sqlite: attempt sessions read failed")
  }

  let task_id = attempt.task_id
  let project_id = self.task_by_id(task_id).project_id
  let _ = self.append_event(
    "system",
    SessionOutcome(
      task_id~,
      attempt_id=attempt.id,
      session_ids~,
      outcome=state,
      detail~,
    ),
    Some(task_id),
    Some(project_id),
    now,
  )
}

///|
/// Look up one attempt by id, open or closed. Used where the attempt's task and
/// state must be read in the same transaction as a write.
pub fn Store::open_attempt_by_id(
  self : Store,
  attempt_id : String,
) -> DispatchAttempt? raise AppError {
  let stmt = self.prepare(
    "SELECT a.id, a.task_id, a.repo_path, t.worktree, a.server_url, a.server_pid, a.state, a.outcome, a.detail, a.created_at, a.finished_at, a.prompt_claimed_at, (SELECT s.id FROM sessions s WHERE s.attempt_id = a.id ORDER BY s.seq LIMIT 1), t.status, t.status_detail, t.status_since FROM dispatch_attempts a JOIN tasks t ON t.seq = a.task_id WHERE a.id = ?",
  )
  bind_text(stmt, 1, attempt_id)
  let result : DispatchAttempt? = try {
    if stmt.step() {
      Some(attempt_from_row(stmt))
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: attempt read failed")
    }
  }
  Store::finalize(stmt)
  result
}

///|
/// The worktree recorded for a task, if any. Worktrees are stable per task.
pub fn Store::task_worktree(
  self : Store,
  id : TaskId,
) -> String? raise AppError {
  self.task_by_id(id).worktree
}

///|
/// Slots currently in use, computed from live attempts. The watcher rechecks
/// this immediately before reserving so a resumption in the same tick cannot
/// oversubscribe the queue.
pub fn Store::open_slot_count(
  self : Store,
  observation : @domain.OpenCodeObservation,
) -> Int32 raise AppError {
  // The same `attempt_holds_slot` rule as the pure planner, so the recheck and
  // the plan cannot drift. Only this database's open attempts are counted:
  // OpenCode sessions Gilir did not dispatch never take a slot.
  let attempts = self.list_open_attempts()
  let mut occupied = 0
  for attempt in attempts {
    if @domain.attempt_holds_slot(attempt, observation.attempt(attempt.id)) {
      occupied = occupied + 1
    }
  }
  occupied
}
