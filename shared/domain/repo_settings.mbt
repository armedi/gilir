///|
/// Per-repository working settings: an optional setup command, optional minimum
/// CPU, memory and disk, and whole env files that are not kept in Git.
///
/// Gilir stores these values and never applies them: it does not run the setup
/// command and does not materialize env files. Everything here is pure so the
/// store, protocol, CLI and dashboard share one path and number rule.

///|
/// One whole env file, identified by a path relative to the repository root.
#derive(Eq, @debug.Debug)
pub(all) struct EnvFile {
  path : String
  content : String
}

///|
/// A repository's complete settings. An empty setup string and absent minimums
/// are the default; every field is optional.
#derive(Eq, @debug.Debug)
pub(all) struct RepoSettings {
  repo_id : Int64
  setup : String
  cpu : Double?
  memory : Double?
  disk : Double?
  env_files : Array[EnvFile]
}

///|
/// A patch field: omitted means keep, an explicit null means clear, and a value
/// replaces the current one.
#derive(Eq, @debug.Debug)
pub(all) enum FieldChange[T] {
  Keep
  Clear
  SetTo(T)
}

///|
/// A partial update of one repository's settings. Env files are upserted whole
/// by destination; removals name destinations to delete.
pub(all) struct RepoSettingsPatch {
  setup : FieldChange[String]
  cpu : FieldChange[Double]
  memory : FieldChange[Double]
  disk : FieldChange[Double]
  env_files : Array[EnvFile]
  remove_env_files : Array[String]
}

///|
pub fn empty_repo_settings(repo_id : Int64) -> RepoSettings {
  {
    repo_id,
    setup: "",
    cpu: None,
    memory: None,
    disk: None,
    env_files: [],
  }
}

///|
/// A minimum in cores or GB must be a positive finite number.
pub fn valid_minimum(value : Double) -> Bool {
  !value.is_nan() && !value.is_inf() && value > 0.0
}

///|
/// Normalize an env file path relative to the repository root. Absolute paths,
/// Windows-style paths, backslashes, embedded NULs, directory-only paths and
/// any path that leaves the repository are rejected. The returned path is
/// canonical: `.` and empty components are dropped and `..` folds lexically.
pub fn normalize_env_path(path : String) -> String? {
  let trimmed = trim_unicode_space(path)
  if trimmed.length() == 0 {
    return None
  }
  if trimmed.has_suffix("/") ||
    trimmed.has_suffix("/.") ||
    trimmed.has_suffix("/..") {
    return None
  }
  for ch in trimmed {
    if ch == '\u{00}' || ch == '\\' {
      return None
    }
  }
  let first = match trimmed.get_char(0) {
    Some(ch) => ch
    None => return None
  }
  if first == '/' {
    return None
  }
  // Reject a Windows drive prefix such as `C:/env` even on POSIX.
  if (first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') {
    match trimmed.get_char(1) {
      Some(':') => return None
      _ => ()
    }
  }
  let parts : Array[String] = []
  for part in trimmed.split("/") {
    let part = part.to_owned()
    if part.length() == 0 || part == "." {
      continue
    }
    if part == ".." {
      if parts.length() == 0 {
        return None
      }
      let _ = parts.pop()
    } else {
      parts.push(part)
    }
  }
  if parts.length() == 0 {
    None
  } else {
    Some(parts.join("/"))
  }
}

///|
/// Validate a patch and return it with env paths normalized. Setup text that
/// is blank clears the setup command; nonblank text is kept exactly. Invalid
/// minimums, unsafe paths, duplicates and a path both set and removed reject
/// the whole patch before anything is written.
pub fn normalize_repo_settings_patch(
  patch : RepoSettingsPatch,
) -> Result[RepoSettingsPatch, String] {
  let setup = match patch.setup {
    Keep => Keep
    Clear => Clear
    SetTo(text) => if is_blank(text) { Clear } else { SetTo(text) }
  }
  let normalize_number = fn(
    name : String,
    change : FieldChange[Double],
  ) -> Result[FieldChange[Double], String] {
    match change {
      Keep | Clear => Ok(change)
      SetTo(value) =>
        if valid_minimum(value) {
          Ok(SetTo(value))
        } else {
          Err(name + " must be a positive number")
        }
    }
  }
  let cpu = match normalize_number("cpu", patch.cpu) {
    Ok(change) => change
    Err(message) => return Err(message)
  }
  let memory = match normalize_number("memory", patch.memory) {
    Ok(change) => change
    Err(message) => return Err(message)
  }
  let disk = match normalize_number("disk", patch.disk) {
    Ok(change) => change
    Err(message) => return Err(message)
  }
  let seen : Map[String, String] = Map([])
  let env_files : Array[EnvFile] = []
  for file in patch.env_files {
    let path = match normalize_env_path(file.path) {
      Some(path) => path
      None =>
        return Err(
          "env file path must be relative to the repository root and stay inside it",
        )
    }
    match seen.get(path) {
      Some(_) => return Err("duplicate env file path \"" + path + "\"")
      None => ()
    }
    seen[path] = "set"
    env_files.push({ path, content: file.content })
  }
  let remove_env_files : Array[String] = []
  for raw in patch.remove_env_files {
    let path = match normalize_env_path(raw) {
      Some(path) => path
      None =>
        return Err(
          "env file path must be relative to the repository root and stay inside it",
        )
    }
    match seen.get(path) {
      Some("set") =>
        return Err(
          "env file path \"" + path + "\" cannot be both set and removed",
        )
      Some(_) => return Err("duplicate env file path \"" + path + "\"")
      None => ()
    }
    seen[path] = "remove"
    remove_env_files.push(path)
  }
  Ok({
    setup,
    cpu,
    memory,
    disk,
    env_files,
    remove_env_files,
  })
}
