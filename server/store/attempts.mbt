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
    worktree: column_opt_worktree(stmt, 3),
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
  observed_at : Int64?,
) -> Array[DispatchAttempt] raise AppError {
  let server_url = trim_space(server_url)
  if server_url.length() == 0 {
    raise @protocol.Invalid("OpenCode server URL is required")
  }
  if server_pid <= 0L {
    raise @protocol.Invalid("OpenCode server PID must be positive")
  }
  let seen : Map[String, Bool] = Map([])
  let ids : Array[String] = []
  for raw in session_ids {
    let id = trim_space(raw)
    if id.length() == 0 || seen.contains(id) {
      continue
    }
    seen[id] = true
    ids.push(id)
  }
  if ids.length() == 0 {
    return []
  }
  let now = match observed_at {
    Some(value) => value
    None => Store::now()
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
          let attempt_id = self.insert_reserved_attempt(
            item.task.id,
            repo.path,
            server_url,
            server_pid,
            now,
            true,
          )
          let relink = self.prepare(
            "UPDATE sessions SET attempt_id = ?, state = 'linked' WHERE id = ?",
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
          // No `session.linked` event: the session was created and audited by
          // the attempt that first linked it. Only the attempt changes.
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
          worktree: column_opt_worktree(stmt, 15),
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
        worktree: column_opt_worktree(stmt, 4),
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
/// The task-selection query, mirroring main's ordering: strict priority, then
/// `todo.changes_requested`/`todo.unblocked`, then fewer direct blockers
/// currently in review, then task order. It only returns a task that is in a
/// todo leaf, has no open attempt, and whose direct blockers are all in-review
/// or done.
let dispatch_candidate_sql : String = "SELECT t.seq, r.path, t.worktree FROM tasks t JOIN repos r ON r.id = t.repo_id WHERE t.status IN ('todo.queued', 'todo.changes_requested', 'todo.unblocked') AND NOT EXISTS (SELECT 1 FROM dispatch_attempts a WHERE a.task_id = t.seq AND a.state = 'reserved') AND NOT EXISTS (SELECT 1 FROM task_dependencies d JOIN tasks b ON b.seq = d.depends_on_id WHERE d.task_id = t.seq AND b.status NOT IN ('in-review', 'done')) ORDER BY CASE t.priority WHEN 'urgent' THEN 0 WHEN 'high' THEN 1 WHEN 'medium' THEN 2 WHEN 'low' THEN 3 ELSE 4 END, CASE WHEN t.status IN ('todo.changes_requested', 'todo.unblocked') THEN 0 ELSE 1 END, (SELECT count(*) FROM task_dependencies d JOIN tasks b ON b.seq = d.depends_on_id WHERE d.task_id = t.seq AND b.status = 'in-review'), t.seq LIMIT 1"

///|
/// Reserve the best eligible task, choosing it inside the write transaction so
/// a stale plan can never claim a task that became ineligible. Returns `None`
/// when the queue is paused or no task is eligible.
///
/// Capacity and server health stay scheduler concerns: this only persists the
/// reservation and moves the task to `in-progress.starting` through the state
/// machine. A missing candidate or a paused queue is `None`, not an error.
pub fn Store::reserve(
  self : Store,
  server_url : String,
  server_pid : Int64,
) -> DispatchAttempt? raise AppError {
  let server_url = trim_space(server_url)
  if server_url.length() == 0 {
    raise @protocol.Invalid("OpenCode server URL is required")
  }
  if server_pid <= 0L {
    raise @protocol.Invalid("OpenCode server PID must be positive")
  }
  let mut attempt : DispatchAttempt? = None
  self.with_tx(fn() raise AppError {
    let settings = self.queue_settings()
    if settings.paused {
      return
    }
    let stmt = self.prepare(dispatch_candidate_sql)
    let row : (Int64, String)? = try {
      if stmt.step() {
        Some((column_int64(stmt, 0), column_text(stmt, 1)))
      } else {
        None
      }
    } catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: dispatch candidate read failed")
      }
    }
    Store::finalize(stmt)
    match row {
      None => ()
      Some((task_seq, repo_path)) => {
        let task_id = @domain.TaskId::new(task_seq.to_int()).unwrap()
        let now = Store::now()
        let attempt_id = self.insert_reserved_attempt(
          task_id,
          repo_path,
          server_url,
          server_pid,
          now,
          false,
        )
        let task = self.task_by_id(task_id)
        let _ = self.append_event(
          "system",
          TaskClaimed(task_id~, attempt_id~, repo_path~),
          Some(task_id),
          Some(task.project_id),
          now,
        )
        let next = self.apply_trigger("system", task, Reserve, now)
        attempt = Some({
          id: attempt_id,
          task_id,
          repo_path,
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
      }
    }
  })
  attempt
}

///|
/// Insert a reserved attempt, retrying a few times so an id collision with an
/// independent Gilir database cannot abort a tick. A resumed attempt starts with
/// its prompt already claimed, so it is never mistaken for an unprompted
/// starting attempt.
fn Store::insert_reserved_attempt(
  self : Store,
  task_id : TaskId,
  repo_path : String,
  server_url : String,
  server_pid : Int64,
  now : Int64,
  prompt_claimed : Bool,
) -> String raise AppError {
  let mut attempt_id = ""
  for _ in 0..<3 {
    let candidate = self.allocate_attempt_id(task_id, now)
    let insert = self.prepare(
      "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, detail, created_at, prompt_claimed_at) VALUES (?, ?, ?, ?, ?, 'reserved', '', ?, ?)",
    )
    bind_text(insert, 1, candidate)
    bind_int(insert, 2, task_id.value.to_int64())
    bind_text(insert, 3, repo_path)
    bind_text(insert, 4, server_url)
    bind_int(insert, 5, server_pid)
    bind_int(insert, 6, now)
    bind_opt_int(insert, 7, if prompt_claimed { Some(now) } else { None })
    let inserted = try {
      let _ = insert.step()
      true
    } catch {
      (error : @sqlite3.SqliteError) => {
        if is_constraint_error(error) {
          false
        } else {
          Store::finalize(insert)
          raise @protocol.Internal("sqlite: attempt insert failed")
        }
      }
    }
    Store::finalize(insert)
    if inserted {
      attempt_id = candidate
      break
    }
  }
  if attempt_id.length() == 0 {
    raise @protocol.Conflict("could not allocate a unique dispatch attempt id")
  }
  attempt_id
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
/// Clean an absolute path the way Go's `filepath.Clean` does: collapse repeated
/// separators and `.` segments, resolve `..` (never above the root), and keep a
/// single leading `/`. Returns `None` for a relative path, which a worktree can
/// never be.
fn clean_absolute_path(path : String) -> String? {
  if !path.has_prefix("/") {
    return None
  }
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() == 0 || part == "." {
      continue
    }
    if part == ".." {
      let _ = segments.pop()
    } else {
      segments.push(part.to_owned())
    }
  }
  match segments.length() {
    0 => Some("/")
    _ => Some("/" + segments.join("/"))
  }
}

///|
/// Look up one attempt inside the caller's transaction, raising NotFound for a
/// missing id and Conflict for a finished one.
fn Store::reserved_attempt_tx(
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
/// Record the OpenCode worktree directory reserved for a task's attempts. It
/// must be called while an attempt for the task is open and before the session
/// is created, so a scheduler retry finds the path instead of creating another
/// worktree. Repeating the same directory is a no-op without an audit event; a
/// different directory is a conflict because a task's worktree never changes
/// once recorded.
pub fn Store::set_task_worktree(
  self : Store,
  attempt_id : String,
  directory : String,
) -> String raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  let directory = trim_space(directory)
  if directory.length() == 0 {
    raise @protocol.Invalid("worktree directory is required")
  }
  let directory = match clean_absolute_path(directory) {
    Some(cleaned) => cleaned
    None =>
      raise @protocol.Invalid(
        "worktree directory \{directory} is not absolute",
      )
  }
  let mut recorded = directory
  self.with_tx(fn() raise AppError {
    let attempt = self.reserved_attempt_tx(attempt_id)
    let task = self.task_by_id(attempt.task_id)
    match task.worktree {
      Some(current) =>
        if current != directory {
          raise @protocol.Conflict(
            "task \{task.id.to_string()} already uses worktree \{current}",
          )
        } else {
          recorded = current
        }
      None => {
        let now = Store::now()
        let update = self.prepare(
          "UPDATE tasks SET worktree = ?, updated_at = ? WHERE seq = ?",
        )
        bind_text(update, 1, directory)
        bind_int(update, 2, now)
        bind_int(update, 3, task.id.value.to_int64())
        let _ = update.step() catch {
          _ => {
            Store::finalize(update)
            raise @protocol.Internal("sqlite: worktree update failed")
          }
        }
        Store::finalize(update)
        // The directory is recorded, so the reserved name is no longer needed.
        self.clear_worktree_name(task.id)
        let _ = self.append_event(
          "system",
          TaskWorktreeRecorded(task_id=task.id, worktree=directory),
          Some(task.id),
          Some(task.project_id),
          now,
        )
      }
    }
  })
  recorded
}

///|
/// Claim the right to send an attempt's first prompt. It returns true exactly
/// once per attempt: a second caller, or one racing a concurrent block, sees
/// false and must not send. Claiming before the POST lets a concurrent block or
/// move see that a prompt may already be in flight.
pub fn Store::claim_prompt(
  self : Store,
  attempt_id : String,
) -> Bool raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  let mut claimed = false
  self.with_tx(fn() raise AppError {
    let stmt = self.prepare(
      "UPDATE dispatch_attempts SET prompt_claimed_at = ? WHERE id = ? AND state = 'reserved' AND prompt_claimed_at IS NULL",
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
    claimed = self.attempt_changed()
    if !claimed {
      // Distinguish an already-claimed attempt from a missing one.
      if self.open_attempt_by_id(attempt_id) is None {
        raise @protocol.NotFound("dispatch attempt \{attempt_id}")
      }
    }
  })
  claimed
}

///|
/// Claim an attempt's first prompt only while its task is still
/// `in-progress.starting`, in one transaction with the claim. The worktree and
/// session calls before a prompt suspend for a long time, so a person can move
/// or block the task in between: sending then would start a run the task no
/// longer owns. Returns false when the attempt is finished, already claimed, or
/// its task has left the starting state.
pub fn Store::claim_prompt_for_starting(
  self : Store,
  attempt_id : String,
) -> Bool raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  let mut claimed = false
  self.with_tx(fn() raise AppError {
    match self.open_attempt_by_id(attempt_id) {
      None => raise @protocol.NotFound("dispatch attempt \{attempt_id}")
      Some(attempt) =>
        if !(attempt.state is Reserved) ||
          attempt.prompt_claimed ||
          attempt.task_status != InProgress(Starting) {
          return
        }
    }
    let stmt = self.prepare(
      "UPDATE dispatch_attempts SET prompt_claimed_at = ? WHERE id = ? AND state = 'reserved' AND prompt_claimed_at IS NULL",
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
    claimed = self.attempt_changed()
  })
  claimed
}

///|
/// Undo a claim whose prompt was definitely not sent, so a later retry can send
/// the same message id. It never reopens an attempt a concurrent write finished.
pub fn Store::release_prompt(
  self : Store,
  attempt_id : String,
) -> Unit raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  self.with_tx(fn() raise AppError {
    let stmt = self.prepare(
      "UPDATE dispatch_attempts SET prompt_claimed_at = NULL WHERE id = ? AND state = 'reserved' AND prompt_claimed_at IS NOT NULL",
    )
    bind_text(stmt, 1, attempt_id)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: attempt update failed")
      }
    }
    Store::finalize(stmt)
  })
}

