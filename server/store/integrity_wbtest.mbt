///|
/// Storage integrity: schema marker, ids, constraints, feeds,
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
  let repo = store.register_repo_root("user", Some(project.id), "/srv/integrity")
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
    status: Some(Todo),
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
/// The full DDL for a fresh version 2 database, for building upgrade fixtures.
fn v2_schema_ddl() -> Array[String] {
  let statements : Array[String] = []
  for entry in v2_table_definitions {
    statements.push("CREATE TABLE " + entry.0 + " " + entry.1)
  }
  for statement in schema_objects {
    statements.push(statement)
  }
  statements
}

///|
/// The schema snapshot, excluding SQLite's internal objects, for comparing a
/// fresh and a migrated database exactly.
fn schema_snapshot(path : String) -> Array[String] raise {
  let conn = @sqlite3.Connection::open(path)
  let stmt = conn.prepare(
    "SELECT type, name, tbl_name, coalesce(sql, '') FROM sqlite_master WHERE name NOT GLOB 'sqlite_*' ORDER BY type, name",
  )
  let rows : Array[String] = []
  while stmt.step() {
    let kind : String = stmt.column(index=0)
    let name : String = stmt.column(index=1)
    let table : String = stmt.column(index=2)
    let sql : String = stmt.column(index=3)
    rows.push(kind + "|" + name + "|" + table + "|" + sql)
  }
  stmt.finalize() catch { _ => () }
  conn.close()
  rows
}

///|
fn raw_int(path : String, sql : String) -> Int64 raise {
  let conn = @sqlite3.Connection::open(path)
  let stmt = conn.prepare(sql)
  let _ = stmt.step()
  let value : Int64 = stmt.column(index=0)
  stmt.finalize() catch { _ => () }
  conn.close()
  value
}

///|
fn raw_text(path : String, sql : String) -> String raise {
  let conn = @sqlite3.Connection::open(path)
  let stmt = conn.prepare(sql)
  let _ = stmt.step()
  let value : String = stmt.column(index=0)
  stmt.finalize() catch { _ => () }
  conn.close()
  value
}

///|
/// A genuine version 2 database with records in every existing table.
let v2_fixture_rows : Array[String] = [
  "INSERT INTO store_meta (key, value) VALUES ('database_id', 'v2-fixed-identity')",
  "INSERT INTO projects (id, name) VALUES (7, 'Legacy')",
  "INSERT INTO repos (id, path) VALUES (3, '/srv/legacy')",
  "INSERT INTO project_repos (project_id, repo_id) VALUES (7, 3)",
  "INSERT INTO tasks (seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at) VALUES (11, 7, 3, 'Legacy task', 'kept body', 'todo', '', 1000, 'high', NULL, 1000, 1000)",
  "INSERT INTO tasks (seq, project_id, repo_id, title, body, status, status_detail, status_since, priority, worktree, created_at, updated_at) VALUES (12, 7, 3, 'Dependent task', '', 'todo', '', 1000, 'medium', NULL, 1000, 1000)",
  "INSERT INTO task_dependencies (task_id, depends_on_id, project_id, created_at) VALUES (12, 11, 7, 1000)",
  "INSERT INTO sessions (task_id, id, url, worktree, created_at) VALUES (11, 's-legacy', '', NULL, 1000)",
  "INSERT INTO comments (id, task_id, actor, message, created_at, edited_at, removed_at) VALUES (5, 11, 'alice', 'kept comment', 1000, NULL, NULL)",
  "INSERT INTO hook_cursors (hook, last_id, updated_at) VALUES ('legacy-hook', 9, 1000)",
  "INSERT INTO activity (id, type, actor, task_id, project_id, timestamp, data) VALUES (9, 'task.created', 'alice', 11, 7, 1000, '{\"task_id\":\"GILIR-11\"}')",
  "INSERT INTO events (id, timestamp, actor, type, data) VALUES (9, 1000, 'alice', 'task.created', '{\"id\":9,\"timestamp\":1000,\"actor\":\"alice\",\"type\":\"task.created\",\"data\":{}}')",
]

