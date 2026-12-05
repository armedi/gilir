///|
using @domain {
  type TaskId,
  type TaskStatus,
  type Priority,
  type Task,
  type Project,
  type Repo,
  type Activity,
  type Comment,
  type QueueSettings,
  type DispatchAttempt,
  type Session,
  type AttemptOutcome,
  type Trigger,
  type StepContext,
  type AttemptState,
  type Dependency,
  type DomainEvent,
  type TaskFilter,
  type TaskDetail,
}

///|
using @protocol {type AppError}

///|
/// SQLite-backed store. One connection is shared by the HTTP server, the
/// watcher and the hook pump. That is safe because the MoonBit async runtime
/// runs tasks on one event loop and never preempts synchronous code:
///
/// - every store call is synchronous, so two tasks cannot interleave inside a
///   statement or a transaction;
/// - `with_tx` takes `BEGIN IMMEDIATE` and runs its body without awaiting, so
///   no other task can observe a half-applied write or open a nested
///   transaction;
/// - cross-process safety comes from WAL plus `<db>.lock` and
///   `busy_timeout`, not from this connection.
///
/// The rule to preserve: never `await` inside `with_tx`, and keep store calls
/// out of long suspending loops unless they are read-only.
pub struct Store {
  conn : @sqlite3.Connection
  path : String
  mut attempt_counter : Int32
}

///|
pub fn Store::open(path : String) -> Store raise AppError {
  let conn = @sqlite3.Connection::open(path) catch {
    _ => raise @protocol.Internal("cannot open database \{path}")
  }
  let store = { conn, path, attempt_counter: 0, }
  {
    errdefer store.close()
    store.reject_legacy_schema()
    for statement in schema_statements {
      store.exec(statement)
    }
    store.ensure_meta()
    store.backfill_comments()
  }
  store
}

///|
fn Store::reject_legacy_schema(self : Store) -> Unit raise AppError {
  // The Go schema derives a text id from seq. table_xinfo includes generated columns.
  let stmt = self.prepare(
    "SELECT 1 FROM pragma_table_xinfo('tasks') WHERE name = 'id' AND type = 'TEXT'",
  )
  defer Store::finalize(stmt)
  let legacy = stmt.step() catch {
    _ => raise @protocol.Internal("cannot read database schema at \{self.path}")
  }
  if legacy {
    raise @protocol.Conflict(
      "database \{self.path} uses the Go-era schema; stop the old service and move or remove the database before starting Gilir",
    )
  }
}

///|
pub fn Store::close(self : Store) -> Unit {
  self.conn.close() catch {
    _ => ()
  }
}

///|
pub fn Store::now() -> Int64 {
  @async.now()
}

///|
pub fn Store::prepare(
  self : Store,
  sql : String,
) -> @sqlite3.Statement raise AppError {
  self.conn.prepare(sql) catch {
    _ => raise @protocol.Internal("sqlite: cannot prepare statement")
  }
}

///|
pub fn Store::finalize(stmt : @sqlite3.Statement) -> Unit {
  stmt.finalize() catch {
    _ => ()
  }
}

///|
pub fn Store::exec(self : Store, sql : String) -> Unit raise AppError {
  let stmt = self.prepare(sql)
  try {
    let _ = stmt.step()
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: statement failed")
    }
  }
  Store::finalize(stmt)
}

///|
fn Store::last_insert_id(self : Store) -> Int64 raise AppError {
  let stmt = self.prepare("SELECT last_insert_rowid()")
  let value = try {
    let _ = stmt.step()
    let column : Int64 = stmt.column(index=0)
    column
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: last_insert_rowid failed")
    }
  }
  Store::finalize(stmt)
  value
}

///|
fn Store::with_tx(
  self : Store,
  f : () -> Unit raise AppError,
) -> Unit raise AppError {
  self.exec("BEGIN IMMEDIATE")
  {
    errdefer {
      self.exec("ROLLBACK") catch {
        _ => ()
      }
    }
    f()
    self.exec("COMMIT")
  }
}

