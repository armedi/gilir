///|
/// The port's own SQLite schema. Internally task IDs are integers; `GILIR-n`
/// is formatted only at the API/CLI boundary.
///
/// `PRAGMA user_version` is the schema marker. `Store::open` refuses, without
/// writing a byte, any database whose version it does not know and any
/// non-empty database without a version, unless that database is
/// demonstrably an earlier unversioned port database (see `schema_tables`).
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
pub const SCHEMA_VERSION : Int32 = 1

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
/// Every table a current port database carries. An unversioned database is
/// adopted only when all of them exist and it recorded a `database_id`.
pub let schema_tables : Array[String] = [
  "projects", "repos", "project_repos", "tasks", "task_dependencies", "dispatch_attempts",
  "sessions", "activity", "events", "comments", "hook_cursors", "queue_settings",
  "store_meta",
]

///|
/// The tables the first port release already had. `comments` came later, so an
/// unversioned database is adopted when it carries these; adoption creates the
/// missing ones and materializes their rows once.
pub let legacy_schema_tables : Array[String] = [
  "projects", "repos", "project_repos", "tasks", "task_dependencies", "dispatch_attempts",
  "sessions", "activity", "events", "hook_cursors", "queue_settings", "store_meta",
]

///|
/// Table definitions keyed by table name, in dependency order. Timestamps are
/// epoch milliseconds; they are validated on read (`column_timestamp`), not by
/// CHECKs, so a corrupt value is reported where it is used.
let table_definitions : Array[(String, String)] = [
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
    "tasks", "(seq INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, repo_id INTEGER NOT NULL, title TEXT NOT NULL CHECK (length(trim(title)) > 0), body TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'backlog' CHECK (status IN ('backlog', 'todo.queued', 'todo.changes_requested', 'todo.unblocked', 'in-progress.starting', 'in-progress.running', 'in-progress.settling', 'waiting.input', 'waiting.idle', 'blocked.manual', 'blocked.timeout_input', 'blocked.timeout_idle', 'failed', 'in-review', 'done')), status_detail TEXT NOT NULL DEFAULT '', status_since INTEGER NOT NULL, priority TEXT NOT NULL DEFAULT 'medium' CHECK (priority IN ('low', 'medium', 'high', 'urgent')), worktree TEXT CHECK (worktree IS NULL OR length(trim(worktree)) > 0), created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, UNIQUE (seq, project_id), FOREIGN KEY (project_id, repo_id) REFERENCES project_repos(project_id, repo_id) ON DELETE RESTRICT) STRICT",
  ),
  (
    "task_dependencies", "(task_id INTEGER NOT NULL, depends_on_id INTEGER NOT NULL, project_id INTEGER NOT NULL, created_at INTEGER NOT NULL, PRIMARY KEY (task_id, depends_on_id), CHECK (task_id <> depends_on_id), FOREIGN KEY (task_id, project_id) REFERENCES tasks(seq, project_id) ON DELETE RESTRICT, FOREIGN KEY (depends_on_id, project_id) REFERENCES tasks(seq, project_id) ON DELETE RESTRICT) STRICT",
  ),
  (
    "dispatch_attempts", "(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE CHECK (length(trim(id)) > 0), task_id INTEGER NOT NULL, repo_path TEXT NOT NULL CHECK (length(trim(repo_path)) > 0), server_url TEXT NOT NULL CHECK (length(trim(server_url)) > 0), server_pid INTEGER NOT NULL CHECK (server_pid > 0), state TEXT NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved', 'success', 'failure', 'abandoned')), outcome TEXT CHECK (outcome IS NULL OR outcome IN ('success', 'failure', 'abandoned')), detail TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL, finished_at INTEGER, prompt_claimed_at INTEGER, FOREIGN KEY (task_id) REFERENCES tasks(seq) ON DELETE RESTRICT) STRICT",
  ),
  (
    "sessions", "(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE CHECK (length(trim(id)) > 0), url TEXT NOT NULL CHECK (length(trim(url)) > 0), state TEXT NOT NULL, attempt_id TEXT NOT NULL, worktree TEXT CHECK (worktree IS NULL OR length(trim(worktree)) > 0), created_at INTEGER NOT NULL, FOREIGN KEY (attempt_id) REFERENCES dispatch_attempts(id) ON DELETE RESTRICT) STRICT",
  ),
  (
    "activity", "(id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL CHECK (length(trim(type)) > 0), actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), task_id INTEGER, project_id INTEGER, timestamp INTEGER NOT NULL, data TEXT NOT NULL DEFAULT '{}') STRICT",
  ),
  (
    "events", "(id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp INTEGER NOT NULL, actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), type TEXT NOT NULL CHECK (length(trim(type)) > 0), data TEXT NOT NULL) STRICT",
  ),
  (
    "comments", "(id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL, actor TEXT NOT NULL CHECK (length(trim(actor)) > 0), message TEXT NOT NULL CHECK (length(trim(message)) > 0), purpose TEXT NOT NULL DEFAULT 'comment', created_at INTEGER NOT NULL, edited_at INTEGER, removed_at INTEGER, FOREIGN KEY (task_id) REFERENCES tasks(seq) ON DELETE RESTRICT) STRICT",
  ),
  (
    "hook_cursors", "(hook TEXT PRIMARY KEY CHECK (length(trim(hook)) > 0), last_id INTEGER NOT NULL DEFAULT 0 CHECK (last_id >= 0), updated_at INTEGER NOT NULL) STRICT",
  ),
  (
    "queue_settings", "(id INTEGER PRIMARY KEY CHECK (id = 1), paused INTEGER NOT NULL DEFAULT 0 CHECK (paused IN (0, 1)), max_concurrency INTEGER NOT NULL DEFAULT 1 CHECK (max_concurrency > 0), updated_at INTEGER NOT NULL) STRICT",
  ),
  (
    "store_meta", "(key TEXT PRIMARY KEY CHECK (length(trim(key)) > 0), value TEXT NOT NULL) STRICT",
  ),
]

