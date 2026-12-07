///|
/// Durable worktree-name reservation.
///
/// OpenCode names a sandbox worktree from a slug the scheduler supplies. A task
/// keeps the first name chosen for it until its directory is recorded, so a
/// crash between creating the worktree and recording it cannot make a retry ask
/// for a second one. Names are reserved per OpenCode project and task in
/// `store_meta`.
let worktree_name_prefix : String = "worktree_name/"

///|
/// A directory-name slug from a task title: lowercase, alphanumeric runs joined
/// with `-`, capped at 48 characters on a word boundary. Matches main's
/// `worktreeSlug` so a task's directory reads like its title.
fn worktree_slug(title : String) -> String {
  let max_length = 48
  let out = StringBuilder()
  let mut pending_separator = false
  let mut wrote_any = false
  // Iterate Unicode characters: indexing UTF-16 code units would split a
  // surrogate pair and panic on a supplementary character in the title.
  for ch in title.iter() {
    let lowered = match lowercase_alnum(ch) {
      Some(value) => value
      None => {
        // `.` and `/` are separators too, so a slug can never be a path that
        // escapes its parent directory.
        pending_separator = wrote_any
        continue
      }
    }
    if pending_separator {
      out.write_char('-')
      pending_separator = false
    }
    out.write_char(lowered)
    wrote_any = true
  }
  let slug = out.to_string()
  let capped = if slug.length() > max_length {
    // Cut at the last `-` within the first 49 characters, else hard-cut.
    let window = slug[:max_length + 1]
    match window.rev_find("-") {
      Some(index) if index > 0 => window[:index].to_owned()
      _ => slug[:max_length].to_owned()
    }
  } else {
    slug
  }
  if capped.length() == 0 {
    "task"
  } else {
    capped
  }
}

///|
/// The lowercase ASCII form of a rune the slug keeps, or `None` for a
/// separator. Go lowercases any rune and then keeps only `[a-z0-9]`, so the only
/// non-ASCII characters that survive are the two whose lowercase form is ASCII.
fn lowercase_alnum(ch : Char) -> Char? {
  let code = ch.to_int()
  if (code >= 'a'.to_int() && code <= 'z'.to_int()) ||
    (code >= '0'.to_int() && code <= '9'.to_int()) {
    return Some(ch)
  }
  if code >= 'A'.to_int() && code <= 'Z'.to_int() {
    return Some((code + 32).unsafe_to_char())
  }
  // U+0130 LATIN CAPITAL LETTER I WITH DOT ABOVE lowercases to `i`.
  if code == 0x130 {
    return Some('i')
  }
  // U+212A KELVIN SIGN lowercases to `k`.
  if code == 0x212A {
    return Some('k')
  }
  None
}

///|
/// The directory basename of a path, stripping trailing separators. The root and
/// an empty path are `/` and `.`, matching `filepath.Base`. Iterating characters
/// avoids splitting a surrogate pair in a directory name.
fn path_basename(path : String) -> String {
  if path.length() == 0 {
    return "."
  }
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() > 0 {
      segments.push(part.to_owned())
    }
  }
  match segments.length() {
    0 => "/"
    _ => segments[segments.length() - 1]
  }
}

///|
/// Lowercase a directory basename for collision comparison. Go's `strings.ToLower`
/// lowercases Unicode, but the only non-ASCII runes whose lowercase form can
/// equal an ASCII slug character are the same two the slug maps explicitly.
fn lowercase_basename(text : String) -> String {
  let out = StringBuilder()
  for ch in text.iter() {
    let code = ch.to_int()
    if code >= 'A'.to_int() && code <= 'Z'.to_int() {
      out.write_char((code + 32).unsafe_to_char())
    } else if code == 0x130 {
      out.write_char('i')
    } else if code == 0x212A {
      out.write_char('k')
    } else {
      out.write_char(ch)
    }
  }
  out.to_string()
}

