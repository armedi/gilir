/// The OpenCode V2 client endpoints.
///
/// Every write except worktree creation is idempotent by construction: Gilir
/// chooses the session and message IDs, and OpenCode returns the existing row
/// when it already has that ID. A retried bootstrap therefore cannot create a
/// second session or duplicate the first prompt.

///|
/// A quiet session tree must idle for this long before it counts as settled.
pub const SETTLE_TIMEOUT_MS : Int64 = 10_000L

///|
/// A task may wait for a person this long before a timeout blocks it and
/// releases its slot.
pub const WAIT_TIMEOUT_MS : Int64 = 900_000L

///|
/// Strictly parse a JSON integer literal: an optional sign and decimal digits,
/// with no fraction or exponent, bounded to Int64. main unmarshals the pid into
/// `*int64`, which fails for `7.5`, `1e2` and overflow.
fn parse_integer_literal(text : String) -> Int64? {
  if text.length() == 0 {
    return None
  }
  let mut index = 0
  let mut negative = false
  let first = char_at(text, 0)
  if first == '+' || first == '-' {
    negative = first == '-'
    index = 1
  }
  if index >= text.length() {
    return None
  }
  let mut value = 0L
  while index < text.length() {
    let code = char_at(text, index).to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return None
    }
    let digit = (code - '0'.to_int()).to_int64()
    if value > (9223372036854775807L - digit) / 10L {
      return None
    }
    value = value * 10L + digit
    index = index + 1
  }
  if negative {
    Some(0L - value)
  } else {
    Some(value)
  }
}

///|
/// The process ID reported by `GET /api/info`. The pid is top-level; a wrapped
/// `{"data":{"pid":n}}` is rejected, and a non-integer number is a malformed
/// response rather than a rounded pid.
pub async fn Client::server_pid(self : Client) -> Int64 raise Error {
  let info = self.call(@http.RequestMethod::Get, "/api/info", None)
  let pid = match field(info, "pid") {
    Some(@json.Json::Number(number, repr~)) => {
      let parsed = match repr {
        Some(text) => parse_integer_literal(text)
        None => {
          // Without a source literal the value must be exactly representable
          // as an integer; `to_int64` truncates, so compare after conversion.
          let truncated = number.to_int64()
          if truncated.to_double() == number {
            Some(truncated)
          } else {
            None
          }
        }
      }
      match parsed {
        Some(value) => Some(value)
        None => raise Failure("opencode: GET /api/info: malformed response")
      }
    }
    _ => None
  }
  match pid {
    Some(value) =>
      if value > 0L {
        value
      } else {
        raise Failure("opencode: GET /api/info: missing or invalid pid")
      }
    None => raise Failure("opencode: GET /api/info: missing or invalid pid")
  }
}

///|
/// Active sessions keyed by ID, as reported by `GET /api/session/active`.
async fn Client::active_sessions(self : Client) -> Array[String] raise Error {
  let value = self.call(@http.RequestMethod::Get, "/api/session/active", None)
  let ids : Array[String] = []
  match field(value, "data") {
    None | Some(@json.Json::Null) =>
      raise Failure("opencode: GET /api/session/active: missing data")
    Some(@json.Json::Object(entries)) =>
      for entry in entries {
        let (id, state) = entry
        if !id.has_prefix("ses") {
          raise Failure("opencode: active session has invalid id " + quote(id))
        }
        match optional_string(state, "type") {
          Some("running") => ids.push(id)
          Some(other) =>
            raise Failure(
              "opencode: active session " +
              id +
              " has unknown state " +
              quote(other),
            )
          None =>
            raise Failure(
              "opencode: active session " +
              id +
              " has unknown state " +
              quote(""),
            )
        }
      }
    Some(_) => raise Failure("opencode: GET /api/session/active: missing data")
  }
  ids.sort()
  ids
}