///|
/// Indexes and append-only triggers. They are dropped with their table, so
/// adoption re-runs them after rebuilding the tables.
let schema_objects : Array[String] = [
  "CREATE INDEX IF NOT EXISTS idx_project_repos_repo ON project_repos (repo_id)",
  "CREATE INDEX IF NOT EXISTS idx_tasks_project ON tasks (project_id)", "CREATE INDEX IF NOT EXISTS idx_tasks_repo ON tasks (repo_id)",
  "CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks (status)", "CREATE INDEX IF NOT EXISTS idx_tasks_priority ON tasks (priority)",
  "CREATE INDEX IF NOT EXISTS idx_dependencies_blocker ON task_dependencies (depends_on_id)",
  "CREATE INDEX IF NOT EXISTS idx_attempts_task ON dispatch_attempts (task_id, state)",
  "CREATE UNIQUE INDEX IF NOT EXISTS idx_attempts_one_reserved_per_task ON dispatch_attempts (task_id) WHERE state = 'reserved'",
  "CREATE INDEX IF NOT EXISTS idx_sessions_attempt ON sessions (attempt_id)", "CREATE INDEX IF NOT EXISTS idx_activity_task ON activity (task_id, id)",
  "CREATE INDEX IF NOT EXISTS idx_events_id ON events (id)", "CREATE INDEX IF NOT EXISTS idx_comments_task ON comments (task_id, id)",
  "CREATE TRIGGER IF NOT EXISTS events_append_only_update BEFORE UPDATE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END",
  "CREATE TRIGGER IF NOT EXISTS events_append_only_delete BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END",
  "CREATE TRIGGER IF NOT EXISTS activity_append_only_update BEFORE UPDATE ON activity BEGIN SELECT RAISE(ABORT, 'activity is append-only'); END",
  "CREATE TRIGGER IF NOT EXISTS activity_append_only_delete BEFORE DELETE ON activity BEGIN SELECT RAISE(ABORT, 'activity is append-only'); END",
]

///|
/// The definition of `table`, read back from the file it lives in.
pub fn table_definition(table : String) -> String? {
  for entry in table_definitions {
    let (name, body) = entry
    if name == table {
      return Some(body)
    }
  }
  None
}

///|
/// The DDL for one table. A fresh database issues all of them; adoption issues
/// it per table after rebuilding that table.
pub fn create_table_sql(table : String) -> String raise AppError {
  match table_definition(table) {
    Some(body) => "CREATE TABLE IF NOT EXISTS \{table} \{body}"
    None => raise @protocol.Internal("unknown table \{table}")
  }
}

///|
/// The full DDL for a fresh database: tables, indexes and triggers. It never
/// writes rows; seeding happens in `Store::open`'s creation transaction.
pub let schema_ddl : Array[String] = {
  let statements : Array[String] = []
  for entry in table_definitions {
    let (name, body) = entry
    statements.push("CREATE TABLE IF NOT EXISTS \{name} \{body}")
  }
  for statement in schema_objects {
    statements.push(statement)
  }
  statements
}
