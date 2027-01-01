///|
/// The port's own SQLite schema. Internally task IDs are integers; `GILIR-n`
/// is formatted only at the API/CLI boundary.
///
/// `PRAGMA user_version` is the schema marker. `Store::open` refuses, without
/// writing a byte, any database with a version other than 2 or 3 and any
/// non-empty database without one. Version 2 replaced the scheduler's attempts,
/// queue settings and nested statuses, which have no counterpart here, so a
/// version 1 database still has to be moved aside.
///
/// Additive changes migrate in place. Version 3 adds the repository settings
/// tables (`repo_settings` and `repo_env_files`) without touching any existing
/// table; `Store::open` creates them and stamps version 3 in one transaction,
/// so a failed upgrade leaves a working version 2 database. A migrated database
/// has exactly the schema a fresh version 3 database gets. There is no general
/// migration framework: each additive version gets one explicit step.
///
/// Two append-only feeds are written together by `Store::append_event`:
///
/// - `activity` is the canonical audit feed. Hooks (`activity_after`, hook
///   cursors, `latest_activity_id`) and `task show` read it.
/// - `events` is the SSE wire feed. It stores each row's ready-to-send JSON
///   envelope so `/api/v1/events` replays after `Last-Event-ID` without
///   re-encoding (`event_envelopes`).
///
/// Every `events` row reuses the id of the `activity` row written in the same
/// transaction, so the feeds share one cursor space with no gaps or drift.
pub const SCHEMA_VERSION : Int32 = 3

///|
/// The schema version this release upgrades from.
let previous_schema_version : Int32 = 2

///|
/// Connection settings applied on every open, after the read-only schema
/// checks. SQLite's default `synchronous=FULL` is kept on purpose: a commit
/// that returned must survive a power loss, as on main.
///
/// `journal_mode=WAL` is deliberately *not* here: switching it rewrites the
/// file header, so it is applied only once the file is known to be ours (see
/// `Store::open`). A refused or failed open therefore leaves the journal mode
/// alone.
pub let connection_pragmas : Array[String] = [
  "PRAGMA busy_timeout=5000", "PRAGMA foreign_keys=ON",
]

///|
pub let journal_pragma : String = "PRAGMA journal_mode=WAL"

///|
/// Table definitions present since version 2, keyed by table name, in
/// dependency order. These bodies are frozen: changing an existing table would
/// mean a new additive version and a migration step instead.
let v2_table_definitions : Array[(String, String)] = [
  (
    "projects", "(id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL CHECK (length(trim(name)) > 0), UNIQUE (name)) STRICT",
  ),
  (
    "repos", "(id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL CHECK (length(trim(path)) > 0), UNIQUE (path)) STRICT",
  ),
  (
    "project_repos", "(project_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, PRIMARY KEY (project_id, repo_id), FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE RESTRICT, FOREIGN KEY (repo_id) REFERENCES repos(id) ON DELETE RESTRICT) STRICT",
  ),
  (
    "tasks", "(seq INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, title TEXT NOT NULL CHECK (length(trim(title)) > 0), body TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'backlog' CHECK (status IN ('backlog', 'todo', 'in-progress', 'blocked', 'in-review', 'done')), status_detail TEXT NOT NULL DEFAULT '', status_since INTEGER NOT NULL, priority TEXT NOT NULL DEFAULT 'medium' CHECK (priority IN ('low', 'medium', 'high', 'urgent')), worktree TEXT CHECK (worktree IS NULL OR length(trim(worktree)) > 0), created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, UNIQUE (seq, project_id), FOREIGN KEY (project_id, repo_id) REFERENCES project_repos(project_id, repo_id) ON DELETE RESTRICT) STRICT",
  ),
  (
    "task_dependencies", "(task_id INTEGER NOT NULL, depends_on_id INTEGER NOT NULL, project_id INTEGER NOT NULL, created_at INTEGER NOT NULL, PRIMARY KEY (task_id, depends_on_id), CHECK (task_id <> depends_on_id), FOREIGN KEY (task_id, project_id) REFERENCES tasks(seq, project_id) ON DELETE RESTRICT, FOREIGN KEY (depends_on_id, project_id) REFERENCES tasks(seq, project_id) ON DELETE RESTRICT) STRICT",
  ),
  (
    "sessions", "(seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL, id TEXT NOT NULL CHECK (length(trim(id)) > 0), url TEXT NOT NULL DEFAULT '', worktree TEXT CHECK (worktree IS NULL OR length(trim(worktree)) > 0), created_at INTEGER NOT NULL, UNIQUE (task_id, id), FOREIGN KEY (task_id) REFERENCES tasks(seq) ON DELETE RESTRICT) STRICT",
  ),
  (
    "activity", "(id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL CHECK (length(trim(type)) > 0), actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), task_id INTEGER, project_id INTEGER, timestamp INTEGER NOT NULL, data TEXT NOT NULL DEFAULT '{}') STRICT",
  ),
  (
    "events", "(id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp INTEGER NOT NULL, actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), type TEXT NOT NULL CHECK (length(trim(type)) > 0), data TEXT NOT NULL) STRICT",
  ),
  (
    "comments", "(id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL, actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), message TEXT NOT NULL CHECK (length(trim(message)) > 0), created_at INTEGER NOT NULL, edited_at INTEGER, removed_at INTEGER, FOREIGN KEY (task_id) REFERENCES tasks(seq) ON DELETE RESTRICT) STRICT",
  ),
  (
    "hook_cursors", "(hook TEXT PRIMARY KEY CHECK (length(trim(hook)) > 0), last_id INTEGER NOT NULL DEFAULT 0 CHECK (last_id >= 0), updated_at INTEGER NOT NULL) STRICT",
  ),
  (
    "store_meta", "(key TEXT PRIMARY KEY CHECK (length(trim(key)) > 0), value TEXT NOT NULL) STRICT",
  ),
]

