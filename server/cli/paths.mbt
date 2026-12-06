///|
/// Path resolution for the service. Gilir is a per-user singleton under
/// `$XDG_DATA_HOME/gilir` (or `~/.local/share/gilir`), and the database path is
/// the `--db` override, then `GILIR_DB`, then `<data dir>/gilir.sqlite`.
///
/// The environment is read through pure helpers so the rules can be tested
/// without touching the process environment: only an *absolute* XDG data home
/// is honoured (a relative one is meaningless to a detached service), and a
/// relative database path is resolved against the working directory before it
/// is prepared.

///|
/// Resolve the per-user data directory, ignoring a relative `XDG_DATA_HOME`.
/// `data_home` is the raw environment value and `home` is `$HOME`.
pub fn data_dir_from(data_home : String?, home : String?) -> String raise @protocol.AppError {
  let base = match data_home {
    Some(value) if value.has_prefix("/") => clean_path(value + "/gilir")
    _ =>
      match home {
        Some(value) if value.has_prefix("/") =>
          clean_path(value + "/.local/share/gilir")
        Some(_) => raise @protocol.Internal("HOME must be an absolute path")
        None => raise @protocol.Internal("HOME is not set")
      }
  }
  base
}

///|
pub fn data_dir() -> String raise @protocol.AppError {
  data_dir_from(
    @env.get_env_var("XDG_DATA_HOME"),
    @env.get_env_var("HOME"),
  )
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
    raise @protocol.Internal("cannot resolve database path \{path}: the working directory is unknown")
  }
  clean_path(if cwd.has_suffix("/") { cwd + path } else { cwd + "/" + path })
}

///|
/// Collapse `.` and `..` segments and duplicate slashes. The result always
/// starts with `/`, since every caller passes an absolute path.
fn clean_path(path : String) -> String {
  let segments : Array[String] = []
  for raw in path.split("/") {
    let segment = raw.to_owned()
    if segment.length() == 0 || segment == "." {
      continue
    } else if segment == ".." {
      if segments.length() > 0 {
        let _ = segments.pop()
      }
    } else {
      segments.push(segment)
    }
  }
  "/" + segments.join("/")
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
/// unopened path; `prepare_database` then creates and canonicalises it.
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
/// Local URL for reaching a service bound to `host`. Wildcard binds, in any
/// IPv6 spelling, map to loopback, which the HTTP allowlist always accepts.
pub fn service_url(host : String, port : Int32) -> String {
  let address = match @httpd.normalize_authority(host) {
    "0.0.0.0" => "127.0.0.1"
    "[::]" => "[::1]"
    _ => host
  }
  "http://\{address}:\{port}"
}

///|
/// Create the data directory (0700) so managed-service state, log and lock
/// files can be written there.
pub async fn ensure_data_dir() -> String raise @protocol.AppError {
  let dir = data_dir()
  @fs.mkdir(dir, permission=0o700, recursive=true, allow_exist=true) catch {
    _ => raise @protocol.Internal("cannot create data directory \{dir}")
  }
  dir
}

///|
/// Create the database's parent directory (0700) and the database file
/// (0600) when missing, then return the canonical path with symlinks resolved.
/// An existing file keeps its mode, and SQLite gives the `-wal` and `-shm`
/// sidecars the main file's permissions.
pub async fn prepare_database(flag : String?) -> String raise @protocol.AppError {
  let cwd = match @env.current_dir() {
    Some(dir) => dir
    None => ""
  }
  // An empty `GILIR_DB` means unset, as in main. The data directory is only
  // resolved for the default, so an absolute `--db`/`GILIR_DB` works even with
  // `HOME` unset.
  let env_db = match @env.get_env_var("GILIR_DB") {
    Some(value) if value.length() > 0 => Some(value)
    _ => None
  }
  let path = database_path_from(flag, env_db, cwd, data_dir)
  let parent = parent_path(path)
  if parent != "." {
    @fs.mkdir(parent, permission=0o700, recursive=true, allow_exist=true) catch {
      _ => raise @protocol.Internal("create database directory: \{parent}")
    }
  }
  // Create exclusively, as main does: a missing file is made with 0600, while
  // an existing database (even a read-only one) is left untouched. A dangling
  // symlink must fail here rather than create its target.
  let created : @fs.File? = try Some(
    @fs.open(
      path,
      mode=@fs.Mode::ReadWrite,
      create_mode=@fs.CreateMode::CreateNew,
      permission=0o600,
    ),
  ) catch {
    _ => None
  }
  match created {
    Some(file) => file.close()
    None =>
      // The file already existed; anything else surfaces from `realpath`.
      if !(@fs.exists(path) catch { _ => false }) {
        raise @protocol.Internal("create database: \{path}")
      }
  }
  let canonical = @fs.realpath(path) catch {
    _ => raise @protocol.Internal("resolve database path: \{path}")
  }
  canonical
}

///|
pub async fn acquire_lock(path : String) -> @fs.File raise @protocol.AppError {
  let file = @fs.open(
    path,
    mode=@fs.Mode::ReadWrite,
    create_mode=@fs.CreateMode::OpenOrCreate,
    permission=0o600,
  ) catch {
    _ => raise @protocol.Internal("cannot open lock file \{path}")
  }
  let locked = file.try_lock(@fs.Lock::Exclusive) catch { _ => false }
  if !locked {
    file.close()
    raise @protocol.Conflict("another Gilir instance holds \{path}")
  }
  file
}
