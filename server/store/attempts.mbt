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
      self.attempt_counter = self.attempt_counter + 1
      let attempt_id = "att-" +
        now.to_string() +
        "-" +
        self.attempt_counter.to_string() +
        "-" +
        task.id.value.to_string()
      let repo = self.repo_by_id(task.repo_id)
      let mut attempt : DispatchAttempt? = None
      self.with_tx(fn() {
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
  let directory = directory.trim().to_string()
  if directory.length() == 0 {
    raise @protocol.Invalid("worktree directory is required")
  }
  let mut recorded = directory
  self.with_tx(fn() {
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
  self.with_tx(fn() {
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
  let state = match outcome {
    AttemptOutcome::Success => "success"
    AttemptOutcome::Failure => "failure"
    AttemptOutcome::Abandoned => "abandoned"
  }
  self.with_tx(fn() {
    let stmt = self.prepare(
      "UPDATE dispatch_attempts SET state = ?, outcome = ?, detail = ?, finished_at = ? WHERE id = ? AND state = 'reserved'",
    )
    bind_text(stmt, 1, state)
    bind_text(stmt, 2, state)
    bind_text(stmt, 3, detail)
    bind_int(stmt, 4, Store::now())
    bind_text(stmt, 5, attempt_id)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: attempt finish failed")
      }
    }
    Store::finalize(stmt)
  })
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
  // Same rule as the pure planner: waiting, running and settling always hold a
  // slot; starting holds one once its prompt may be in flight; a manual block
  // holds one only while its session tree is still active. Counting an idle
  // manual block here would stall the queue against a slot nobody uses.
  let attempts = self.list_open_attempts()
  let mut occupied = 0
  for attempt in attempts {
    if attempt.state != AttemptState::Reserved {
      continue
    }
    if attempt.task_status.holds_slot() {
      occupied = occupied + 1
    } else if attempt.task_status == @domain.InProgress(@domain.Starting) &&
      attempt.prompt_claimed {
      occupied = occupied + 1
    } else if attempt.task_status == @domain.Blocked(@domain.Manual) {
      // A manual block is known idle only when the observation positively says
      // its tree is quiet. Unknown counts as occupied so a failed lookup cannot
      // free a slot that is really in use.
      let mut known_idle = false
      for item in observation.attempts {
        if item.attempt_id == attempt.id && item.quiet && !item.tree_active {
          known_idle = true
        }
      }
      if !known_idle {
        occupied = occupied + 1
      }
    }
  }
  occupied
}