///|
/// Whether the last write through this connection changed a row.
fn Store::attempt_changed(self : Store) -> Bool {
  let changed = self.conn.changes() catch { _ => 0L }
  changed > 0L
}

///|
/// Durably record an OpenCode session against a reserved attempt. The session
/// must run in the task's recorded worktree, which is copied onto the session
/// row for display. Repeating the same link is a no-op without another audit
/// event. The session timeline is written before the scheduler prompts the
/// model.
pub fn Store::link_session(
  self : Store,
  attempt_id : String,
  session_id : String,
  url : String,
  worktree : String,
) -> Unit raise AppError {
  let attempt_id = trim_space(attempt_id)
  let session_id = trim_space(session_id)
  let url = trim_space(url)
  let worktree = trim_space(worktree)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  if session_id.length() == 0 {
    raise @protocol.Invalid("session ID is required")
  }
  if url.length() == 0 {
    raise @protocol.Invalid("session URL is required")
  }
  if worktree.length() == 0 {
    raise @protocol.Invalid("session worktree is required")
  }
  let worktree = match clean_absolute_path(worktree) {
    Some(cleaned) => cleaned
    None =>
      raise @protocol.Invalid(
        "session worktree \{worktree} is not absolute",
      )
  }
  self.with_tx(fn() raise AppError {
    let attempt = match self.open_attempt_by_id(attempt_id) {
      Some(attempt) => attempt
      None => raise @protocol.NotFound("dispatch attempt \{attempt_id}")
    }
    if attempt.worktree != Some(worktree) {
      let current = match attempt.worktree {
        Some(path) => path
        None => ""
      }
      raise @protocol.Conflict(
        "session worktree \{worktree} does not match task \{attempt.task_id.to_string()} worktree \{current}",
      )
    }
    let existing = self.prepare(
      "SELECT attempt_id, url, coalesce(worktree, '') FROM sessions WHERE id = ?",
    )
    bind_text(existing, 1, session_id)
    let row : (String, String, String)? = try {
      if existing.step() {
        Some(
          (
            column_text(existing, 0),
            column_text(existing, 1),
            column_text(existing, 2),
          ),
        )
      } else {
        None
      }
    } catch {
      _ => {
        Store::finalize(existing)
        raise @protocol.Internal("sqlite: session read failed")
      }
    }
    Store::finalize(existing)
    match row {
      Some((linked_attempt, linked_url, linked_worktree)) =>
        // Repeating the same link is a no-op even after the attempt finished,
        // so a retried bootstrap never fails on its own earlier write.
        if linked_attempt == attempt_id &&
          linked_url == url &&
          linked_worktree == worktree {
          return
        } else {
          raise @protocol.Conflict(
            "session \{session_id} is already linked elsewhere",
          )
        }
      None => ()
    }
    if !(attempt.state is Reserved) {
      raise @protocol.Conflict("attempt \{attempt_id} is already finished")
    }
    let now = Store::now()
    let insert = self.prepare(
      "INSERT INTO sessions (id, url, state, attempt_id, worktree, created_at) VALUES (?, ?, 'linked', ?, ?, ?)",
    )
    bind_text(insert, 1, session_id)
    bind_text(insert, 2, url)
    bind_text(insert, 3, attempt_id)
    bind_text(insert, 4, worktree)
    bind_int(insert, 5, now)
    let _ = insert.step() catch {
      (error : @sqlite3.SqliteError) => {
        Store::finalize(insert)
        if is_constraint_error(error) {
          raise @protocol.Conflict("session \{session_id} is already linked")
        } else {
          raise @protocol.Internal("sqlite: session link failed")
        }
      }
    }
    Store::finalize(insert)
    let task = self.task_by_id(attempt.task_id)
    let _ = self.append_event(
      "system",
      SessionLinked(
        task_id=task.id,
        session_id~,
        url~,
        attempt_id~,
      ),
      Some(task.id),
      Some(task.project_id),
      now,
    )
  })
}

