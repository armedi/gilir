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
///
/// Feeds. Every mutation appends one row to each of two append-only tables in
/// its own transaction (`append_event`), so both commit or neither does:
///
/// - `activity` is the canonical, validated audit feed. Hooks read it through
///   `activity_after`, `hook_cursor`/`save_hook_cursor` and
///   `latest_activity_id`; `task show` reads it through `show`.
/// - `events` is the SSE wire feed. `event_envelopes` replays it after a
///   `Last-Event-ID`. Each row reuses its activity row's id, so both feeds
///   have the same ids in the same order.
///
/// Change notification. A transaction that appended activity bumps
/// `activity_revision` after `COMMIT` and wakes `wait_for_activity` waiters,
/// so listeners can block instead of polling. Hook-cursor writes and
/// transactions without activity never bump it.
///
/// Opening. `Store::open` only accepts an empty file, a database stamped with
/// `SCHEMA_VERSION`, or an earlier unversioned port database that carries
/// every `schema_tables` table and a `database_id`. Anything else is refused
/// before any write. An adopted database is rebuilt in place onto the current
/// constraints. Port databases older than the `comments` table do not carry
/// every table and are refused; nothing backfills them.
pub struct Store {
  conn : @sqlite3.Connection
  path : String
  mut tx_activity : Bool
  mut activity_revision : Int64
  activity_changed : @cond_var.Cond
}

///|
/// What the read-only inspection decided about an existing file.
priv enum SchemaState {
  Fresh
  Current
  Adopt
}

///|
pub fn Store::open(path : String) -> Store raise AppError {
  let conn = @sqlite3.Connection::open(path) catch {
    _ => raise @protocol.Internal("cannot open database \{path}")
  }
  let store = {
    conn,
    path,
    tx_activity: false,
    activity_revision: 0L,
    activity_changed: @cond_var.Cond(),
  }
  {
    errdefer store.close()
    // Everything up to here is read-only: a refused file stays byte-identical.
    let state = store.inspect_schema()
    for statement in connection_pragmas {
      store.exec(statement)
    }
    if store.query_int("PRAGMA foreign_keys", "foreign key check") != 1L {
      raise @protocol.Internal(
        "foreign key enforcement could not be enabled for \{path}",
      )
    }
    match state {
      Fresh => store.create_schema()
      Adopt => store.adopt_schema()
      Current => ()
    }
  }
  store
}

///|
/// Decide, without writing, whether the file may be opened.
fn Store::inspect_schema(self : Store) -> SchemaState raise AppError {
  // A file that is not SQLite at all fails on this first read, before any
  // schema probe would report a generic prepare error.
  let version = self.schema_version()
  self.reject_legacy_schema()
  if version == SCHEMA_VERSION.to_int64() {
    // The marker is not proof of ownership: a foreign file can carry the same
    // number. Both accepted states must still look like a port database.
    if self.is_port_database() {
      return Current
    }
    raise @protocol.Conflict(
      "database file \{self.path} claims schema version \{SCHEMA_VERSION} but is not a gilir database; delete the database file and restart to recreate it",
    )
  }
  if version > SCHEMA_VERSION.to_int64() {
    raise @protocol.Conflict(
      "database schema version \{version} is newer than supported version \{SCHEMA_VERSION}; upgrade gilir or point it at another database file",
    )
  }
  if version != 0L {
    raise @protocol.Conflict(
      "database schema version \{version} is not supported; delete the database file and restart to recreate it",
    )
  }
  let objects = self.query_int(
    "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'", "schema inspection",
  )
  if objects == 0L {
    return Fresh
  }
  if self.is_port_database() {
    Adopt
  } else {
    raise @protocol.Conflict(
      "database file \{self.path} is not empty and carries no gilir schema version; delete the database file and restart to recreate it",
    )
  }
}