///|
async test "a stamped version alone does not make a database ours" {
  let dir = @fs.tmpdir(prefix="gilir-fake-stamp-")
  defer @fs.rmdir(dir, recursive=true)
  for version in [2, 3] {
    let stamped = "\{dir}/stamped-\{version}.sqlite"
    raw_database(stamped, [
      "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)",
      "INSERT INTO notes (body) VALUES ('keep me')",
      "PRAGMA user_version = \{version}",
    ])
    let before = @fs.read_file(stamped).binary()
    let refused = error_of(() => Store::open(stamped).close())
    match refused {
      Some(@protocol.Conflict(message)) =>
        assert_true(
          message.contains(
            "claims schema version \{version} but is not a gilir database; delete the database file",
          ),
        )
      other => fail("expected a conflict, got \{message_of(other)}")
    }
    assert_eq(@fs.read_file(stamped).binary(), before)
  }

  // Every table but no database_id is equally not ours, and neither is a file
  // whose tables have other definitions.
  let identity = "INSERT INTO store_meta (key, value) VALUES ('database_id', 'x')"
  for version in [2, 3] {
    let base = if version == 2 { v2_schema_ddl() } else { schema_ddl }
    let altered = base.map(fn(sql) {
      sql.replace(old="'in-review', 'done'", new="'in-review', 'done', 'failed'")
    })
    for i, statements in [base, altered + [identity]] {
      let path = "\{dir}/partial-\{version}-\{i}.sqlite"
      raw_database(path, statements + ["PRAGMA user_version = \{version}"])
      let before = @fs.read_file(path).binary()
      let message = message_of(error_of(() => Store::open(path).close()))
      assert_true(
        message.contains(
          "claims schema version \{version} but is not a gilir database",
        ),
      )
      assert_eq(@fs.read_file(path).binary(), before)
    }
  }
}

///|
async test "other and newer schema versions are refused untouched" {
  let dir = @fs.tmpdir(prefix="gilir-version-")
  defer @fs.rmdir(dir, recursive=true)
  let newer = dir + "/newer.sqlite"
  raw_database(newer, ["CREATE TABLE t (x INTEGER)", "PRAGMA user_version = 4"])
  let before = @fs.read_file(newer).binary()
  let message = message_of(error_of(() => Store::open(newer).close()))
  assert_true(
    message.contains(
      "database schema version 4 is newer than supported version 3",
    ),
  )
  assert_eq(@fs.read_file(newer).binary(), before)

  // Version 1 was the scheduler's schema; only version 2 migrates.
  for version in [1, -3] {
    let other = "\{dir}/other-\{version}.sqlite"
    raw_database(other, [
      "CREATE TABLE t (x INTEGER)",
      "PRAGMA user_version = \{version}",
    ])
    let before = @fs.read_file(other).binary()
    let message = message_of(error_of(() => Store::open(other).close()))
    assert_true(
      message.contains(
        "has schema version \{version}, but this gilir needs version 3 and can only migrate from version 2; move or delete the database file",
      ),
    )
    assert_eq(@fs.read_file(other).binary(), before)
  }
}