///|
/// A session as the scheduler needs it. Times are epoch milliseconds.
pub(all) struct SessionInfo {
  id : String
  parent_id : String?
  title : String
  directory : String
  outcome : String?
  created_at : Int64
  updated_at : Int64
  busy_at : Int64?
  idle_at : Int64?
}

///|
/// Decode one `sessionInfo`. `"parentID":""` is a root; a non-empty parent must
/// look like a session id, the time and location blocks are required, and the
/// outcome is one of the known values.
pub fn session_from(value : @json.Json) -> SessionInfo raise Error {
  guard value is @json.Json::Object(_) else { raise Failure("missing data") }
  let id = match optional_string(value, "id") {
    Some(id) => id
    None => raise Failure("missing data")
  }
  if !id.has_prefix("ses") {
    raise Failure("invalid session id " + quote(id))
  }
  let parent_id = match optional_string(value, "parentID") {
    None => None
    Some(text) =>
      if text.length() == 0 {
        None
      } else if !text.has_prefix("ses") {
        raise Failure("invalid parent id " + quote(text))
      } else {
        Some(text)
      }
  }
  let time = match field(value, "time") {
    Some(@json.Json::Object(_) as time) => time
    _ => raise Failure("missing session time")
  }
  let created_at = match optional_millis(time, "created") {
    Some(value) => value
    None => raise Failure("missing session time")
  }
  let updated_at = match optional_millis(time, "updated") {
    Some(value) => value
    None => raise Failure("missing session time")
  }
  let busy_at = millis_or_zero(time, "busy")
  let idle_at = millis_or_zero(time, "idle")
  let location = match field(value, "location") {
    Some(@json.Json::Object(_) as location) => location
    _ => raise Failure("missing session location")
  }
  let directory = match optional_string(location, "directory") {
    Some(text) if text.length() > 0 => text
    _ => raise Failure("missing session location")
  }
  let outcome = match optional_string(value, "outcome") {
    None => None
    Some(text) =>
      if text.length() == 0 {
        None
      } else {
        match text {
          "succeeded" | "failed" | "interrupted" => Some(text)
          _ => raise Failure("unknown session outcome " + quote(text))
        }
      }
  }
  {
    id,
    parent_id,
    title: optional_string(value, "title").unwrap_or(""),
    directory,
    outcome,
    created_at,
    updated_at,
    busy_at,
    idle_at,
  }
}

///|
/// A `time` member that may be absent, `null` or `0`; the last two mean "not
/// reported".
fn millis_or_zero(value : @json.Json, name : String) -> Int64? raise Error {
  match optional_millis(value, name) {
    Some(ts) => if ts <= 0L { None } else { Some(ts) }
    None => None
  }
}

///|
/// `GET /api/session/<id>`.
pub async fn Client::session(
  self : Client,
  session_id : String,
) -> SessionInfo raise Error {
  if !session_id.has_prefix("ses") {
    raise Failure(
      "opencode: session id " + quote(session_id) + " must start with \"ses\"",
    )
  }
  let path = "/api/session/" + escape_segment(session_id)
  let value = self.call(@http.RequestMethod::Get, path, None)
  let data = match field(value, "data") {
    Some(@json.Json::Object(_) as data) => data
    _ => raise Failure("opencode: GET " + path + ": missing data")
  }
  let info = session_from(data) catch {
    e => raise Failure("opencode: GET " + path + ": " + error_message(e))
  }
  if info.id != session_id {
    raise Failure(
      "opencode: GET " + path + ": returned session " + quote(info.id),
    )
  }
  info
}

///|
/// The root of a session tree by walking `parentID` upward. A cycle, an
/// over-deep chain or a missing ancestor fails closed rather than looping.
pub async fn Client::session_root(
  self : Client,
  session_id : String,
  cache : Map[String, SessionInfo],
) -> String raise Error {
  let seen : Map[String, Bool] = Map([])
  let mut current = session_id
  for _depth = 0; _depth < 64; _depth = _depth + 1 {
    if seen.get(current).unwrap_or(false) {
      raise Failure(
        "opencode: session " +
        session_id +
        " has a parent cycle through " +
        current,
      )
    }
    seen[current] = true
    let info = match cache.get(current) {
      Some(cached) => cached
      None => {
        let fetched = self.session(current)
        cache[current] = fetched
        fetched
      }
    }
    match info.parent_id {
      None => return info.id
      Some(parent) => current = parent
    }
  }
  raise Failure(
    "opencode: session " + session_id + " is nested more than 64 levels deep",
  )
}

