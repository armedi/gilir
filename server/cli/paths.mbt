///|
/// Platform-neutral data directory resolution. Gilir is a per-user singleton
/// under `$XDG_DATA_HOME/gilir` (or `~/.local/share/gilir`).
pub fn data_dir() -> String raise @protocol.AppError {
  match @env.get_env_var("XDG_DATA_HOME") {
    Some(value) if value.trim().length() > 0 =>
      value.trim().to_string() + "/gilir"
    _ => {
      let home = match @env.get_env_var("HOME") {
        Some(value) if value.trim().length() > 0 => value.trim().to_string()
        _ => raise @protocol.Internal("HOME is not set")
      }
      home + "/.local/share/gilir"
    }
  }
}

///|
pub async fn ensure_data_dir() -> String raise @protocol.AppError {
  let dir = data_dir()
  @fs.mkdir(dir, permission=0o755, recursive=true, allow_exist=true) catch {
    _ => raise @protocol.Internal("cannot create data directory \{dir}")
  }
  dir
}

///|
pub async fn acquire_lock(path : String) -> @fs.File raise @protocol.AppError {
  let file = @fs.open(
    path,
    mode=@fs.Mode::ReadWrite,
    create_mode=@fs.CreateMode::OpenOrCreate,
    permission=0o644,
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
