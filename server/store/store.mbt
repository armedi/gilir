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
  type TaskListPage,
  type TaskListQuery,
  type TaskDetail,
  type StatusFilter,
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
/// `SCHEMA_VERSION` that carries every port table and a `database_id`, or an
/// earlier unversioned port database with the first release's tables. Anything
/// else is refused before any write; the journal mode is switched to WAL only
/// after the file is accepted, so a refusal leaves it byte-identical. (SQLite
/// itself may replay a hot journal left by a crashed writer on first read,
/// exactly as main does; that is recovery, not a write of ours.) An adopted
/// database is rebuilt in place onto the current constraints and its event-only
/// comments are materialized once. Reopening an adopted database does no work
/// at all.
pub struct Store {
  conn : @sqlite3.Connection
  path : String
  mut in_tx : Bool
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
    in_tx: false,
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
      Fresh => {
        store.create_schema()
        // Switching the journal mode rewrites the header, so it happens only
        // after the file is known to be ours and the creation committed.
        store.enable_wal()
      }
      Adopt => {
        store.adopt_schema()
        store.enable_wal()
      }
      Current => store.enable_wal()
    }
  }
  store
}

///|
/// Switch the file to WAL. Only called for a database that passed the schema
/// checks; keeps a refused file byte-identical.
fn Store::enable_wal(self : Store) -> Unit raise AppError {
  self.exec(journal_pragma)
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
  // `name GLOB 'sqlite_*'`, not `NOT LIKE 'sqlite_%'`: `_` is a LIKE wildcard,
  // so `NOT LIKE` would call a file whose only table is `sqliteNotes` empty and
  // stamp our schema onto it.
  let objects = self.query_int(
    "SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'", "schema inspection",
  )
  if objects == 0L {
    return Fresh
  }
  if self.is_adoptable_port_database() {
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
/// Whether the file is a *current* port database: every port table exists with
/// exactly this release's definition, and a `database_id` is recorded. Table
/// names alone are not enough: a file stamped with the right version but the
/// old definitions (no CHECKs) would otherwise pass as current and never be
/// rebuilt.
fn Store::is_port_database(self : Store) -> Bool raise AppError {
  for table in schema_tables {
    let body = match table_definition(table) {
      Some(body) => body
      None => return false
    }
    let stmt = self.prepare(
      "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
    )
    bind_text(stmt, 1, table)
    let stored : String? = try {
      if stmt.step() {
        Some(column_text(stmt, 0))
      } else {
        None
      }
    } catch {
      _ => {
        Store::finalize(stmt)
        return false
      }
    }
    Store::finalize(stmt)
    match stored {
      Some(sql) if sql.contains(body) => ()
      _ => return false
    }
  }
  self.has_database_id()
}

///|
/// An unversioned file is adopted when it carries either the current tables or
/// the first release's tables (which lack `comments`), records an identity, and
/// its two feeds pair up row for row. Anything else is a foreign file.
fn Store::is_adoptable_port_database(self : Store) -> Bool raise AppError {
  if !self.has_tables(schema_tables) && !self.has_tables(legacy_schema_tables) {
    return false
  }
  if !self.has_database_id() {
    return false
  }
  // Every port mutation wrote both feeds together, so each event pairs with
  // one activity row of the same type. The first release also wrote
  // `comment.purpose` markers to `activity` alone and let both feeds allocate
  // their own ids, so an event's id is its activity row's id less the markers
  // before it (with no markers, the ids are equal). A database whose feeds
  // disagree otherwise cannot be one of ours, and adopting it would silently
  // change what a stored hook cursor means.
  let mismatched = self.query_int(
    "WITH paired AS (\{legacy_event_pairing}) SELECT (SELECT count(*) FROM (SELECT event_id, type FROM paired EXCEPT SELECT id, type FROM events)) + (SELECT count(*) FROM (SELECT id, type FROM events EXCEPT SELECT event_id, type FROM paired))",
    "schema inspection",
  )
  mismatched == 0L
}

///|
/// Each non-marker activity row with the id its paired `events` row carries
/// in an unadopted database: `(activity_id, event_id, type)`.
let legacy_event_pairing : String = "SELECT id AS activity_id, id - markers AS event_id, type FROM (SELECT id, type, sum(type = 'comment.purpose') OVER (ORDER BY id) AS markers FROM activity) WHERE type <> 'comment.purpose'"

///|
fn Store::has_database_id(self : Store) -> Bool raise AppError {
  let ids = self.query_int(
    "SELECT count(*) FROM store_meta WHERE key = 'database_id' AND length(trim(value)) > 0",
    "schema inspection",
  )
  ids > 0L
}

///|
fn Store::has_tables(self : Store, tables : Array[String]) -> Bool raise AppError {
  for table in tables {
    let stmt = self.prepare(
      "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
    )
    bind_text(stmt, 1, table)
    let count = step_int(stmt, "schema inspection")
    if count == 0L {
      return false
    }
  }
  true
}

///|
/// Trim leading and trailing Unicode white space, like Go's `strings.TrimSpace`
/// which main uses before validating an identifier. SQLite's `trim` in the
/// CHECKs strips plain spaces only, so values are normalized here before they
/// reach SQL.
///
/// `length()` and `get_char` work in UTF-16 code units, so a string ending in a
/// supplementary character ends on a low surrogate that `get_char` cannot
/// decode. `is_space_at` treats an undecodable unit as non-space and walks off
/// it, which keeps a valid Unicode name from aborting the process.
pub fn trim_unicode_space(text : String) -> String {
  let is_space_at = fn(index : Int32) -> Bool {
    match text.get_char(index) {
      Some(ch) => ch.is_whitespace()
      None => false
    }
  }
  let mut start = 0
  let mut end = text.length()
  while start < end && is_space_at(start) {
    start = start + 1
  }
  while end > start && is_space_at(end - 1) {
    end = end - 1
  }
  text[start:end].to_owned()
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
    // The file was inspected before this transaction; if another writer got
    // there first, refuse instead of stamping over its schema.
    if self.schema_version() != 0L ||
      self.query_int(
        "SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'",
        "schema inspection",
      ) != 0L {
      raise @protocol.Conflict(
        "database \{self.path} changed while it was being initialized; retry",
      )
    }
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
/// A table the release did not have (such as `comments`) is created empty and
/// then backfilled once from the event log. Foreign keys are off for the copy
/// and verified with `foreign_key_check` before commit; any failure rolls the
/// whole adoption back, and the journal mode is switched only after adoption
/// succeeds, so a failed adoption leaves the file's stored bytes alone.
fn Store::adopt_schema(self : Store) -> Unit raise AppError {
  self.exec("PRAGMA foreign_keys=OFF")
  let mut foreign_keys_off = true
  defer {
    if foreign_keys_off {
      self.exec("PRAGMA foreign_keys=ON") catch {
        _ => ()
      }
    }
  }
  self.with_tx(fn() raise AppError {
    // The file was inspected before this transaction; re-check under the
    // write lock so it cannot have been adopted or stamped by another writer
    // in between.
    if self.schema_version() != 0L ||
      !self.is_adoptable_port_database() {
      raise @protocol.Conflict(
        "database \{self.path} changed while it was being opened; retry",
      )
    }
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
      if self.has_tables([name]) {
        let columns = self.table_columns(name).join(", ")
        let staging = "gilir_rebuild_" + name
        self.exec("CREATE TABLE \{staging} \{body}")
        self.exec(
          "INSERT INTO \{staging} (\{columns}) SELECT \{columns} FROM \{name}",
        )
        self.exec("DROP TABLE \{name}")
        self.exec("ALTER TABLE \{staging} RENAME TO \{name}")
      } else {
        // A table this release did not have yet; create it empty.
        self.exec(create_table_sql(name))
      }
    }
    // Before the append-only triggers return: fold the first release's
    // activity-only purpose markers away so both feeds share ids again.
    let purposes = self.fold_legacy_purpose_markers()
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
    // A stored cursor past the feed means "everything so far delivered"; clamp
    // it to the latest activity id so new events still arrive instead of being
    // suppressed until the feed catches up.
    let clamp = self.prepare(
      "UPDATE hook_cursors SET last_id = (SELECT coalesce(max(id), 0) FROM activity) WHERE last_id > (SELECT coalesce(max(id), 0) FROM activity)",
    )
    step_write(clamp, "hook cursor clamp")
    // Comments that only exist in the event log get their row once, here.
    // Reopening never repeats it: the version stamp makes the next open
    // `Current`. The first release kept edits and removals in the event log
    // too, so they are replayed onto the rows recovered here, and only those:
    // a row the old `comments` table already held is its final state.
    let recovered : Map[Int64, Int64] = Map([])
    let events = self.prepare(
      "SELECT id, timestamp, actor, data FROM events WHERE type = 'task.commented' ORDER BY id",
    )
    let rows : Array[(Int64, Int64, String, String)] = []
    let read_events = try {
      while events.step() {
        rows.push(
          (
            column_int64(events, 0),
            column_timestamp(events, 1),
            column_text(events, 3),
            column_text(events, 2),
          ),
        )
      }
      false
    } catch {
      _ => true
    }
    Store::finalize(events)
    if read_events {
      raise @protocol.Internal("sqlite: comment recovery read failed")
    }
    for row in rows {
      let (_event_id, timestamp, data_text, event_actor) = row
      let comment = legacy_comment_payload(data_text)
      let comment = match comment {
        Some(value) => value
        None => continue
      }
      let comment_id = match legacy_field(comment, "id") {
        Some(@json.Json::Number(number, ..)) => number.to_int64()
        _ => continue
      }
      let task_seq = match legacy_task_seq(comment) {
        Some(seq) => seq
        None => continue
      }
      // One statement per row: a stepped statement is exhausted and cannot be
      // re-bound.
      let insert = self.prepare(
        "INSERT OR IGNORE INTO comments (id, task_id, actor, message, purpose, created_at) SELECT ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM tasks WHERE seq = ?)",
      )
      bind_int(insert, 1, comment_id)
      bind_int(insert, 2, task_seq)
      bind_text(
        insert, 3, legacy_text(comment, "actor").unwrap_or(event_actor),
      )
      bind_text(insert, 4, legacy_text(comment, "message").unwrap_or(""))
      bind_text(insert, 5, purposes.get(comment_id).unwrap_or("comment"))
      bind_int(
        insert, 6, legacy_number(comment, "created_at").unwrap_or(timestamp),
      )
      bind_int(insert, 7, task_seq)
      step_write(insert, "comment recovery")
      if self.changes() > 0L {
        recovered[comment_id] = task_seq
      }
    }
    if recovered.length() > 0 {
      self.replay_legacy_comment_changes(recovered)
    }
    self.exec("PRAGMA user_version = \{SCHEMA_VERSION}")
  }) catch {
    @protocol.Invalid(message) | @protocol.Conflict(message) =>
      raise @protocol.Conflict(
        "database \{self.path} cannot be adopted (\{message}); delete the database file and restart to recreate it",
      )
    error => raise error
  }
  // Turning enforcement back on must be observed, not assumed.
  self.exec("PRAGMA foreign_keys=ON")
  foreign_keys_off = false
  if self.query_int("PRAGMA foreign_keys", "foreign key check") != 1L {
    raise @protocol.Internal(
      "foreign key enforcement could not be re-enabled for \{self.path}",
    )
  }
}

///|
/// The first release wrote a `comment.purpose` row to `activity` alone after a
/// review or unblock comment, while both feeds allocated their own ids. Pair
/// every event with its activity row again (`legacy_event_pairing`), drop the
/// markers, and return the purpose each recorded, by comment id. A database
/// without markers is left as it is. Runs inside adoption, on the rebuilt
/// tables, before the append-only triggers exist.
fn Store::fold_legacy_purpose_markers(
  self : Store,
) -> Map[Int64, String] raise AppError {
  let purposes : Map[Int64, String] = Map([])
  let read = self.prepare(
    "SELECT data FROM activity WHERE type = 'comment.purpose' ORDER BY id",
  )
  let markers : Array[String] = []
  let failed = try {
    while read.step() {
      markers.push(column_text(read, 0))
    }
    false
  } catch {
    _ => true
  }
  Store::finalize(read)
  if failed {
    raise @protocol.Internal("sqlite: comment purpose read failed")
  }
  if markers.is_empty() {
    return purposes
  }
  for text in markers {
    let data = @json.parse(text) catch { _ => continue }
    match (legacy_number(data, "comment_id"), legacy_text(data, "purpose")) {
      (Some(id), Some(purpose)) if purpose == "review_comment" ||
        purpose == "unblock" => purposes[id] = purpose
      _ => ()
    }
  }
  // Event ids are what clients saw: SSE resumes from them, and every release
  // after the first saved hook cursors in them. So the event ids stay and the
  // activity rows move onto them. The mapping is keyed so each lookup is one
  // probe. Activity ids only ever move down, so negate them first and no
  // renumbered id can collide with one not yet moved.
  self.exec(
    "CREATE TEMP TABLE gilir_activity_ids (activity_id INTEGER PRIMARY KEY, event_id INTEGER NOT NULL)",
  )
  self.exec(
    "INSERT INTO temp.gilir_activity_ids (activity_id, event_id) SELECT activity_id, event_id FROM (\{legacy_event_pairing})",
  )
  // A saved hook cursor is a bare id: the first release counted activity ids,
  // every later release event ids, and the file does not say which. Take the
  // reading that never skips: the last event whose activity row was at or
  // below the cursor. An activity-space cursor then resumes exactly, and an
  // event-space one may repeat a few events, under the same event ids, which a
  // consumer that deduplicates by id drops. A skipped event is never recovered.
  self.exec(
    "UPDATE hook_cursors SET last_id = coalesce((SELECT max(event_id) FROM temp.gilir_activity_ids WHERE activity_id <= hook_cursors.last_id), 0)",
  )
  self.exec("DELETE FROM activity WHERE type = 'comment.purpose'")
  self.exec("UPDATE activity SET id = -id")
  self.exec(
    "UPDATE activity SET id = (SELECT event_id FROM temp.gilir_activity_ids WHERE activity_id = -activity.id)",
  )
  self.exec("DROP TABLE temp.gilir_activity_ids")
  purposes
}

///|
/// Apply the first release's event-only comment edits and removals, in event
/// order, to the comments recovered by adoption (`recovered` maps a comment id
/// to its task). An event naming another comment or task changes nothing.
fn Store::replay_legacy_comment_changes(
  self : Store,
  recovered : Map[Int64, Int64],
) -> Unit raise AppError {
  let read = self.prepare(
    "SELECT timestamp, type, data FROM events WHERE type IN ('task.comment_edited', 'task.comment_removed') ORDER BY id",
  )
  let rows : Array[(Int64, String, String)] = []
  let failed = try {
    while read.step() {
      rows.push(
        (column_timestamp(read, 0), column_text(read, 1), column_text(read, 2)),
      )
    }
    false
  } catch {
    _ => true
  }
  Store::finalize(read)
  if failed {
    raise @protocol.Internal("sqlite: comment change read failed")
  }
  for row in rows {
    let (timestamp, kind, data_text) = row
    let data = match legacy_event_data(data_text) {
      Some(value) => value
      None => continue
    }
    if kind == "task.comment_edited" {
      let comment = match legacy_field(data, "comment") {
        Some(value) => value
        None => continue
      }
      let (comment_id, task_seq) = match
        (legacy_number(comment, "id"), legacy_task_seq(comment)) {
        (Some(id), Some(seq)) => (id, seq)
        _ => continue
      }
      let message = match legacy_text(comment, "message") {
        Some(text) if trim_space(text).length() > 0 => text
        _ => continue
      }
      if recovered.get(comment_id) != Some(task_seq) {
        continue
      }
      let update = self.prepare(
        "UPDATE comments SET message = ?, edited_at = ? WHERE id = ? AND task_id = ? AND removed_at IS NULL",
      )
      bind_text(update, 1, message)
      bind_int(
        update, 2, legacy_number(comment, "edited_at").unwrap_or(timestamp),
      )
      bind_int(update, 3, comment_id)
      bind_int(update, 4, task_seq)
      step_write(update, "comment edit recovery")
    } else {
      let comment_id = match legacy_number(data, "comment_id") {
        Some(id) => id
        None => continue
      }
      let task_seq = match legacy_task_seq(data) {
        Some(seq) => seq
        None => continue
      }
      if recovered.get(comment_id) != Some(task_seq) {
        continue
      }
      let update = self.prepare(
        "UPDATE comments SET removed_at = ? WHERE id = ? AND task_id = ? AND removed_at IS NULL",
      )
      bind_int(update, 1, timestamp)
      bind_int(update, 2, comment_id)
      bind_int(update, 3, task_seq)
      step_write(update, "comment removal recovery")
    }
  }
}

///|
/// The payload of a stored `events` envelope, `{id, timestamp, actor, type,
/// data}`.
fn legacy_event_data(envelope_text : String) -> @json.Json? {
  let envelope = @json.parse(envelope_text) catch { _ => return None }
  legacy_field(envelope, "data")
}

///|
/// Extract the comment object from a stored `events` envelope. A comment
/// event's payload is `{"comment": {...}}`.
fn legacy_comment_payload(envelope_text : String) -> @json.Json? {
  match legacy_event_data(envelope_text) {
    Some(payload) => legacy_field(payload, "comment")
    None => None
  }
}

///|
fn legacy_field(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
fn legacy_text(value : @json.Json, name : String) -> String? {
  match legacy_field(value, name) {
    Some(@json.Json::String(text)) => Some(text)
    _ => None
  }
}

///|
fn legacy_number(value : @json.Json, name : String) -> Int64? {
  match legacy_field(value, name) {
    Some(@json.Json::Number(number, ..)) => Some(number.to_int64())
    _ => None
  }
}

///|
fn legacy_task_seq(comment : @json.Json) -> Int64? {
  match legacy_text(comment, "task_id") {
    Some(text) =>
      match @domain.TaskId::parse(text) {
        Some(id) => Some(id.value)
        None => None
      }
    None => None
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
/// are effectively unique across processes, restarts and databases; the callers
/// still treat the unique key as the guard.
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
/// a duplicate key is a conflict with existing state; a CHECK or NOT NULL
/// violation means the request carried an invalid value. Everything else
/// (a foreign key on a delete, an append-only trigger) depends on what the
/// caller was doing, so it is left to the call site.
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
/// SQLite's synchronous step API reports the primary code only, so the extended
/// code is often absent; SQLite's fixed message prefixes are the fallback. A
/// trigger's arbitrary `RAISE` text cannot be told apart from an engine
/// message, which is why "Other" exists instead of guessing.
fn classify_constraint(
  extended : @sqlite3.ExtendedCode?,
  msg : String,
) -> ConstraintKind {
  match extended {
    Some(ConstraintUnique | ConstraintPrimaryKey | ConstraintRowId) => Duplicate
    Some(ConstraintCheck | ConstraintNotNull | ConstraintDatatype) => Violation
    Some(ConstraintForeignKey) => Other
    Some(_) => Other
    None =>
      if msg.has_prefix("UNIQUE constraint failed") ||
        msg.has_prefix("PRIMARY KEY constraint failed") {
        Duplicate
      } else if msg.has_prefix("CHECK constraint failed") ||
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
/// constraint failures `Conflict`, and any non-constraint failure `Internal`.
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
  if self.in_tx {
    // A nested BEGIN would silently commit the outer transaction. Every store
    // call that writes already assumes it runs inside one.
    raise @protocol.Internal("sqlite: nested transaction")
  }
  self.exec("BEGIN IMMEDIATE")
  self.in_tx = true
  self.tx_activity = false
  {
    errdefer {
      self.tx_activity = false
      self.in_tx = false
      self.exec("ROLLBACK") catch {
        _ => ()
      }
    }
    f()
    self.exec("COMMIT")
    self.in_tx = false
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
fn corrupt_timestamp(
  stmt : @sqlite3.Statement,
  index : Int32,
  value : @sqlite3.Value,
) -> AppError {
  let column = column_name(stmt, index)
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
/// A required epoch-millisecond timestamp. Anything but a positive integer
/// within the representable range is corruption and is rejected rather than
/// returned.
pub fn column_timestamp(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Int64 raise AppError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
  match value {
    @sqlite3.Value::Integer(number) if valid_timestamp(number) => number
    _ => raise corrupt_timestamp(stmt, index, value)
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
/// An optional timestamp: `NULL` is absent; any other invalid timestamp is
/// corruption.
pub fn column_opt_timestamp(
  stmt : @sqlite3.Statement,
  index : Int32,
) -> Int64? raise AppError {
  let value : @sqlite3.Value = stmt.column(index~) catch {
    _ => raise @protocol.Internal("sqlite: column read failed")
  }
  match value {
    @sqlite3.Value::Null => None
    @sqlite3.Value::Integer(number) if valid_timestamp(number) => Some(number)
    _ => raise corrupt_timestamp(stmt, index, value)
  }
}

///|
/// The newest timestamp the display formatter can render: year 9999 in epoch
/// milliseconds. A larger value would overflow the civil-date arithmetic, so it
/// is corruption too, not a date far in the future.
pub let max_timestamp : Int64 = 253_402_300_799_999

///|
/// Zero is not a representable *recorded* time in this store: it is the value
/// older releases seeded `queue_settings.updated_at` with to mean "unset", and
/// every writer here passes either `Store::now()` or a caller's positive clock.
fn valid_timestamp(value : Int64) -> Bool {
  value > 0L && value <= max_timestamp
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
  if !self.in_tx {
    // Writing one feed without the other would open a gap, and an autocommit
    // activity row cannot be rolled back with its event.
    raise @protocol.Internal("sqlite: activity append outside a transaction")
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
      Some(id) => Some(id.value)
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
    "id": @domain.int64_json(activity_id),
    "timestamp": @domain.int64_json(timestamp),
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
          "id": @domain.int64_json(id),
          "timestamp": @domain.int64_json(timestamp),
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
    Some(seq) => @domain.TaskId::new(seq)
    None => None
  }
  // Main rejects a row whose payload is not JSON or not an object, and treats
  // JSON null as an empty object. Returning a silent `null` would hide
  // corruption from hooks and the dashboard.
  let data = @json.parse(data_text) catch {
    _ =>
      raise @protocol.Internal(
        "database contains corrupt activity data in \{column_name(stmt, 6)}",
      )
  }
  let data = match data {
    @json.Json::Object(_) => data
    @json.Json::Null => @json.Json::object({})
    _ =>
      raise @protocol.Internal(
        "database contains corrupt activity data in \{column_name(stmt, 6)}",
      )
  }
  {
    id: column_int64(stmt, 0),
    kind: column_text(stmt, 1),
    actor: column_text(stmt, 2),
    task_id,
    project_id: column_opt_int64(stmt, 4),
    timestamp: column_timestamp(stmt, 5),
    data,
  }
}

///|
fn column_name(stmt : @sqlite3.Statement, index : Int32) -> String {
  stmt.column_name(index~) catch { _ => "column \{index}" }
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
  // Unicode white space, not just SQLite's `trim` set, so a name that differs
  // from another only by a non-breaking space cannot share (or fork) a cursor.
  let hook = trim_unicode_space(hook)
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
      // Nothing changed: return the existing settings without rewriting
      // `updated_at` or appending a queue event, as main does.
      result = current
      return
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
