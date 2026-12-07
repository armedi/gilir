///|
/// Storage integrity: schema marker, adoption, ids, constraints, feeds,
/// paging, hook cursors and change notification.
fn error_of(f : () -> Unit raise @protocol.AppError) -> @protocol.AppError? {
  f() catch {
    error => return Some(error)
  }
  None
}

///|
fn message_of(error : @protocol.AppError?) -> String {
  match error {
    Some(@protocol.Invalid(message))
    | Some(@protocol.Conflict(message))
    | Some(@protocol.NotFound(message))
    | Some(@protocol.Internal(message)) => message
    None => "<no error>"
  }
}

///|
/// Run raw SQL on a plain connection, as another program would.
fn raw_exec(conn : @sqlite3.Connection, sql : String) -> Unit raise {
  let stmt = conn.prepare(sql)
  defer (stmt.finalize() catch { _ => () })
  let _ = stmt.step()
}

///|
fn raw_database(path : String, statements : Array[String]) -> Unit raise {
  let conn = @sqlite3.Connection::open(path)
  for statement in statements {
    raw_exec(conn, statement)
  }
  conn.close()
}

///|
fn is_lower_hex(text : String, length : Int32) -> Bool {
  text.length() == length &&
  text.iter().all(fn(c) { (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') })
}

///|
fn seeded_store(path : String) -> (Store, Repo) raise {
  let store = Store::open(path)
  let project = store.create_project("user", "Core")
  let repo = store.register_repo_root("user", Some(project.id), "/tmp/opencode/integrity")
  (store, repo)
}

///|
fn new_task(
  store : Store,
  repo : Repo,
  title : String,
) -> Task raise @protocol.AppError {
  store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title,
    body: "",
    status: Some(Todo(Queued)),
    priority: None,
  })
}

///|
async test "a non-empty foreign database is refused and left untouched" {
  let dir = @fs.tmpdir(prefix="gilir-foreign-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/foreign.sqlite"
  raw_database(path, [
    "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)", "INSERT INTO notes (body) VALUES ('keep me')",
  ])
  let before = @fs.read_file(path).binary()
  let refused = error_of(() => Store::open(path).close())
  match refused {
    Some(@protocol.Conflict(message)) =>
      assert_true(
        message.contains(
          "is not empty and carries no gilir schema version; delete the database file and restart to recreate it",
        ),
      )
    other => fail("expected a conflict, got \{message_of(other)}")
  }
  assert_eq(@fs.read_file(path).binary(), before)
}

///|
async test "a file that is not a database is refused with a clear message" {
  let dir = @fs.tmpdir(prefix="gilir-notdb-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/notes.txt"
  @fs.write_file(path, "these are notes, not a database")
  let before = @fs.read_file(path).binary()
  let refused = error_of(() => Store::open(path).close())
  match refused {
    Some(@protocol.Conflict(message)) =>
      assert_true(
        message.contains(
          "is not a SQLite database; move or remove it before starting Gilir",
        ),
      )
    other => fail("expected a conflict, got \{message_of(other)}")
  }
  assert_eq(@fs.read_file(path).binary(), before)
}

///|
async test "a stamped version alone does not make a database ours" {
  let dir = @fs.tmpdir(prefix="gilir-fake-stamp-")
  defer @fs.rmdir(dir, recursive=true)
  let stamped = dir + "/stamped.sqlite"
  raw_database(stamped, [
    "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)",
    "INSERT INTO notes (body) VALUES ('keep me')",
    "PRAGMA user_version = 1",
  ])
  let before = @fs.read_file(stamped).binary()
  let refused = error_of(() => Store::open(stamped).close())
  match refused {
    Some(@protocol.Conflict(message)) =>
      assert_true(
        message.contains(
          "claims schema version 1 but is not a gilir database; delete the database file",
        ),
      )
    other => fail("expected a conflict, got \{message_of(other)}")
  }
  assert_eq(@fs.read_file(stamped).binary(), before)

  // Every table but no database_id is equally not ours.
  let partial = dir + "/partial-stamped.sqlite"
  raw_database(partial, legacy_port_schema + ["PRAGMA user_version = 1"])
  let before = @fs.read_file(partial).binary()
  let message = message_of(error_of(() => Store::open(partial).close()))
  assert_true(message.contains("claims schema version 1 but is not a gilir database"))
  assert_eq(@fs.read_file(partial).binary(), before)
}

///|
async test "other and newer schema versions are refused untouched" {
  let dir = @fs.tmpdir(prefix="gilir-version-")
  defer @fs.rmdir(dir, recursive=true)
  let newer = dir + "/newer.sqlite"
  raw_database(newer, ["CREATE TABLE t (x INTEGER)", "PRAGMA user_version = 2"])
  let before = @fs.read_file(newer).binary()
  let message = message_of(error_of(() => Store::open(newer).close()))
  assert_true(
    message.contains(
      "database schema version 2 is newer than supported version 1",
    ),
  )
  assert_eq(@fs.read_file(newer).binary(), before)

  let other = dir + "/other.sqlite"
  raw_database(other, ["CREATE TABLE t (x INTEGER)", "PRAGMA user_version = -3"])
  let before = @fs.read_file(other).binary()
  let message = message_of(error_of(() => Store::open(other).close()))
  assert_true(
    message.contains(
      "database schema version -3 is not supported; delete the database file and restart to recreate it",
    ),
  )
  assert_eq(@fs.read_file(other).binary(), before)
}

///|
async test "an unversioned database without the full port schema is refused" {
  let dir = @fs.tmpdir(prefix="gilir-partial-")
  defer @fs.rmdir(dir, recursive=true)
  // Every port table, but no database_id: not demonstrably a port database.
  let path = dir + "/partial.sqlite"
  raw_database(path, legacy_port_schema)
  let before = @fs.read_file(path).binary()
  let message = message_of(error_of(() => Store::open(path).close()))
  assert_true(message.contains("carries no gilir schema version"))
  assert_eq(@fs.read_file(path).binary(), before)
}

///|
async test "a fresh database is stamped, seeded and gets a durable random id" {
  let dir = @fs.tmpdir(prefix="gilir-fresh-")
  defer @fs.rmdir(dir, recursive=true)
  let before = Store::now()
  let first = Store::open(dir + "/a.sqlite")
  let first_id = first.database_id()
  assert_eq(
    first.query_int("PRAGMA user_version", "version"),
    SCHEMA_VERSION.to_int64(),
  )
  assert_true(first.queue_settings().updated_at >= before)
  assert_eq(first.latest_activity_id(), 0L)
  first.close()
  let second = Store::open(dir + "/b.sqlite")
  let second_id = second.database_id()
  second.close()
  assert_true(is_lower_hex(first_id, 32))
  assert_true(is_lower_hex(second_id, 32))
  assert_true(first_id != second_id)
  let reopened = Store::open(dir + "/a.sqlite")
  defer reopened.close()
  assert_eq(reopened.database_id(), first_id)
}

///|
async test "reopening a populated database writes nothing" {
  let dir = @fs.tmpdir(prefix="gilir-reopen-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/store.sqlite"
  let (store, repo) = seeded_store(path)
  let task = new_task(store, repo, "commented")
  let kept = store.comment("user", task.id, "kept")
  let edited = store.comment("user", task.id, "edited")
  let _ = store.edit_comment("user", task.id, edited.id, "edited twice")
  let removed = store.comment("user", task.id, "removed")
  store.remove_comment("user", task.id, removed.id)
  let snapshot = fn(store : Store) raise {
    (
      store.query_int("SELECT count(*) FROM comments", "count"),
      store.query_int("SELECT count(*) FROM activity", "count"),
      store.query_int("SELECT count(*) FROM events", "count"),
      store.latest_activity_id(),
      store.query_int("SELECT coalesce(max(id), 0) FROM events", "max"),
      store.comments_for_task(task.id).map(fn(c) { (c.id, c.message) }),
    )
  }
  let before = snapshot(store)
  store.close()
  let reopened = Store::open(path)
  defer reopened.close()
  assert_eq(snapshot(reopened), before)
  assert_eq(reopened.comments_for_task(task.id).map(fn(c) { c.id }), [
    kept.id,
    edited.id,
  ])
}

///|
/// The port's schema before it carried a version marker or its CHECKs.
let legacy_port_schema : Array[String] = [
  "CREATE TABLE IF NOT EXISTS projects (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL CHECK (length(trim(name)) > 0), UNIQUE (name)) STRICT",
  "CREATE TABLE IF NOT EXISTS repos (id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL CHECK (length(trim(path)) > 0), UNIQUE (path)) STRICT",
  "CREATE TABLE IF NOT EXISTS project_repos (project_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, PRIMARY KEY (project_id, repo_id), FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE RESTRICT, FOREIGN KEY (repo_id) REFERENCES repos(id) ON DELETE RESTRICT) STRICT",
  "CREATE TABLE IF NOT EXISTS tasks (seq INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, title TEXT NOT NULL CHECK (length(trim(title)) > 0), body TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'backlog', status_detail TEXT NOT NULL DEFAULT '', status_since INTEGER NOT NULL, priority TEXT NOT NULL DEFAULT 'medium', worktree TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, UNIQUE (seq, project_id), FOREIGN KEY (project_id, repo_id) REFERENCES project_repos(project_id, repo_id) ON DELETE RESTRICT) STRICT",
  "CREATE TABLE IF NOT EXISTS task_dependencies (task_id INTEGER NOT NULL, depends_on_id INTEGER NOT NULL, project_id INTEGER NOT NULL, created_at INTEGER NOT NULL, PRIMARY KEY (task_id, depends_on_id), CHECK (task_id <> depends_on_id), FOREIGN KEY (task_id, project_id) REFERENCES tasks(seq, project_id) ON DELETE RESTRICT, FOREIGN KEY (depends_on_id, project_id) REFERENCES tasks(seq, project_id) ON DELETE RESTRICT) STRICT",
  "CREATE TABLE IF NOT EXISTS dispatch_attempts (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE CHECK (length(trim(id)) > 0), task_id INTEGER NOT NULL, repo_path TEXT NOT NULL, server_url TEXT NOT NULL, server_pid INTEGER NOT NULL CHECK (server_pid > 0), state TEXT NOT NULL DEFAULT 'reserved', outcome TEXT, detail TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, finished_at INTEGER, prompt_claimed_at INTEGER, FOREIGN KEY (task_id) REFERENCES tasks(seq) ON DELETE RESTRICT) STRICT",
  "CREATE TABLE IF NOT EXISTS sessions (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, url TEXT NOT NULL, state TEXT NOT NULL, attempt_id TEXT NOT NULL, worktree TEXT, created_at INTEGER NOT NULL, FOREIGN KEY (attempt_id) REFERENCES dispatch_attempts(id) ON DELETE RESTRICT) STRICT",
  "CREATE TABLE IF NOT EXISTS activity (id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL, actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), task_id INTEGER, project_id INTEGER, timestamp INTEGER NOT NULL, data TEXT NOT NULL DEFAULT '{}') STRICT",
  "CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp INTEGER NOT NULL, actor TEXT NOT NULL, type TEXT NOT NULL, data TEXT NOT NULL) STRICT",
  "CREATE TABLE IF NOT EXISTS comments (id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL, actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), message TEXT NOT NULL CHECK (length(trim(message)) > 0), purpose TEXT NOT NULL DEFAULT 'comment', created_at INTEGER NOT NULL, edited_at INTEGER, removed_at INTEGER, FOREIGN KEY (task_id) REFERENCES tasks(seq) ON DELETE RESTRICT) STRICT",
  "CREATE TABLE IF NOT EXISTS hook_cursors (hook TEXT PRIMARY KEY CHECK (length(trim(hook)) > 0), last_id INTEGER NOT NULL DEFAULT 0 CHECK (last_id >= 0), updated_at INTEGER NOT NULL) STRICT",
  "CREATE TABLE IF NOT EXISTS queue_settings (id INTEGER PRIMARY KEY CHECK (id = 1), paused INTEGER NOT NULL DEFAULT 0 CHECK (paused IN (0, 1)), max_concurrency INTEGER NOT NULL DEFAULT 1 CHECK (max_concurrency > 0), updated_at INTEGER NOT NULL) STRICT",
  "CREATE TABLE IF NOT EXISTS store_meta (key TEXT PRIMARY KEY CHECK (length(trim(key)) > 0), value TEXT NOT NULL) STRICT",
  "CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks (status)", "CREATE INDEX IF NOT EXISTS idx_events_id ON events (id)",
  "CREATE TRIGGER IF NOT EXISTS activity_append_only_delete BEFORE DELETE ON activity BEGIN SELECT RAISE(ABORT, 'activity is append-only'); END",
  "INSERT OR IGNORE INTO queue_settings (id, paused, max_concurrency, updated_at) VALUES (1, 0, 1, 0)",
]

///|
/// The first port release: `legacy_port_schema` before the `comments` table.
let first_release_schema : Array[String] = {
  let statements : Array[String] = []
  for statement in legacy_port_schema {
    if !statement.contains("comments") {
      statements.push(statement)
    }
  }
  statements
}

///|
async test "a foreign table that only looks like sqlite_ is still refused" {
  let dir = @fs.tmpdir(prefix="gilir-like-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/lookalike.sqlite"
  // `name NOT LIKE 'sqlite_%'` treats `_` as a wildcard and would call this
  // empty, stamping our schema onto an unrelated file.
  raw_database(path, [
    "CREATE TABLE sqliteNotes (x INTEGER)", "INSERT INTO sqliteNotes VALUES (1)",
  ])
  let before = @fs.read_file(path).binary()
  let message = message_of(error_of(() => Store::open(path).close()))
  assert_true(message.contains("carries no gilir schema version"))
  assert_eq(@fs.read_file(path).binary(), before)
}

///|
async test "a stamped database with the old definitions is not current" {
  let dir = @fs.tmpdir(prefix="gilir-olddef-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/olddef.sqlite"
  // Version 1 but no CHECKs: the marker alone must not pass it as current, or
  // it would never be rebuilt.
  raw_database(
    path,
    legacy_port_schema +
    [
      "INSERT INTO store_meta (key, value) VALUES ('database_id', 'old')",
      "PRAGMA user_version = 1",
    ],
  )
  let message = message_of(error_of(() => Store::open(path).close()))
  assert_true(message.contains("claims schema version 1 but is not a gilir database"))
}

///|
async test "a database whose feeds disagree is not adopted" {
  let dir = @fs.tmpdir(prefix="gilir-drift-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/drift.sqlite"
  // activity 1,2,3 but only events 1,2: a hook that acknowledged event 2 would
  // skip activity 3 after adoption, so this cannot be one of our databases.
  raw_database(
    path,
    first_release_schema +
    [
      "INSERT INTO store_meta (key, value) VALUES ('database_id', 'drift')",
      "INSERT INTO activity (id, type, actor, timestamp, data) VALUES (1, 'a', 'user', 1, '{}')",
      "INSERT INTO activity (id, type, actor, timestamp, data) VALUES (2, 'b', 'user', 2, '{}')",
      "INSERT INTO activity (id, type, actor, timestamp, data) VALUES (3, 'c', 'user', 3, '{}')",
      "INSERT INTO events (id, timestamp, actor, type, data) VALUES (1, 1, 'user', 'a', '{}')",
      "INSERT INTO events (id, timestamp, actor, type, data) VALUES (2, 2, 'user', 'b', '{}')",
    ],
  )
  let before = @fs.read_file(path).binary()
  let message = message_of(error_of(() => Store::open(path).close()))
  assert_true(message.contains("carries no gilir schema version"))
  assert_eq(@fs.read_file(path).binary(), before)
}

///|
async test "a database without the comments table is adopted and recovered once" {
  let dir = @fs.tmpdir(prefix="gilir-first-release-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/first.sqlite"
  let payload = @json.Json::object({
    "comment": @json.Json::object({
      "id": @json.Json::number(600.0),
      "task_id": @json.Json::string("GILIR-1"),
      "actor": @json.Json::string("agent:old"),
      "message": @json.Json::string("legacy note"),
      "created_at": @json.Json::number(1000.0),
    }),
  })
  let envelope = @json.Json::object({
    "id": @json.Json::number(1.0),
    "timestamp": @json.Json::number(1000.0),
    "actor": @json.Json::string("agent:old"),
    "type": @json.Json::string("task.commented"),
    "data": payload,
  })
  let activity_insert = "INSERT INTO activity (id, type, actor, task_id, project_id, timestamp, data) VALUES (1, 'task.commented', 'agent:old', 1, 1, 1000, '" +
    payload.stringify() +
    "')"
  let event_insert = "INSERT INTO events (id, timestamp, actor, type, data) VALUES (1, 1000, 'agent:old', 'task.commented', '" +
    envelope.stringify() +
    "')"
  raw_database(
    path,
    first_release_schema +
    [
      "INSERT INTO store_meta (key, value) VALUES ('database_id', 'first')",
      "INSERT INTO projects (name) VALUES ('Core')",
      "INSERT INTO repos (path) VALUES ('/tmp/opencode/first')",
      "INSERT INTO project_repos (project_id, repo_id) VALUES (1, 1)",
      "INSERT INTO tasks (project_id, repo_id, title, status_since, created_at, updated_at) VALUES (1, 1, 'legacy', 1000, 1000, 1000)",
      activity_insert,
      event_insert,
      "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES ('deploy', 1, 1000)",
    ],
  )
  let store = Store::open(path)
  let task = @domain.TaskId::new(1L).unwrap()
  let comments = store.comments_for_task(task)
  assert_eq(comments.length(), 1)
  assert_eq(comments[0].id, 600L)
  assert_eq(comments[0].actor, "agent:old")
  assert_eq(comments[0].message, "legacy note")
  assert_eq(comments[0].created_at, 1000L)
  // The adopted database's cursor keeps pointing at the same event.
  assert_eq(store.hook_cursor("deploy"), (1L, true))
  store.close()
  // Reopening recovers nothing again and appends no activity.
  let baseline = @fs.read_file(path).binary()
  let reopened = Store::open(path)
  defer reopened.close()
  assert_eq(reopened.comments_for_task(task).length(), 1)
  assert_eq(reopened.latest_activity_id(), 1L)
  assert_eq(@fs.read_file(path).binary(), baseline)
}

///|
/// One first-release feed write: the activity row and, unless `event` is
/// `None`, the events row with its own id, as that release allocated them.
fn first_release_write(
  activity_id : Int,
  event : Int?,
  kind : String,
  timestamp : Int,
  data : @json.Json,
) -> Array[String] {
  let rows = [
    "INSERT INTO activity (id, type, actor, task_id, project_id, timestamp, data) VALUES (\{activity_id}, '\{kind}', 'user', 1, 1, \{timestamp}, '\{data.stringify()}')",
  ]
  match event {
    Some(event_id) => {
      let envelope = @json.Json::object({
        "id": @json.Json::number(0.0),
        "timestamp": @json.Json::number(timestamp.to_double()),
        "actor": @json.Json::string("user"),
        "type": @json.Json::string(kind),
        "data": data,
      })
      rows.push(
        "INSERT INTO events (id, timestamp, actor, type, data) VALUES (\{event_id}, \{timestamp}, 'user', '\{kind}', '\{envelope.stringify()}')",
      )
    }
    None => ()
  }
  rows
}

///|
fn first_release_comment(id : Int, message : String, edited_at : Int?) -> @json.Json {
  let fields = {
    "id": @json.Json::number(id.to_double()),
    "task_id": @json.Json::string("GILIR-1"),
    "actor": @json.Json::string("user"),
    "message": @json.Json::string(message),
    "created_at": @json.Json::number(1000.0),
  }
  match edited_at {
    Some(at) => fields["edited_at"] = @json.Json::number(at.to_double())
    None => ()
  }
  @json.Json::object({ "comment": @json.Json::object(fields) })
}

///|
async test "a first-release database with purpose markers, edits and removals is adopted" {
  let dir = @fs.tmpdir(prefix="gilir-first-markers-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/markers.sqlite"
  let marker = @json.Json::object({
    "comment_id": @json.Json::number(600.0),
    "purpose": @json.Json::string("review_comment"),
  })
  let removal = @json.Json::object({
    "task_id": @json.Json::string("GILIR-1"),
    "comment_id": @json.Json::number(602.0),
  })
  let status = @json.Json::object({ "task_id": @json.Json::string("GILIR-1") })
  // Activity ids run one ahead of event ids after the review's marker (3).
  let writes = first_release_write(1, Some(1), "task.created", 1000, status) +
    first_release_write(
      2,
      Some(2),
      "task.commented",
      1000,
      first_release_comment(600, "please fix", None),
    ) +
    first_release_write(3, None, "comment.purpose", 1000, marker) +
    first_release_write(4, Some(3), "task.status_changed", 1000, status) +
    first_release_write(
      5,
      Some(4),
      "task.commented",
      1000,
      first_release_comment(601, "first text", None),
    ) +
    first_release_write(
      6,
      Some(5),
      "task.comment_edited",
      5000,
      first_release_comment(601, "edited text", Some(5000)),
    ) +
    first_release_write(
      7,
      Some(6),
      "task.commented",
      1000,
      first_release_comment(602, "gone", None),
    ) +
    first_release_write(8, Some(7), "task.comment_removed", 6000, removal)
  raw_database(
    path,
    first_release_schema +
    [
      "INSERT INTO store_meta (key, value) VALUES ('database_id', 'markers')",
      "INSERT INTO projects (name) VALUES ('Core')",
      "INSERT INTO repos (path) VALUES ('/tmp/opencode/markers')",
      "INSERT INTO project_repos (project_id, repo_id) VALUES (1, 1)",
      "INSERT INTO tasks (project_id, repo_id, title, status_since, created_at, updated_at) VALUES (1, 1, 'legacy', 1000, 1000, 1000)",
    ] +
    writes +
    // Both hooks acknowledged the status change: `deploy` by its event id (3),
    // as every release after the first saved cursors, and `early` by its
    // activity id (4), as the first release did.
    [
      "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES ('deploy', 3, 1000)",
      "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES ('early', 4, 1000)",
    ],
  )
  let store = Store::open(path)
  defer store.close()
  let task = @domain.TaskId::new(1L).unwrap()
  // The removed comment stays removed; the edited one keeps its last text;
  // the review comment keeps the purpose the dispatch prompt looks for.
  assert_eq(
    store
    .comments_for_task(task)
    .map(fn(c) { (c.id, c.message, c.edited_at, c.purpose) }),
    [
      (600L, "please fix", None, "review_comment"),
      (601L, "edited text", Some(5000L), "comment"),
    ],
  )
  // The marker is gone and every activity row now carries its event's id.
  // Event ids did not move, so SSE resume ids and the saved cursor still mean
  // "delivered through the status change".
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM activity WHERE type = 'comment.purpose'",
      "count",
    ),
    0L,
  )
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM activity a JOIN events e ON e.id = a.id AND e.type = a.type",
      "count",
    ),
    7L,
  )
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM events WHERE id BETWEEN 1 AND 7",
      "count",
    ),
    7L,
  )
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM activity WHERE id = 3 AND type = 'task.status_changed'",
      "count",
    ),
    1L,
  )
  // The file cannot say which numbering a cursor used, so adoption reads both
  // the way that skips nothing. The first-release hook resumes exactly at the
  // pending comment (event 4).
  assert_eq(store.hook_cursor("early"), (3L, true))
  assert_eq(
    store.activity_after(3L, 1).map(fn(a) { (a.id, a.kind) }),
    [(4L, "task.commented")],
  )
  // The event-id hook steps back to the last event before the marker, so it
  // sees the status change again under its unchanged id (3) rather than miss
  // anything.
  assert_eq(store.hook_cursor("deploy"), (2L, true))
  assert_eq(
    store.activity_after(2L, 2).map(fn(a) { (a.id, a.kind) }),
    [(3L, "task.status_changed"), (4L, "task.commented")],
  )
  // New writes keep both feeds on one id.
  let _ = store.comment("user", task, "after adoption")
  assert_eq(
    store.latest_activity_id(),
    store.query_int("SELECT max(id) FROM events", "max"),
  )
}

///|
async test "an unversioned port database is adopted onto the current constraints" {
  let dir = @fs.tmpdir(prefix="gilir-adopt-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/port.sqlite"
  let rows = [
    "INSERT INTO store_meta (key, value) VALUES ('database_id', 'gilir-1700000000000-0')",
    "INSERT INTO projects (name) VALUES ('Core')", "INSERT INTO repos (path) VALUES ('/tmp/opencode/adopt')",
    "INSERT INTO project_repos (project_id, repo_id) VALUES (1, 1)", "INSERT INTO tasks (project_id, repo_id, title, status, status_since, created_at, updated_at) VALUES (1, 1, 'kept', 'todo.queued', 1000, 1000, 1000)",
    "INSERT INTO tasks (project_id, repo_id, title, status, status_since, created_at, updated_at) VALUES (1, 1, 'deleted', 'backlog', 1000, 1000, 1000)",
    "DELETE FROM tasks WHERE seq = 2", "INSERT INTO comments (task_id, actor, message, created_at) VALUES (1, 'user', 'note', 1000)",
    "INSERT INTO activity (type, actor, task_id, project_id, timestamp, data) VALUES ('task.created', 'user', 1, 1, 1000, '{}')",
    "INSERT INTO events (timestamp, actor, type, data) VALUES (1000, 'user', 'task.created', '{}')",
  ]
  raw_database(path, legacy_port_schema + rows)
  let store = Store::open(path)
  assert_eq(store.database_id(), "gilir-1700000000000-0")
  assert_eq(
    store.query_int("PRAGMA user_version", "version"),
    SCHEMA_VERSION.to_int64(),
  )
  assert_true(store.queue_settings().updated_at > 0L)
  assert_eq(store.task_by_id(@domain.TaskId::new(1L).unwrap()).title, "kept")
  assert_eq(
    store.comments_for_task(@domain.TaskId::new(1L).unwrap()).length(),
    1,
  )
  // The AUTOINCREMENT high-water mark survived: a deleted id is never reused.
  let repo = store.repo_by_id(1L)
  let next = new_task(store, repo, "next")
  assert_eq(next.id.value, 3)
  assert_eq(
    store.latest_activity_id(),
    store.query_int("SELECT max(id) FROM events", "max"),
  )
  // The rebuilt tables enforce the new CHECKs and keep their triggers.
  let bad = error_of(() => {
    store.exec("UPDATE tasks SET status = 'sleeping' WHERE seq = 1")
  })
  assert_true(bad is Some(@protocol.Invalid(_)))
  let delete = error_of(() => store.exec("DELETE FROM events"))
  assert_true(delete is Some(@protocol.Conflict(_)))
  store.close()
  // The second open sees a current database and adopts nothing again.
  let reopened = Store::open(path)
  defer reopened.close()
  assert_eq(reopened.database_id(), "gilir-1700000000000-0")
  assert_eq(reopened.task_by_id(next.id).title, "next")
}

///|
test "constraint errors are classified" {
  let cases : Array[(@sqlite3.ExtendedCode?, String, ConstraintKind)] = [
    (Some(ConstraintUnique), "x", Duplicate),
    (Some(ConstraintPrimaryKey), "x", Duplicate),
    (Some(ConstraintRowId), "x", Duplicate),
    // A foreign key on a write is not a value error: it depends on what the
    // caller was doing (a delete is a conflict, an insert a dangling
    // reference). The call site decides.
    (Some(ConstraintForeignKey), "x", Other),
    (Some(ConstraintCheck), "x", Violation),
    (Some(ConstraintNotNull), "x", Violation),
    (Some(ConstraintDatatype), "x", Violation),
    (Some(ConstraintTrigger), "x", Other),
    // Primary result codes only: SQLite's message prefix decides.
    (None, "UNIQUE constraint failed: repos.path", Duplicate),
    (None, "FOREIGN KEY constraint failed", Other),
    (None, "CHECK constraint failed: x > 0", Violation),
    (None, "NOT NULL constraint failed: tasks.title", Violation),
    (None, "cannot store TEXT value in INTEGER column t.x", Violation),
    (None, "activity is append-only", Other),
  ]
  for entry in cases {
    let (extended, msg, expected) = entry
    let kind = classify_constraint(extended, msg)
    let same = match (kind, expected) {
      (Duplicate, Duplicate) | (Violation, Violation) | (Other, Other) => true
      _ => false
    }
    if !same {
      fail("misclassified \{msg}")
    }
  }
  // Real SQLite failures through the same path.
  let conn = @sqlite3.Connection::open(":memory:")
  defer (conn.close() catch { _ => () })
  raw_exec(
    conn, "CREATE TABLE t (x INTEGER NOT NULL UNIQUE CHECK (x > 0)) STRICT",
  )
  raw_exec(conn, "INSERT INTO t (x) VALUES (1)")
  let failure = fn(sql : String) -> Error {
    raw_exec(conn, sql) catch {
      error => return error
    }
    Failure::Failure("statement succeeded")
  }
  let duplicate = failure("INSERT INTO t (x) VALUES (1)")
  let check = failure("INSERT INTO t (x) VALUES (0)")
  assert_true(is_constraint_error(duplicate))
  assert_true(
    map_constraint_error(duplicate, "write", duplicate="already exists")
    is @protocol.Conflict("already exists"),
  )
  assert_true(map_constraint_error(check, "write") is @protocol.Invalid(_))
  let syntax = failure("INSERT INTO missing (x) VALUES (1)")
  assert_false(is_constraint_error(syntax))
  assert_true(
    map_constraint_error(syntax, "write")
    is @protocol.Internal("sqlite: write failed"),
  )
}

///|
test "constraint violations surface as the right AppError" {
  let (store, repo) = seeded_store(":memory:")
  defer store.close()
  let duplicate = error_of(() => {
    let _ = store.create_project("user", "Core")
  })
  assert_true(
    duplicate is Some(@protocol.Conflict("project name \"Core\" is already in use")),
  )
  let duplicate_repo = error_of(() => {
    store.exec("INSERT INTO repos (path) VALUES ('/tmp/opencode/integrity')")
  })
  assert_true(duplicate_repo is Some(@protocol.Conflict(_)))
  let dangling = error_of(() => {
    store.exec(
      "INSERT INTO tasks (project_id, repo_id, title, status_since, created_at, updated_at) VALUES (99, 99, 't', 1, 1, 1)",
    )
  })
  // A foreign-key failure means existing state blocks the write, as on main,
  // where every constraint error is a conflict. The task commands themselves
  // pre-validate ownership and report the actionable `Invalid` first.
  assert_true(dangling is Some(@protocol.Conflict(_)))
  let task = new_task(store, repo, "valid")
  assert_eq(task.status, Todo(Queued))
}

///|
test "the schema rejects invalid values and accepts valid ones" {
  let (store, repo) = seeded_store(":memory:")
  defer store.close()
  let task = new_task(store, repo, "constrained")
  let seq = task.id.value.to_string()
  let task_insert = fn(column : String, value : String) {
    "INSERT INTO tasks (project_id, repo_id, title, status_since, created_at, updated_at, \{column}) VALUES (1, 1, 't', 1, 1, 1, \{value})"
  }
  let attempt_insert = fn(id : String, rest : String) {
    "INSERT INTO dispatch_attempts (id, task_id, repo_path, server_url, server_pid, state, outcome, created_at) VALUES ('\{id}', \{seq}, \{rest}, 1)"
  }
  let rejected = [
    task_insert("status", "'todo'"),
    task_insert("status", "'in-progress'"),
    task_insert("priority", "'critical'"),
    task_insert("worktree", "'  '"),
    attempt_insert("a1", "'/repo', 'http://oc', 1, 'running', NULL"),
    attempt_insert("a2", "'/repo', 'http://oc', 1, 'success', 'done'"),
    attempt_insert("a3", "' ', 'http://oc', 1, 'success', NULL"),
    attempt_insert("a4", "'/repo', '', 1, 'success', NULL"),
    "INSERT INTO sessions (id, url, state, attempt_id, created_at) VALUES ('  ', 'http://oc/s', 'active', 'ok', 1)",
    "INSERT INTO sessions (id, url, state, attempt_id, created_at) VALUES ('ses_x', '', 'active', 'ok', 1)",
    "INSERT INTO sessions (id, url, state, attempt_id, worktree, created_at) VALUES ('ses_y', 'http://oc/s', 'active', 'ok', ' ', 1)",
    "INSERT INTO events (id, timestamp, actor, type, data) VALUES (900, 1, ' ', 'x', '{}')",
    "INSERT INTO activity (type, actor, timestamp) VALUES ('', 'user', 1)",
  ]
  // A valid parent attempt for the session rows, so only the CHECKs can fail.
  store.exec(
    attempt_insert("ok", "'/repo', 'http://oc', 1, 'success', 'success'"),
  )
  for sql in rejected {
    let error = error_of(() => store.exec(sql))
    if !(error is Some(@protocol.Invalid(_))) {
      fail(
        "expected \{sql} to be rejected as invalid, got \{message_of(error)}",
      )
    }
  }
  store.exec(task_insert("status", "'blocked.timeout_idle'"))
  store.exec(task_insert("priority", "'urgent'"))
  store.exec(task_insert("worktree", "'/tmp/wt'"))
  store.exec(
    "INSERT INTO sessions (id, url, state, attempt_id, worktree, created_at) VALUES ('ses_ok', 'http://oc/s', 'active', 'ok', NULL, 1)",
  )
  let blank_link = error_of(() => {
    store.link_session("ok", " ", "http://oc/s", "/tmp/wt")
  })
  assert_true(blank_link is Some(@protocol.Invalid(_)))
  // SQLite's `trim` strips only plain spaces, so a tab-only id or URL would
  // pass the CHECK. The store trims like main before it binds.
  let tab_link = error_of(() => {
    store.link_session("ok", "\t", "http://oc/s", "/tmp/wt")
  })
  assert_true(tab_link is Some(@protocol.Invalid(_)))
  let blank_url = error_of(() => {
    store.link_session("ok", "ses_tab", "\u{00A0}", "/tmp/wt")
  })
  assert_true(blank_url is Some(@protocol.Invalid(_)))
  // A trimmed value is stored trimmed.
  let live = store.reserve("http://oc", 1L).unwrap()
  let worktree = store.set_task_worktree(live.id, "/tmp/wt-trim")
  store.link_session(" " + live.id + " ", " ses_trim ", " http://oc/s ", worktree)
  let sessions = store.sessions_for_task(live.task_id)
  assert_eq(sessions[sessions.length() - 1].id, "ses_trim")
  // An unknown attempt is a not-found, not a silent no-op that validated
  // nothing.
  let missing = error_of(() => {
    store.link_session("missing", "ses_x", "http://oc/s", "/tmp/wt")
  })
  assert_true(missing is Some(@protocol.NotFound(_)))
}

///|
test "corrupt timestamps are rejected on read" {
  let (store, repo) = seeded_store(":memory:")
  defer store.close()
  let task = new_task(store, repo, "clock")
  store.exec("UPDATE tasks SET created_at = 0 WHERE seq = \{task.id.value}")
  let error = error_of(() => {
    let _ = store.task_by_id(task.id)
  })
  match error {
    Some(@protocol.Internal(message)) =>
      assert_true(message.contains("database contains corrupt timestamp 0"))
    other => fail("expected a corrupt timestamp, got \{message_of(other)}")
  }
  store.exec(
    "UPDATE tasks SET created_at = 5, status_since = -1 WHERE seq = \{task.id.value}",
  )
  assert_true(
    error_of(() => {
      let _ = store.list_tasks({
        project_id: None,
        repo_id: None,
        status: None,
        priority: None,
      })
    })
    is Some(@protocol.Internal(_)),
  )
  store.exec("UPDATE queue_settings SET updated_at = 0")
  assert_true(
    error_of(() => {
      let _ = store.queue_settings()
    })
    is Some(@protocol.Internal(_)),
  )
  // A timestamp the display formatter cannot represent is corruption too.
  store.exec("UPDATE queue_settings SET updated_at = 9223372036854775807")
  assert_true(
    error_of(() => {
      let _ = store.queue_settings()
    })
    is Some(@protocol.Internal(_)),
  )
  store.exec("UPDATE tasks SET created_at = 1000, status_since = 1000")
  store.exec(
    "UPDATE queue_settings SET updated_at = \{max_timestamp}",
  )
  assert_eq(store.queue_settings().updated_at, max_timestamp)
  // An attempt read keeps the diagnostic instead of replacing it.
  let _ = new_task(store, repo, "attempt clock")
  let attempt = store.reserve("http://127.0.0.1:1", 1L).unwrap()
  store.exec(
    "UPDATE tasks SET status_since = 0 WHERE seq = \{attempt.task_id.value}",
  )
  assert_true(
    error_of(() => {
      let _ = store.list_open_attempts()
    })
    is Some(@protocol.Internal(_)),
  )
}

///|
async test "attempt ids are random and survive reopening" {
  let dir = @fs.tmpdir(prefix="gilir-attempt-id-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/store.sqlite"
  let (store, repo) = seeded_store(path)
  let first = new_task(store, repo, "first")
  let attempt = store.reserve("http://127.0.0.1:1", 1L).unwrap()
  assert_true(is_lower_hex(attempt.id, 32))
  store.close()
  let reopened = Store::open(path)
  defer reopened.close()
  assert_eq(reopened.open_attempt_for_task(first.id).unwrap().id, attempt.id)
  let second = new_task(reopened, repo, "second")
  let next = reopened.reserve("http://127.0.0.1:1", 1L).unwrap()
  assert_eq(next.task_id, second.id)
  assert_true(is_lower_hex(next.id, 32))
  assert_true(next.id != attempt.id)
}

///|
test "activity and events share ids and order" {
  let (store, repo) = seeded_store(":memory:")
  defer store.close()
  let task = new_task(store, repo, "feeds")
  let _ = store.comment("user", task.id, "hello")
  let _ = store.block("user", task.id, "hold")
  let activity = store.activity_after(0L, 0)
  let events = store.event_envelopes(0L, 0)
  assert_eq(activity.length(), events.length())
  for i, entry in activity {
    match events[i] {
      {
        "id": Number(id, ..),
        "type": String(kind),
        "actor": String(actor),
        "data": data,
        ..
      } => {
        assert_eq(id.to_int64(), entry.id)
        assert_eq(kind, entry.kind)
        assert_eq(actor, entry.actor)
        assert_eq(data, entry.data)
      }
      _ => fail("malformed envelope")
    }
  }
  let latest = store.latest_activity_id()
  assert_eq(activity[activity.length() - 1].id, latest)
  assert_eq(store.query_int("SELECT max(id) FROM events", "max"), latest)
  // Activity rows keep their project and task columns.
  let created = activity.filter(fn(entry) { entry.kind == "task.created" })
  assert_eq(created[0].task_id, Some(task.id))
  assert_eq(created[0].project_id, Some(task.project_id))
}

///|
test "activity paging follows the default and maximum page" {
  let store = Store::open(":memory:")
  defer store.close()
  assert_eq(store.activity_after(0L, 0).length(), 0)
  store.exec("BEGIN")
  for i = 0; i < 1100; i = i + 1 {
    store.exec(
      "INSERT INTO activity (type, actor, timestamp, data) VALUES ('test.row', 'user', \{i + 1}, '{}')",
    )
  }
  store.exec("COMMIT")
  assert_eq(store.activity_after(0L, 0).length(), 100)
  assert_eq(store.activity_after(0L, -5).length(), 100)
  assert_eq(store.activity_after(0L, 5000).length(), 1000)
  assert_eq(store.activity_after(0L, 7).map(fn(a) { a.id }), [
    1L, 2, 3, 4, 5, 6, 7,
  ])
  assert_eq(store.activity_after(1095L, 100).length(), 5)
  assert_eq(store.activity_after(1100L, 100).length(), 0)
  assert_eq(store.latest_activity_id(), 1100L)
  let negative = error_of(() => {
    let _ = store.activity_after(-1L, 10)
  })
  assert_true(
    negative is Some(@protocol.Invalid("activity cursor must not be negative")),
  )
  let negative = error_of(() => {
    let _ = store.event_envelopes(-1L, 10)
  })
  assert_true(negative is Some(@protocol.Invalid(_)))
}

///|
test "hook cursors are validated and only move forward" {
  let store = Store::open(":memory:")
  defer store.close()
  assert_eq(store.latest_activity_id(), 0L)
  for hook in ["", "   ", "\u{00A0}", "\t\n"] {
    assert_true(
      error_of(() => {
        let _ = store.hook_cursor(hook)
      })
      is Some(@protocol.Invalid("hook name is required")),
    )
    assert_true(
      error_of(() => store.save_hook_cursor(hook, 0L))
      is Some(@protocol.Invalid("hook name is required")),
    )
  }
  // A name and its Unicode-space-padded form are the same cursor.
  store.save_hook_cursor("\u{00A0}deploy\u{00A0}", 0L)
  assert_eq(store.hook_cursor("deploy"), (0L, true))
  assert_true(
    error_of(() => store.save_hook_cursor("h", -1L))
    is Some(@protocol.Invalid("hook cursor must not be negative")),
  )
  assert_true(
    error_of(() => store.save_hook_cursor("h", 1L))
    is Some(@protocol.Invalid("hook cursor 1 exceeds latest activity ID 0")),
  )
  assert_eq(store.hook_cursor("h"), (0L, false))
  // Zero is a valid cursor on an empty store.
  store.save_hook_cursor(" h ", 0L)
  assert_eq(store.hook_cursor("h"), (0L, true))
  let _ = store.create_project("user", "A")
  let _ = store.create_project("user", "B")
  let latest = store.latest_activity_id()
  assert_eq(latest, store.activity_after(0L, 0)[1].id)
  store.save_hook_cursor("h", latest)
  store.save_hook_cursor("h", latest - 1L)
  assert_eq(store.hook_cursor("h"), (latest, true))
  store.save_hook_cursor("h", latest)
  assert_eq(store.hook_cursor("h"), (latest, true))
}

///|
async test "committed activity wakes waiters; other writes do not" {
  let store = Store::open(":memory:")
  defer store.close()
  assert_eq(store.activity_revision(), 0L)
  // The timeout is long; the waiter must return because of the broadcast, not
  // because the wait expired.
  let started = Store::now()
  let woke = @async.with_task_group(async fn(group) {
    let waiter = group.spawn(async fn() {
      store.wait_for_activity(0L, 60_000)
    })
    @async.sleep(10)
    let _ = store.create_project("user", "Wake")
    waiter.wait()
  })
  assert_true(Store::now() - started < 30_000L)
  assert_true(woke > 0L)
  assert_eq(woke, store.activity_revision())
  // A stale revision returns at once; a current one times out unchanged.
  assert_eq(store.wait_for_activity(0L, 5000), woke)
  assert_eq(store.wait_for_activity(woke, 10), woke)
  // Hook cursors, rolled-back transactions and reads never bump it.
  store.save_hook_cursor("h", store.latest_activity_id())
  let _ = error_of(() => {
    let _ = store.create_project("user", "Wake")
  })
  let _ = store.activity_after(0L, 0)
  assert_eq(store.activity_revision(), woke)
  // A rollback *after* the activity row was appended must not bump the
  // revision either: the feed never committed, so a waiter would wake up to
  // nothing.
  let cursor = store.latest_activity_id()
  let rolled_back = error_of(() => {
    store.with_tx(fn() raise @protocol.AppError {
      let _ = store.append_event(
        "user",
        @domain.ProjectCreated(project={ id: 99L, name: "ghost" }),
        None,
        Some(99L),
        1L,
      )
      raise @protocol.Conflict("forced rollback")
    })
  })
  assert_true(rolled_back is Some(@protocol.Conflict("forced rollback")))
  assert_eq(store.latest_activity_id(), cursor)
  assert_eq(store.activity_revision(), woke)
  assert_eq(store.wait_for_activity(woke, 10), woke)
}

///|
test "repository unlink and removal report conflicts, not invalid values" {
  let (store, first) = seeded_store(":memory:")
  defer store.close()
  let project = store.list_projects()[0]
  // The task must exist while the repository is linked to one project only.
  let task = new_task(store, first, "dependent")
  // A second project, so `first` may be unlinked from one of them.
  let other = store.create_project("user", "Other")
  let _ = store.link_repo("user", first.id, other.id)
  // A task in the project targets the repository: main reports a conflict.
  let blocked_unlink = error_of(() => {
    let _ = store.unlink_repo("user", first.id, project.id)
  })
  assert_true(blocked_unlink is Some(@protocol.Conflict(_)))
  let blocked_remove = error_of(() => store.remove_repo("user", first.id))
  assert_true(blocked_remove is Some(@protocol.Conflict(_)))
  // Once the dependent task is gone both work.
  store.delete_task("user", task.id)
  let remaining = store.unlink_repo("user", first.id, project.id)
  assert_eq(remaining.project_ids, [other.id])
  store.remove_repo("user", first.id)
  assert_eq(store.list_repos(None).length(), 0)
}

///|
test "an activity append is refused outside a transaction" {
  let (store, repo) = seeded_store(":memory:")
  defer store.close()
  let before = store.latest_activity_id()
  let refused = error_of(() => {
    let _ = store.append_event(
      "user",
      @domain.ProjectCreated(project={ id: 1L, name: "X" }),
      None,
      Some(1L),
      1L,
    )
  })
  assert_true(
    refused is Some(@protocol.Internal("sqlite: activity append outside a transaction")),
  )
  // Autocommit appended nothing, so the feed did not gap.
  assert_eq(store.latest_activity_id(), before)
  let _ = repo
}

///|
test "a malformed activity payload is refused, null becomes an object" {
  let (store, _repo) = seeded_store(":memory:")
  defer store.close()
  store.exec(
    "INSERT INTO activity (id, type, actor, timestamp, data) VALUES (900, 'test.row', 'user', 1, 'not json')",
  )
  let corrupt = error_of(() => {
    let _ = store.activity_after(899L, 10)
  })
  assert_true(
    corrupt is Some(@protocol.Internal(message)) &&
    message.contains("corrupt activity data"),
  )
  store.exec(
    "INSERT INTO activity (id, type, actor, timestamp, data) VALUES (901, 'test.row', 'user', 1, 'null')",
  )
  let rows = store.activity_after(900L, 10)
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].data, @json.Json::object({}))
}

///|
async test "adoption clamps a future hook cursor to the feed" {
  let dir = @fs.tmpdir(prefix="gilir-cursor-clamp-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/clamp.sqlite"
  raw_database(
    path,
    first_release_schema +
    [
      "INSERT INTO store_meta (key, value) VALUES ('database_id', 'clamp')",
      "INSERT INTO activity (id, type, actor, timestamp, data) VALUES (1, 'a', 'user', 1, '{}')",
      "INSERT INTO events (id, timestamp, actor, type, data) VALUES (1, 1, 'user', 'a', '{}')",
      // The old store accepted any non-negative cursor, including one ahead of
      // the feed; that would suppress every new event until it caught up.
      "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES ('ahead', 99, 1000)",
    ],
  )
  let store = Store::open(path)
  defer store.close()
  assert_eq(store.hook_cursor("ahead"), (1L, true))
  let project = store.create_project("user", "After")
  let events = store.activity_after(1L, 10)
  assert_eq(events.length(), 1)
  assert_eq(events[0].project_id, Some(project.id))
}

///|
async test "a failed adoption rolls back and leaves the file alone" {
  let dir = @fs.tmpdir(prefix="gilir-bad-adopt-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/dangling.sqlite"
  raw_database(
    path,
    first_release_schema +
    [
      "INSERT INTO store_meta (key, value) VALUES ('database_id', 'dangling')",
      // A task whose project/repo were never linked: foreign_key_check fails.
      "INSERT INTO tasks (project_id, repo_id, title, status_since, created_at, updated_at) VALUES (9, 9, 'orphan', 1000, 1000, 1000)",
    ],
  )
  let before = @fs.read_file(path).binary()
  let refused = error_of(() => Store::open(path).close())
  assert_true(refused is Some(@protocol.Conflict(_)))
  assert_eq(@fs.read_file(path).binary(), before)
  let conn = @sqlite3.Connection::open(path)
  defer (conn.close() catch { _ => () })
  let stmt = conn.prepare("PRAGMA user_version")
  defer (stmt.finalize() catch { _ => () })
  let _ = stmt.step()
  let version : Int64 = stmt.column(index=0)
  assert_eq(version, 0L)
}
