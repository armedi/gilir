///|
/// Files on disk: the data directory, the database, the singleton service
/// files and the advisory locks that guard them.
///
/// Path resolution follows main's `cmd/gilir`: the data directory is an
/// absolute `XDG_DATA_HOME` (else `$HOME/.local/share`) with `gilir` appended,
/// and the database is the `--db` override, then `GILIR_DB`, then
/// `<data dir>/gilir.sqlite`. A relative XDG data home is meaningless to a
/// detached service and is ignored, and a relative database path is made
/// absolute against the working directory before it is prepared.
///
/// The environment is read through pure helpers so the rules can be tested
/// without touching the process environment.

///|
/// The platform data root, as main's `dataDir`: an absolute `XDG_DATA_HOME`,
/// else `$HOME/.local/share`. A relative `XDG_DATA_HOME` is ignored, per the
/// XDG spec, and a `HOME` that is not absolute is reported rather than used.
/// `data_home` is the raw environment value and `home` is `$HOME`; both are
/// passed in so the rule is testable.
pub fn data_root_from(
  data_home : String?,
  home : String?,
) -> String raise @protocol.AppError {
  match data_home {
    Some(value) if value.has_prefix("/") => clean_path(value)
    _ =>
      match home {
        Some(value) if value.has_prefix("/") =>
          clean_path(value + "/.local/share")
        Some(_) => raise @protocol.Internal("HOME must be an absolute path")
        // Main's `os.UserHomeDir` fails with `$HOME is not defined` and every
        // caller wraps it; the service path prepends `locate data directory`.
        None => raise @protocol.Internal("$HOME is not defined")
      }
  }
}

///|
/// The per-user Gilir directory: `<data root>/gilir`.
pub fn data_dir_from(
  data_home : String?,
  home : String?,
) -> String raise @protocol.AppError {
  clean_path(data_root_from(data_home, home) + "/gilir")
}

///|
pub fn data_dir() -> String raise @protocol.AppError {
  data_dir_from(
    @env.get_env_var("XDG_DATA_HOME"),
    @env.get_env_var("HOME"),
  )
}

///|
/// The singleton managed-service files. They live in the user data directory
/// rather than beside the database, so one service is managed per user and a
/// foreground `gilir serve` never touches them.
priv struct ServicePaths {
  dir : String
  hooks_dir : String
  state : String
  log : String
  op_lock : String
}

///|
fn service_paths() -> ServicePaths raise @protocol.AppError {
  let dir = data_dir()
  {
    dir,
    hooks_dir: dir + "/hooks",
    state: dir + "/service.json",
    log: dir + "/service.log",
    op_lock: dir + "/service.lock",
  }
}

///|
/// Create the service directory (0700) so the state, log and operation lock
/// can be written there.
async fn ServicePaths::prepare(self : ServicePaths) -> Unit raise @protocol.AppError {
  @fs.mkdir(self.dir, permission=0o700, recursive=true, allow_exist=true) catch {
    error =>
      raise @protocol.Internal(
        "create service directory: \{os_cause("mkdir", self.dir, error)}",
      )
  }
}

///|
/// Lexically clean an absolute or relative slash path, as `filepath.Clean`.
fn clean_path(path : String) -> String {
  let rooted = path.has_prefix("/")
  let parts : Array[String] = []
  for part in path.split("/") {
    match part.to_owned() {
      "" | "." => ()
      ".." =>
        if parts.length() > 0 && parts[parts.length() - 1] != ".." {
          let _ = parts.pop()
        } else if !rooted {
          parts.push("..")
        }
      other => parts.push(other)
    }
  }
  let joined = parts.join("/")
  if rooted {
    "/" + joined
  } else if joined.length() == 0 {
    "."
  } else {
    joined
  }
}

///|
/// Make `path` absolute against `cwd`, mirroring `filepath.Abs`: an already
/// absolute path is cleaned (`.`/`..` segments) but otherwise unchanged, and a
/// relative path joins the working directory. Home expansion is deliberately
/// not done; a shell expands `~` before the CLI sees it.
pub fn absolute_path(path : String, cwd : String) -> String raise @protocol.AppError {
  if path.has_prefix("/") {
    return clean_path(path)
  }
  if cwd.length() == 0 || !cwd.has_prefix("/") {
    raise @protocol.Internal(
      "cannot resolve database path \{path}: the working directory is unknown",
    )
  }
  clean_path(if cwd.has_suffix("/") { cwd + path } else { cwd + "/" + path })
}

