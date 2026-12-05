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
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/integrity")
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
  assert_eq(store.task_by_id(@domain.TaskId::new(1).unwrap()).title, "kept")
  assert_eq(
    store.comments_for_task(@domain.TaskId::new(1).unwrap()).length(),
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
    (Some(ConstraintForeignKey), "x", Violation),
    (Some(ConstraintCheck), "x", Violation),
    (Some(ConstraintNotNull), "x", Violation),
    (Some(ConstraintDatatype), "x", Violation),
    (Some(ConstraintTrigger), "x", Other),
    // Primary result codes only: SQLite's message prefix decides.
    (None, "UNIQUE constraint failed: repos.path", Duplicate),
    (None, "FOREIGN KEY constraint failed", Violation),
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
    duplicate is Some(@protocol.Conflict("project Core already exists")),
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
  assert_true(dangling is Some(@protocol.Invalid(_)))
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
    store.link_session("ok", " ", "http://oc/s", "active")
  })
  assert_true(blank_link is Some(@protocol.Invalid(_)))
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
}

///|
async test "attempt ids are random and survive reopening" {
  let dir = @fs.tmpdir(prefix="gilir-attempt-id-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/store.sqlite"
  let (store, repo) = seeded_store(path)
  let first = new_task(store, repo, "first")
  let attempt = store.reserve("http://127.0.0.1:1", 1L, first.id).unwrap()
  assert_true(is_lower_hex(attempt.id, 32))
  store.close()
  let reopened = Store::open(path)
  defer reopened.close()
  assert_eq(reopened.open_attempt_for_task(first.id).unwrap().id, attempt.id)
  let second = new_task(reopened, repo, "second")
  let next = reopened.reserve("http://127.0.0.1:1", 1L, second.id).unwrap()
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
  for hook in ["", "   "] {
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
  let woke = @async.with_task_group(async fn(group) {
    let waiter = group.spawn(async fn() { store.wait_for_activity(0L, 5000) })
    @async.sleep(1)
    let _ = store.create_project("user", "Wake")
    waiter.wait()
  })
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
}