///|
/// Terminalize a reserved attempt exactly once and always audit the outcome. It
/// never moves a task to in-review: review is an explicit human or agent
/// decision.
///
/// - `Success` only closes the attempt; the scheduler calls it once the task has
///   already left the runtime states.
/// - `Failure` also fails the task (`failed`, with the detail as its status
///   detail) when the attempt is the task's latest and the task is still in a
///   scheduler-owned runtime state. A manual block stays in place.
/// - `Abandoned` never changes task state.
pub fn Store::finish_attempt(
  self : Store,
  attempt_id : String,
  outcome : AttemptOutcome,
  detail : String,
) -> Unit raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  self.with_tx(fn() raise AppError {
    let attempt = self.reserved_attempt_tx(attempt_id)
    let task = self.task_by_id(attempt.task_id)
    let latest = self.is_latest_attempt(attempt)
    let now = Store::now()
    self.finish_attempt_tx(attempt, outcome, detail, now)
    if outcome is Failure && latest && task.status.scheduler_owned() {
      let _ = self.apply_trigger(
        "system",
        task,
        SessionFailed(Some(detail)),
        now,
      )
    }
  })
}

///|
/// Abandon a reserved attempt whose task left the run (it is no longer in a
/// scheduler-owned state) before a prompt was sent, in one transaction with the
/// check. It reports whether the attempt was abandoned, so a watcher racing a
/// person cannot prompt a task that just left the queue.
///
/// A task still in a runtime state keeps its attempt, so a prompt OpenCode
/// dropped is resent with the same message ID. An attempt whose prompt was
/// claimed may already have work on the wire; abandoning it would leave live
/// work attached to a closed attempt, so it is left for observation instead.
pub fn Store::abandon_attempt_before_prompt(
  self : Store,
  attempt_id : String,
) -> Bool raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  let mut abandoned = false
  self.with_tx(fn() raise AppError {
    let attempt = match self.open_attempt_by_id(attempt_id) {
      Some(attempt) => attempt
      None => raise @protocol.NotFound("dispatch attempt \{attempt_id}")
    }
    if !(attempt.state is Reserved) {
      // Closed by a concurrent write: it is no longer a bootstrap candidate.
      abandoned = true
      return
    }
    let task = self.task_by_id(attempt.task_id)
    if task.status.scheduler_owned() || attempt.prompt_claimed {
      return
    }
    let reason = if task.status.is_within(Blocked(Manual)) ||
      task.status.is_within(Blocked(Timeout(Input))) {
      "task was blocked before the prompt was sent"
    } else {
      "task moved to " +
      task.status.to_string() +
      " before the prompt was sent"
    }
    // Abandoned never changes task state; only the attempt and its sessions
    // settle.
    self.finish_attempt_tx(
      attempt,
      @domain.AttemptOutcome::Abandoned,
      reason,
      Store::now(),
    )
    abandoned = true
  })
  abandoned
}