///|
/// The directory part of a path, or `.` when there is none.
pub fn parent_path(path : String) -> String {
  match path.rev_find("/") {
    Some(0) => "/"
    Some(at) => path[:at].to_owned()
    None => "."
  }
}

///|
/// Resolve the database path from the override, environment and data
/// directory, making a relative path absolute against `cwd`. This is the
/// unopened path; `prepare_database` then creates and canonicalises it. The
/// data directory is only resolved for the default, so an absolute override
/// works with `HOME` unset.
pub fn database_path_from(
  flag : String?,
  gilir_db : String?,
  cwd : String,
  data_dir : () -> String raise @protocol.AppError,
) -> String raise @protocol.AppError {
  match flag {
    Some(path) => absolute_path(path, cwd)
    None =>
      match gilir_db {
        Some(path) if path.length() > 0 => absolute_path(path, cwd)
        _ => data_dir() + "/gilir.sqlite"
      }
  }
}

///|
/// The database path from `override`, `GILIR_DB`, or the data directory.
fn database_path(requested : String) -> String raise @protocol.AppError {
  let cwd = match @env.current_dir() {
    Some(dir) => dir
    None => ""
  }
  // An empty `GILIR_DB` means unset, as in main.
  let env_db = match @env.get_env_var("GILIR_DB") {
    Some(value) if value.length() > 0 => Some(value)
    _ => None
  }
  let flag = if requested.length() > 0 { Some(requested) } else { None }
  database_path_from(flag, env_db, cwd, data_dir)
}

///|
/// Resolve the database path (`requested`, else `GILIR_DB`, else the data
/// directory), create its parent directory (0700) and the
/// file (0600) when missing, and return the canonical path with symlinks
/// resolved. An existing file keeps its mode; SQLite gives the -wal and -shm
/// sidecars the main file's permissions. The canonical path is what the lock
/// file, the startup line and the service record use.
async fn prepare_database(requested : String) -> String raise @protocol.AppError {
  let path = database_path(requested)
  let parent = parent_path(path)
  if parent != "." {
    let mkdir_error : Error? = try {
      @fs.mkdir(parent, permission=0o700, recursive=true, allow_exist=true)
      None
    } catch {
      error => Some(error)
    }
    match mkdir_error {
      None => ()
      Some(error) => {
        // `MkdirAll` reports an existing non-directory component as ENOTDIR
        // ("not a directory"); the recursive mkdir here sees EEXIST. Name the
        // real cause when the OS says the path exists for that reason.
        let blocked = block_existing_path(parent) catch { _ => "" }
        let detail = if blocked.length() > 0 {
          "mkdir \{blocked}: not a directory"
        } else {
          os_cause("mkdir", parent, error)
        }
        raise @protocol.Internal("create database directory: \{detail}")
      }
    }
  }
  // Create exclusively, as main does: a missing file is made with 0600, while
  // an existing database (even a read-only one) is left untouched. A dangling
  // symlink must fail here rather than create its target.
  let created : @fs.File? = try {
    Some(
      @fs.open(
        path,
        mode=@fs.Mode::ReadWrite,
        create_mode=@fs.CreateMode::CreateNew,
        permission=0o600,
      ),
    )
  } catch {
    error =>
      if is_exists_error(error) {
        None
      } else {
        raise @protocol.Internal(
          "create database: \{os_cause("open", path, error)}",
        )
      }
  }
  match created {
    Some(file) => file.close()
    None => ()
  }
  @fs.realpath(path) catch {
    error =>
      raise @protocol.Internal(
        "resolve database path: \{os_cause("lstat", path, error)}",
      )
  }
}

///|
/// The outcome of a non-blocking exclusive lock attempt.
priv enum LockAttempt {
  Acquired(@fs.File)
  /// Another open file description holds the lock.
  Held
  /// The lock file could not be opened or locked for another reason.
  Failed(String)
}

///|
/// Take a non-blocking exclusive lock on `path`, creating it 0600. The
/// kernel releases the lock when the file is closed or the process dies; the
/// file itself stays.
async fn lock_file(path : String) -> LockAttempt noraise {
  let file = @fs.open(
    path,
    mode=@fs.Mode::ReadWrite,
    create_mode=@fs.CreateMode::OpenOrCreate,
    permission=0o600,
  ) catch {
    error => return Failed(os_cause("open", path, error))
  }
  let locked = file.try_lock(@fs.Lock::Exclusive) catch {
    error => {
      file.close()
      return Failed(os_cause("flock", path, error))
    }
  }
  if locked {
    Acquired(file)
  } else {
    file.close()
    Held
  }
}