///|
/// Active session trees as root -> active members, plus every session fetched
/// on the way. A stale active entry that is already gone contributes nothing
/// instead of failing the whole tick; any other error, including an untagged
/// 404, fails the call.
pub(all) struct ActiveTrees {
  trees : Map[String, Array[String]]
  sessions : Map[String, SessionInfo]
}

///|
pub async fn Client::active_trees(self : Client) -> ActiveTrees raise Error {
  let ids = self.active_sessions()
  let sessions : Map[String, SessionInfo] = Map([])
  let trees : Map[String, Array[String]] = Map([])
  for id in ids {
    let root = self.session_root(id, sessions) catch {
      e => if is_session_not_found(e) { continue } else { raise e }
    }
    let members = trees.get(root).unwrap_or([])
    let next = members.copy()
    next.push(id)
    trees[root] = next
  }
  { trees, sessions, }
}

///|
/// Pending forms in a directory (`GET /api/form`).
pub(all) struct PendingForm {
  id : String
  session_id : String
  title : String
}

///|
/// Pending permission requests in a directory (`GET /api/permission/request`).
pub(all) struct PendingPermission {
  id : String
  session_id : String
  action : String
  resources : Array[String]
  message : String
}

///|
/// Read one location-scoped `{"location":..., "data":[...]}` response. A
/// tagged `LocationNotFoundError` is "no pending items"; any other 404 is an
/// error.
async fn Client::location_get(
  self : Client,
  endpoint : String,
  directory : String,
) -> Array[@json.Json]? raise Error {
  if !is_absolute(directory) {
    raise Failure(
      "opencode: location directory " + quote(directory) + " is not absolute",
    )
  }
  let path = endpoint +
    "?location%5Bdirectory%5D=" +
    query_escape(clean_path(directory))
  let value = self.call(@http.RequestMethod::Get, path, None) catch {
    e => if is_location_not_found(e) { return None } else { raise e }
  }
  match field(value, "data") {
    Some(@json.Json::Array(items)) => Some(items)
    None | Some(@json.Json::Null) =>
      raise Failure("opencode: GET " + path + ": missing data")
    Some(_) => raise Failure("opencode: GET " + path + ": malformed data")
  }
}

///|
/// Pending forms. Forms not owned by a session (MCP elicitations use the
/// `global` owner) are skipped because no session tree waits on them.
pub async fn Client::location_forms(
  self : Client,
  directory : String,
) -> Array[PendingForm] raise Error {
  let items : Array[PendingForm] = []
  let entries = match self.location_get("/api/form", directory) {
    Some(entries) => entries
    None => return items
  }
  for entry in entries {
    let id = optional_string(entry, "id").unwrap_or("")
    let session_id = optional_string(entry, "sessionID").unwrap_or("")
    if !id.has_prefix("frm_") {
      raise Failure("opencode: invalid form id " + quote(id))
    }
    if !session_id.has_prefix("ses") {
      continue
    }
    items.push({
      id,
      session_id,
      title: optional_string(entry, "title").unwrap_or(""),
    })
  }
  items
}