///|
/// Read the schema marker. A file SQLite cannot read as a database at all is
/// refused with an actionable message instead of a bare prepare failure.
fn Store::schema_version(self : Store) -> Int64 raise AppError {
  let stmt = self.conn.prepare("PRAGMA user_version") catch {
    error => raise unreadable_database(self.path, error)
  }
  let version = try {
    let _ = stmt.step()
    let column : Int64 = stmt.column(index=0)
    Some(column)
  } catch {
    error => {
      Store::finalize(stmt)
      raise unreadable_database(self.path, error)
    }
  }
  Store::finalize(stmt)
  match version {
    Some(value) => value
    None => raise @protocol.Internal("sqlite: schema version read failed")
  }
}

///|
fn unreadable_database(path : String, error : Error) -> AppError {
  let not_a_database = match error {
    @sqlite3.SqliteError(code=@sqlite3.ErrorCode::NotADb, ..) => true
    @sqlite3.SqliteError(msg~, ..) => msg.contains("not a database")
    _ => false
  }
  if not_a_database {
    @protocol.Conflict(
      "database file \{path} is not a SQLite database; move or remove it before starting Gilir",
    )
  } else {
    @protocol.Internal("sqlite: cannot read database \{path}")
  }
}

///|
/// Whether the file carries the tables a port database must have. A stamped
/// version only says which schema the file *claims*; this is what proves it.
fn Store::is_port_database(self : Store) -> Bool raise AppError {
  for table in schema_tables {
    let stmt = self.prepare(
      "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
    )
    bind_text(stmt, 1, table)
    let count = step_int(stmt, "schema inspection")
    if count == 0L {
      return false
    }
  }
  let ids = self.query_int(
    "SELECT count(*) FROM store_meta WHERE key = 'database_id' AND length(trim(value)) > 0",
    "schema inspection",
  )
  if ids == 0L {
    return false
  }
  let aligned = self.query_int(
    "SELECT (SELECT coalesce(max(id), 0) FROM events) <= (SELECT coalesce(max(id), 0) FROM activity)",
    "schema inspection",
  )
  aligned == 1L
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
/// Create the schema, seed queue settings and the database id, and stamp the
/// version, all in one transaction.
fn Store::create_schema(self : Store) -> Unit raise AppError {
  let database_id = random_hex(16)
  self.with_tx(fn() raise AppError {
    for statement in schema_ddl {
      self.exec(statement)
    }
    let now = Store::now()
    let settings = self.prepare(
      "INSERT INTO queue_settings (id, paused, max_concurrency, updated_at) VALUES (1, 0, 1, ?)",
    )
    bind_int(settings, 1, now)
    step_write(settings, "queue settings seed")
    let meta = self.prepare(
      "INSERT INTO store_meta (key, value) VALUES ('database_id', ?)",
    )
    bind_text(meta, 1, database_id)
    step_write(meta, "database id record")
    self.exec("PRAGMA user_version = \{SCHEMA_VERSION}")
  })
}

///|
/// Rebuild an unversioned port database onto the current definitions, keeping
/// every row, id and AUTOINCREMENT high-water mark, then stamp the version.
///
/// `CREATE TABLE IF NOT EXISTS` cannot add CHECKs to an existing table, so each
/// table is copied into a fresh definition (SQLite's documented table rebuild).
/// Foreign keys are off for the copy and verified with `foreign_key_check`
/// before commit; any failure rolls the whole adoption back.
fn Store::adopt_schema(self : Store) -> Unit raise AppError {
  self.exec("PRAGMA foreign_keys=OFF")
  defer (self.exec("PRAGMA foreign_keys=ON") catch { _ => () })
  self.with_tx(fn() raise AppError {
    let sequences : Array[(String, Int64)] = []
    let read = self.prepare("SELECT name, seq FROM sqlite_sequence")
    let failed = try {
      while read.step() {
        sequences.push((column_text(read, 0), column_int64(read, 1)))
      }
      false
    } catch {
      _ => true
    }
    Store::finalize(read)
    if failed {
      raise @protocol.Internal("sqlite: sequence read failed")
    }
    for entry in table_definitions {
      let (name, body) = entry
      let columns = self.table_columns(name).join(", ")
      let staging = "gilir_rebuild_" + name
      self.exec("CREATE TABLE \{staging} \{body}")
      self.exec(
        "INSERT INTO \{staging} (\{columns}) SELECT \{columns} FROM \{name}",
      )
      self.exec("DROP TABLE \{name}")
      self.exec("ALTER TABLE \{staging} RENAME TO \{name}")
    }
    for entry in sequences {
      let (name, seq) = entry
      let update = self.prepare(
        "UPDATE sqlite_sequence SET seq = max(seq, ?) WHERE name = ?",
      )
      bind_int(update, 1, seq)
      bind_text(update, 2, name)
      step_write(update, "sequence restore")
      if self.changes() == 0L {
        let insert = self.prepare(
          "INSERT INTO sqlite_sequence (name, seq) SELECT ?, ? WHERE EXISTS (SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?)",
        )
        bind_text(insert, 1, name)
        bind_int(insert, 2, seq)
        bind_text(insert, 3, name)
        step_write(insert, "sequence restore")
      }
    }
    for statement in schema_objects {
      self.exec(statement)
    }
    let check = self.prepare("PRAGMA foreign_key_check")
    let dangling = check.step() catch {
      _ => {
        Store::finalize(check)
        raise @protocol.Internal("sqlite: foreign key check failed")
      }
    }
    Store::finalize(check)
    if dangling {
      raise @protocol.Conflict(
        "database \{self.path} has dangling references and cannot be adopted; delete the database file and restart to recreate it",
      )
    }
    let now = Store::now()
    let normalize = self.prepare(
      "UPDATE queue_settings SET updated_at = ? WHERE updated_at <= 0",
    )
    bind_int(normalize, 1, now)
    step_write(normalize, "queue settings normalize")
    let seed = self.prepare(
      "INSERT OR IGNORE INTO queue_settings (id, paused, max_concurrency, updated_at) VALUES (1, 0, 1, ?)",
    )
    bind_int(seed, 1, now)
    step_write(seed, "queue settings seed")
    self.exec("PRAGMA user_version = \{SCHEMA_VERSION}")
  }) catch {
    @protocol.Invalid(message) | @protocol.Conflict(message) =>
      raise @protocol.Conflict(
        "database \{self.path} cannot be adopted (\{message}); delete the database file and restart to recreate it",
      )
    error => raise error
  }
}

///|
fn Store::table_columns(
  self : Store,
  table : String,
) -> Array[String] raise AppError {
  let stmt = self.prepare("SELECT name FROM pragma_table_info(?) ORDER BY cid")
  bind_text(stmt, 1, table)
  let columns : Array[String] = []
  let failed = try {
    while stmt.step() {
      columns.push("\"" + column_text(stmt, 0) + "\"")
    }
    false
  } catch {
    _ => true
  }
  Store::finalize(stmt)
  if failed || columns.length() == 0 {
    raise @protocol.Internal("sqlite: cannot read the columns of \{table}")
  }
  columns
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
/// `n_bytes` of platform entropy as lowercase hex. Identifiers built from it
/// cannot collide across processes, restarts or databases.
fn random_hex(n_bytes : Int32) -> String raise AppError {
  let bytes = match @env.rand(n_bytes) {
    Some(bytes) if bytes.length() == n_bytes => bytes
    _ => raise @protocol.Internal("cannot generate a random identifier")
  }
  let digits = "0123456789abcdef"
  let builder = StringBuilder()
  for byte in bytes {
    let value = byte.to_int()
    builder.write_char(digits.get_char(value >> 4).unwrap())
    builder.write_char(digits.get_char(value & 15).unwrap())
  }
  builder.to_string()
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
/// Run one statement. A constraint violation is classified like any other
/// write (`map_constraint_error`).
pub fn Store::exec(self : Store, sql : String) -> Unit raise AppError {
  step_write(self.prepare(sql), "statement")
}

///|
fn Store::changes(self : Store) -> Int64 raise AppError {
  self.conn.changes() catch {
    _ => raise @protocol.Internal("sqlite: change count failed")
  }
}

///|
/// Step a statement that yields one integer and finalize it.
fn step_int(stmt : @sqlite3.Statement, what : String) -> Int64 raise AppError {
  let value = try {
    if stmt.step() {
      let column : Int64 = stmt.column(index=0)
      Some(column)
    } else {
      None
    }
  } catch {
    _ => None
  }
  Store::finalize(stmt)
  match value {
    Some(number) => number
    None => raise @protocol.Internal("sqlite: \{what} failed")
  }
}

///|
fn Store::query_int(
  self : Store,
  sql : String,
  what : String,
) -> Int64 raise AppError {
  step_int(self.prepare(sql), what)
}

///|
fn Store::last_insert_id(self : Store) -> Int64 raise AppError {
  self.query_int("SELECT last_insert_rowid()", "last_insert_rowid")
}

///|
/// How a failed write is reported. SQLite's constraint result codes decide it:
/// a duplicate key is a conflict with existing state; a foreign-key, CHECK,
/// NOT NULL or type violation means the request carried an invalid value.
priv enum ConstraintKind {
  Duplicate
  Violation
  Other
}

///|
fn constraint_kind(error : Error) -> (ConstraintKind, String)? {
  match error {
    @sqlite3.SqliteError(code=@sqlite3.ErrorCode::Constraint, extended~, msg~) =>
      Some((classify_constraint(extended, msg), msg))
    _ => None
  }
}

///|
fn classify_constraint(
  extended : @sqlite3.ExtendedCode?,
  msg : String,
) -> ConstraintKind {
  match extended {
    Some(ConstraintUnique | ConstraintPrimaryKey | ConstraintRowId) => Duplicate
    Some(
      ConstraintForeignKey
      | ConstraintCheck
      | ConstraintNotNull
      | ConstraintDatatype,
    ) => Violation
    Some(_) => Other
    // The synchronous step API reports primary result codes only, so SQLite's
    // fixed message prefixes classify the violation.
    None =>
      if msg.has_prefix("UNIQUE constraint failed") ||
        msg.has_prefix("PRIMARY KEY constraint failed") {
        Duplicate
      } else if msg.has_prefix("FOREIGN KEY constraint failed") ||
        msg.has_prefix("CHECK constraint failed") ||
        msg.has_prefix("NOT NULL constraint failed") ||
        msg.has_prefix("cannot store") {
        Violation
      } else {
        Other
      }
  }
}

///|
pub fn is_constraint_error(error : Error) -> Bool {
  constraint_kind(error) is Some(_)
}

///|
/// Map a failed write to an `AppError`. Duplicates become `Conflict` (with
/// `duplicate` as the message when given), value violations `Invalid`, other
/// constraint failures (such as an append-only trigger) `Conflict`, and any
/// non-constraint failure `Internal`.
fn map_constraint_error(
  error : Error,
  what : String,
  duplicate? : String,
) -> AppError {
  match constraint_kind(error) {
    Some((Duplicate, message)) =>
      @protocol.Conflict(duplicate.unwrap_or("\{what} rejected: \{message}"))
    Some((Violation, message)) =>
      @protocol.Invalid("\{what} rejected: \{message}")
    Some((Other, message)) => @protocol.Conflict("\{what} rejected: \{message}")
    None => @protocol.Internal("sqlite: \{what} failed")
  }
}

///|
/// Step a write statement to completion, finalize it, and map a failure.
fn step_write(
  stmt : @sqlite3.Statement,
  what : String,
  duplicate? : String,
) -> Unit raise AppError {
  let failure = try {
    let _ = stmt.step()
    None
  } catch {
    error => Some(map_constraint_error(error, what, duplicate?))
  }
  Store::finalize(stmt)
  match failure {
    Some(error) => raise error
    None => ()
  }
}

///|
/// Step a delete guarded by `ON DELETE RESTRICT`: any constraint failure means
/// the row is still referenced and is reported with `message`.
fn step_restricted_delete(
  stmt : @sqlite3.Statement,
  what : String,
  message : String,
) -> Unit raise AppError {
  let failure = try {
    let _ = stmt.step()
    None
  } catch {
    error =>
      Some(
        if is_constraint_error(error) {
          @protocol.Conflict(message)
        } else {
          @protocol.Internal("sqlite: \{what} failed")
        },
      )
  }
  Store::finalize(stmt)
  match failure {
    Some(error) => raise error
    None => ()
  }
}

///|
fn Store::with_tx(
  self : Store,
  f : () -> Unit raise AppError,
) -> Unit raise AppError {
  self.exec("BEGIN IMMEDIATE")
  self.tx_activity = false
  {
    errdefer {
      self.tx_activity = false
      self.exec("ROLLBACK") catch {
        _ => ()
      }
    }
    f()
    self.exec("COMMIT")
  }
  if self.tx_activity {
    self.tx_activity = false
    self.activity_revision = self.activity_revision + 1L
    self.activity_changed.broadcast()
  }
}

///|
/// The number of committed transactions that appended activity since this
/// store was opened. It only grows.
pub fn Store::activity_revision(self : Store) -> Int64 {
  self.activity_revision
}

///|
/// Wait until the activity revision differs from `revision` or `timeout_ms`
/// elapses, and return the current revision. Returns at once when `revision`
/// is already stale, so a listener that reads the revision before reading the
/// feed never misses a commit.
pub async fn Store::wait_for_activity(
  self : Store,
  revision : Int64,
  timeout_ms : Int32,
) -> Int64 {
  if self.activity_revision != revision {
    return self.activity_revision
  }
  let _ = @async.with_timeout_opt(timeout_ms, async fn() {
    while self.activity_revision == revision {
      self.activity_changed.wait()
    }
  })
  self.activity_revision
}

///|
pub fn Store::database_id(self : Store) -> String raise AppError {
  let stmt = self.prepare(
    "SELECT value FROM store_meta WHERE key = 'database_id'",
  )
  let text = try {
    if stmt.step() {
      let column : String = stmt.column(index=0)
      Some(column)
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: database id read failed")
    }
  }
  Store::finalize(stmt)
  match text {
    Some(value) => value
    None => raise @protocol.NotFound("database id")
  }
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
fn corrupt_timestamp(
  stmt : @sqlite3.Statement,
  index : Int32,
  value : @sqlite3.Value,
) -> AppError {
  let column = stmt.column_name(index~) catch { _ => "column \{index}" }
  let shown = match value {
    @sqlite3.Value::Integer(number) => number.to_string()
    @sqlite3.Value::Real(number) => number.to_string()
    @sqlite3.Value::Text(text) => "'" + text + "'"
    @sqlite3.Value::Blob(_) => "a blob"
    @sqlite3.Value::Null => "NULL"
  }
  @protocol.Internal(
    "database contains corrupt timestamp \{shown} in \{column}",
  )
}

///|
/// A required epoch-millisecond timestamp. Anything but a positive integer is
/// corruption and is rejected rather than returned.
pub fn column_timestamp(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Int64 raise AppError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
  match value {
    @sqlite3.Value::Integer(number) if number > 0L => number
    _ => raise corrupt_timestamp(stmt, index, value)
  }
}

///|
/// An optional timestamp: `NULL` is absent; any other non-positive or
/// non-integer value is corruption.
pub fn column_opt_timestamp(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Int64? raise AppError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
  match value {
    @sqlite3.Value::Null => None
    @sqlite3.Value::Integer(number) if number > 0L => Some(number)
    _ => raise corrupt_timestamp(stmt, index, value)
  }
}

///|
pub fn column_status(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> TaskStatus raise AppError {
  let text = column_text(stmt, index)
  match TaskStatus::parse(text) {
    Some(status) => status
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
/// Append one immutable activity row and its SSE event in the caller's
/// transaction. The event reuses the activity id, so the two feeds cannot gap
/// or drift. Returns the new activity id.
///
/// The store builds every row itself, so any failure here, including a
/// constraint, is an internal error and rolls the caller's transaction back.
pub fn Store::append_event(
  self : Store,
  actor : String,
  event : DomainEvent,
  task_id : TaskId?,
  project_id : Int64?,
  timestamp : Int64,
) -> Int64 raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let timestamp = if timestamp > 0L { timestamp } else { Store::now() }
  let kind = event.kind()
  let payload = event.data_json()
  let activity = self.prepare(
    "INSERT INTO activity (type, actor, task_id, project_id, timestamp, data) VALUES (?, ?, ?, ?, ?, ?)",
  )
  bind_text(activity, 1, kind)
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
  bind_text(activity, 6, payload.stringify())
  let _ = activity.step() catch {
    _ => {
      Store::finalize(activity)
      raise @protocol.Internal("sqlite: activity append failed")
    }
  }
  Store::finalize(activity)
  let activity_id = self.last_insert_id()
  let envelope = @json.Json::object({
    "id": @json.Json::number(activity_id.to_double()),
    "timestamp": @json.Json::number(timestamp.to_double()),
    "actor": @json.Json::string(actor),
    "type": @json.Json::string(kind),
    "data": payload,
  }).stringify()
  let events = self.prepare(
    "INSERT INTO events (id, timestamp, actor, type, data) VALUES (?, ?, ?, ?, ?)",
  )
  bind_int(events, 1, activity_id)
  bind_int(events, 2, timestamp)
  bind_text(events, 3, actor)
  bind_text(events, 4, kind)
  bind_text(events, 5, envelope)
  let _ = events.step() catch {
    _ => {
      Store::finalize(events)
      raise @protocol.Internal("sqlite: event append failed")
    }
  }
  Store::finalize(events)
  self.tx_activity = true
  activity_id
}

///|
/// The newest activity id, or 0 when there is none. A new hook starts here so
/// it does not replay history; it is also the newest SSE event id.
pub fn Store::latest_activity_id(self : Store) -> Int64 raise AppError {
  self.query_int(
    "SELECT coalesce(max(id), 0) FROM activity", "latest activity id",
  )
}

///|
/// Page size used when a caller asks for a non-positive limit.
pub let default_activity_limit : Int32 = 100

///|
/// Largest page a feed read returns.
pub let max_activity_limit : Int32 = 1000

///|
fn page_bounds(after : Int64, limit : Int32) -> Int64 raise AppError {
  if after < 0L {
    raise @protocol.Invalid("activity cursor must not be negative")
  }
  if limit <= 0 {
    default_activity_limit.to_int64()
  } else if limit > max_activity_limit {
    max_activity_limit.to_int64()
  } else {
    limit.to_int64()
  }
}

///|
/// SSE envelopes with ids strictly after `after`, oldest first. The id is part
/// of each stored envelope so replay can set `Last-Event-ID`. Paging follows
/// `activity_after`.
pub fn Store::event_envelopes(
  self : Store,
  after : Int64,
  limit : Int32,
) -> Array[@json.Json] raise AppError {
  let limit = page_bounds(after, limit)
  let stmt = self.prepare(
    "SELECT id, timestamp, actor, type, data FROM events WHERE id > ? ORDER BY id LIMIT ?",
  )
  bind_int(stmt, 1, after)
  bind_int(stmt, 2, limit)
  let items : Array[@json.Json] = []
  let failure = try {
    while stmt.step() {
      let id = column_int64(stmt, 0)
      let timestamp = column_timestamp(stmt, 1)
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
    @protocol.Internal(message) => Some(message)
    _ => Some("sqlite: event read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
fn activity_from_row(stmt : @sqlite3.Statement) -> Activity raise AppError {
  let data_text = column_text(stmt, 6)
  let task_id = match column_opt_int64(stmt, 3) {
    Some(seq) => @domain.TaskId::new(seq.to_int())
    None => None
  }
  {
    id: column_int64(stmt, 0),
    kind: column_text(stmt, 1),
    actor: column_text(stmt, 2),
    task_id,
    project_id: column_opt_int64(stmt, 4),
    timestamp: column_timestamp(stmt, 5),
    data: @json.parse(data_text) catch {
      _ => @json.null
    },
  }
}

///|
/// Activity rows with ids strictly after `after`, oldest first. A
/// non-positive `limit` reads `default_activity_limit` rows; larger requests
/// are capped at `max_activity_limit`. A negative cursor is invalid.
pub fn Store::activity_after(
  self : Store,
  after : Int64,
  limit : Int32,
) -> Array[Activity] raise AppError {
  let limit = page_bounds(after, limit)
  self.read_activity(
    "SELECT id, type, actor, task_id, project_id, timestamp, data FROM activity WHERE id > ? ORDER BY id LIMIT ?",
    after,
    Some(limit),
  )
}

///|
fn Store::read_activity(
  self : Store,
  sql : String,
  key : Int64,
  limit : Int64?,
) -> Array[Activity] raise AppError {
  let stmt = self.prepare(sql)
  bind_int(stmt, 1, key)
  match limit {
    Some(value) => bind_int(stmt, 2, value)
    None => ()
  }
  let items : Array[Activity] = []
  let failure = try {
    while stmt.step() {
      items.push(activity_from_row(stmt))
    }
    None
  } catch {
    @protocol.Internal(message) => Some(message)
    _ => Some("sqlite: activity read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
fn normalize_hook(hook : String) -> String raise AppError {
  let hook = hook.trim().to_owned()
  if hook.length() == 0 {
    raise @protocol.Invalid("hook name is required")
  }
  hook
}

///|
/// A hook's durable cursor. `initialized` is false when the hook never saved
/// one, so a new hook can start at `latest_activity_id` instead of replaying.
pub fn Store::hook_cursor(
  self : Store,
  hook : String,
) -> (Int64, Bool) raise AppError {
  let hook = normalize_hook(hook)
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
/// Persist a hook cursor. Cursors only move forward: a lower or equal value is
/// ignored, so a stale or duplicated delivery cannot rewind a hook. A negative
/// cursor or one beyond the latest activity id is invalid; zero is accepted.
/// Cursor state is operational metadata and appends no activity.
pub fn Store::save_hook_cursor(
  self : Store,
  hook : String,
  cursor : Int64,
) -> Unit raise AppError {
  let hook = normalize_hook(hook)
  if cursor < 0L {
    raise @protocol.Invalid("hook cursor must not be negative")
  }
  self.with_tx(fn() raise AppError {
    let latest = self.latest_activity_id()
    if cursor > latest {
      raise @protocol.Invalid(
        "hook cursor \{cursor} exceeds latest activity ID \{latest}",
      )
    }
    let stmt = self.prepare(
      "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES (?, ?, ?) ON CONFLICT(hook) DO UPDATE SET last_id = excluded.last_id, updated_at = excluded.updated_at WHERE excluded.last_id > hook_cursors.last_id",
    )
    bind_text(stmt, 1, hook)
    bind_int(stmt, 2, cursor)
    bind_int(stmt, 3, Store::now())
    step_write(stmt, "hook cursor write")
  })
}

///|
pub fn Store::queue_settings(self : Store) -> QueueSettings raise AppError {
  let stmt = self.prepare(
    "SELECT paused, max_concurrency, updated_at FROM queue_settings WHERE id = 1",
  )
  let result : Result[QueueSettings?, AppError] = try {
    if stmt.step() {
      Ok(
        Some({
          paused: column_int64(stmt, 0) != 0L,
          max_concurrency: column_int64(stmt, 1).to_int(),
          updated_at: column_timestamp(stmt, 2),
        }),
      )
    } else {
      Ok(None)
    }
  } catch {
    @protocol.Internal(message) => Err(@protocol.Internal(message))
    _ => Err(@protocol.Internal("sqlite: queue settings read failed"))
  }
  Store::finalize(stmt)
  match result {
    Ok(Some(settings)) => settings
    Ok(None) => raise @protocol.NotFound("queue settings")
    Err(error) => raise error
  }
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
    step_write(stmt, "queue settings update")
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
/// The message for a failed read: a store-raised `Internal` (such as a
/// corrupt timestamp) keeps its own message; anything else gets `fallback`.
fn read_failure(error : Error, fallback : String) -> String {
  match error {
    @protocol.Internal(message) => message
    _ => fallback
  }
}