///|
fn Store::ensure_meta(self : Store) -> Unit raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM store_meta WHERE key = 'database_id'",
  )
  let count = try {
    let _ = stmt.step()
    let column : Int64 = stmt.column(index=0)
    column
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: meta lookup failed")
    }
  }
  Store::finalize(stmt)
  if count == 0L {
    let value = "gilir-" +
      Store::now().to_string() +
      "-" +
      self.attempt_counter.to_string()
    self.attempt_counter = self.attempt_counter + 1
    let insert = self.prepare(
      "INSERT INTO store_meta (key, value) VALUES ('database_id', ?)",
    )
    bind_text(insert, 1, value)
    let _ = insert.step() catch {
      _ => {
        Store::finalize(insert)
        raise @protocol.Internal("sqlite: cannot record database id")
      }
    }
    Store::finalize(insert)
  }
}

///|
pub fn Store::database_id(self : Store) -> String raise AppError {
  let stmt = self.prepare(
    "SELECT value FROM store_meta WHERE key = 'database_id'",
  )
  let text = try {
    let _ = stmt.step()
    let column : String = stmt.column(index=0)
    column
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.NotFound("database id")
    }
  }
  Store::finalize(stmt)
  text
}

///|
pub fn bind_text(
  stmt : @sqlite3.Statement,
  index : Int32,
  value : String,
) -> Unit raise AppError {
  stmt.bind(index~, value) catch {
    _ => raise @protocol.Internal("sqlite: bind failed")
  }
}

///|
pub fn bind_int(
  stmt : @sqlite3.Statement,
  index : Int32,
  value : Int64,
) -> Unit raise AppError {
  stmt.bind(index~, value) catch {
    _ => raise @protocol.Internal("sqlite: bind failed")
  }
}

///|
pub fn bind_opt_text(
  stmt : @sqlite3.Statement,
  index : Int32,
  value : String?,
) -> Unit raise AppError {
  match value {
    Some(text) => bind_text(stmt, index, text)
    None =>
      stmt.bind(index~, @sqlite3.Value::Null) catch {
        _ => raise @protocol.Internal("sqlite: bind failed")
      }
  }
}

///|
pub fn bind_opt_int(
  stmt : @sqlite3.Statement,
  index : Int32,
  value : Int64?,
) -> Unit raise AppError {
  match value {
    Some(number) => bind_int(stmt, index, number)
    None =>
      stmt.bind(index~, @sqlite3.Value::Null) catch {
        _ => raise @protocol.Internal("sqlite: bind failed")
      }
  }
}

///|
/// Trim whitespace the way Go's `strings.TrimSpace` does, which includes the
/// Unicode spaces MoonBit's ASCII-only `trim` leaves behind. A value made only
/// of a non-breaking space must read as empty at the storage boundary.
pub fn trim_space(text : String) -> String {
  let chars = text.iter().collect()
  let mut begin = 0
  while begin < chars.length() && is_unicode_space(chars[begin]) {
    begin = begin + 1
  }
  let mut end = chars.length()
  while end > begin && is_unicode_space(chars[end - 1]) {
    end = end - 1
  }
  let out = StringBuilder()
  for index = begin; index < end; index = index + 1 {
    out.write_char(chars[index])
  }
  out.to_string()
}

///|
fn is_unicode_space(ch : Char) -> Bool {
  let code = ch.to_int()
  code == 0x09 ||
  code == 0x0A ||
  code == 0x0B ||
  code == 0x0C ||
  code == 0x0D ||
  code == 0x20 ||
  code == 0x85 ||
  code == 0xA0 ||
  (code >= 0x1680 && code <= 0x1680) ||
  (code >= 0x2000 && code <= 0x200A) ||
  code == 0x2028 ||
  code == 0x2029 ||
  code == 0x202F ||
  code == 0x205F ||
  code == 0x3000 ||
  code == 0xFEFF
}

