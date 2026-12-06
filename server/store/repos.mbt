///|
/// Repository operations. A repo is globally registered by its canonical
/// working directory and linked to one or more projects.
///
/// `add_repo` resolves the GitHub work tree before the transaction: the
/// canonical root is what the port stores, duplicates are detected on it, and
/// `auto_project_name` is derived from it. Everything resembling I/O runs
/// outside `with_tx`, which cannot await.

///|
/// `filepath.Base`: the last element of `path`, with trailing separators
/// ignored. An empty path is `.`, and a path that is entirely separators is
/// `/`.
fn path_base(path : String) -> String {
  let trimmed = path.trim_end(chars="/").to_owned()
  if trimmed.length() == 0 {
    return if path.length() == 0 { "." } else { "/" }
  }
  match trimmed.rev_find("/") {
    Some(index) => trimmed[index + 1:].to_owned()
    None => trimmed
  }
}

///|
/// `filepath.Dir`: everything before the last element, cleaned of trailing
/// separators. An empty path is `.`, and `/` stays `/`.
fn path_dir(path : String) -> String {
  if path.length() == 0 {
    return "."
  }
  let trimmed = path.trim_end(chars="/").to_owned()
  if trimmed.length() == 0 {
    return "/"
  }
  match trimmed.rev_find("/") {
    Some(index) =>
      if index == 0 {
        "/"
      } else {
        trimmed[:index].to_owned().trim_end(chars="/").to_owned()
      }
    None => "."
  }
}

///|
/// The OS reason behind a filesystem failure, phrased like Go's error text:
/// `no such file or directory` rather than `No such file or directory`.
fn os_reason(error : Error) -> String {
  match error {
    @os_error.OSError(_, ..) => {
      // `OSError` renders as `OSError(context: reason)`; the trailing reason is
      // the platform's message, which Go lower-cases at the start of a `%v`.
      let text = error.to_string()
      let reason = match text.rev_find(": ") {
        Some(index) => text[index + 2:].to_owned()
        None => text
      }
      let reason = reason.trim_end(chars=")\"").to_owned()
      match reason.get_char(0) {
        Some(first) if first >= 'A' && first <= 'Z' =>
          ((first.to_int() + 32).unsafe_to_char()).to_string() +
          reason[1:].to_owned()
        _ => reason
      }
    }
    _ => error.to_string()
  }
}

///|
/// Resolve `path` to the absolute, symlink-free top level of its Git work
/// tree. The input may be any directory inside the work tree, including a
/// symlinked path; a non-directory and a path outside any work tree are
/// refused. This is the port's `canonicalGitRoot`.
async fn canonical_git_root(path : String) -> String raise AppError {
  let path = trim_unicode_space(path)
  if path.length() == 0 {
    raise @protocol.Invalid("repository path is required")
  }
  // `realpath` performs `filepath.Abs` and `filepath.EvalSymlinks` in one
  // step, resolving a relative path against the process working directory.
  let resolved = @fs.realpath(path) catch {
    error => raise @protocol.Invalid("resolve repository path: \{os_reason(error)}")
  }
  let kind = @fs.kind(resolved) catch {
    error => raise @protocol.Invalid("inspect repository path: \{os_reason(error)}")
  }
  if kind != @fs.FileKind::Directory {
    raise @protocol.Invalid("repository path is not a directory")
  }
  // Merged output keeps git's diagnostic, as `CombinedOutput` does; a missing
  // git binary yields an empty detail and the same refusal, like main.
  let (code, output) = try {
    @process.collect_output_merged("git", [
      "-C", resolved, "rev-parse", "--show-toplevel",
    ])
  } catch {
    _ => (1, "")
  }
  let text = trim_unicode_space(output.text() catch { _ => "" })
  if code != 0 {
    raise @protocol.Invalid(
      "\{path.escape()} is not inside a Git work tree: \{text}",
    )
  }
  if text.length() == 0 {
    raise @protocol.Invalid("git did not report a top-level directory")
  }
  let root = @fs.realpath(text) catch {
    error => raise @protocol.Invalid("resolve Git root: \{os_reason(error)}")
  }
  let kind = @fs.kind(root) catch {
    _ => raise @protocol.Invalid("Git root is not an accessible directory")
  }
  if kind != @fs.FileKind::Directory {
    raise @protocol.Invalid("Git root is not an accessible directory")
  }
  root
}

///|
/// Register the Git work tree containing `path`. The stored path is the
/// resolved absolute top level, registered globally at most once.
///
/// A `Some(project)` links the repo to that existing project; `None` creates a
/// project named after the repository basename and links the two.
pub async fn Store::add_repo(
  self : Store,
  actor : String,
  project_id : Int64?,
  path : String,
) -> Repo raise AppError {
  let actor = match @domain.normalize_actor(actor) {
    Some(value) => value
    None => raise @protocol.Invalid("actor must be non-empty")
  }
  let project_id = match project_id {
    Some(id) if id < 0L =>
      raise @protocol.Invalid("project must be a non-negative ID")
    // A zero project means "choose one", which is the port's `None`.
    Some(0L) => None
    Some(id) => Some(id)
    None => None
  }
  let root = canonical_git_root(path)
  self.register_repo_root(actor, project_id, root)
}