///|
/// Whether an attempt is its task's newest attempt. A reserved attempt always
/// is under the one-reserved-attempt-per-task index, but a direct writer or a
/// historical row could break that, so the failure path checks it.
fn Store::is_latest_attempt(
  self : Store,
  attempt : DispatchAttempt,
) -> Bool raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM dispatch_attempts WHERE task_id = ? AND seq > (SELECT seq FROM dispatch_attempts WHERE id = ?)",
  )
  bind_int(stmt, 1, attempt.task_id.value.to_int64())
  bind_text(stmt, 2, attempt.id)
  let newer = try {
    let _ = stmt.step()
    column_int64(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: latest attempt read failed")
    }
  }
  Store::finalize(stmt)
  newer == 0L
}

///|
/// Fire one scheduler trigger for the task of an open attempt, in one
/// transaction with loading both, and return the task plus whether it changed.
///
/// It is idempotent: a trigger the machine ignores in the current state (the
/// same observation repeated) writes nothing and reports `false`. A trigger the
/// machine refuses because a person moved the task since the scheduler last read
/// it is a Conflict, and so is a finished attempt.
///
/// `observed_at` is when the scheduler observed the condition; it stamps the new
/// `status_since` and the audit rows so the scheduler's settle and wait timers
/// run on its own clock. `None` means now.
///
/// `WAIT_TIMEOUT` also records an explanatory comment from the scheduler: what
/// OpenCode waits on, that the session was left running, and how to resume.
pub fn Store::transition_attempt(
  self : Store,
  attempt_id : String,
  trigger : Trigger,
  observed_at : Int64?,
) -> (Task, Bool) raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  match trigger {
    PromptAccepted
    | TreeActive
    | TreeQuiet
    | SettleElapsed
    | PendingInput(_)
    | WaitTimeout => ()
    _ =>
      raise @protocol.Invalid(
        "\{trigger.reason()} is not a scheduler attempt trigger",
      )
  }
  let mut result : Task? = None
  let mut changed = false
  self.with_tx(fn() raise AppError {
    let attempt = self.reserved_attempt_tx(attempt_id)
    let before = self.task_by_id(attempt.task_id)
    let now = match observed_at {
      Some(value) => value
      None => Store::now()
    }
    let task = self.apply_trigger("system", before, trigger, now)
    changed =
      task.status != before.status || task.status_detail != before.status_detail
    if changed && trigger is WaitTimeout {
      let message = wait_timeout_comment(
        before,
        task,
        self.first_session_of(attempt_id),
        now,
      )
      let _ = self.insert_comment(
        "system",
        task,
        message,
        "wait_timeout",
        now,
      )
    }
    result = Some(task)
  })
  match result {
    Some(task) => (task, changed)
    None => raise @protocol.Internal("attempt transition produced no task")
  }
}

