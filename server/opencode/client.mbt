///|
/// OpenCode V2 client and service discovery.
///
/// Discovery never starts OpenCode. It reads the managed service state from
/// `opencode service status` / `service get password`, or from
/// `GILIR_OPENCODE_URL` + `OPENCODE_PASSWORD` for an external server.
using @domain {
  type OpenCodeObservation,
  type ObservationHealth,
  type AttemptObservation,
  type DispatchAttempt,
}

///|
/// A quiet session tree must idle for this long before it counts as settled.
pub const SETTLE_TIMEOUT_MS : Int64 = 10_000L

///|
/// A task may wait for a person this long before a timeout blocks it and
/// releases its slot.
pub const WAIT_TIMEOUT_MS : Int64 = 900_000L

///|
fn base64_encode(text : String) -> String {
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  let bytes : Array[Int32] = []
  for i = 0; i < text.length(); i = i + 1 {
    bytes.push(text.get_char(i).unwrap().to_int())
  }
  let out = StringBuilder::new()
  let mut i = 0
  while i < bytes.length() {
    let a = bytes[i]
    let b = if i + 1 < bytes.length() { bytes[i + 1] } else { 0 }
    let c = if i + 2 < bytes.length() { bytes[i + 2] } else { 0 }
    out.write_char(alphabet.get_char((a >> 2) & 0x3F).unwrap())
    out.write_char(
      alphabet.get_char((((a & 0x03) << 4) | (b >> 4)) & 0x3F).unwrap(),
    )
    if i + 1 < bytes.length() {
      out.write_char(
        alphabet.get_char((((b & 0x0F) << 2) | (c >> 6)) & 0x3F).unwrap(),
      )
    } else {
      out.write_char('=')
    }
    if i + 2 < bytes.length() {
      out.write_char(alphabet.get_char(c & 0x3F).unwrap())
    } else {
      out.write_char('=')
    }
    i = i + 3
  }
  out.to_string()
}

///|
pub(all) struct Discovery {
  url : String
  password : String
}

///|
fn first_http_line(text : String) -> String? {
  for line in text.split("\n") {
    let trimmed = line.trim().to_string()
    if trimmed.has_prefix("http://") || trimmed.has_prefix("https://") {
      return Some(trimmed)
    }
  }
  None
}

///|
pub async fn discover() -> Discovery raise @protocol.AppError {
  let env_url = @env.get_env_var("GILIR_OPENCODE_URL")
  let env_password = @env.get_env_var("OPENCODE_PASSWORD").unwrap_or("")
  match env_url {
    Some(url) if url.trim().length() > 0 =>
      { url: url.trim().to_string(), password: env_password, }
    _ => {
      let (code, stdout, stderr) = @process.collect_output("opencode", [
        "service", "status",
      ]) catch {
        _ => raise @protocol.Internal("opencode CLI is not installed")
      }
      let output = stdout.text() catch { _ => "" }
      let errors = stderr.text() catch { _ => "" }
      let url = match first_http_line(output) {
        Some(value) => value
        None => {
          if output.contains("stopped") || output.contains("not running") {
            raise @protocol.Conflict(
              "OpenCode is not running: start it with \"opencode service start\"",
            )
          }
          let detail = if errors.trim().length() > 0 { errors } else { output }
          raise @protocol.Internal("opencode service status failed: \{detail}")
        }
      }
      let (password_code, password_out, _) = @process.collect_output(
        "opencode",
        ["service", "get", "password"],
      ) catch {
        _ => raise @protocol.Internal("opencode service password unavailable")
      }
      let password = password_out.text() catch { _ => "" }
      { url, password: password.trim().to_string(), }
    }
  }
}

///|
pub struct Client {
  base : String
  password : String
}

///|
pub fn Client::new(discovery : Discovery) -> Client {
  { base: discovery.url, password: discovery.password, }
}

///|
pub fn Client::url(self : Client) -> String {
  self.base
}

///|
fn Client::headers(self : Client) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map::new()
  headers[@http.CaseInsensitiveString("accept")] = "application/json"
  if self.password.length() > 0 {
    headers[@http.CaseInsensitiveString("authorization")] = "Basic " +
      base64_encode("opencode:" + self.password)
  }
  headers
}