///|
pub async fn Client::location_permissions(
  self : Client,
  directory : String,
) -> Array[PendingPermission] raise Error {
  let items : Array[PendingPermission] = []
  let entries = match self.location_get("/api/permission/request", directory) {
    Some(entries) => entries
    None => return items
  }
  for entry in entries {
    let id = optional_string(entry, "id").unwrap_or("")
    let session_id = optional_string(entry, "sessionID").unwrap_or("")
    let action = optional_string(entry, "action").unwrap_or("")
    if !id.has_prefix("per") {
      raise Failure("opencode: invalid permission id " + quote(id))
    }
    if !session_id.has_prefix("ses") {
      raise Failure(
        "opencode: permission " +
        id +
        " has invalid session id " +
        quote(session_id),
      )
    }
    if action.length() == 0 {
      raise Failure("opencode: permission " + id + " has no action")
    }
    let resources : Array[String] = []
    match field(entry, "resources") {
      None | Some(@json.Json::Null) => ()
      Some(@json.Json::Array(values)) =>
        for value in values {
          match value {
            @json.Json::String(text) => resources.push(text)
            _ =>
              raise Failure(
                "opencode: permission " + id + " has a non-string resource",
              )
          }
        }
      Some(_) =>
        raise Failure(
          "opencode: permission " + id + " resources are not an array",
        )
    }
    items.push({
      id,
      session_id,
      action,
      resources,
      message: optional_string(entry, "message").unwrap_or(""),
    })
  }
  items
}

///|
/// Background shells still running in a directory (`GET /api/shell`).
pub async fn Client::running_shells(
  self : Client,
  directory : String,
) -> Array[String] raise Error {
  let items : Array[String] = []
  let entries = match self.location_get("/api/shell", directory) {
    Some(entries) => entries
    None => return items
  }
  for entry in entries {
    let id = optional_string(entry, "id").unwrap_or("")
    let status = optional_string(entry, "status").unwrap_or("")
    if !id.has_prefix("sh_") {
      raise Failure("opencode: invalid shell id " + quote(id))
    }
    match status {
      "running" => items.push(id)
      "exited" | "timeout" | "killed" => ()
      other =>
        raise Failure(
          "opencode: shell " + id + " has unknown status " + quote(other),
        )
    }
  }
  items
}

///|
/// The inbox IDs queued for a session and not yet delivered.
pub async fn Client::inbox(
  self : Client,
  session_id : String,
) -> Array[String] raise Error {
  if !session_id.has_prefix("ses") {
    raise Failure(
      "opencode: session id " + quote(session_id) + " must start with \"ses\"",
    )
  }
  let path = "/api/session/" + escape_segment(session_id) + "/inbox"
  let value = self.call(@http.RequestMethod::Get, path, None)
  let entries = match field(value, "data") {
    Some(@json.Json::Array(items)) => items
    _ => raise Failure("opencode: GET " + path + ": missing data")
  }
  let ids : Array[String] = []
  for entry in entries {
    let id = optional_string(entry, "id").unwrap_or("")
    if !id.has_prefix("msg_") {
      raise Failure("opencode: GET " + path + ": invalid inbox id " + quote(id))
    }
    ids.push(id)
  }
  ids
}

///|
/// The creation time (epoch ms) of a delivered user message. A message still
/// queued in the inbox is a tagged 404; check `is_message_not_found`.
pub async fn Client::message_created_at(
  self : Client,
  session_id : String,
  message_id : String,
) -> Int64 raise Error {
  if !session_id.has_prefix("ses") {
    raise Failure(
      "opencode: session id " + quote(session_id) + " must start with \"ses\"",
    )
  }
  if !message_id.has_prefix("msg_") {
    raise Failure(
      "opencode: message id " + quote(message_id) + " must start with \"msg_\"",
    )
  }
  let path = "/api/session/" +
    escape_segment(session_id) +
    "/message/" +
    escape_segment(message_id)
  let value = self.call(@http.RequestMethod::Get, path, None)
  let data = match field(value, "data") {
    Some(@json.Json::Object(_) as data) => data
    _ =>
      raise Failure(
        "opencode: GET " + path + ": response is not user message " + message_id,
      )
  }
  let id = optional_string(data, "id").unwrap_or("")
  let kind = optional_string(data, "type").unwrap_or("")
  let time = match field(data, "time") {
    Some(@json.Json::Object(_) as time) => time
    _ =>
      raise Failure(
        "opencode: GET " + path + ": response is not user message " + message_id,
      )
  }
  let created_at = optional_millis(time, "created")
  match created_at {
    Some(ts) =>
      if id == message_id && kind == "user" {
        ts
      } else {
        raise Failure(
          "opencode: GET " +
          path +
          ": response is not user message " +
          message_id,
        )
      }
    None =>
      raise Failure(
        "opencode: GET " + path + ": response is not user message " + message_id,
      )
  }
}