///|
/// Tables added by version 3: per-repository settings and whole env files.
/// Both cascade from a successful repository removal. Scalar settings are one
/// lazy row; absent means all defaults.
let settings_table_definitions : Array[(String, String)] = [
  (
    "repo_settings", "(repo_id INTEGER PRIMARY KEY, setup TEXT NOT NULL DEFAULT '', cpu REAL CHECK (cpu IS NULL OR cpu > 0), memory REAL CHECK (memory IS NULL OR memory > 0), disk REAL CHECK (disk IS NULL OR disk > 0), FOREIGN KEY (repo_id) REFERENCES repos(id) ON DELETE CASCADE) STRICT",
  ),
  (
    "repo_env_files", "(repo_id INTEGER NOT NULL, path TEXT NOT NULL CHECK (length(path) > 0), content TEXT NOT NULL, PRIMARY KEY (repo_id, path), FOREIGN KEY (repo_id) REFERENCES repos(id) ON DELETE CASCADE) STRICT",
  ),
]

///|
/// Every current table in dependency order.
let table_definitions : Array[(String, String)] = {
  let all : Array[(String, String)] = []
  for entry in v2_table_definitions {
    all.push(entry)
  }
  for entry in settings_table_definitions {
    all.push(entry)
  }
  all
}

///|
/// Indexes and append-only triggers.
let schema_objects : Array[String] = [
  "CREATE INDEX IF NOT EXISTS idx_project_repos_repo ON project_repos (repo_id)",
  "CREATE INDEX IF NOT EXISTS idx_tasks_project ON tasks (project_id)", "CREATE INDEX IF NOT EXISTS idx_tasks_repo ON tasks (repo_id)",
  "CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks (status)", "CREATE INDEX IF NOT EXISTS idx_tasks_priority ON tasks (priority)",
  "CREATE INDEX IF NOT EXISTS idx_dependencies_blocker ON task_dependencies (depends_on_id)",
  "CREATE INDEX IF NOT EXISTS idx_sessions_task ON sessions (task_id, seq)", "CREATE INDEX IF NOT EXISTS idx_activity_task ON activity (task_id, id)",
  "CREATE INDEX IF NOT EXISTS idx_events_id ON events (id)", "CREATE INDEX IF NOT EXISTS idx_comments_task ON comments (task_id, id)",
  "CREATE TRIGGER IF NOT EXISTS events_append_only_update BEFORE UPDATE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END",
  "CREATE TRIGGER IF NOT EXISTS events_append_only_delete BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END",
  "CREATE TRIGGER IF NOT EXISTS activity_append_only_update BEFORE UPDATE ON activity BEGIN SELECT RAISE(ABORT, 'activity is append-only'); END",
  "CREATE TRIGGER IF NOT EXISTS activity_append_only_delete BEFORE DELETE ON activity BEGIN SELECT RAISE(ABORT, 'activity is append-only'); END",
]

///|
fn table_statements(
  definitions : Array[(String, String)],
) -> Array[String] {
  let statements : Array[String] = []
  for entry in definitions {
    let (name, body) = entry
    statements.push("CREATE TABLE \{name} \{body}")
  }
  statements
}

///|
/// The statements version 3 adds to a version 2 database. Plain CREATE TABLE:
/// an unexpected existing object fails the transaction instead of being
/// silently skipped, so a partial upgrade can never look finished.
let migration_v3_ddl : Array[String] = table_statements(settings_table_definitions)

///|
/// The full DDL for a fresh database: tables, indexes and triggers. It never
/// writes rows; seeding happens in `Store::open`'s creation transaction.
pub let schema_ddl : Array[String] = {
  let statements = table_statements(table_definitions)
  for statement in schema_objects {
    statements.push(statement)
  }
  statements
}