///|
pub async fn Client::get_json(
  self : Client,
  path : String,
) -> @json.Json raise @protocol.AppError {
  let (response, body) = @http.get(self.base + path, headers=self.headers()) catch {
    _ => raise @protocol.Internal("OpenCode is not reachable")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal("OpenCode GET \{path}: HTTP \{response.code}")
  }
  let text = body.text() catch { _ => "{}" }
  @json.parse(text) catch {
    _ => @json.null
  }
}

///|
pub async fn Client::post_json(
  self : Client,
  path : String,
  payload : @json.Json,
) -> @json.Json raise @protocol.AppError {
  let body = payload.stringify()
  let (response, data) = @http.post(
    self.base + path,
    body,
    headers=self.headers(),
  ) catch {
    _ => raise @protocol.Internal("OpenCode is not reachable")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal("OpenCode POST \{path}: HTTP \{response.code}")
  }
  let text = data.text() catch { _ => "{}" }
  @json.parse(text) catch {
    _ => @json.null
  }
}

///|
fn json_string(value : @json.Json, key : String) -> String? {
  match value {
    @json.Json::Object(fields) =>
      match fields.get(key) {
        Some(@json.Json::String(text)) => Some(text)
        _ => None
      }
    _ => None
  }
}

///|
pub async fn Client::server_pid(
  self : Client,
) -> Int64 raise @protocol.AppError {
  let info = self.get_json("/api/info")
  match json_string(info, "pid") {
    Some(text) => {
      let value = @string.parse_int(text) catch { _ => 0 }
      value.to_int64()
    }
    None => 0L
  }
}

///|
pub struct ActiveSession {
  id : String
  directory : String
  parent_id : String?
}

///|
pub async fn Client::active_sessions(
  self : Client,
) -> Array[ActiveSession] raise @protocol.AppError {
  let value = self.get_json("/api/session/active")
  let items : Array[ActiveSession] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        let id = json_string(entry, "id").unwrap_or("")
        let directory = json_string(entry, "directory").unwrap_or("")
        let parent_id = json_string(entry, "parentID")
        if id.length() > 0 {
          items.push({ id, directory, parent_id, })
        }
      }
    @json.Json::Object(fields) =>
      match fields.get("sessions") {
        Some(@json.Json::Array(entries)) =>
          for entry in entries {
            let id = json_string(entry, "id").unwrap_or("")
            let directory = json_string(entry, "directory").unwrap_or("")
            let parent_id = json_string(entry, "parentID")
            if id.length() > 0 {
              items.push({ id, directory, parent_id, })
            }
          }
        _ => ()
      }
    _ => ()
  }
  items
}

///|
pub async fn Client::create_session(
  self : Client,
  directory : String,
  title : String,
) -> String raise @protocol.AppError {
  let payload = @json.Json::object({
    "title": @json.Json::string(title),
    "directory": @json.Json::string(directory),
  })
  let response = self.post_json("/api/session", payload)
  json_string(response, "id").unwrap_or("")
}

///|
pub async fn Client::prompt(
  self : Client,
  session_id : String,
  message_id : String,
  text : String,
) -> Unit raise @protocol.AppError {
  let payload = @json.Json::object({
    "messageID": @json.Json::string(message_id),
    "text": @json.Json::string(text),
  })
  let _ = self.post_json("/api/session/\{session_id}/prompt", payload)
}

///|
/// Passive observation. The watcher never creates sessions or prompts except
/// when applying a reservation; this call only reads service state.
pub async fn observe(
  client : Client,
  attempts : Array[DispatchAttempt],
) -> OpenCodeObservation raise @protocol.AppError {
  let sessions = client.active_sessions() catch {
    error =>
      return {
        health: @domain.Unavailable(message=error.message()),
        active_trees: 0,
        attempts: [],
      }
  }
  let observations : Array[AttemptObservation] = []
  let mut active_trees = 0
  for session in sessions {
    if session.parent_id == None {
      active_trees = active_trees + 1
    }
  }
  for attempt in attempts {
    let mut found = None
    for session in sessions {
      let matches = match attempt.session_id {
        Some(id) => session.id == id
        None => session.directory == attempt.worktree.unwrap_or("")
      }
      if matches {
        found = Some(session)
        break
      }
    }
    let directory = attempt.worktree.unwrap_or(attempt.repo_path)
    let pending_forms = if attempt.task_status.scheduler_owned() {
      client.location_forms(directory) catch {
        _ => []
      }
    } else {
      []
    }
    let pending_permissions = if attempt.task_status.scheduler_owned() {
      client.location_permissions(directory) catch {
        _ => []
      }
    } else {
      []
    }
    let shells = client.running_shells(directory) catch { _ => [] }
    let pending_input = pending_forms.length() > 0 ||
      pending_permissions.length() > 0
    let running = shells.length() > 0
    let since = @async.now() - attempt.task_status_since
    let observation : AttemptObservation = {
      attempt_id: attempt.id,
      tree_active: (match found {
        Some(_) => true
        None => false
      }) ||
      running,
      pending_input,
      quiet: match found {
        Some(_) => false
        None => true
      },
      failed: false,
      session_id: match found {
        Some(session) => Some(session.id)
        None => None
      },
      session_url: match found {
        Some(session) => Some(client.base + "/server/" + session.id)
        None => None
      },
      failure_detail: None,
      settle_elapsed: since >= SETTLE_TIMEOUT_MS,
      wait_elapsed: since >= WAIT_TIMEOUT_MS,
    }
    observations.push(observation)
  }
  { health: @domain.Available, active_trees, attempts: observations, }
}

