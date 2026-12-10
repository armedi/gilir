///|
/// An in-process fake OpenCode V2 server for watcher bootstrap tests. It speaks
/// the JSON shapes the client expects, creates real worktree directories (so a
/// recorded worktree can be stat'ed), records every write, and can be told to
/// fail the next prompt or worktree request, or to run a hook on a request.

///|
pub(all) struct BootstrapSession {
  mut id : String
  mut parent : String
  mut title : String
  mut directory : String
  mut running : Bool
  mut idle_at : Int64
  mut outcome : String
  mut delivered : Map[String, Int64]
  mut inbox : Array[String]
}

///|
pub(all) struct FakePrompt {
  session_id : String
  message_id : String
  text : String
}

///|
pub(all) struct FakeWorktreeRequest {
  project_id : String
  name : String
  from : String
}

///|
pub(all) struct FakeOC {
  mut pid : Int64
  root : String
  project_root : String
  mut inventory : Array[String]
  mut sessions : Map[String, BootstrapSession]
  mut active : Map[String, Bool]
  mut worktree_requests : Array[FakeWorktreeRequest]
  mut prompts : Array[FakePrompt]
  mut prompt_attempts : Int32
  mut prompt_fault : String
  mut worktree_fault : String
  mut hide_created : Bool
  mut on_request : (String) -> Unit
}

///|
fn FakeOC::new(root : String, project_root : String) -> FakeOC {
  {
    pid: 4242L,
    root,
    project_root,
    inventory: [],
    sessions: Map([]),
    active: Map([]),
    worktree_requests: [],
    prompts: [],
    prompt_attempts: 0,
    prompt_fault: "",
    worktree_fault: "",
    hide_created: false,
    on_request: fn(_path) { () },
  }
}

///|
fn FakeOC::session_json(
  _self : FakeOC,
  session : BootstrapSession,
) -> @json.Json {
  let fields = {
    "id": @json.Json::string(session.id),
    "title": @json.Json::string(session.title),
    "location": @json.Json::object({
      "directory": @json.Json::string(session.directory),
    }),
    "time": @json.Json::object({
      "created": @json.Json::number(1.0),
      "updated": @json.Json::number(1.0),
      "idle": if session.idle_at > 0L {
        @json.Json::number(session.idle_at.to_double())
      } else {
        @json.null
      },
    }),
  }
  if session.parent.length() > 0 {
    fields["parentID"] = @json.Json::string(session.parent)
  }
  if session.outcome.length() > 0 {
    fields["outcome"] = @json.Json::string(session.outcome)
  }
  @json.Json::object(fields)
}

///|
/// Split a request path into its non-empty segments.
fn path_segments(path : String) -> Array[String] {
  let segments : Array[String] = []
  for part in path.split("/") {
    if part.length() > 0 {
      segments.push(part.to_owned())
    }
  }
  segments
}

///|
/// Answer one request. `body` is the parsed request payload.
async fn FakeOC::handle(
  self : FakeOC,
  verb : String,
  raw_path : String,
  body : @json.Json,
) -> (Int32, @json.Json) {
  let path = match raw_path.find("?") {
    Some(index) => raw_path[:index].to_owned()
    None => raw_path
  }
  (self.on_request)(path)
  let segments = path_segments(path)
  // Every fake route starts with "api".
  if segments.length() < 1 || segments[0] != "api" {
    return not_found()
  }
  if verb == "GET" && path == "/api/info" {
    return (
      200,
      @json.Json::object({ "pid": @json.Json::number(self.pid.to_double()) }),
    )
  }
  if verb == "GET" && path == "/api/session/active" {
    let data : Map[String, @json.Json] = Map([])
    for id, running in self.active {
      if running {
        data[id] = @json.Json::object({ "type": @json.Json::string("running") })
      }
    }
    return (200, @json.Json::object({ "data": @json.Json::object(data) }))
  }
  if verb == "GET" && path == "/api/location" {
    let directory = query_value(raw_path, "location%5Bdirectory%5D")
    if directory != self.project_root {
      return (
        404,
        @json.Json::object({
          "_tag": @json.Json::string("LocationNotFoundError"),
          "message": @json.Json::string("no such location"),
        }),
      )
    }
    return (
      200,
      @json.Json::object({
        "directory": @json.Json::string(directory),
        "project": @json.Json::object({
          "id": @json.Json::string("prj_gilir"),
          "directory": @json.Json::string(directory),
        }),
      }),
    )
  }
  if verb == "GET" && path == "/api/worktree" {
    let items : Array[@json.Json] = []
    for directory in self.inventory {
      items.push(
        @json.Json::object({
          "directory": @json.Json::string(directory),
          "strategy": @json.Json::string("git"),
        }),
      )
    }
    items.push(
      @json.Json::object({
        "directory": @json.Json::string(self.project_root),
        "strategy": @json.Json::string("git"),
      }),
    )
    return (200, @json.Json::array(items))
  }
  if verb == "GET" &&
    (
      path == "/api/form" ||
      path == "/api/permission/request" ||
      path == "/api/shell"
    ) {
    let directory = query_value(raw_path, "location%5Bdirectory%5D")
    return (
      200,
      @json.Json::object({
        "location": @json.Json::object({
          "directory": @json.Json::string(directory),
        }),
        "data": @json.Json::array([]),
      }),
    )
  }
  if verb == "POST" && path == "/api/worktree" {
    return self.create_worktree(body)
  }
  if verb == "POST" && path == "/api/session" {
    return self.create_session(body)
  }
  if segments.length() >= 3 && segments[0] == "api" && segments[1] == "session" {
    let id = segments[2]
    if verb == "GET" && segments.length() == 4 && segments[3] == "inbox" {
      return self.inbox(id)
    }
    if verb == "GET" && segments.length() == 5 && segments[3] == "message" {
      return self.message(id, segments[4])
    }
    if verb == "GET" && segments.length() == 3 {
      return self.get_session(id)
    }
    if verb == "POST" && segments.length() == 4 && segments[3] == "prompt" {
      return self.prompt(id, body)
    }
  }
  not_found()
}

