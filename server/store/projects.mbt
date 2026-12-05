///|
pub fn Store::create_project(
  self : Store,
  actor : String,
  name : String,
) -> Project raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let name = name.trim().to_owned()
  if name.length() == 0 {
    raise @protocol.Invalid("name is required")
  }
  let mut project : Project = { id: 0L, name, }
  self.with_tx(fn() raise AppError {
    let stmt = self.prepare("INSERT INTO projects (name) VALUES (?)")
    bind_text(stmt, 1, name)
    try {
      let _ = stmt.step()
    } catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Conflict("project \{name} already exists")
      }
    }
    Store::finalize(stmt)
    let id = self.last_insert_id()
    let now = Store::now()
    project = { id, name, }
    let _ = self.append_event(
      actor,
      ProjectCreated(project~),
      None,
      Some(id),
      now,
    )
  })
  project
}

///|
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
  let name = name.trim().to_owned()
  if id <= 0L {
    raise @protocol.Invalid("id must be a positive ID")
  }
  if name.length() == 0 {
    raise @protocol.Invalid("name is required")
  }
  let mut project : Project = { id: 0L, name, }
  self.with_tx(fn() raise AppError {
    let existing = self.project_by_id(id)
    let stmt = self.prepare("UPDATE projects SET name = ? WHERE id = ?")
    bind_text(stmt, 1, name)
    bind_int(stmt, 2, id)
    try {
      let _ = stmt.step()
    } catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Conflict("project \{name} already exists")
      }
    }
    Store::finalize(stmt)
    project = { id, name, }
    let _ = self.append_event(
      actor,
      ProjectRenamed(id~, name~),
      None,
      Some(id),
      Store::now(),
    )
    if existing.id == 0L {
      raise @protocol.NotFound("project \{id}")
    }
  })
  project
}

///|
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
    raise @protocol.Invalid("id must be a positive ID")
  }
  self.with_tx(fn() raise AppError {
    let _ = self.project_by_id(id)
    let stmt = self.prepare("DELETE FROM projects WHERE id = ?")
    bind_int(stmt, 1, id)
    try {
      let _ = stmt.step()
    } catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Conflict(
          "project \{id} still has repositories or tasks",
        )
      }
    }
    Store::finalize(stmt)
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
  let stmt = self.prepare("SELECT id, name FROM projects ORDER BY name")
  let items : Array[Project] = []
  let failure = try {
    while stmt.step() {
      items.push({ id: column_int64(stmt, 0), name: column_text(stmt, 1), })
    }
    None
  } catch {
    _ => Some("sqlite: project read failed")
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
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: project read failed")
    }
  }
  Store::finalize(stmt)
  match result {
    Some(project) => project
    None => raise @protocol.NotFound("project \{id}")
  }
}
