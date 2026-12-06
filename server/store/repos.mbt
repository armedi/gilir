///|
/// Repository operations. A repo is globally registered by its canonical
/// working directory and linked to one or more projects.
fn basename(path : String) -> String {
  let trimmed = path.trim_end(chars="/").to_owned()
  let mut start = 0
  for i = 0; i < trimmed.length(); i = i + 1 {
    if trimmed.get_char(i).unwrap() == '/' {
      start = i + 1
    }
  }
  trimmed[start:].to_owned()
}

///|
pub fn Store::add_repo(
  self : Store,
  actor : String,
  project_id : Int64?,
  path : String,
) -> Repo raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let path = path.trim().to_owned()
  if path.length() == 0 {
    raise @protocol.Invalid("path is required")
  }
  let mut repo : Repo = { id: 0L, path, project_ids: [], }
  self.with_tx(fn() raise AppError {
    let target_project = match project_id {
      Some(id) => {
        let _ = self.project_by_id(id)
        id
      }
      None => self.project_for_repo_path(path)
    }
    let existing = self.repo_by_path(path)
    let (repo_id, created) = match existing {
      Some(found) => (found.id, false)
      None => {
        let stmt = self.prepare("INSERT INTO repos (path) VALUES (?)")
        bind_text(stmt, 1, path)
        let _ = stmt.step() catch {
          _ => {
            Store::finalize(stmt)
            raise @protocol.Conflict("repository \{path} already exists")
          }
        }
        Store::finalize(stmt)
        (self.last_insert_id(), true)
      }
    }
    let link = self.prepare(
      "INSERT OR IGNORE INTO project_repos (project_id, repo_id) VALUES (?, ?)",
    )
    bind_int(link, 1, target_project)
    bind_int(link, 2, repo_id)
    let _ = link.step() catch {
      _ => {
        Store::finalize(link)
        raise @protocol.Internal("sqlite: repository link failed")
      }
    }
    Store::finalize(link)
    repo = self.repo_by_id(repo_id)
    let event : DomainEvent = if created {
      RepoAdded(repo~)
    } else {
      RepoLinked(repo_id~, project_id=target_project)
    }
    let _ = self.append_event(
      actor,
      event,
      None,
      Some(target_project),
      Store::now(),
    )
  })
  repo
}

///|
pub fn Store::link_repo(
  self : Store,
  actor : String,
  repo_id : Int64,
  project_id : Int64,
) -> Repo raise AppError {
  self.mutate_repo_link(actor, repo_id, project_id, true)
}

///|
pub fn Store::unlink_repo(
  self : Store,
  actor : String,
  repo_id : Int64,
  project_id : Int64,
) -> Repo raise AppError {
  self.mutate_repo_link(actor, repo_id, project_id, false)
}

///|
fn Store::mutate_repo_link(
  self : Store,
  actor : String,
  repo_id : Int64,
  project_id : Int64,
  link : Bool,
) -> Repo raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  if repo_id <= 0L || project_id <= 0L {
    raise @protocol.Invalid("repo and project IDs must be positive")
  }
  let mut repo : Repo = { id: 0L, path: "", project_ids: [], }
  self.with_tx(fn() raise AppError {
    // main loads the repository before the project, and both a missing repo
    // and a missing project are not-found.
    repo = self.repo_by_id(repo_id)
    let _ = self.project_by_id(project_id)
    let present = self.repo_linked(project_id, repo_id)
    if link {
      if present {
        // Linking an already-linked pair is a no-op without an audit event.
        return
      }
      let stmt = self.prepare(
        "INSERT INTO project_repos (project_id, repo_id) VALUES (?, ?)",
      )
      bind_int(stmt, 1, project_id)
      bind_int(stmt, 2, repo_id)
      let _ = stmt.step() catch {
        _ => {
          Store::finalize(stmt)
          raise @protocol.Internal("sqlite: repository link failed")
        }
      }
      Store::finalize(stmt)
    } else {
      if !present {
        // Unlinking an absent link is a no-op without an audit event.
        return
      }
      if repo.project_ids.length() <= 1 {
        raise @protocol.Conflict(
          "repository \{repo_id} must remain linked to at least one project",
        )
      }
      if self.repo_task_count(project_id, repo_id) > 0L {
        raise @protocol.Conflict(
          "repository \{repo_id} still has tasks in project \{project_id}",
        )
      }
      let stmt = self.prepare(
        "DELETE FROM project_repos WHERE project_id = ? AND repo_id = ?",
      )
      bind_int(stmt, 1, project_id)
      bind_int(stmt, 2, repo_id)
      let _ = stmt.step() catch {
        _ => {
          Store::finalize(stmt)
          raise @protocol.Internal("sqlite: repository unlink failed")
        }
      }
      Store::finalize(stmt)
    }
    repo = self.repo_by_id(repo_id)
    let event : DomainEvent = if link {
      RepoLinked(repo_id~, project_id~)
    } else {
      RepoUnlinked(repo_id~, project_id~)
    }
    let _ = self.append_event(
      actor,
      event,
      None,
      Some(project_id),
      Store::now(),
    )
  })
  repo
}