///|
/// The OpenCode project that owns `directory` (`GET /api/location`).
pub async fn Client::project_id(
  self : Client,
  directory : String,
) -> String raise Error {
  if !is_absolute(directory) {
    raise Failure(
      "opencode: location directory " + quote(directory) + " is not absolute",
    )
  }
  let cleaned = clean_path(directory)
  let path = "/api/location?location%5Bdirectory%5D=" + query_escape(cleaned)
  let value = self.call(@http.RequestMethod::Get, path, None)
  let project = match field(value, "project") {
    Some(@json.Json::Object(_) as project) => project
    _ =>
      raise Failure(
        "opencode: GET /api/location: missing project for " + quote(cleaned),
      )
  }
  let project_id = optional_string(project, "id").unwrap_or("")
  if project_id.length() == 0 {
    raise Failure(
      "opencode: GET /api/location: missing project for " + quote(cleaned),
    )
  }
  let resolved = optional_string(value, "directory")
  match resolved {
    Some(text) =>
      if clean_path(text) == cleaned {
        project_id
      } else {
        raise Failure(
          "opencode: GET /api/location: resolved " +
          quote(text) +
          ", want " +
          quote(cleaned),
        )
      }
    None =>
      raise Failure(
        "opencode: GET /api/location: resolved \"\", want " + quote(cleaned),
      )
  }
}

///|
/// One sandbox worktree of a project.
pub(all) struct Worktree {
  directory : String
  strategy : String
}

///|
fn worktree_from(
  value : @json.Json,
  verb : String,
  path : String,
) -> Worktree raise Error {
  let directory = match optional_string(value, "directory") {
    Some(text) => text
    None =>
      raise Failure(
        "opencode: " + verb + " " + path + ": invalid worktree directory",
      )
  }
  if !is_absolute(directory) {
    raise Failure(
      "opencode: " +
      verb +
      " " +
      path +
      ": invalid worktree directory " +
      quote(directory),
    )
  }
  {
    directory: clean_path(directory),
    strategy: optional_string(value, "strategy").unwrap_or(""),
  }
}

///|
/// The project's worktrees, including the main checkout.
pub async fn Client::list_worktrees(
  self : Client,
  project_id : String,
) -> Array[Worktree] raise Error {
  let project_id = project_id.trim().to_owned()
  if project_id.length() == 0 {
    raise Failure("opencode: worktree list requires a project ID")
  }
  let path = "/api/worktree?projectID=" + query_escape(project_id)
  let value = self.call(@http.RequestMethod::Get, path, None)
  let items : Array[Worktree] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        items.push(worktree_from(entry, "GET", path))
      }
    _ => raise Failure("opencode: GET " + path + ": malformed data")
  }
  items
}