///|
/// Take the operation lock that serializes lifecycle commands.
async fn lock_operations(paths : ServicePaths) -> @fs.File raise @protocol.AppError {
  match lock_file(paths.op_lock) {
    Acquired(file) => file
    Held =>
      raise @protocol.Conflict("another gilir service operation is in progress")
    Failed(cause) => raise @protocol.Internal("lock service state: \{cause}")
  }
}

///|
/// Whether a process currently owns `db_path`. The lock file is probed,
/// never created or unlinked.
async fn database_lock_held(db_path : String) -> Bool noraise {
  let path = db_path + ".lock"
  if !(@fs.exists(path) catch { _ => false }) {
    return false
  }
  match lock_file(path) {
    Acquired(file) => {
      file.close()
      false
    }
    Held => true
    Failed(_) => false
  }
}

///|
/// The record, when `service.json` holds a valid one.
async fn read_record(paths : ServicePaths) -> ServiceRecord? noraise {
  let text = @fs.read_file(paths.state).text() catch { _ => return None }
  decode_record(text)
}

///|
/// Publish the record atomically: a 0600 temporary file in the same
/// directory, renamed over `service.json`, so a concurrent reader sees the old
/// record or the new one and never a partial file.
///
/// The whole publication runs protected from cancellation. A signal can arrive
/// between opening the temporary file and renaming it, and the record is the
/// worker's only identity: an interrupted write must either finish or leave no
/// file behind, never a partial `service.json` or a stray temp file.
async fn write_record(
  paths : ServicePaths,
  record : ServiceRecord,
) -> Unit raise @protocol.AppError {
  let failure : Error? = try {
    @async.protect_from_cancel(async fn() {
      write_record_unsafe(paths, record)
    })
    None
  } catch {
    error => Some(error)
  }
  match failure {
    None => ()
    Some(error) => raise as_app_error(error)
  }
}

///|
/// The publication body. It runs only inside `protect_from_cancel`, so a
/// cancellation cannot abandon it between the operations below.
async fn write_record_unsafe(
  paths : ServicePaths,
  record : ServiceRecord,
) -> Unit raise @protocol.AppError {
  paths.prepare()
  let suffix = random_hex(8) catch {
    Failure(message) =>
      raise @protocol.Internal("create service state: \{message}")
  }
  let temp = paths.dir + "/.gilir-service-" + suffix
  let file = @fs.open(
    temp,
    mode=@fs.Mode::WriteOnly,
    create_mode=@fs.CreateMode::CreateNew,
    permission=0o600,
  ) catch {
    error =>
      raise @protocol.Internal(
        "create service state: \{os_cause("open", temp, error)}",
      )
  }
  // From here on the temp file exists, so every exit path removes it.
  let written : @protocol.AppError? = try {
    @fs.chmod(temp, 0o600) catch {
      error =>
        raise @protocol.Internal(
          "protect service state: \{os_cause("chmod", temp, error)}",
        )
    }
    file.write(encode_record(record)) catch {
      error =>
        raise @protocol.Internal(
          "write service state: \{os_cause("write", temp, error)}",
        )
    }
    None
  } catch {
    error => Some(error)
  }
  file.close()
  let failure = match written {
    Some(error) => Some(error)
    None =>
      try {
        @fs.rename(temp, paths.state, replace=true)
        None
      } catch {
        error =>
          Some(
            @protocol.Internal(
              "publish service state: \{os_cause("rename", temp, error)}",
            ),
          )
      }
  }
  match failure {
    None => ()
    Some(error) => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      raise error
    }
  }
}

///|
/// The first existing component of `path` that is not a directory, or empty
/// when every component is usable. Go's `MkdirAll` names this ENOTDIR.
async fn block_existing_path(path : String) -> String {
  let mut prefix = ""
  let mut blocked = ""
  for part in path.split("/") {
    let segment = part.to_owned()
    if segment.length() == 0 {
      continue
    }
    prefix = prefix + "/" + segment
    let kind = @fs.kind(prefix) catch { _ => break }
    match kind {
      @fs.FileKind::Directory => ()
      @fs.FileKind::Unknown => break
      _ => {
        blocked = prefix
        break
      }
    }
  }
  blocked
}

///|
fn is_exists_error(error : Error) -> Bool {
  match error {
    @os_error.OSError(errno, ..) =>
      @os_error.OSError(errno, context="").is_EEXIST()
    _ => false
  }
}