///|
/// The transactional half of `add_repo`: record an already-canonical root,
/// link it to its project, and audit both writes in one transaction.
fn Store::register_repo_root(
  self : Store,
  actor : String,
  project_id : Int64?,
  root : String,
) -> Repo raise AppError {
  let mut repo : Repo = { id: 0L, path: root, project_ids: [], }
  self.with_tx(fn() raise AppError {
    // A caller-chosen project must exist before anything is written, so a
    // failed add never creates an auto project.
    match project_id {
      Some(id) => {
        let _ = self.project_by_id(id)
        ()
      }
      None => ()
    }
    match self.repo_by_path(root) {
      Some(found) =>
        raise @protocol.Conflict(
          "repository \{root.escape()} is already registered as repo \{found.id}",
        )
      None => ()
    }
    let target_project = match project_id {
      Some(id) => id
      None => self.insert_project(actor, self.auto_project_name(root)).id
    }
    let stmt = self.prepare("INSERT INTO repos (path) VALUES (?)")
    bind_text(stmt, 1, root)
    step_write(
      stmt,
      "repository insert",
      duplicate="repository \{root.escape()} is already registered",
    )
    let repo_id = self.last_insert_id()
    let link = self.prepare(
      "INSERT INTO project_repos (project_id, repo_id) VALUES (?, ?)",
    )
    bind_int(link, 1, target_project)
    bind_int(link, 2, repo_id)
    step_write(link, "repository link")
    repo = self.repo_by_id(repo_id)
    let _ = self.append_event(
      actor,
      RepoAdded(repo~),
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
  if repo_id <= 0L {
    raise @protocol.Invalid("repository must be a positive ID")
  }
  if project_id <= 0L {
    raise @protocol.Invalid("project must be a positive ID")
  }
  let mut repo : Repo = { id: 0L, path: "", project_ids: [], }
  self.with_tx(fn() raise AppError {
    // The repository is reported first, as main loads it before the project.
    let _ = self.repo_by_id(repo_id)
    let _ = self.project_by_id(project_id)
    let present = self.repo_linked(project_id, repo_id)
    if link {
      if present {
        // Main treats a duplicate link as a no-op without an audit event.
        repo = self.repo_by_id(repo_id)
        return
      }
      let stmt = self.prepare(
        "INSERT INTO project_repos (project_id, repo_id) VALUES (?, ?)",
      )
      bind_int(stmt, 1, project_id)
      bind_int(stmt, 2, repo_id)
      step_write(stmt, "repository link")
    } else {
      if !present {
        // An absent pair is a no-op, even for a repository with a single link.
        repo = self.repo_by_id(repo_id)
        return
      }
      let count = self.repo_project_count(repo_id)
      if count <= 1 {
        raise @protocol.Conflict(
          "repository \{repo_id} must remain linked to at least one project",
        )
      }
      let stmt = self.prepare(
        "DELETE FROM project_repos WHERE project_id = ? AND repo_id = ?",
      )
      bind_int(stmt, 1, project_id)
      bind_int(stmt, 2, repo_id)
      // A task in this project still targets the repository, so the delete is
      // refused by the foreign key. Main reports that as a conflict with the
      // project, not as an invalid value.
      step_restricted_delete(
        stmt,
        "repository unlink",
        "repository \{repo_id} still has tasks in project \{project_id}",
      )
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
    raise @protocol.Invalid("repository must be a positive ID")
  }
  self.with_tx(fn() raise AppError {
    let repo = self.repo_by_id(repo_id)
    // Check dependents before unlinking, as main does: a task references the
    // repository through the project_repos composite key, so the unlink would
    // otherwise fail with a foreign-key error and report the wrong reason.
    let dependents = self.prepare(
      "SELECT count(*) FROM tasks WHERE repo_id = ?",
    )
    bind_int(dependents, 1, repo_id)
    let count = step_int(dependents, "repository task count")
    if count > 0L {
      raise @protocol.Conflict(
        "repository \{repo_id} still has dependent tasks",
      )
    }
    let unlink = self.prepare("DELETE FROM project_repos WHERE repo_id = ?")
    bind_int(unlink, 1, repo_id)
    step_write(unlink, "repository unlink")
    let stmt = self.prepare("DELETE FROM repos WHERE id = ?")
    bind_int(stmt, 1, repo_id)
    step_restricted_delete(
      stmt,
      "repository delete",
      "repository \{repo_id} still has dependent tasks",
    )
    let _ = self.append_event(
      actor,
      RepoRemoved(repo_id~),
      None,
      // Main records a project only when the repository had exactly one link;
      // with several, the removal belongs to none of them.
      match repo.project_ids {
        [only] => Some(only)
        _ => None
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
  if project_id is Some(id) && id < 0L {
    raise @protocol.Invalid("project must be a non-negative ID")
  }
  // Repositories are listed in registration order, as main does. A positive
  // project restricts the result; zero lists every repository.
  let stmt = match project_id {
    Some(id) if id > 0L => {
      let stmt = self.prepare(
        "SELECT r.id, r.path FROM repos r WHERE r.id IN (SELECT repo_id FROM project_repos WHERE project_id = ?) ORDER BY r.id",
      )
      bind_int(stmt, 1, id)
      stmt
    }
    _ => self.prepare("SELECT id, path FROM repos ORDER BY id")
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
    error => Some(read_failure(error, "sqlite: repository read failed"))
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
    error => Some(read_failure(error, "sqlite: repository links read failed"))
  }
  Store::finalize(stmt)
  match failure {
    Some(message) => raise @protocol.Internal(message)
    None => items
  }
}

///|
fn Store::repo_project_count(
  self : Store,
  repo_id : Int64,
) -> Int32 raise AppError {
  let stmt = self.prepare(
    "SELECT count(*) FROM project_repos WHERE repo_id = ?",
  )
  bind_int(stmt, 1, repo_id)
  let count = try {
    let _ = stmt.step()
    column_int64(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: repository count failed")
    }
  }
  Store::finalize(stmt)
  count.to_int()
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