///|
/// Create a sandbox worktree for the project. `name` selects the directory
/// slug so a retry can find an earlier creation through `list_worktrees`;
/// OpenCode suffixes duplicates rather than being idempotent. The call runs the
/// project's setup script, so it uses the longer timeout. An explicit
/// `from` starts the worktree from that checkout.
pub async fn Client::create_worktree(
  self : Client,
  project_id : String,
  name : String,
  from? : String,
) -> Worktree raise Error {
  let project_id = project_id.trim().to_owned()
  let name = name.trim().to_owned()
  if project_id.length() == 0 {
    raise Failure("opencode: worktree creation requires a project ID")
  }
  if name.length() == 0 {
    raise Failure("opencode: worktree creation requires a name")
  }
  let fields = {
    "projectID": @json.Json::string(project_id),
    "name": @json.Json::string(name),
  }
  if from is Some(directory) {
    if directory.length() == 0 {
      raise Failure("opencode: worktree creation requires a source checkout")
    }
    if !is_absolute(directory) {
      raise Failure(
        "opencode: worktree source " + quote(directory) + " is not absolute",
      )
    }
    fields["from"] = @json.Json::string(clean_path(directory))
  }
  let value = self.call(
    @http.RequestMethod::Post,
    "/api/worktree",
    Some(@json.Json::object(fields)),
    timeout_ms=CREATE_WORKTREE_TIMEOUT_MS,
  )
  worktree_from(value, "POST", "/api/worktree")
}

///|
/// Create a root session with a caller-chosen ID. OpenCode returns the existing
/// session for a repeated ID, so retries are safe.
pub async fn Client::create_session(
  self : Client,
  id : String,
  title : String,
  directory : String,
) -> SessionInfo raise Error {
  if !id.has_prefix("ses") {
    raise Failure(
      "opencode: session id " + quote(id) + " must start with \"ses\"",
    )
  }
  if !is_absolute(directory) {
    raise Failure(
      "opencode: session directory " + quote(directory) + " is not absolute",
    )
  }
  let cleaned = clean_path(directory)
  let value = self.call(
    @http.RequestMethod::Post,
    "/api/session",
    Some(
      @json.Json::object({
        "id": @json.Json::string(id),
        "title": @json.Json::string(title),
        "location": @json.Json::object({
          "directory": @json.Json::string(cleaned),
        }),
      }),
    ),
  )
  let data = match field(value, "data") {
    Some(@json.Json::Object(_) as data) => data
    _ => raise Failure("opencode: POST /api/session: missing data")
  }
  let session = session_from(data) catch {
    e => raise Failure("opencode: POST /api/session: " + error_message(e))
  }
  if session.id != id {
    raise Failure(
      "opencode: POST /api/session: returned session " +
      quote(session.id) +
      ", want " +
      quote(id),
    )
  }
  match session.parent_id {
    Some(parent) =>
      raise Failure(
        "opencode: POST /api/session: session " +
        id +
        " is a child of " +
        parent,
      )
    None => ()
  }
  if clean_path(session.directory) != cleaned {
    raise DirectoryMismatch(got=session.directory, want=cleaned)
  }
  session
}

///|
/// Send text as a user message with a caller-chosen ID. Resending the same ID
/// returns the original message, so retries are safe.
pub async fn Client::prompt(
  self : Client,
  session_id : String,
  message_id : String,
  text : String,
) -> Unit raise Error {
  if !session_id.has_prefix("ses") {
    raise Failure(
      "opencode: session id " + quote(session_id) + " must start with \"ses\"",
    )
  }
  if !message_id.has_prefix("msg_") {
    raise Failure(
      "opencode: message id " + quote(message_id) + " must start with \"msg_\"",
    )
  }
  let path = "/api/session/" + escape_segment(session_id) + "/prompt"
  let value = self.call(
    @http.RequestMethod::Post,
    path,
    Some(
      @json.Json::object({
        "id": @json.Json::string(message_id),
        "text": @json.Json::string(text),
      }),
    ),
  )
  let data = match field(value, "data") {
    Some(@json.Json::Object(_) as data) => data
    _ =>
      raise Failure(
        "opencode: POST " +
        path +
        ": response does not confirm user message " +
        message_id,
      )
  }
  let id = optional_string(data, "id").unwrap_or("")
  let session = optional_string(data, "sessionID").unwrap_or("")
  let kind = optional_string(data, "type").unwrap_or("")
  if id != message_id || session != session_id || kind != "user" {
    raise Failure(
      "opencode: POST " +
      path +
      ": response does not confirm user message " +
      message_id,
    )
  }
}