///|
fn not_found() -> (Int32, @json.Json) {
  (404, @json.Json::object({ "_tag": @json.Json::string("RouteNotFound") }))
}

///|
async fn FakeOC::create_worktree(
  self : FakeOC,
  body : @json.Json,
) -> (Int32, @json.Json) {
  let project_id = json_string_field(body, "projectID").unwrap_or("")
  let name = json_string_field(body, "name").unwrap_or("")
  let from = json_string_field(body, "from").unwrap_or("")
  self.worktree_requests.push({ project_id, name, from, })
  let fault = self.worktree_fault
  self.worktree_fault = ""
  if fault == "503" {
    return (
      503,
      @json.Json::object({
        "_tag": @json.Json::string("Unavailable"),
        "message": @json.Json::string("busy"),
      }),
    )
  }
  if fault == "400" {
    return (
      400,
      @json.Json::object({
        "_tag": @json.Json::string("WorktreeError"),
        "message": @json.Json::string("not a git repository"),
      }),
    )
  }
  if name.length() == 0 {
    return (
      400,
      @json.Json::object({ "_tag": @json.Json::string("InvalidRequestError") }),
    )
  }
  if from.length() > 0 && from != self.project_root {
    return (
      400,
      @json.Json::object({
        "_tag": @json.Json::string("WorktreeError"),
        "message": @json.Json::string("not a checkout of this project"),
      }),
    )
  }
  let mut directory = self.root + "/" + name
  let mut suffix = 2
  while directory_exists(directory) {
    directory = self.root + "/" + name + "-" + suffix.to_string()
    suffix = suffix + 1
  }
  make_directory(directory + "/.git")
  if !self.hide_created {
    self.inventory.push(directory)
  }
  return (
    200,
    @json.Json::object({
      "directory": @json.Json::string(directory),
      "strategy": @json.Json::string("git"),
    }),
  )
}

///|
fn FakeOC::create_session(
  self : FakeOC,
  body : @json.Json,
) -> (Int32, @json.Json) {
  let id = json_string_field(body, "id").unwrap_or("")
  let title = json_string_field(body, "title").unwrap_or("")
  let directory = match json_field(body, "location") {
    Some(location) => json_string_field(location, "directory").unwrap_or("")
    None => ""
  }
  if !self.sessions.contains(id) {
    self.sessions[id] = {
      id,
      parent: "",
      title,
      directory,
      running: false,
      idle_at: 0L,
      outcome: "",
      delivered: Map([]),
      inbox: [],
    }
  }
  let session = self.sessions[id]
  (200, @json.Json::object({ "data": self.session_json(session) }))
}

///|
fn FakeOC::get_session(self : FakeOC, id : String) -> (Int32, @json.Json) {
  match self.sessions.get(id) {
    Some(session) =>
      (200, @json.Json::object({ "data": self.session_json(session) }))
    None =>
      (
        404,
        @json.Json::object({
          "_tag": @json.Json::string("SessionNotFoundError"),
          "sessionID": @json.Json::string(id),
        }),
      )
  }
}

///|
fn FakeOC::inbox(self : FakeOC, id : String) -> (Int32, @json.Json) {
  let items : Array[@json.Json] = []
  match self.sessions.get(id) {
    Some(session) =>
      for message_id in session.inbox {
        items.push(
          @json.Json::object({
            "id": @json.Json::string(message_id),
            "type": @json.Json::string("user"),
          }),
        )
      }
    None => ()
  }
  (200, @json.Json::object({ "data": @json.Json::array(items) }))
}