///|
/// Round a duration in milliseconds to whole minutes the way Go's
/// `time.Duration.Round(time.Minute).String()` does: half away from zero, then
/// `0s`, `<m>m0s` or `<h>h<m>m0s`.
fn format_rounded_duration(ms : Int64) -> String {
  let sign = if ms < 0 { "-" } else { "" }
  let magnitude = if ms < 0 { -ms } else { ms }
  // Round to the nearest minute, half away from zero.
  let minutes = (magnitude + 30_000L) / 60_000L
  let hours = minutes / 60L
  let rest = minutes - hours * 60L
  if hours > 0L {
    sign + hours.to_string() + "h" + rest.to_string() + "m0s"
  } else if minutes > 0L {
    sign + minutes.to_string() + "m0s"
  } else {
    "0s"
  }
}

///|
/// The first linked session of an attempt, id and URL, in link order.
fn Store::first_session_of(
  self : Store,
  attempt_id : String,
) -> (String, String)? raise AppError {
  let stmt = self.prepare(
    "SELECT id, url FROM sessions WHERE attempt_id = ? ORDER BY seq LIMIT 1",
  )
  bind_text(stmt, 1, attempt_id)
  let row : (String, String)? = try {
    if stmt.step() {
      Some((column_text(stmt, 0), column_text(stmt, 1)))
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: attempt session read failed")
    }
  }
  Store::finalize(stmt)
  row
}