///|
pub fn column_text(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> String raise AppError {
  try {
    let column : String = stmt.column(index~)
    column
  } catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
}

///|
pub fn column_int64(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Int64 raise AppError {
  try {
    let column : Int64 = stmt.column(index~)
    column
  } catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
}

///|
pub fn column_opt_text(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> String? raise AppError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
  match value {
    @sqlite3.Value::Null => None
    @sqlite3.Value::Text(text) => Some(text)
    _ => None
  }
}

///|
pub fn column_opt_int64(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Int64? raise AppError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
  match value {
    @sqlite3.Value::Null => None
    @sqlite3.Value::Integer(number) => Some(number)
    _ => None
  }
}

///|
/// A stored worktree path, treating a blank value as absent. Main normalizes a
/// blank recorded worktree to "no worktree" on read, so a legacy row with `''`
/// cannot look like a directory that matches a session.
pub fn column_opt_worktree(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> String? raise AppError {
  match column_opt_text(stmt, index) {
    Some(text) =>
      if text.trim().length() == 0 {
        None
      } else {
        Some(text)
      }
    None => None
  }
}

///|
pub fn column_status(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> TaskStatus raise AppError {
  let text = column_text(stmt, index)
  match TaskStatus::parse(text) {
    Some(status) =>
      // Only leaves are persisted. A stored parent alias (`todo`, `waiting`)
      // would silently become a leaf and could be dispatched or re-attached as
      // one, so reject it rather than guess.
      if text == status.to_string() {
        status
      } else {
        raise @protocol.Internal(
          "database contains non-leaf task status \{text}",
        )
      }
    None =>
      raise @protocol.Internal("database contains unknown task status \{text}")
  }
}

///|
pub fn column_priority(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Priority raise AppError {
  let text = column_text(stmt, index)
  match Priority::parse(text) {
    Some(priority) => priority
    None =>
      raise @protocol.Internal("database contains unknown priority \{text}")
  }
}

///|
pub fn parse_json_field(text : String, key : String) -> @json.Json {
  let value = @json.parse(text) catch { _ => @json.null }
  match value {
    @json.Json::Object(fields) => fields.get(key).unwrap_or(@json.null)
    _ => @json.null
  }
}

///|
/// Whether an SQLite error is a constraint violation (unique, foreign key or
/// check). Only those are safe to report as a conflict; an I/O or misuse error
/// must surface as an internal failure instead of being retried or relabelled.
pub fn is_constraint_error(error : @sqlite3.SqliteError) -> Bool {
  match error {
    @sqlite3.SqliteError(code=@sqlite3.Constraint, ..) => true
    _ => false
  }
}

///|
/// Append one immutable activity row plus the corresponding typed event.
/// Returns the new activity id.
pub fn Store::append_event(
  self : Store,
  actor : String,
  event : DomainEvent,
  task_id : TaskId?,
  project_id : Int64?,
  timestamp : Int64,
) -> Int64 raise AppError {
  let data = event.data_json().stringify()
  let activity = self.prepare(
    "INSERT INTO activity (type, actor, task_id, project_id, timestamp, data) VALUES (?, ?, ?, ?, ?, ?)",
  )
  bind_text(activity, 1, event.kind())
  bind_text(activity, 2, actor)
  bind_opt_int(
    activity,
    3,
    match task_id {
      Some(id) => Some(id.value.to_int64())
      None => None
    },
  )
  bind_opt_int(activity, 4, project_id)
  bind_int(activity, 5, timestamp)
  bind_text(activity, 6, data)
  let _ = activity.step() catch {
    _ => {
      Store::finalize(activity)
      raise @protocol.Internal("sqlite: activity append failed")
    }
  }
  Store::finalize(activity)
  let activity_id = self.last_insert_id()

  let stored = @json.Json::object({
    "id": @json.Json::number(0.0),
    "timestamp": @json.Json::number(timestamp.to_double()),
    "actor": @json.Json::string(actor),
    "type": @json.Json::string(event.kind()),
    "data": event.data_json(),
  }).stringify()
  let events = self.prepare(
    "INSERT INTO events (timestamp, actor, type, data) VALUES (?, ?, ?, ?)",
  )
  bind_int(events, 1, timestamp)
  bind_text(events, 2, actor)
  bind_text(events, 3, event.kind())
  bind_text(events, 4, stored)
  let _ = events.step() catch {
    _ => {
      Store::finalize(events)
      raise @protocol.Internal("sqlite: event append failed")
    }
  }
  Store::finalize(events)
  activity_id
}

///|
pub fn Store::latest_event_id(self : Store) -> Int64 raise AppError {
  let stmt = self.prepare("SELECT coalesce(max(id), 0) FROM events")
  let value = try {
    let _ = stmt.step()
    let column : Int64 = stmt.column(index=0)
    column
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: event cursor failed")
    }
  }
  Store::finalize(stmt)
  value
}

///|
pub fn Store::events_after(
  self : Store,
  after : Int64,
  limit : Int32,
) -> Array[@json.Json] raise AppError {
  let stmt = self.prepare(
    "SELECT timestamp, actor, type, data FROM events WHERE id > ? ORDER BY id LIMIT ?",
  )
  bind_int(stmt, 1, after)
  bind_int(stmt, 2, limit.to_int64())
  let items : Array[@json.Json] = []
  let failure = try {
    while stmt.step() {
      let timestamp = column_int64(stmt, 0)
      let actor = column_text(stmt, 1)
      let kind = column_text(stmt, 2)
      let data_text = column_text(stmt, 3)
      let data = @json.parse(data_text) catch { _ => @json.null }
      let payload = match data {
        @json.Json::Object(fields) => fields.get("data").unwrap_or(@json.null)
        _ => @json.null
      }
      items.push(
        @json.Json::object({
          "id": @json.Json::number(
            (after + items.length().to_int64() + 1L).to_double(),
          ),
          "timestamp": @json.Json::number(timestamp.to_double()),
          "actor": @json.Json::string(actor),
          "type": @json.Json::string(kind),
          "data": payload,
        }),
      )
    }
    None
  } catch {
    _ => Some("sqlite: event read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
/// Read the event ids and payloads strictly after `after`. The id is included
/// in the stored JSON envelope, so SSE replay can set `Last-Event-ID`.
pub fn Store::event_envelopes(
  self : Store,
  after : Int64,
  limit : Int32,
) -> Array[@json.Json] raise AppError {
  let stmt = self.prepare(
    "SELECT id, timestamp, actor, type, data FROM events WHERE id > ? ORDER BY id LIMIT ?",
  )
  bind_int(stmt, 1, after)
  bind_int(stmt, 2, limit.to_int64())
  let items : Array[@json.Json] = []
  let failure = try {
    while stmt.step() {
      let id = column_int64(stmt, 0)
      let timestamp = column_int64(stmt, 1)
      let actor = column_text(stmt, 2)
      let kind = column_text(stmt, 3)
      let data_text = column_text(stmt, 4)
      let data = @json.parse(data_text) catch { _ => @json.null }
      let payload = match data {
        @json.Json::Object(fields) => fields.get("data").unwrap_or(@json.null)
        _ => @json.null
      }
      items.push(
        @json.Json::object({
          "id": @json.Json::number(id.to_double()),
          "timestamp": @json.Json::number(timestamp.to_double()),
          "actor": @json.Json::string(actor),
          "type": @json.Json::string(kind),
          "data": payload,
        }),
      )
    }
    None
  } catch {
    _ => Some("sqlite: event read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
pub fn Store::activity_after(
  self : Store,
  after : Int64,
  limit : Int32,
) -> Array[Activity] raise AppError {
  // Hooks and SSE share one ordered feed: the `events` table. Its ids are the
  // only cursor space, so a hook cursor can never be compared with an
  // unrelated activity sequence.
  let stmt = self.prepare(
    "SELECT id, timestamp, actor, type, data FROM events WHERE id > ? ORDER BY id LIMIT ?",
  )
  bind_int(stmt, 1, after)
  bind_int(stmt, 2, limit.to_int64())
  let items : Array[Activity] = []
  let failure = try {
    while stmt.step() {
      let kind = column_text(stmt, 3)
      let data_text = column_text(stmt, 4)
      let data = @json.parse(data_text) catch { _ => @json.null }
      let payload = match data {
        @json.Json::Object(fields) => fields.get("data").unwrap_or(@json.null)
        _ => @json.null
      }
      let task_id = match payload {
        @json.Json::Object(fields) =>
          match fields.get("task_id") {
            Some(@json.Json::String(text)) => @domain.TaskId::parse(text)
            _ => None
          }
        _ => None
      }
      items.push({
        id: column_int64(stmt, 0),
        kind,
        actor: column_text(stmt, 2),
        task_id,
        project_id: None,
        timestamp: column_int64(stmt, 1),
        data: payload,
      })
    }
    None
  } catch {
    _ => Some("sqlite: event read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
pub fn Store::hook_cursor(
  self : Store,
  hook : String,
) -> (Int64, Bool) raise AppError {
  let stmt = self.prepare("SELECT last_id FROM hook_cursors WHERE hook = ?")
  bind_text(stmt, 1, hook)
  let result : (Int64, Bool) = try {
    if stmt.step() {
      (column_int64(stmt, 0), true)
    } else {
      (0L, false)
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: hook cursor read failed")
    }
  }
  Store::finalize(stmt)
  result
}

///|
/// Persist a hook cursor. Cursors only move forward: a stale or duplicated
/// delivery cannot rewind a hook and make it replay or skip events.
pub fn Store::save_hook_cursor(
  self : Store,
  hook : String,
  cursor : Int64,
) -> Unit raise AppError {
  let stmt = self.prepare(
    "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES (?, ?, ?) ON CONFLICT(hook) DO UPDATE SET last_id = max(hook_cursors.last_id, excluded.last_id), updated_at = excluded.updated_at",
  )
  bind_text(stmt, 1, hook)
  bind_int(stmt, 2, cursor)
  bind_int(stmt, 3, Store::now())
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: hook cursor write failed")
    }
  }
  Store::finalize(stmt)
}

///|
pub fn Store::queue_settings(self : Store) -> QueueSettings raise AppError {
  let stmt = self.prepare(
    "SELECT paused, max_concurrency, updated_at FROM queue_settings WHERE id = 1",
  )
  let result : QueueSettings = try {
    let _ = stmt.step()
    {
      paused: column_int64(stmt, 0) != 0L,
      max_concurrency: column_int64(stmt, 1).to_int(),
      updated_at: column_int64(stmt, 2),
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.NotFound("queue settings")
    }
  }
  Store::finalize(stmt)
  result
}

///|
pub fn Store::update_queue_settings(
  self : Store,
  actor : String,
  paused : Bool?,
  max_concurrency : Int32?,
) -> QueueSettings raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  match max_concurrency {
    Some(value) =>
      if value <= 0 {
        raise @protocol.Invalid("max_concurrency must be positive")
      }
    None => ()
  }
  let mut result = self.queue_settings()
  self.with_tx(fn() raise AppError {
    let current = self.queue_settings()
    let next_paused = match paused {
      Some(value) => value
      None => current.paused
    }
    let next_max = match max_concurrency {
      Some(value) => value
      None => current.max_concurrency
    }
    if next_paused == current.paused && next_max == current.max_concurrency {
      result = current
      result = current
    }
    let now = Store::now()
    let stmt = self.prepare(
      "UPDATE queue_settings SET paused = ?, max_concurrency = ?, updated_at = ? WHERE id = 1",
    )
    bind_int(stmt, 1, if next_paused { 1L } else { 0L })
    bind_int(stmt, 2, next_max.to_int64())
    bind_int(stmt, 3, now)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: queue settings update failed")
      }
    }
    Store::finalize(stmt)
    let _ = self.append_event(
      actor,
      QueueUpdated(paused=next_paused, max_concurrency=next_max),
      None,
      None,
      now,
    )
    let next : QueueSettings = {
      paused: next_paused,
      max_concurrency: next_max,
      updated_at: now,
    }
    result = next
  })
  result
}

///|
/// Test seam for the comment backfill: write an event row with a caller-chosen
/// payload, as an older Gilir would have.
pub fn Store::insert_legacy_event(
  self : Store,
  kind : String,
  actor : String,
  data : @json.Json,
) -> Unit raise AppError {
  let stmt = self.prepare(
    "INSERT INTO events (timestamp, actor, type, data) VALUES (?, ?, ?, ?)",
  )
  bind_int(stmt, 1, Store::now())
  bind_text(stmt, 2, actor)
  bind_text(stmt, 3, kind)
  bind_text(stmt, 4, data.stringify())
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: legacy event insert failed")
    }
  }
  Store::finalize(stmt)
}