///|
fn FakeOC::message(
  self : FakeOC,
  id : String,
  message_id : String,
) -> (Int32, @json.Json) {
  if self.sessions.get(id) is Some(session) &&
    session.delivered.get(message_id) is Some(created) {
    return (
      200,
      @json.Json::object({
        "data": @json.Json::object({
          "id": @json.Json::string(message_id),
          "type": @json.Json::string("user"),
          "time": @json.Json::object({
            "created": @json.Json::number(created.to_double()),
          }),
        }),
      }),
    )
  }
  (
    404,
    @json.Json::object({ "_tag": @json.Json::string("MessageNotFoundError") }),
  )
}

///|
fn FakeOC::prompt(
  self : FakeOC,
  id : String,
  body : @json.Json,
) -> (Int32, @json.Json) {
  let message_id = json_string_field(body, "id").unwrap_or("")
  let text = json_string_field(body, "text").unwrap_or("")
  self.prompt_attempts = self.prompt_attempts + 1
  let fault = self.prompt_fault
  self.prompt_fault = ""
  if fault == "503" {
    return (
      503,
      @json.Json::object({
        "_tag": @json.Json::string("Unavailable"),
        "message": @json.Json::string("busy"),
      }),
    )
  }
  if fault == "400" {
    return (
      400,
      @json.Json::object({
        "_tag": @json.Json::string("InvalidRequestError"),
        "message": @json.Json::string("invalid"),
      }),
    )
  }
  if fault == "401" {
    return (
      401,
      @json.Json::object({ "_tag": @json.Json::string("Unauthorized") }),
    )
  }
  if fault == "429" {
    return (
      429,
      @json.Json::object({ "_tag": @json.Json::string("RateLimited") }),
    )
  }
  // Deliver an accepted prompt before starting the run.
  match self.sessions.get(id) {
    Some(session) =>
      if !session.delivered.contains(message_id) &&
        !session.inbox.contains(message_id) {
        session.delivered[message_id] = @store.Store::now()
        session.running = true
        self.active[id] = true
        self.prompts.push({ session_id: id, message_id, text, })
      }
    None => ()
  }
  if fault == "503-after" {
    return (
      503,
      @json.Json::object({
        "_tag": @json.Json::string("Unavailable"),
        "message": @json.Json::string("response lost after delivery"),
      }),
    )
  }
  return (
    200,
    @json.Json::object({
      "data": @json.Json::object({
        "id": @json.Json::string(message_id),
        "sessionID": @json.Json::string(id),
        "type": @json.Json::string("user"),
      }),
    }),
  )
}

///|
fn json_string_field(value : @json.Json, name : String) -> String? {
  match json_field(value, name) {
    Some(@json.Json::String(text)) => Some(text)
    _ => None
  }
}

///|
fn query_value(url : String, name : String) -> String {
  match url.find("?") {
    Some(index) => {
      let query = url[index + 1:]
      for pair in query.split("&") {
        match pair.find("=") {
          Some(equals) =>
            if pair[:equals] == name {
              return percent_decode(pair[equals + 1:].to_owned())
            }
          None => ()
        }
      }
      ""
    }
    None => ""
  }
}

///|
fn percent_decode(text : String) -> String {
  let bytes : Array[Byte] = []
  let mut i = 0
  while i < text.length() {
    let ch = text.get_char(i).unwrap()
    if ch == '%' && i + 2 < text.length() {
      let high = percent_hex_digit(text.get_char(i + 1).unwrap()).unwrap_or(0)
      let low = percent_hex_digit(text.get_char(i + 2).unwrap()).unwrap_or(0)
      bytes.push(((high * 16 + low) & 0xFF).to_byte())
      i = i + 3
    } else if ch == '+' {
      bytes.push(b' ')
      i = i + 1
    } else if ch.to_int() < 128 {
      bytes.push(ch.to_int().to_byte())
      i = i + 1
    } else {
      for byte in @utf8.encode(ch.to_string()) {
        bytes.push(byte)
      }
      i = i + 1
    }
  }
  @utf8.decode(Bytes::from_array(bytes)) catch {
    _ => ""
  }
}

///|
fn percent_hex_digit(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(10 + ch.to_int() - 'a'.to_int())
  } else if ch >= 'A' && ch <= 'F' {
    Some(10 + ch.to_int() - 'A'.to_int())
  } else {
    None
  }
}

///|
async fn directory_exists(path : String) -> Bool {
  let kind = @fs.kind(path) catch { _ => return false }
  kind is @fs.FileKind::Directory
}

///|
async fn make_directory(path : String) -> Unit {
  @fs.mkdir(path, recursive=true, allow_exist=true) catch {
    _ => ()
  }
}