///|
pub fn Store::remove_repo(
  self : Store,
  actor : String,
  repo_id : Int64,
) -> Unit raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  if repo_id <= 0L {
    raise @protocol.Invalid("id must be a positive ID")
  }
  self.with_tx(fn() raise AppError {
    let repo = self.repo_by_id(repo_id)
    // Count first: the tasks foreign key is RESTRICT, so deleting the links of
    // a repository that still has tasks would fail with an opaque SQLite error.
    if self.repo_task_count_any(repo_id) > 0L {
      raise @protocol.Conflict(
        "repository \{repo_id} still has dependent tasks",
      )
    }
    let unlink = self.prepare("DELETE FROM project_repos WHERE repo_id = ?")
    bind_int(unlink, 1, repo_id)
    let _ = unlink.step() catch {
      _ => {
        Store::finalize(unlink)
        raise @protocol.Internal("sqlite: repository unlink failed")
      }
    }
    Store::finalize(unlink)
    let stmt = self.prepare("DELETE FROM repos WHERE id = ?")
    bind_int(stmt, 1, repo_id)
    let _ = stmt.step() catch {
      _ => {
        Store::finalize(stmt)
        raise @protocol.Internal("sqlite: repository removal failed")
      }
    }
    Store::finalize(stmt)
    let _ = self.append_event(
      actor,
      RepoRemoved(repo_id~),
      None,
      match repo.project_ids {
        [first, ..] => Some(first)
        [] => None
      },
      Store::now(),
    )
  })
}

