///|
/// Project operations. A project groups repositories and the tasks that run
/// against them; its name is unique, trimmed and non-blank.

///|
/// Create a project with a non-blank, trimmed, unique name.
pub fn Store::create_project(
  self : Store,
  actor : String,
  name : String,
) -> Project raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let name = trim_unicode_space(name)
  if name.length() == 0 {
    raise @protocol.Invalid("project name is required")
  }
  let mut project : Project = { id: 0L, name, }
  self.with_tx(fn() raise AppError {
    if self.project_name_taken(name) {
      raise @protocol.Conflict(
        "project name \{quote_text(name)} is already in use",
      )
    }
    project = self.insert_project(actor, name)
  })
  project
}

///|
/// Change a project's name to a non-blank, trimmed, unique name. Renaming to
/// the current name is a no-op without an audit event.
pub fn Store::rename_project(
  self : Store,
  actor : String,
  id : Int64,
  name : String,
) -> Project raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  if id <= 0L {
    raise @protocol.Invalid("project must be a positive ID")
  }
  let name = trim_unicode_space(name)
  if name.length() == 0 {
    raise @protocol.Invalid("project name is required")
  }
  let mut project : Project = { id: 0L, name, }
  self.with_tx(fn() raise AppError {
    let existing = self.project_by_id(id)
    project = { id, name, }
    if existing.name == name {
      return
    }
    if self.project_name_taken(name) {
      raise @protocol.Conflict(
        "project name \{quote_text(name)} is already in use",
      )
    }
    let stmt = self.prepare("UPDATE projects SET name = ? WHERE id = ?")
    bind_text(stmt, 1, name)
    bind_int(stmt, 2, id)
    step_write(
      stmt,
      "project write",
      duplicate="project name \{quote_text(name)} is already in use",
    )
    let _ = self.append_event(
      actor,
      ProjectRenamed(id~, old_name=existing.name, name~),
      None,
      Some(id),
      Store::now(),
    )
  })
  project
}

///|
/// Delete a project that has no tasks and whose repositories all stay linked
/// to at least one other project. Dependent work and orphaned repositories are
/// never discarded; a project that only shares its repositories is deleted
/// along with its own link rows.
pub fn Store::delete_project(
  self : Store,
  actor : String,
  id : Int64,
) -> Unit raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  if id <= 0L {
    raise @protocol.Invalid("project must be a positive ID")
  }
  self.with_tx(fn() raise AppError {
    let _ = self.project_by_id(id)
    let tasks = self.prepare("SELECT count(*) FROM tasks WHERE project_id = ?")
    bind_int(tasks, 1, id)
    let count = step_int(tasks, "project task count")
    if count > 0L {
      raise @protocol.Conflict("project \{id} still has dependent tasks")
    }
    // A repository this project is the only link for would be orphaned by the
    // deletion, so it is refused; repositories linked elsewhere lose only this
    // project's row.
    let orphaned = self.prepare(
      "SELECT count(*) FROM project_repos current WHERE current.project_id = ? AND NOT EXISTS (SELECT 1 FROM project_repos other WHERE other.repo_id = current.repo_id AND other.project_id <> current.project_id)",
    )
    bind_int(orphaned, 1, id)
    let orphans = step_int(orphaned, "project repository count")
    if orphans > 0L {
      raise @protocol.Conflict(
        "project \{id} owns the only link for \{orphans} repositories",
      )
    }
    let unlink = self.prepare("DELETE FROM project_repos WHERE project_id = ?")
    bind_int(unlink, 1, id)
    step_write(unlink, "project unlink")
    let stmt = self.prepare("DELETE FROM projects WHERE id = ?")
    bind_int(stmt, 1, id)
    step_write(stmt, "project delete")
    let _ = self.append_event(
      actor,
      ProjectDeleted(id~),
      None,
      Some(id),
      Store::now(),
    )
  })
}

///|
pub fn Store::list_projects(self : Store) -> Array[Project] raise AppError {
  // Projects are listed in creation order, as main does.
  let stmt = self.prepare("SELECT id, name FROM projects ORDER BY id")
  let items : Array[Project] = []
  let failure = try {
    while stmt.step() {
      items.push({ id: column_int64(stmt, 0), name: column_text(stmt, 1), })
    }
    None
  } catch {
    error => Some(read_failure(error, "sqlite: project read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
pub fn Store::project_by_id(self : Store, id : Int64) -> Project raise AppError {
  let stmt = self.prepare("SELECT id, name FROM projects WHERE id = ?")
  bind_int(stmt, 1, id)
  let result : Project? = try {
    if stmt.step() {
      Some({ id: column_int64(stmt, 0), name: column_text(stmt, 1), })
    } else {
      None
    }
  } catch {
    error => {
      Store::finalize(stmt)
      raise @protocol.Internal(
        read_failure(error, "sqlite: project read failed"),
      )
    }
  }
  Store::finalize(stmt)
  match result {
    Some(project) => project
    None => raise @protocol.NotFound("project \{id}")
  }
}

///|
/// Insert one project and audit its creation. The caller owns the transaction
/// and has already checked that the name is free.
fn Store::insert_project(
  self : Store,
  actor : String,
  name : String,
) -> Project raise AppError {
  let stmt = self.prepare("INSERT INTO projects (name) VALUES (?)")
  bind_text(stmt, 1, name)
  step_write(
    stmt,
    "project create",
    duplicate="project name \{quote_text(name)} is already in use",
  )
  let id = self.last_insert_id()
  let project : Project = { id, name, }
  let _ = self.append_event(
    actor,
    ProjectCreated(project~),
    None,
    Some(id),
    Store::now(),
  )
  project
}

///|
fn Store::project_name_taken(
  self : Store,
  name : String,
) -> Bool raise AppError {
  let stmt = self.prepare("SELECT count(*) FROM projects WHERE name = ?")
  bind_text(stmt, 1, name)
  step_int(stmt, "project name check") > 0L
}

///|
/// The project name `add_repo` creates when no project is given: the
/// repository basename, then `<parent>/<basename>`, then `<basename>-2`,
/// `<basename>-3`, ... until one is free.
fn Store::auto_project_name(
  self : Store,
  root : String,
) -> String raise AppError {
  let base = trim_unicode_space(path_base(root))
  let base = if base.length() == 0 { "project" } else { base }
  if !self.project_name_taken(base) {
    return base
  }
  let parent = trim_unicode_space(path_base(path_dir(root)))
  if parent.length() > 0 && parent != "." && parent != "/" {
    // `filepath.Join(parent, base)`: concatenate and clean, so a base of `.`
    // or `..` folds against the parent instead of forming `p2/.`.
    let candidate = join_path(parent, base)
    if !self.project_name_taken(candidate) {
      return candidate
    }
  }
  let mut suffix = 2
  while true {
    let candidate = base + "-" + suffix.to_string()
    if !self.project_name_taken(candidate) {
      return candidate
    }
    suffix = suffix + 1
  }
  base
}
