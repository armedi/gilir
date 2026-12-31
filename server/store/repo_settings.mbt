///|
/// Per-repository working settings: env file contents, setup command and
/// optional minimum CPU/memory/disk. Settings belong to a repository, not a
/// project, so repos shared across projects agree.
///
/// Env file contents are ordinary stored data, but only `repo_settings` reads
/// them. The change event records which fields and paths changed, never the
/// values, so activity, SSE and hook payloads stay free of contents.

///|
fn compare_setting_text(left : String, right : String) -> Int {
  let a = left.code_units()
  let b = right.code_units()
  let mut i = 0
  while i < a.length() && i < b.length() {
    if a[i] != b[i] {
      return a[i].to_int() - b[i].to_int()
    }
    i = i + 1
  }
  a.length() - b.length()
}

///|
fn applied_minimum(
  current : Double?,
  change : @domain.FieldChange[Double],
) -> Double? {
  match change {
    @domain.Keep => current
    @domain.Clear => None
    @domain.SetTo(value) => Some(value)
  }
}

///|
fn minimum_changed(current : Double?, next : Double?) -> Bool {
  match (current, next) {
    (None, None) => false
    (Some(left), Some(right)) => left != right
    _ => true
  }
}

///|
fn Store::load_repo_settings(
  self : Store,
  repo_id : Int64,
) -> @domain.RepoSettings raise AppError {
  let mut setup = ""
  let mut cpu : Double? = None
  let mut memory : Double? = None
  let mut disk : Double? = None
  let stmt = self.prepare(
    "SELECT setup, cpu, memory, disk FROM repo_settings WHERE repo_id = ?",
  )
  bind_int(stmt, 1, repo_id)
  let failure = try {
    if stmt.step() {
      setup = column_text(stmt, 0)
      cpu = column_opt_real(stmt, 1)
      memory = column_opt_real(stmt, 2)
      disk = column_opt_real(stmt, 3)
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: repository settings read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => ()
  }
  let env_files : Array[@domain.EnvFile] = []
  let files = self.prepare(
    "SELECT path, content FROM repo_env_files WHERE repo_id = ? ORDER BY path",
  )
  bind_int(files, 1, repo_id)
  let file_failure = try {
    while files.step() {
      let file : @domain.EnvFile = {
        path: column_text(files, 0),
        content: column_text(files, 1),
      }
      env_files.push(file)
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: repository env files read failed"))
  }
  Store::finalize(files)
  match file_failure {
    Some(message) => raise @protocol.Internal(message)
    None => ()
  }
  { repo_id, setup, cpu, memory, disk, env_files }
}

///|
/// Read one repository's settings. This is the only operation that returns env
/// file contents.
pub fn Store::repo_settings(
  self : Store,
  repo_id : Int64,
) -> @domain.RepoSettings raise AppError {
  if repo_id <= 0L {
    raise @protocol.Invalid("repository must be a positive ID")
  }
  let _ = self.repo_by_id(repo_id)
  self.load_repo_settings(repo_id)
}

///|
/// Apply a partial update to one repository's settings and append one safe
/// `repo.settings_changed` event when anything actually changed. An empty patch
/// or a no-op is successful and writes nothing.
pub fn Store::update_repo_settings(
  self : Store,
  actor : String,
  repo_id : Int64,
  patch : @domain.RepoSettingsPatch,
) -> Unit raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  if repo_id <= 0L {
    raise @protocol.Invalid("repository must be a positive ID")
  }
  let patch = match @domain.normalize_repo_settings_patch(patch) {
    Ok(value) => value
    Err(message) => raise @protocol.Invalid(message)
  }
  self.with_tx(fn() raise AppError {
    let _ = self.repo_by_id(repo_id)
    let current = self.load_repo_settings(repo_id)
    let next_setup = match patch.setup {
      @domain.Keep => current.setup
      @domain.Clear => ""
      @domain.SetTo(text) => text
    }
    let next_cpu = applied_minimum(current.cpu, patch.cpu)
    let next_memory = applied_minimum(current.memory, patch.memory)
    let next_disk = applied_minimum(current.disk, patch.disk)
    let env_map : Map[String, String] = Map([])
    for file in current.env_files {
      env_map[file.path] = file.content
    }
    let changed_paths : Array[String] = []
    let mark_path = fn(path : String) {
      if !changed_paths.contains(path) {
        changed_paths.push(path)
      }
    }
    for path in patch.remove_env_files {
      if env_map.contains(path) {
        let _ = env_map.remove(path)
        mark_path(path)
      }
    }
    for file in patch.env_files {
      let changed = match env_map.get(file.path) {
        Some(existing) => existing != file.content
        None => true
      }
      if changed {
        env_map[file.path] = file.content
        mark_path(file.path)
      }
    }
    let fields : Array[String] = []
    if next_setup != current.setup {
      fields.push("setup")
    }
    if minimum_changed(current.cpu, next_cpu) {
      fields.push("cpu")
    }
    if minimum_changed(current.memory, next_memory) {
      fields.push("memory")
    }
    if minimum_changed(current.disk, next_disk) {
      fields.push("disk")
    }
    if changed_paths.length() > 0 {
      fields.push("env_files")
    }
    if fields.length() == 0 {
      return
    }
    fields.sort_by(fn(left, right) { compare_setting_text(left, right) })
    changed_paths.sort_by(fn(left, right) { compare_setting_text(left, right) })
    let all_empty = next_setup.length() == 0 &&
      next_cpu is None &&
      next_memory is None &&
      next_disk is None
    if all_empty {
      let stmt = self.prepare("DELETE FROM repo_settings WHERE repo_id = ?")
      bind_int(stmt, 1, repo_id)
      step_write(stmt, "repository settings clear")
    } else {
      let stmt = self.prepare(
        "INSERT INTO repo_settings (repo_id, setup, cpu, memory, disk) VALUES (?, ?, ?, ?, ?) ON CONFLICT(repo_id) DO UPDATE SET setup = excluded.setup, cpu = excluded.cpu, memory = excluded.memory, disk = excluded.disk",
      )
      bind_int(stmt, 1, repo_id)
      bind_text(stmt, 2, next_setup)
      bind_opt_real(stmt, 3, next_cpu)
      bind_opt_real(stmt, 4, next_memory)
      bind_opt_real(stmt, 5, next_disk)
      step_write(stmt, "repository settings write")
    }
    for path in patch.remove_env_files {
      let stmt = self.prepare(
        "DELETE FROM repo_env_files WHERE repo_id = ? AND path = ?",
      )
      bind_int(stmt, 1, repo_id)
      bind_text(stmt, 2, path)
      step_write(stmt, "repository env file delete")
    }
    for file in patch.env_files {
      let stmt = self.prepare(
        "INSERT INTO repo_env_files (repo_id, path, content) VALUES (?, ?, ?) ON CONFLICT(repo_id, path) DO UPDATE SET content = excluded.content",
      )
      bind_int(stmt, 1, repo_id)
      bind_text(stmt, 2, file.path)
      bind_text(stmt, 3, file.content)
      step_write(stmt, "repository env file write")
    }
    let _ = self.append_event(
      actor,
      @domain.RepoSettingsChanged(repo_id~, fields~, env_paths=changed_paths),
      None,
      None,
      Store::now(),
    )
  })
}
