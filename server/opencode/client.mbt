/// OpenCode V2 client and managed-service discovery.
///
/// Discovery never starts OpenCode: it reads `opencode service status` /
/// `service get password`, or `GILIR_OPENCODE_URL` + `OPENCODE_PASSWORD`.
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
/// UTF-8 byte length of a string.
fn utf8_length(text : String) -> Int32 {
  // Count the UTF-8 encoding directly, which is exact for surrogate pairs.
  let bytes = @utf8.encode(text)
  bytes.length()
}

///|
/// The UTF-8 bytes of a string.
fn utf8_bytes(text : String) -> Bytes {
  @utf8.encode(text)
}

///|
/// Base64 (standard alphabet, padded). The web UI link encodes the origin this
/// way, so the encoding must be exact.
fn base64_encode(text : String) -> String {
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  // Base64 works over UTF-8 bytes, not characters.
  let encoded = utf8_bytes(text)
  let bytes : Array[Int32] = []
  for i = 0; i < encoded.length(); i = i + 1 {
    bytes.push(encoded[i].to_int())
  }
  let out = StringBuilder()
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
/// Percent-encode one value over its UTF-8 bytes (RFC 3986 unreserved
/// characters stay bare). Encoding UTF-16 code units would corrupt any path
/// with a non-ASCII character.
fn encode_query(text : String) -> String {
  let out = StringBuilder()
  let digits = "0123456789ABCDEF"
  let bytes = utf8_bytes(text)
  for i = 0; i < bytes.length(); i = i + 1 {
    let value = bytes[i].to_int()
    let bare = (value >= 0x61 && value <= 0x7A) ||
      (value >= 0x41 && value <= 0x5A) ||
      (value >= 0x30 && value <= 0x39) ||
      value == 0x2D ||
      value == 0x5F ||
      value == 0x2E ||
      value == 0x7E
    if bare {
      out.write_char(Int32::unsafe_to_char(value))
    } else {
      out.write_char('%')
      out.write_char(digits.get_char((value >> 4) & 0xF).unwrap())
      out.write_char(digits.get_char(value & 0xF).unwrap())
    }
  }
  out.to_string()
}

///|
/// Percent-encode one path segment, additionally keeping `/` bare so absolute
/// directories survive.
fn encode_path(text : String) -> String {
  let out = StringBuilder()
  let digits = "0123456789ABCDEF"
  let bytes = utf8_bytes(text)
  for i = 0; i < bytes.length(); i = i + 1 {
    let value = bytes[i].to_int()
    let bare = (value >= 0x61 && value <= 0x7A) ||
      (value >= 0x41 && value <= 0x5A) ||
      (value >= 0x30 && value <= 0x39) ||
      value == 0x2D ||
      value == 0x5F ||
      value == 0x2E ||
      value == 0x7E ||
      value == 0x2F
    if bare {
      out.write_char(Int32::unsafe_to_char(value))
    } else {
      out.write_char('%')
      out.write_char(digits.get_char((value >> 4) & 0xF).unwrap())
      out.write_char(digits.get_char(value & 0xF).unwrap())
    }
  }
  out.to_string()
}

///|
pub(all) struct Discovery {
  url : String
  password : String
}

///|
/// The loopback origin of the managed or external service. Credentials never
/// appear here.
fn first_http_line(text : String) -> String? {
  for line in text.split("\n") {
    let trimmed = line.trim().to_owned()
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
      { url: url.trim().to_owned(), password: env_password, }
    _ => {
      let (code, stdout, stderr) = @process.collect_output("opencode", [
        "service", "status",
      ]) catch {
        _ =>
          raise @protocol.Internal(
            "the opencode CLI is not installed: install OpenCode or set GILIR_OPENCODE_URL and OPENCODE_PASSWORD",
          )
      }
      let output = stdout.text() catch { _ => "" }
      let errors = stderr.text() catch { _ => "" }
      let url = match first_http_line(output) {
        Some(value) => value
        None =>
          if output.contains("stopped") || output.contains("not running") {
            raise @protocol.Conflict(
              "OpenCode is not running: start it with \"opencode service start\"",
            )
          } else {
            let detail = if errors.trim().length() > 0 {
              errors
            } else {
              output
            }
            raise @protocol.Internal(
              "opencode service status failed (exit \{code}): \{detail}",
            )
          }
      }
      let (password_code, password_out, _) = @process.collect_output(
        "opencode",
        ["service", "get", "password"],
      ) catch {
        _ => raise @protocol.Internal("opencode service password unavailable")
      }
      let password = (password_out.text() catch { _ => "" }).trim().to_owned()
      if password_code != 0 || password.length() == 0 {
        raise @protocol.Internal(
          "opencode service get password returned no password (exit \{password_code})",
        )
      }
      { url, password, }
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
/// The service origin, without credentials or a trailing slash.
pub fn Client::url(self : Client) -> String {
  // Strip the scheme, then cut at the first `/` after the authority so
  // `http://host:1/` keeps its origin instead of collapsing to `http:`.
  let start = if self.base.has_prefix("https://") {
    8
  } else if self.base.has_prefix("http://") {
    7
  } else {
    0
  }
  let mut end = self.base.length()
  for i = start; i < self.base.length(); i = i + 1 {
    if self.base.get_char(i).unwrap() == '/' {
      end = i
      break
    }
  }
  self.base[:end].to_owned()
}

///|
/// The web UI link for a session: `<origin>/server/<base64(origin)>/session/<id>`.
pub fn Client::link(self : Client, session_id : String) -> String {
  let origin = self.url()
  origin +
  "/server/" +
  base64_encode(origin) +
  "/session/" +
  encode_path(session_id)
}

///|
fn Client::headers(self : Client) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("accept")] = "application/json"
  if self.password.length() > 0 {
    headers[@http.CaseInsensitiveString("authorization")] = "Basic " +
      base64_encode("opencode:" + self.password)
  }
  headers
}

///|
/// One answered HTTP exchange. OpenCode tags its error bodies with a `_tag`
/// field that identifies what the 404 is about (`SessionNotFoundError`,
/// `MessageNotFoundError`, `LocationNotFoundError`, ...), so callers can tell a
/// deleted row from a route or a server the client does not understand.
pub(all) struct HttpResponse {
  code : Int32
  tag : String
  message : String
  body : @json.Json
}

///|
/// The `_tag`/`message` OpenCode reports in a non-2xx body, truncated like
/// main does. A body that is not an object, or does not name them, yields empty
/// strings, which read as "untagged".
fn error_tag(value : @json.Json) -> (String, String) {
  let tag = json_string(value, "_tag").unwrap_or("")
  let message = json_string(value, "message").unwrap_or("")
  // The tag is compared exactly, so it is only length-bounded, never trimmed:
  // a whitespace-padded tag is not the tagged 404 main recognises.
  (truncate(tag, 100), truncate(message.trim().to_owned(), 300))
}

///|
/// Send one request and return its status, tag and body. Transport failures
/// are raised; caller-specific handling of non-2xx responses happens above it.
async fn Client::exchange_typed(
  self : Client,
  verb : @http.RequestMethod,
  path : String,
  payload : @json.Json?,
) -> HttpResponse raise OpenCodeError {
  let headers = self.headers()
  // `@http.request` writes a `Json` body as empty; send the serialized string
  // so OpenCode actually receives the payload.
  let body : String = match payload {
    Some(value) => value.stringify()
    None => ""
  }
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  // The HTTP client only writes a body when Content-Length is supplied; without
  // it the request goes out empty and OpenCode creates a blank session.
  // Content-Length is a byte count. `String::length()` counts UTF-16 code
  // units, so a non-ASCII title would send a short length and truncate the
  // JSON body.
  headers[@http.CaseInsensitiveString("content-length")] = utf8_length(body).to_string()
  let (response, data) = @http.request(
    self.url() + path,
    verb,
    headers,
    body,
  ) catch {
    _ => raise OpenCodeError::Failure(message="OpenCode is not reachable")
  }
  let text = data.text() catch { _ => "" }
  let parsed = @json.parse(text) catch { _ => @json.null }
  let (tag, message) = if response.code >= 200 && response.code < 300 {
    ("", "")
  } else {
    error_tag(parsed)
  }
  {
    code: response.code,
    tag,
    message,
    body: parsed,
  }
}

///|
let auth_help = "cannot authenticate to OpenCode: check OPENCODE_PASSWORD or the managed service password"

///|
/// Keep read errors compatible with callers that classify tagged 404s.
async fn Client::exchange(
  self : Client,
  verb : @http.RequestMethod,
  path : String,
  payload : @json.Json?,
) -> HttpResponse raise @protocol.AppError {
  let response = self.exchange_typed(verb, path, payload) catch {
    (error : OpenCodeError) => raise @protocol.Internal(error.message())
  }
  if response.code == 401 || response.code == 403 {
    raise @protocol.Internal(auth_help)
  }
  response
}

///|
/// The `opencode: ...` text for a failed exchange, matching main's formatting.
fn describe_http(
  verb : @http.RequestMethod,
  path : String,
  response : HttpResponse,
) -> String {
  let error : OpenCodeError = Status(
    verb=method_name(verb),
    path~,
    code=response.code,
    tag=response.tag,
    detail=response.message,
  )
  error.message()
}

///|
/// The status a tagged 404 reports, or `None` for any other answer. Only a
/// tagged 404 means "this row is gone"; an untagged 404 is a routing or server
/// problem and must fail like any other error.
fn tagged_404(response : HttpResponse, tag : String) -> Bool {
  response.code == 404 && response.tag == tag
}

///|
async fn Client::request(
  self : Client,
  verb : @http.RequestMethod,
  path : String,
  payload : @json.Json?,
) -> @json.Json raise @protocol.AppError {
  let response = self.exchange(verb, path, payload)
  if response.code == 404 {
    // A tagged 404 is the documented "this row is gone" answer. Callers use it
    // to distinguish a deleted session from an unreadable server.
    raise @protocol.NotFound("OpenCode 404 for \{path}")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal(describe_http(verb, path, response))
  }
  response.body
}

///|
/// A JSON write whose non-2xx responses keep their status code, so the watcher
/// can tell a definitive refusal from a transient one. A body `_tag`/`message`
/// is folded into the detail for the human-readable error.
async fn Client::write(
  self : Client,
  verb : @http.RequestMethod,
  path : String,
  payload : @json.Json?,
) -> @json.Json raise OpenCodeError {
  let response = self.exchange_typed(verb, path, payload)
  let code = response.code
  if code >= 200 && code < 300 {
    return response.body
  }
  if code == 401 || code == 403 {
    // The server refused the credentials outright: say how to fix them rather
    // than only naming the status. This is not definitive, so the caller still
    // retries after a credential rotation.
    raise OpenCodeError::Status(
      verb=method_name(verb),
      path~,
      code~,
      tag="AuthenticationError",
      detail=auth_help,
    )
  }
  let (tag, detail) = error_tag(data_of(response.body))
  raise OpenCodeError::Status(verb=method_name(verb), path~, code~, tag~, detail~)
}

///|
fn method_name(verb : @http.RequestMethod) -> String {
  match verb {
    @http.RequestMethod::Get => "GET"
    @http.RequestMethod::Post => "POST"
    @http.RequestMethod::Put => "PUT"
    @http.RequestMethod::Patch => "PATCH"
    @http.RequestMethod::Delete => "DELETE"
    @http.RequestMethod::Head => "HEAD"
    @http.RequestMethod::Options => "OPTIONS"
    @http.RequestMethod::Connect => "CONNECT"
    @http.RequestMethod::Trace => "TRACE"
  }
}

///|
fn truncate(text : String, limit : Int32) -> String {
  if text.length() <= limit {
    text
  } else {
    text[:limit].to_owned() + "…"
  }
}

///|
fn field(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
/// Unwrap `{ "data": ... }`, the envelope every V2 object response uses.
fn data_of(value : @json.Json) -> @json.Json {
  field(value, "data").unwrap_or(value)
}

///|
fn json_string(value : @json.Json, name : String) -> String? {
  match field(value, name) {
    Some(@json.Json::String(text)) => Some(text)
    _ => None
  }
}

///|
fn json_int(value : @json.Json, name : String) -> Int64? {
  match field(value, name) {
    Some(@json.Json::Number(number, ..)) => Some(number.to_int64())
    _ => None
  }
}

///|
/// The process ID reported by `GET /api/info`.
pub async fn Client::server_pid(
  self : Client,
) -> Int64 raise @protocol.AppError {
  // Main reads the pid at the top level of `/api/info` (unwrapped) and requires
  // a positive integer. Accepting a wrapped or fractional pid would let an
  // unreadable identity look like a live server and mask a restart.
  let info = self.request(@http.RequestMethod::Get, "/api/info", None)
  match field(info, "pid") {
    Some(@json.Json::Number(value, ..)) =>
      if value < 1.0 || value > 9007199254740992.0 ||
        value != value.floor() {
        raise @protocol.Internal(
          "OpenCode /api/info returned an invalid pid",
        )
      } else {
        value.to_int64()
      }
    Some(_) =>
      raise @protocol.Internal("OpenCode /api/info returned an invalid pid")
    None => raise @protocol.Internal("OpenCode /api/info is missing pid")
  }
}

///|
/// Active sessions keyed by ID, as reported by `GET /api/session/active`. The
/// response is `{"data": {"<sessionID>": {"type": "running"}}}`.
pub(all) struct ActiveSessions {
  ids : Array[String]
}

///|
pub async fn Client::active_sessions(
  self : Client,
) -> ActiveSessions raise @protocol.AppError {
  let value = self.request(
    @http.RequestMethod::Get,
    "/api/session/active",
    None,
  )
  let ids : Array[String] = []
  match field(value, "data") {
    None =>
      raise @protocol.Internal("OpenCode /api/session/active is missing data")
    Some(@json.Json::Object(entries)) =>
      for entry in entries {
        let (id, state) = entry
        if !id.has_prefix("ses") {
          raise @protocol.Internal(
            "OpenCode active session \{id} has an invalid id",
          )
        }
        match json_string(state, "type") {
          Some("running") => ids.push(id)
          Some(other) =>
            raise @protocol.Internal(
              "OpenCode active session \{id} has unknown state \{other}",
            )
          None =>
            raise @protocol.Internal(
              "OpenCode active session \{id} has no state",
            )
        }
      }
    Some(_) =>
      raise @protocol.Internal(
        "OpenCode /api/session/active data is not an object",
      )
  }
  ids.sort()
  { ids, }
}

///|
pub(all) struct SessionInfo {
  id : String
  directory : String
  parent_id : String?
  idle_at : Int64?
  outcome : String?
}

///|
fn session_from(value : @json.Json) -> SessionInfo raise @protocol.AppError {
  let id = match json_string(value, "id") {
    Some(id) => id
    None => raise @protocol.Internal("OpenCode session has no id")
  }
  if !id.has_prefix("ses") {
    raise @protocol.Internal("OpenCode session \{id} has an invalid id")
  }
  // V2 reports the directory under `location` and the idle timestamp under
  // `time`; older fixtures used top-level `directory`/`idleAt`, so accept both.
  let directory = json_string(value, "directory").unwrap_or("")
  let directory = if directory.length() > 0 {
    directory
  } else {
    match field(value, "location") {
      Some(location) => json_string(location, "directory").unwrap_or("")
      None => ""
    }
  }
  let idle_at = match json_int(value, "idleAt") {
    Some(ts) => Some(ts)
    None =>
      match field(value, "time") {
        Some(time) => json_int(time, "idle")
        None => None
      }
  }
  let parent_id = match json_string(value, "parentID") {
    // An empty parentID is a root in OpenCode, not a parent to fetch.
    Some(parent) =>
      if parent.trim().length() > 0 {
        Some(parent)
      } else {
        None
      }
    None => None
  }
  {
    id,
    directory,
    parent_id,
    idle_at,
    outcome: json_string(value, "outcome"),
  }
}

///|
/// Request one object, treating only OpenCode's tagged 404 for `tag` as
/// `NotFound`. An untagged or differently-tagged 404 is an unreadable server or
/// route, so it fails like any other error instead of masquerading as a
/// missing row.
async fn Client::request_tagged(
  self : Client,
  verb : @http.RequestMethod,
  path : String,
  payload : @json.Json?,
  tag : String,
) -> @json.Json raise @protocol.AppError {
  let response = self.exchange(verb, path, payload)
  if tagged_404(response, tag) {
    raise @protocol.NotFound("OpenCode 404 for \{path}")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal(describe_http(verb, path, response))
  }
  response.body
}

///|
/// `GET /api/session/<id>`. A missing session is a `NotFound` so the watcher
/// can distinguish a vanished session from an unreadable server.
pub async fn Client::session(
  self : Client,
  session_id : String,
) -> SessionInfo raise @protocol.AppError {
  if !session_id.has_prefix("ses") {
    raise @protocol.Invalid("invalid OpenCode session id")
  }
  let value = self.request_tagged(
    @http.RequestMethod::Get,
    "/api/session/" + encode_path(session_id),
    None,
    "SessionNotFoundError",
  )
  let info = session_from(data_of(value))
  // A reply for another session would let a stale or wrong row attach itself
  // to this tree, so identity is checked before anything caches it.
  if info.id != session_id {
    raise @protocol.Internal(
      "OpenCode returned session \{info.id}, expected \{session_id}",
    )
  }
  info
}

///|
/// The root of a session tree by walking `parentID` upward. A cycle or an
/// over-deep chain fails closed rather than looping.
pub async fn Client::session_root(
  self : Client,
  session_id : String,
  cache : Map[String, SessionInfo],
) -> String raise @protocol.AppError {
  let mut current = session_id
  let mut depth = 0
  while depth < 64 {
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
      Some(parent) => {
        current = parent
        depth = depth + 1
      }
    }
  }
  raise @protocol.Internal("OpenCode session \{session_id} has a parent cycle")
}

///|
/// Active session trees as root -> active members, plus every session fetched
/// on the way. A stale active entry that is already gone contributes nothing
/// instead of failing the whole tick.
pub(all) struct ActiveTrees {
  trees : Map[String, Array[String]]
  sessions : Map[String, SessionInfo]
}

///|
pub async fn Client::active_trees(
  self : Client,
) -> ActiveTrees raise @protocol.AppError {
  let active = self.active_sessions()
  let sessions : Map[String, SessionInfo] = Map([])
  let trees : Map[String, Array[String]] = Map([])
  for id in active.ids {
    let root = self.session_root(id, sessions) catch {
      (error : @protocol.AppError) =>
        match error {
          NotFound(_) => continue
          _ => raise error
        }
    }
    let members = trees.get(root).unwrap_or([])
    let next = members.copy()
    next.push(id)
    trees[root] = next
  }
  { trees, sessions, }
}

///|
/// Pending forms in a directory (`GET /api/form`). A location OpenCode does
/// not know has no pending items.
pub(all) struct PendingForm {
  id : String
  session_id : String
  title : String
}

///|
pub fn location_data(
  value : @json.Json,
) -> Array[@json.Json] raise @protocol.AppError {
  match field(value, "data") {
    Some(@json.Json::Array(items)) => items
    None =>
      raise @protocol.Internal("OpenCode location response is missing data")
    Some(_) =>
      raise @protocol.Internal("OpenCode location data is not an array")
  }
}

///|
async fn Client::location(
  self : Client,
  endpoint : String,
  directory : String,
) -> Array[@json.Json] raise @protocol.AppError {
  if !directory.has_prefix("/") {
    raise @protocol.Invalid("OpenCode location directory must be absolute")
  }
  let path = endpoint + "?location%5Bdirectory%5D=" + encode_query(directory)
  let response = self.exchange(@http.RequestMethod::Get, path, None)
  // Only the tagged LocationNotFoundError means OpenCode does not know this
  // directory, which reads as "no pending items". An untagged 404 is a broken
  // route or server and must fail, otherwise a real outage looks quiet.
  if tagged_404(response, "LocationNotFoundError") {
    return []
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal(
      describe_http(@http.RequestMethod::Get, path, response),
    )
  }
  location_data(response.body)
}

///|
pub async fn Client::location_forms(
  self : Client,
  directory : String,
) -> Array[PendingForm] raise @protocol.AppError {
  let items : Array[PendingForm] = []
  for entry in self.location("/api/form", directory) {
    let id = json_string(entry, "id").unwrap_or("")
    let session_id = json_string(entry, "sessionID").unwrap_or("")
    if !id.has_prefix("frm_") {
      raise @protocol.Internal("OpenCode form \{id} has an invalid id")
    }
    // Forms with a non-session owner (MCP elicitations use "global") are not
    // owned by any session tree, so no task waits on them.
    if !session_id.has_prefix("ses") {
      continue
    }
    items.push({
      id,
      session_id,
      title: json_string(entry, "title").unwrap_or(""),
    })
  }
  items
}

///|
pub(all) struct PendingPermission {
  id : String
  session_id : String
  action : String
  resources : Array[String]
  message : String
}

///|
pub async fn Client::location_permissions(
  self : Client,
  directory : String,
) -> Array[PendingPermission] raise @protocol.AppError {
  let items : Array[PendingPermission] = []
  for entry in self.location("/api/permission/request", directory) {
    let id = json_string(entry, "id").unwrap_or("")
    let session_id = json_string(entry, "sessionID").unwrap_or("")
    let action = json_string(entry, "action").unwrap_or("")
    if !id.has_prefix("per") {
      raise @protocol.Internal("OpenCode permission \{id} has an invalid id")
    }
    if !session_id.has_prefix("ses") {
      raise @protocol.Internal(
        "OpenCode permission \{id} has an invalid session id",
      )
    }
    if action.length() == 0 {
      raise @protocol.Internal("OpenCode permission \{id} has no action")
    }
    let resources : Array[String] = []
    match field(entry, "resources") {
      Some(@json.Json::Array(values)) =>
        for value in values {
          match value {
            @json.Json::String(text) => resources.push(text)
            _ =>
              raise @protocol.Internal(
                "OpenCode permission \{id} has a non-string resource",
              )
          }
        }
      Some(@json.Json::Null) | None => ()
      Some(_) =>
        raise @protocol.Internal(
          "OpenCode permission \{id} resources are not an array",
        )
    }
    items.push({
      id,
      session_id,
      action,
      resources,
      message: json_string(entry, "message").unwrap_or(""),
    })
  }
  items
}

///|
/// Background shells still running in a directory (`GET /api/shell`).
pub async fn Client::running_shells(
  self : Client,
  directory : String,
) -> Array[String] raise @protocol.AppError {
  let items : Array[String] = []
  for entry in self.location("/api/shell", directory) {
    let id = json_string(entry, "id").unwrap_or("")
    let status_ = json_string(entry, "status").unwrap_or("")
    if !id.has_prefix("sh_") {
      raise @protocol.Internal("OpenCode shell \{id} has an invalid id")
    }
    match status_ {
      "running" => items.push(id)
      "exited" | "timeout" | "killed" => ()
      other =>
        raise @protocol.Internal(
          "OpenCode shell \{id} has unknown status \{other}",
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
) -> Array[String] raise @protocol.AppError {
  if !session_id.has_prefix("ses") {
    raise @protocol.Invalid("invalid OpenCode session id")
  }
  let value = self.request_tagged(
    @http.RequestMethod::Get,
    "/api/session/" + encode_path(session_id) + "/inbox",
    None,
    "SessionNotFoundError",
  )
  let ids : Array[String] = []
  for entry in location_data(value) {
    let id = json_string(entry, "id").unwrap_or("")
    if !id.has_prefix("msg_") {
      raise @protocol.Internal("OpenCode inbox entry \{id} has an invalid id")
    }
    ids.push(id)
  }
  ids
}

///|
/// The creation time (Unix ms) of a delivered user message, or `None` when the
/// session exists but has not delivered that message yet (OpenCode's tagged
/// `MessageNotFoundError`). A vanished session raises `NotFound` so the caller
/// can fail the attempt instead of reading "not delivered".
pub async fn Client::message_created_at(
  self : Client,
  session_id : String,
  message_id : String,
) -> Int64? raise @protocol.AppError {
  if !session_id.has_prefix("ses") {
    raise @protocol.Invalid("invalid OpenCode session id")
  }
  if !message_id.has_prefix("msg_") {
    raise @protocol.Invalid("invalid OpenCode message id")
  }
  let path = "/api/session/" +
    encode_path(session_id) +
    "/message/" +
    encode_path(message_id)
  let response = self.exchange(@http.RequestMethod::Get, path, None)
  if tagged_404(response, "MessageNotFoundError") {
    return None
  }
  if tagged_404(response, "SessionNotFoundError") {
    raise @protocol.NotFound("OpenCode 404 for \{path}")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal(
      describe_http(@http.RequestMethod::Get, path, response),
    )
  }
  // The reply must be a `data`-wrapped user message; an unwrapped or wrongly
  // typed body is not evidence of delivery.
  let message = match field(response.body, "data") {
    Some(@json.Json::Object(_) as value) => value
    _ =>
      raise @protocol.Internal(
        "OpenCode /api/session message response is missing data",
      )
  }
  if json_string(message, "id") != Some(message_id) ||
    json_string(message, "type") != Some("user") {
    raise @protocol.Internal(
      "OpenCode did not report user message \{message_id}",
    )
  }
  let created = match field(message, "time") {
    Some(time) => json_int(time, "created")
    None => None
  }
  match created {
    Some(at) =>
      if at < 0L || at > 9007199254740992L {
        raise @protocol.Internal(
          "OpenCode message \{message_id} has an invalid creation time",
        )
      } else {
        Some(at)
      }
    None =>
      raise @protocol.Internal(
        "OpenCode message \{message_id} has no creation time",
      )
  }
}

///|
/// The OpenCode project that owns `directory` (`GET /api/location`).
pub async fn Client::project_id(
  self : Client,
  directory : String,
) -> String raise @protocol.AppError {
  if !directory.has_prefix("/") {
    raise @protocol.Invalid("OpenCode location directory must be absolute")
  }
  let value = self.request(
    @http.RequestMethod::Get,
    "/api/location?location%5Bdirectory%5D=" + encode_query(directory),
    None,
  )
  let resolved = match json_string(value, "directory") {
    Some(path) => path
    None => raise @protocol.Internal("OpenCode /api/location has no directory")
  }
  if resolved != directory {
    raise @protocol.Internal(
      "OpenCode resolved \{resolved}, expected \{directory}",
    )
  }
  match field(value, "project") {
    Some(project) =>
      match json_string(project, "id") {
        Some(id) if id.length() > 0 => id
        _ =>
          raise @protocol.Internal(
            "OpenCode /api/location is missing the project id",
          )
      }
    None =>
      raise @protocol.Internal("OpenCode /api/location is missing the project")
  }
}

///|
pub(all) struct Worktree {
  directory : String
  strategy : String
}

///|
fn worktree_from(value : @json.Json) -> Worktree raise @protocol.AppError {
  match json_string(value, "directory") {
    Some(directory) =>
      if !directory.has_prefix("/") {
        raise @protocol.Internal(
          "OpenCode worktree directory \{directory} is not absolute",
        )
      } else {
        { directory, strategy: json_string(value, "strategy").unwrap_or(""), }
      }
    None => raise @protocol.Internal("OpenCode worktree has no directory")
  }
}

///|
/// The project's worktrees, including the main checkout.
pub async fn Client::list_worktrees(
  self : Client,
  project_id : String,
) -> Array[Worktree] raise @protocol.AppError {
  if project_id.trim().length() == 0 {
    raise @protocol.Invalid("OpenCode worktree list requires a project ID")
  }
  let value = self.request(
    @http.RequestMethod::Get,
    "/api/worktree?projectID=" + encode_query(project_id),
    None,
  )
  let items : Array[Worktree] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        items.push(worktree_from(entry))
      }
    _ => raise @protocol.Internal("OpenCode /api/worktree is not an array")
  }
  items
}

///|
/// Create a sandbox worktree for the project. `name` selects the directory
/// slug so a retry can find an earlier creation through `list_worktrees`;
/// OpenCode itself suffixes duplicates rather than being idempotent. `from` is
/// the checkout the worktree starts at, so a task whose repository is a linked
/// worktree of the project does not start from the project's canonical
/// checkout.
pub async fn Client::create_worktree(
  self : Client,
  project_id : String,
  name : String,
  from~ : String,
) -> Worktree raise OpenCodeError {
  if project_id.trim().length() == 0 {
    raise OpenCodeError::Failure(
      message="OpenCode worktree creation requires a project ID",
    )
  }
  if name.trim().length() == 0 {
    raise OpenCodeError::Failure(
      message="OpenCode worktree creation requires a name",
    )
  }
  if from.trim().length() == 0 {
    raise OpenCodeError::Failure(
      message="OpenCode worktree creation requires a source checkout",
    )
  }
  if !from.has_prefix("/") {
    raise OpenCodeError::Failure(
      message="OpenCode worktree source \"" + from + "\" is not absolute",
    )
  }
  let value = self.write(
    @http.RequestMethod::Post,
    "/api/worktree",
    Some(
      @json.Json::object({
        "projectID": @json.Json::string(project_id),
        "name": @json.Json::string(name),
        "from": @json.Json::string(clean_path(from)),
      }),
    ),
  )
  let worktree = try {
    worktree_from(data_of(value))
  } catch {
    (error : @protocol.AppError) =>
      raise OpenCodeError::Failure(message=error.message())
  }
  worktree
}

///|
/// Create a root session with a caller-chosen ID. OpenCode returns the existing
/// session for a repeated ID, so retries are safe. A returned session in a
/// different directory is a `DirectoryMismatch`: the attempt cannot use a
/// checkout that belongs to another run.
pub async fn Client::create_session(
  self : Client,
  id : String,
  title : String,
  directory : String,
) -> SessionInfo raise OpenCodeError {
  if !id.has_prefix("ses") {
    raise OpenCodeError::Failure(message="invalid OpenCode session id")
  }
  if !directory.has_prefix("/") {
    raise OpenCodeError::Failure(
      message="OpenCode session directory must be absolute",
    )
  }
  let value = self.write(
    @http.RequestMethod::Post,
    "/api/session",
    Some(
      @json.Json::object({
        "id": @json.Json::string(id),
        "title": @json.Json::string(title),
        "location": @json.Json::object({
          "directory": @json.Json::string(clean_path(directory)),
        }),
      }),
    ),
  )
  let session = try {
    session_from(data_of(value))
  } catch {
    (error : @protocol.AppError) =>
      raise OpenCodeError::Failure(message=error.message())
  }
  if session.id != id {
    raise OpenCodeError::Failure(
      message="OpenCode created session \{session.id}, expected \{id}",
    )
  }
  if session.parent_id != None {
    raise OpenCodeError::Failure(
      message="OpenCode created a child session, expected a root",
    )
  }
  if clean_path(session.directory) != clean_path(directory) {
    raise OpenCodeError::DirectoryMismatch(
      got=session.directory,
      want=directory,
    )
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
) -> Unit raise OpenCodeError {
  if !session_id.has_prefix("ses") {
    raise OpenCodeError::Failure(message="invalid OpenCode session id")
  }
  if !message_id.has_prefix("msg_") {
    raise OpenCodeError::Failure(message="invalid OpenCode message id")
  }
  let value = self.write(
    @http.RequestMethod::Post,
    "/api/session/" + encode_path(session_id) + "/prompt",
    Some(
      @json.Json::object({
        "id": @json.Json::string(message_id),
        "text": @json.Json::string(text),
      }),
    ),
  )
  let confirmed = data_of(value)
  if json_string(confirmed, "id") != Some(message_id) ||
    json_string(confirmed, "sessionID") != Some(session_id) ||
    json_string(confirmed, "type") != Some("user") {
    raise OpenCodeError::Failure(
      message="OpenCode did not confirm user message \{message_id}",
    )
  }
}

///|
/// Normalize a path the way main's `filepath.Clean` does before comparing it:
/// collapse `.`/`..` and repeated or trailing separators. A relative path is
/// only trimmed.
fn clean_path(path : String) -> String {
  if !path.has_prefix("/") {
    return path.trim().to_owned()
  }
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() == 0 || part == "." {
      continue
    }
    if part == ".." {
      let _ = segments.pop()
    } else {
      segments.push(part.to_owned())
    }
  }
  match segments.length() {
    0 => "/"
    _ => "/" + segments.join("/")
  }
}