///|
/// Remove `service.json` unconditionally. Callers hold the operation lock.
async fn remove_record(paths : ServicePaths) -> Unit noraise {
  @fs.remove(paths.state, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// Remove `service.json` only when it still records `instance`, or when it is
/// unreadable. An exiting worker must never discard the record another worker
/// published after its own was lost.
///
/// The check and the removal are one atomic claim: `service.json` is renamed to
/// a private name first, so only one claimant can ever act on a given record
/// and a concurrent publication renames a *new* file into place instead of
/// being deleted. A record that belongs to someone else is restored without
/// ever overwriting a newer publication.
async fn remove_record_if(paths : ServicePaths, instance : String) -> Unit noraise {
  let claim = paths.dir + "/.gilir-service-claim-" + instance
  @fs.rename(paths.state, claim, replace=true) catch {
    _ => return
  }
  let text = @fs.read_file(claim).text() catch { _ => "" }
  if record_owned_by(text, instance) {
    @fs.remove(claim, allow_missing=true) catch {
      _ => ()
    }
    return
  }
  // Not ours: put it back unless a newer record took the name meanwhile.
  @fs.rename(claim, paths.state) catch {
    _ =>
      @fs.remove(claim, allow_missing=true) catch {
        _ => ()
      }
  }
}

///|
/// Whether a worker named `instance` may delete a record with this content:
/// its own record, or one that is not a valid record at all.
fn record_owned_by(text : String, instance : String) -> Bool {
  match decode_record(text) {
    Some(record) => record.instance == instance
    None => true
  }
}

///|
/// `count` random bytes as lowercase hex.
fn random_hex(count : Int) -> String raise Failure {
  match @env.rand(count) {
    Some(bytes) if bytes.length() == count => hex_bytes(bytes)
    _ => raise Failure("no random source")
  }
}

///|
/// The process id of this process.
fn current_pid() -> Int {
  @sys.getpid()
}

///|
/// The tail suffix of `service.log` written since `offset`.
async fn log_tail(path : String, offset : Int64) -> String noraise {
  let file = @fs.open(path, mode=@fs.Mode::ReadOnly) catch { _ => return "" }
  defer file.close()
  let size = file.size() catch { _ => return "" }
  let (start, length) = log_tail_window(size, offset)
  if length <= 0L {
    return ""
  }
  let bytes = file.read_exactly_at(length.to_int(), position=start) catch {
    _ => return ""
  }
  log_tail_suffix(@utf8.decode_lossy(bytes[:]))
}

///|
/// The OS's reason for a failed syscall in Go's `syscall.Errno` spelling:
/// `no such file or directory`, `is a directory`. MoonBit's `OSError` display
/// is `OSError("<call context>: <path>: <reason>")`, and the path is already
/// in the message the caller builds, so only the reason survives here.
fn os_reason(error : Error) -> String {
  let text = match error {
    @os_error.OSError(_) as os => os.to_string()
    _ => error.to_string()
  }
  // Drop the `OSError(` wrapper so its own parentheses are not a separator.
  let inner = if text.has_prefix("OSError(") && text.has_suffix(")") {
    text[8:text.length() - 1]
  } else {
    text
  }
  // Everything before the last `: ` is the call context and the path.
  let reason = match inner.rev_find(": ") {
    Some(at) => inner[at + 2:].to_owned()
    None => inner.to_owned()
  }
  let trimmed = go_trim_space(reason.replace_all(old="\"", new=""))
  // Go's `syscall.Errno` text is lowercase; MoonBit's `strerror` capitalizes.
  if trimmed.length() > 0 {
    trimmed[:1].to_lower().to_owned() + trimmed[1:].to_owned()
  } else {
    trimmed
  }
}

///|
/// An I/O error in Go's `op path: reason` form.
fn os_cause(op : String, path : String, error : Error) -> String {
  match error {
    @os_error.OSError(_) => "\{op} \{path}: \{os_reason(error)}"
    @protocol.Internal(message)
    | @protocol.Invalid(message)
    | @protocol.Conflict(message)
    | @protocol.NotFound(message) => message
    Failure(message) => message
    other => "\{op} \{path}: \{other}"
  }
}

///|
/// The message of any raised error, for embedding as a cause: a protocol
/// error's or failure's own text, otherwise the error's display form.
fn error_text(error : Error) -> String {
  match error {
    @protocol.NotFound(message)
    | @protocol.Invalid(message)
    | @protocol.Conflict(message)
    | @protocol.Internal(message) => message
    Failure(message) => message
    @os_error.OSError(_) => os_reason(error)
    other => other.to_string()
  }
}