///|
/// Keep the first worktree name chosen for a task in an OpenCode project until
/// its directory is recorded. `existing` reports whether an earlier call already
/// reserved the name and may have sent the create request.
pub fn Store::reserve_worktree_name(
  self : Store,
  attempt_id : String,
  project_id : String,
  directories : Array[String],
) -> (String, Bool) raise AppError {
  let attempt_id = trim_space(attempt_id)
  if attempt_id.length() == 0 {
    raise @protocol.Invalid("attempt ID is required")
  }
  let mut name = ""
  let mut existing = false
  self.with_tx(fn() raise AppError {
    let attempt = match self.open_attempt_by_id(attempt_id) {
      Some(attempt) => attempt
      None => raise @protocol.NotFound("dispatch attempt \{attempt_id}")
    }
    if !(attempt.state is Reserved) {
      raise @protocol.Conflict("attempt \{attempt_id} is already finished")
    }
    let prefix = worktree_name_prefix + project_id + "/"
    let key = prefix + attempt.task_id.value.to_string()
    let lookup = self.prepare("SELECT value FROM store_meta WHERE key = ?")
    bind_text(lookup, 1, key)
    let found : String? = try {
      if lookup.step() {
        Some(column_text(lookup, 0))
      } else {
        None
      }
    } catch {
      _ => {
        Store::finalize(lookup)
        raise @protocol.Internal("sqlite: worktree name read failed")
      }
    }
    Store::finalize(lookup)
    match found {
      Some(value) => {
        name = value
        existing = true
      }
      None => {
        let used : Map[String, Bool] = Map([])
        for directory in directories {
          used[lowercase_basename(path_basename(directory))] = true
        }
        let reserved = self.prepare(
          "SELECT value FROM store_meta WHERE substr(key, 1, length(?)) = ?",
        )
        bind_text(reserved, 1, prefix)
        bind_text(reserved, 2, prefix)
        let failure = try {
          while reserved.step() {
            used[column_text(reserved, 0)] = true
          }
          None
        } catch {
          _ => Some("sqlite: worktree name list failed")
        }
        Store::finalize(reserved)
        match failure {
          Some(message) => raise @protocol.Internal(message)
          None => ()
        }
        let base = worktree_slug(self.attempt_title(attempt.task_id))
        let mut candidate = base
        let mut suffix = 2
        while used.contains(candidate) {
          candidate = base + "-" + suffix.to_string()
          suffix = suffix + 1
        }
        let insert = self.prepare(
          "INSERT INTO store_meta (key, value) VALUES (?, ?)",
        )
        bind_text(insert, 1, key)
        bind_text(insert, 2, candidate)
        let _ = insert.step() catch {
          _ => {
            Store::finalize(insert)
            raise @protocol.Internal("sqlite: worktree name write failed")
          }
        }
        Store::finalize(insert)
        name = candidate
      }
    }
  })
  (name, existing)
}

///|
/// The title of a task, read inside the caller's transaction.
fn Store::attempt_title(self : Store, task_id : TaskId) -> String raise AppError {
  let stmt = self.prepare("SELECT title FROM tasks WHERE seq = ?")
  bind_int(stmt, 1, task_id.value.to_int64())
  let title = try {
    let _ = stmt.step()
    column_text(stmt, 0)
  } catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: worktree title read failed")
    }
  }
  Store::finalize(stmt)
  title
}

///|
/// Release a task's reserved worktree name in the caller's transaction. The
/// directory is recorded, or the task went away, so the reservation no longer
/// protects anything; a later attempt keeps using the recorded directory.
pub fn Store::clear_worktree_name(
  self : Store,
  task_id : TaskId,
) -> Unit raise AppError {
  let stmt = self.prepare(
    "DELETE FROM store_meta WHERE key GLOB ?",
  )
  bind_text(stmt, 1, worktree_name_prefix + "*/" + task_id.value.to_string())
  let _ = stmt.step() catch {
    _ => {
      Store::finalize(stmt)
      raise @protocol.Internal("sqlite: worktree name clear failed")
    }
  }
  Store::finalize(stmt)
}