///|
pub fn Store::list_repos(
  self : Store,
  project_id : Int64?,
) -> Array[Repo] raise AppError {
  let stmt = match project_id {
    Some(id) => {
      let stmt = self.prepare(
        "SELECT r.id, r.path FROM repos r JOIN project_repos pr ON pr.repo_id = r.id WHERE pr.project_id = ? ORDER BY r.path",
      )
      bind_int(stmt, 1, id)
      stmt
    }
    None => self.prepare("SELECT id, path FROM repos ORDER BY path")
  }
  let items : Array[Repo] = []
  let failure = try {
    while stmt.step() {
      let id = column_int64(stmt, 0)
      items.push({
        id,
        path: column_text(stmt, 1),
        project_ids: self.load_project_ids(id),
      })
    }
    None
  } catch {
    _ => Some("sqlite: repository read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
fn Store::load_project_ids(
  self : Store,
  repo_id : Int64,
) -> Array[Int64] raise AppError {
  let stmt = self.prepare(
    "SELECT project_id FROM project_repos WHERE repo_id = ? ORDER BY project_id",
  )
  bind_int(stmt, 1, repo_id)
  let items : Array[Int64] = []
  let failure = try {
    while stmt.step() {
      items.push(column_int64(stmt, 0))
    }
    None
  } catch {
    _ => Some("sqlite: repository links read failed")
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
/// Count the tasks in one project that target one repository, used to refuse
/// unlinking a repository that is still in use there.
fn Store::repo_task_count(
  self : Store,
  project_id : Int64,
  repo_id : Int64,
) -> Int64 raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM tasks WHERE project_id = ? AND repo_id = ?",
  )
  bind_int(stmt, 1, project_id)
  bind_int(stmt, 2, repo_id)
  let count = try {
    let _ = stmt.step()
    column_int64(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: repository task count failed")
    }
  }
  Store::finalize(stmt)
  count
}

///|
/// Count every task that targets a repository, whichever project it is in.
fn Store::repo_task_count_any(self : Store, repo_id : Int64) -> Int64 raise AppError {
  let stmt = self.prepare("SELECT count(*) FROM tasks WHERE repo_id = ?")
  bind_int(stmt, 1, repo_id)
  let count = try {
    let _ = stmt.step()
    column_int64(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: repository task count failed")
    }
  }
  Store::finalize(stmt)
  count
}

///|
pub fn Store::repo_by_id(self : Store, repo_id : Int64) -> Repo raise AppError {
  let stmt = self.prepare("SELECT id, path FROM repos WHERE id = ?")
  bind_int(stmt, 1, repo_id)
  let result : Repo? = try {
    if stmt.step() {
      Some({
        id: column_int64(stmt, 0),
        path: column_text(stmt, 1),
        project_ids: [],
      })
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: repository read failed")
    }
  }
  Store::finalize(stmt)
  match result {
    Some(repo) =>
      {
        id: repo.id,
        path: repo.path,
        project_ids: self.load_project_ids(repo.id),
      }
    None => raise @protocol.NotFound("repository \{repo_id}")
  }
}

///|
fn Store::repo_by_path(self : Store, path : String) -> Repo? raise AppError {
  let stmt = self.prepare("SELECT id, path FROM repos WHERE path = ?")
  bind_text(stmt, 1, path)
  let result : Repo? = try {
    if stmt.step() {
      Some({
        id: column_int64(stmt, 0),
        path: column_text(stmt, 1),
        project_ids: [],
      })
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: repository read failed")
    }
  }
  Store::finalize(stmt)
  match result {
    Some(repo) =>
      Some({
        id: repo.id,
        path: repo.path,
        project_ids: self.load_project_ids(repo.id),
      })
    None => None
  }
}

///|
pub fn Store::repo_linked(
  self : Store,
  project_id : Int64,
  repo_id : Int64,
) -> Bool raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM project_repos WHERE project_id = ? AND repo_id = ?",
  )
  bind_int(stmt, 1, project_id)
  bind_int(stmt, 2, repo_id)
  let count = try {
    let _ = stmt.step()
    column_int64(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: repository link read failed")
    }
  }
  Store::finalize(stmt)
  count > 0L
}

///|
/// Pick the project a repo is added to when `--project` is omitted. If a
/// project with the repo basename exists it is reused; otherwise it is created.
fn Store::project_for_repo_path(
  self : Store,
  path : String,
) -> Int64 raise AppError {
  let name = basename(path)
  guard name.length() > 0 else {
    raise @protocol.Invalid("path has no basename")
  }
  let lookup = self.prepare("SELECT id FROM projects WHERE name = ?")
  bind_text(lookup, 1, name)
  let existing : Int64? = try {
    if lookup.step() {
      Some(column_int64(lookup, 0))
    } else {
      None
    }
  } catch {
    _ => {
      Store::finalize(lookup)
      raise @protocol.Internal("sqlite: project lookup failed")
    }
  }
  Store::finalize(lookup)
  match existing {
    Some(id) => id
    None => {
      let insert = self.prepare("INSERT INTO projects (name) VALUES (?)")
      bind_text(insert, 1, name)
      let _ = insert.step() catch {
        _ => {
          Store::finalize(insert)
          raise @protocol.Internal("sqlite: project create failed")
        }
      }
      Store::finalize(insert)
      self.last_insert_id()
    }
  }
}