///|
/// A pending form (or MCP elicitation) a session waits on.
pub(all) struct PendingForm {
  id : String
  session_id : String
  title : String
}

///|
/// A pending permission request a session waits on.
pub(all) struct PendingPermission {
  id : String
  session_id : String
  action : String
  message : String
}

///|
fn location_items(value : @json.Json) -> Array[@json.Json] {
  match value {
    @json.Json::Array(items) => items
    @json.Json::Object(fields) =>
      match fields.get("data") {
        Some(@json.Json::Array(items)) => items
        _ => []
      }
    _ => []
  }
}

///|
/// Pending forms in a directory. A location OpenCode does not know has no
/// pending items.
pub async fn Client::location_forms(
  self : Client,
  directory : String,
) -> Array[PendingForm] raise @protocol.AppError {
  let encoded = encode_query(directory)
  let value = self.get_json("/api/form?location%5Bdirectory%5D=" + encoded)
  let items : Array[PendingForm] = []
  for entry in location_items(value) {
    let id = json_string(entry, "id").unwrap_or("")
    let session_id = json_string(entry, "sessionID").unwrap_or("")
    if id.has_prefix("frm_") && session_id.has_prefix("ses") {
      items.push({
        id,
        session_id,
        title: json_string(entry, "title").unwrap_or(""),
      })
    }
  }
  items
}

///|
/// Pending permission requests in a directory.
pub async fn Client::location_permissions(
  self : Client,
  directory : String,
) -> Array[PendingPermission] raise @protocol.AppError {
  let encoded = encode_query(directory)
  let value = self.get_json(
    "/api/permission/request?location%5Bdirectory%5D=" + encoded,
  )
  let items : Array[PendingPermission] = []
  for entry in location_items(value) {
    let id = json_string(entry, "id").unwrap_or("")
    let session_id = json_string(entry, "sessionID").unwrap_or("")
    let action = json_string(entry, "action").unwrap_or("")
    if id.has_prefix("per") &&
      session_id.has_prefix("ses") &&
      action.length() > 0 {
      items.push({
        id,
        session_id,
        action,
        message: json_string(entry, "message").unwrap_or(""),
      })
    }
  }
  items
}

///|
/// Background shells still running in a directory. Exited commands are never
/// reported.
pub async fn Client::running_shells(
  self : Client,
  directory : String,
) -> Array[String] raise @protocol.AppError {
  let encoded = encode_query(directory)
  let value = self.get_json("/api/shell?location%5Bdirectory%5D=" + encoded)
  let items : Array[String] = []
  for entry in location_items(value) {
    let id = json_string(entry, "id").unwrap_or("")
    let status_ = json_string(entry, "status").unwrap_or("")
    if id.has_prefix("sh_") && status_ == "running" {
      items.push(id)
    }
  }
  items
}

///|
/// Percent-encode a directory for a query-string parameter.
fn encode_query(text : String) -> String {
  let out = StringBuilder::new()
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '-' ||
      ch == '_' ||
      ch == '.' ||
      ch == '~' ||
      ch == '/' {
      out.write_char(ch)
    } else {
      let value = ch.to_int()
      let digits = "0123456789ABCDEF"
      out.write_char('%')
      out.write_char(digits.get_char((value >> 4) & 0xF).unwrap())
      out.write_char(digits.get_char(value & 0xF).unwrap())
    }
  }
  out.to_string()
}