///|
async test "version 2 databases migrate in place keeping every record" {
  let dir = @fs.tmpdir(prefix="gilir-migrate-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/v2.sqlite"
  raw_database(
    path,
    v2_schema_ddl() + v2_fixture_rows + ["PRAGMA user_version = 2"],
  )

  let store = Store::open(path)
  assert_eq(
    store.query_int("PRAGMA user_version", "version"),
    SCHEMA_VERSION.to_int64(),
  )
  assert_eq(store.database_id(), "v2-fixed-identity")
  let projects = store.list_projects()
  assert_eq(projects.length(), 1)
  assert_eq(projects[0].id, 7L)
  assert_eq(projects[0].name, "Legacy")
  let repos = store.list_repos(None)
  assert_eq(repos.length(), 1)
  assert_eq(repos[0].id, 3L)
  assert_eq(repos[0].path, "/srv/legacy")
  assert_eq(repos[0].project_ids, [7L])
  let task = store.task_by_id(@domain.TaskId::new(11L).unwrap())
  assert_eq(task.title, "Legacy task")
  assert_eq(task.body, "kept body")
  assert_eq(task.priority, @domain.High)
  let detail = store.show(task.id)
  assert_eq(detail.comments.length(), 1)
  assert_eq(detail.comments[0].message, "kept comment")
  assert_eq(detail.sessions.length(), 1)
  assert_eq(detail.sessions[0].id, "s-legacy")
  let dependent = store.show(@domain.TaskId::new(12L).unwrap())
  assert_eq(dependent.blockers, [task.id])
  assert_eq(dependent.task.title, "Dependent task")
  let activity = store.activity_after(0L, 100)
  assert_eq(activity.length(), 1)
  assert_eq(activity[0].id, 9L)
  assert_eq(activity[0].kind, "task.created")
  let events = store.event_envelopes(0L, 100)
  assert_eq(events.length(), 1)
  assert_true(events[0].stringify().contains("\"id\":9"))
  assert_eq(store.hook_cursor("legacy-hook"), (9L, true))
  assert_eq(store.repo_settings(3L), @domain.empty_repo_settings(3L))
  store.close()

  // The upgraded schema is exactly the one a fresh database gets.
  let fresh = dir + "/fresh.sqlite"
  let fresh_store = Store::open(fresh)
  fresh_store.close()
  assert_eq(schema_snapshot(path), schema_snapshot(fresh))

  // Reopening the migrated database keeps the same records.
  let reopened = Store::open(path)
  defer reopened.close()
  assert_eq(reopened.list_projects()[0].name, "Legacy")
  assert_eq(reopened.task_by_id(task.id).body, "kept body")
  assert_eq(reopened.database_id(), "v2-fixed-identity")
  assert_eq(reopened.comments_for_task(task.id)[0].message, "kept comment")
  assert_eq(reopened.activity_after(0L, 100)[0].id, 9L)
}

///|
async test "a failed version 2 upgrade rolls back and leaves version 2 intact" {
  let dir = @fs.tmpdir(prefix="gilir-migrate-fail-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/v2.sqlite"
  raw_database(
    path,
    v2_schema_ddl() +
    v2_fixture_rows +
    [
      "PRAGMA user_version = 2",
      // The second migration table's name already exists with another shape,
      // so the first CREATE succeeds and the second fails midway.
      "CREATE TABLE repo_env_files (bogus TEXT)",
    ],
  )
  let refused = error_of(() => Store::open(path).close())
  assert_true(refused is Some(_))
  assert_eq(raw_int(path, "PRAGMA user_version"), 2L)
  assert_eq(
    raw_int(
      path,
      "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'repo_settings'",
    ),
    0L,
  )
  assert_eq(
    raw_int(
      path,
      "SELECT count(*) FROM tasks WHERE seq = 11 AND title = 'Legacy task'",
    ),
    1L,
  )
  assert_eq(
    raw_int(
      path,
      "SELECT count(*) FROM comments WHERE id = 5 AND message = 'kept comment'",
    ),
    1L,
  )
  assert_eq(raw_int(path, "SELECT count(*) FROM events WHERE id = 9"), 1L)
  assert_eq(
    raw_int(path, "SELECT count(*) FROM task_dependencies WHERE task_id = 12 AND depends_on_id = 11"),
    1L,
  )
  assert_eq(
    raw_text(path, "SELECT value FROM store_meta WHERE key = 'database_id'"),
    "v2-fixed-identity",
  )
  assert_eq(
    raw_int(
      path,
      "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'repo_env_files' AND sql LIKE '%bogus%'",
    ),
    1L,
  )
  // Once the conflicting object is gone, the same database upgrades cleanly.
  raw_database(path, ["DROP TABLE repo_env_files"])
  let store = Store::open(path)
  defer store.close()
  assert_eq(
    store.query_int("PRAGMA user_version", "version"),
    SCHEMA_VERSION.to_int64(),
  )
  assert_eq(store.list_projects()[0].name, "Legacy")
  assert_eq(
    store.comments_for_task(@domain.TaskId::new(11L).unwrap()).length(),
    1,
  )
}

///|
async test "a fresh database is stamped and gets a durable random id" {
  let dir = @fs.tmpdir(prefix="gilir-fresh-")
  defer @fs.rmdir(dir, recursive=true)
  let first = Store::open(dir + "/a.sqlite")
  let first_id = first.database_id()
  assert_eq(
    first.query_int("PRAGMA user_version", "version"),
    SCHEMA_VERSION.to_int64(),
  )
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
    store.exec("INSERT INTO repos (path) VALUES ('/srv/integrity')")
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
  assert_eq(task.status, Todo)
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
  let session_insert = fn(values : String) {
    "INSERT INTO sessions (task_id, id, url, worktree, created_at) VALUES (\{seq}, \{values}, 1)"
  }
  let rejected = [
    task_insert("status", "'todo.queued'"),
    task_insert("status", "'failed'"),
    task_insert("priority", "'critical'"),
    task_insert("worktree", "'  '"),
    session_insert("'  ', '', NULL"),
    session_insert("'ses_x', '', ' '"),
    "INSERT INTO events (id, timestamp, actor, type, data) VALUES (900, 1, ' ', 'x', '{}')",
    "INSERT INTO activity (type, actor, timestamp) VALUES ('', 'user', 1)",
    "INSERT INTO repo_settings (repo_id, cpu) VALUES (1, 0)",
    "INSERT INTO repo_env_files (repo_id, path, content) VALUES (1, '', 'x')",
  ]
  for sql in rejected {
    let error = error_of(() => store.exec(sql))
    if !(error is Some(@protocol.Invalid(_))) {
      fail(
        "expected \{sql} to be rejected as invalid, got \{message_of(error)}",
      )
    }
  }
  for status in @domain.all_statuses() {
    store.exec(task_insert("status", "'\{status.to_string()}'"))
  }
  store.exec(task_insert("priority", "'urgent'"))
  store.exec(task_insert("worktree", "'/tmp/wt'"))
  store.exec(session_insert("'ses_ok', '', NULL"))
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
      let _ = store.list_tasks()
    })
    is Some(@protocol.Internal(_)),
  )
  // A timestamp the display formatter cannot represent is corruption too.
  store.exec("UPDATE tasks SET status_since = 9223372036854775807")
  assert_true(
    error_of(() => {
      let _ = store.task_by_id(task.id)
    })
    is Some(@protocol.Internal(_)),
  )
  store.exec("UPDATE tasks SET status_since = \{max_timestamp}")
  assert_eq(store.task_by_id(task.id).status_since, max_timestamp)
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