///|
/// Explain a WAIT_TIMEOUT block to the people reading the task: what OpenCode
/// waits on, that its session keeps running, and how to resume.
fn wait_timeout_comment(
  before : Task,
  after : Task,
  open : (String, String)?,
  now : Int64,
) -> String {
  let waited = format_rounded_duration(now - before.status_since)
  let session = match open {
    Some((session_id, url)) =>
      if url.length() > 0 {
        "OpenCode session " + session_id + " (" + url + ")"
      } else {
        "OpenCode session " + session_id
      }
    None => "Its OpenCode session"
  }
  let detail = match after.status_detail.strip_suffix(".") {
    Some(trimmed) => trimmed.to_owned()
    None => after.status_detail
  }
  let next_step = match after.status {
    Blocked(Timeout(Input)) =>
      "Answer the pending question or permission in OpenCode and the task resumes automatically."
    _ =>
      "Continue the session in OpenCode to resume automatically, move the task to in-review if the work is done, or unblock it for a fresh attempt."
  }
  "Gilir stopped counting this task against the concurrency limit after waiting " +
  waited +
  ": " +
  detail +
  ".\n\n" +
  session +
  " was left running and was not interrupted. " +
  next_step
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
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  let mut closed = false
  self.with_tx(fn() raise AppError {
    let attempt = self.reserved_attempt_tx(attempt_id)
    if expected.contains(attempt.task_status) {
      self.finish_attempt_tx(attempt, outcome, detail, Store::now())
      closed = true
    }
  })
  closed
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
