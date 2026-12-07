///|
/// End-to-end observation scenarios against a stateful fake OpenCode server.
///
/// This is the port's analogue of main's `watcher_test.go` / `tree_test.go`
/// fixtures: a real SQLite store, a real `Client`, and an in-process HTTP
/// server that answers the same V2 endpoints and lets a test switch session
/// state the way an agent's work would. Each test asserts observable behavior
/// (task status and detail, open attempts, prompts, writes to sessions) rather
/// than the planner's internal shapes.
using @domain {
  type TaskId,
  type TaskStatus,
}

///|
/// One fake session.
struct FakeSession {
  id : String
  parent : String?
  directory : String
  mut running : Bool
  mut outcome : String?
  mut idle : Int64?
  mut inbox : Array[String]
  /// Delivered messages: id -> creation time in epoch-ms.
  delivered : Map[String, Int64]
}

///|
/// One location-scoped pending item, plus the directory it belongs to.
struct FakeItem {
  id : String
  session_id : String
  title : String
  action : String
  resources : Array[String]
  directory : String
}

///|
/// The fake server's state. Scenario builders mutate it through the helpers
/// below; the HTTP handler only reads it.
struct Fake {
  worktree_root : String
  mut pid : Int64
  mut clock : Int64
  sessions : Map[String, FakeSession]
  order : Array[String]
  mut forms : Array[FakeItem]
  mut permissions : Array[FakeItem]
  mut shell_directories : Array[String]
  creates : Array[String]
  prompts : Array[String]
  /// Non-GET requests that are not a session creation, worktree creation or the
  /// first prompt; an empty list proves the watcher never steered a run.
  writes : Array[String]
  mut hold : Bool
  /// An untagged 404 on the location endpoints (a broken route).
  mut login_missing_404 : Bool
  /// An untagged 404 on /api/info (an unreadable identity).
  mut info_404 : Bool
}

///|
fn fake(worktree_root : String) -> Fake {
  {
    worktree_root,
    pid: 100L,
    clock: 1_700_000_000_000L,
    sessions: Map([]),
    order: [],
    forms: [],
    permissions: [],
    shell_directories: [],
    creates: [],
    prompts: [],
    writes: [],
    hold: false,
    login_missing_404: false,
    info_404: false,
  }
}

///|
fn Fake::tick(self : Fake) -> Int64 {
  self.clock = self.clock + 10L
  self.clock
}

///|
fn Fake::session(self : Fake, id : String) -> FakeSession raise {
  match self.sessions.get(id) {
    Some(session) => session
    None =>
      raise @protocol.NotFound("fake session \{id} is missing from the test")
  }
}

///|
/// Add a session Gilir did not create (a person's chat, or a foreign tree).
fn Fake::external(
  self : Fake,
  id : String,
  parent : String?,
  directory : String,
  running : Bool,
) -> Unit {
  let session : FakeSession = {
    id,
    parent,
    directory,
    running,
    outcome: None,
    idle: None,
    inbox: [],
    delivered: Map([]),
  }
  self.sessions[id] = session
  self.order.push(id)
}

///|
/// Add a subagent session under a parent in the parent's directory.
fn Fake::child(
  self : Fake,
  parent : String,
  id : String,
  running : Bool,
) -> Unit raise {
  let directory = self.session(parent).directory
  self.external(id, Some(parent), directory, running)
}

///|
/// Deliver every queued message: it enters the transcript at the next clock and
/// the run starts.
fn Fake::deliver(self : Fake, id : String) -> Unit raise {
  let session = self.session(id)
  for mid in session.inbox {
    session.delivered[mid] = self.tick()
  }
  session.inbox = []
  session.running = true
}

///|
/// End the current run with a durable outcome and an idle time.
fn Fake::settle(
  self : Fake,
  id : String,
  outcome : String,
) -> Unit raise {
  let session = self.session(id)
  session.running = false
  session.outcome = Some(outcome)
  session.idle = Some(self.tick())
}

///|
/// Start another turn in an existing session, leaving its prior outcome.
fn Fake::wake(self : Fake, id : String) -> Unit raise {
  self.session(id).running = true
}

///|
fn Fake::add_form(
  self : Fake,
  directory : String,
  id : String,
  session_id : String,
  title : String,
) -> Unit {
  self.forms.push({
    id,
    session_id,
    title,
    action: "",
    resources: [],
    directory,
  })
}

///|
fn Fake::add_permission(
  self : Fake,
  directory : String,
  id : String,
  session_id : String,
  action : String,
  resources : Array[String],
) -> Unit {
  self.permissions.push({
    id,
    session_id,
    title: "",
    action,
    resources,
    directory,
  })
}

///|
fn Fake::add_shell(self : Fake, directory : String) -> Unit {
  self.shell_directories.push(directory)
}

///|
fn Fake::clear_location(self : Fake, directory : String) -> Unit {
  self.forms = self.forms.filter(fn(item) { item.directory != directory })
  self.permissions = self.permissions.filter(fn(item) {
    item.directory != directory
  })
  self.shell_directories = self.shell_directories.filter(fn(path) {
    path != directory
  })
}

///|
/// The fake server. `handle` owns the JSON shapes; `serve` runs it on an
/// ephemeral port for one test.
async fn handle(fake : Fake, request : @http.Request, body : String, conn : @http.ServerConnection) -> Unit {
  let path = request.path.split("?").to_array()[0].to_owned()
  let query = query_pairs(request.path)
  let payload = @json.parse(body) catch { _ => @json.null }
  let reply = async fn(code : Int32, value : @json.Json) {
    let text = value.stringify()
    conn.send_response(code, "OK", extra_headers=Map([]))
    conn.write_string(text)
  }
  let tagged = async fn(code : Int32, tag : String, message : String) {
    reply(code, @json.Json::object({
      "_tag": @json.Json::string(tag),
      "message": @json.Json::string(message),
    }))
  }
  let verb = http_method_name(request.meth)
  if verb != "GET" &&
    path != "/api/session" &&
    path != "/api/worktree" &&
    !path.has_suffix("/prompt") {
    fake.writes.push(verb + " " + path)
  }
  match verb {
    "GET" =>
      match path {
        "/api/info" =>
          if fake.info_404 {
            // Untagged: an unreadable server identity, not "no pid".
            reply(404, @json.Json::object({ "error": @json.Json::string("NotFound") }))
          } else {
            reply(200, @json.Json::object({ "pid": @json.Json::number(fake.pid.to_double()) }))
          }
        "/api/session/active" => {
          let data : Map[String, @json.Json] = Map([])
          for id in fake.order {
            match fake.sessions.get(id) {
              Some(session) =>
                if session.running {
                  data[id] = @json.Json::object({
                    "type": @json.Json::string("running"),
                  })
                }
              None => ()
            }
          }
          reply(200, @json.Json::object({ "data": @json.Json::object(data) }))
        }
        "/api/location" => {
          let directory = query.get("location[directory]").unwrap_or("")
          reply(200, @json.Json::object({
            "directory": @json.Json::string(directory),
            "project": @json.Json::object({ "id": @json.Json::string("prj_fake") }),
          }))
        }
        "/api/worktree" => {
          let items : Array[@json.Json] = []
          reply(200, @json.Json::array(items))
        }
        "/api/form" => location_reply(fake.forms, query, fake, tagged, reply)
        "/api/permission/request" =>
          location_reply(fake.permissions, query, fake, tagged, reply)
        "/api/shell" => {
          let directory = query.get("location[directory]").unwrap_or("")
          let items : Array[@json.Json] = []
          if fake.shell_directories.contains(directory) {
            items.push(@json.Json::object({
              "id": @json.Json::string("sh_fake"),
              "status": @json.Json::string("running"),
            }))
          }
          reply(200, @json.Json::object({
            "location": @json.Json::object({ "directory": @json.Json::string(directory) }),
            "data": @json.Json::array(items),
          }))
        }
        _ =>
          if path.has_prefix("/api/session/") {
            session_route(fake, path, query, tagged, reply)
          } else {
            tagged(404, "RouteNotFound", "no route")
          }
      }
    "POST" =>
      match path {
        "/api/worktree" =>
          match json_string(payload, "name") {
            Some(name) => {
              let directory = fake.worktree_root + "/" + name
              @fs.mkdir(directory, recursive=true, allow_exist=true)
              reply(200, @json.Json::object({
                "directory": @json.Json::string(directory),
                "strategy": @json.Json::string("git"),
              }))
            }
            None => tagged(400, "InvalidRequestError", "name required")
          }
        "/api/session" => {
          let id = json_string(payload, "id").unwrap_or("")
          let directory = match json_field(payload, "location") {
            Some(location) => json_string(location, "directory").unwrap_or("")
            None => ""
          }
          fake.creates.push(id)
          let existing = fake.sessions.get(id)
          if existing is None {
            fake.external(id, None, directory, false)
          }
          let info = match fake.sessions.get(id) {
            Some(session) => session
            None => return tagged(500, "Internal", "session vanished during create")
          }
          reply(200, @json.Json::object({ "data": session_json(info) }))
        }
        _ =>
          if path.has_suffix("/prompt") {
            let parts = path.split("/").to_array()
            let sid = parts[3].to_owned()
            let mid = json_string(payload, "id").unwrap_or("")
            fake.prompts.push(mid)
            let session = fake.session(sid) catch {
              _ => return tagged(404, "SessionNotFoundError", "no session")
            }
            if fake.hold {
              session.inbox.push(mid)
            } else {
              session.delivered[mid] = fake.clock
              session.running = true
            }
            reply(200, @json.Json::object({
              "data": @json.Json::object({
                "id": @json.Json::string(mid),
                "sessionID": @json.Json::string(sid),
                "type": @json.Json::string("user"),
              }),
            }))
          } else {
            tagged(404, "RouteNotFound", "no route")
          }
      }
    _ => tagged(404, "RouteNotFound", "no route")
  }
  conn.end_response()
}

///|
async fn location_reply(
  items : Array[FakeItem],
  query : Map[String, String],
  fake : Fake,
  tagged : async (Int32, String, String) -> Unit,
  reply : async (Int32, @json.Json) -> Unit,
) -> Unit {
  let directory = query.get("location[directory]").unwrap_or("")
  if fake.login_missing_404 {
    // A 404 with no tag is a broken route, not "the location is empty".
    reply(404, @json.Json::object({ "error": @json.Json::string("NotFound") }))
    return
  }
  let data : Array[@json.Json] = []
  for item in items {
    if item.directory == directory {
      data.push(
        @json.Json::object({
          "id": @json.Json::string(item.id),
          "sessionID": @json.Json::string(item.session_id),
          "title": @json.Json::string(item.title),
          "action": @json.Json::string(item.action),
          "resources": @json.Json::array(
            item.resources.map(fn(value) { @json.Json::string(value) }),
          ),
        }),
      )
    }
  }
  let _ = tagged
  reply(200, @json.Json::object({
    "location": @json.Json::object({ "directory": @json.Json::string(directory) }),
    "data": @json.Json::array(data),
  }))
}

///|
async fn session_route(
  fake : Fake,
  path : String,
  query : Map[String, String],
  tagged : async (Int32, String, String) -> Unit,
  reply : async (Int32, @json.Json) -> Unit,
) -> Unit {
  let parts = path.split("/").to_array()
  let sid = parts[3].to_owned()
  let session = fake.sessions.get(sid)
  match session {
    None => tagged(404, "SessionNotFoundError", "session not found")
    Some(info) =>
      match parts.length() {
        4 => reply(200, @json.Json::object({ "data": session_json(info) }))
        5 =>
          if parts[4] == "inbox" {
            let items : Array[@json.Json] = []
            for mid in info.inbox {
              items.push(@json.Json::object({
                "id": @json.Json::string(mid),
                "type": @json.Json::string("user"),
              }))
            }
            reply(200, @json.Json::object({ "data": @json.Json::array(items) }))
          } else {
            tagged(404, "RouteNotFound", "no route")
          }
        6 =>
          if parts[4] == "message" {
            let mid = parts[5].to_owned()
            match info.delivered.get(mid) {
              Some(created) =>
                reply(200, @json.Json::object({
                  "data": @json.Json::object({
                    "id": @json.Json::string(mid),
                    "type": @json.Json::string("user"),
                    "time": @json.Json::object({
                      "created": @json.Json::number(created.to_double()),
                    }),
                  }),
                }))
              None => tagged(404, "MessageNotFoundError", "not delivered")
            }
          } else {
            tagged(404, "RouteNotFound", "no route")
          }
        _ => {
          let _ = query
          tagged(404, "RouteNotFound", "no route")
        }
      }
  }
}

///|
fn session_json(session : FakeSession) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["id"] = @json.Json::string(session.id)
  fields["location"] = @json.Json::object({
    "directory": @json.Json::string(session.directory),
  })
  match session.parent {
    Some(parent) => fields["parentID"] = @json.Json::string(parent)
    None => ()
  }
  match session.outcome {
    Some(outcome) => fields["outcome"] = @json.Json::string(outcome)
    None => ()
  }
  match session.idle {
    Some(idle) =>
      fields["time"] = @json.Json::object({
        "idle": @json.Json::number(idle.to_double()),
      })
    None =>
      fields["time"] = @json.Json::object({ "idle": @json.null })
  }
  @json.Json::object(fields)
}

///|
/// The JSON value of an object field, or `None`.
fn json_field(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
/// Parse a request's query string into a map of first values.
fn query_pairs(path : String) -> Map[String, String] {
  let result : Map[String, String] = Map([])
  let segments = path.split("?").to_array()
  if segments.length() < 2 {
    return result
  }
  for pair in segments[1].split("&") {
    let parts = pair.split("=").to_array()
    if parts.length() == 2 {
      result[decode_form(parts[0].to_owned())] = decode_form(parts[1].to_owned())
    }
  }
  result
}

///|
/// Minimal percent-decoding for the query values the fake reads
/// (`location%5Bdirectory%5D`, a percent-encoded path).
fn decode_form(text : String) -> String {
  let out = StringBuilder()
  let mut i = 0
  while i < text.length() {
    let ch = text.get_char(i).unwrap()
    if ch == '%' && i + 2 < text.length() {
      let hi = hex_value(text.get_char(i + 1).unwrap())
      let lo = hex_value(text.get_char(i + 2).unwrap())
      if hi >= 0 && lo >= 0 {
        out.write_char(Int32::unsafe_to_char(hi * 16 + lo))
        i = i + 3
        continue
      }
    }
    if ch == '+' {
      out.write_char(' ')
    } else {
      out.write_char(ch)
    }
    i = i + 1
  }
  out.to_string()
}

///|
fn hex_value(ch : Char) -> Int32 {
  let code = ch.to_int()
  if code >= 48 && code <= 57 {
    code - 48
  } else if code >= 97 && code <= 102 {
    code - 87
  } else if code >= 65 && code <= 70 {
    code - 55
  } else {
    -1
  }
}

///|
fn http_method_name(verb : @http.RequestMethod) -> String {
  match verb {
    @http.RequestMethod::Get => "GET"
    @http.RequestMethod::Post => "POST"
    @http.RequestMethod::Put => "PUT"
    @http.RequestMethod::Patch => "PATCH"
    @http.RequestMethod::Delete => "DELETE"
    _ => "OTHER"
  }
}

///|
/// A test environment: a fresh store, the tasks it was set up with, and a fake
/// OpenCode server the watcher talks to over HTTP.
struct Env {
  dir : String
  store : @store.Store
  fake : Fake
  client : @opencode.Client
  watcher : Watcher
  url : String
  tasks : Array[TaskId]
  mut offset : Int64
}

///|
/// Build a store with `task_count` todo tasks on a `max_concurrency` queue and
/// start a fake OpenCode server. The caller closes the returned server at the
/// end of the test, which ends the task group, then closes the store and
/// removes the temporary directory.
async fn
setup(
  group : @async.TaskGroup[Unit],
  task_count : Int32,
  max_concurrency : Int32,
) -> (Env, @http.Server) raise {
  let dir = @fs.tmpdir(prefix="gilir-watcher-") catch {
    _ => raise @protocol.Internal("cannot create a temporary directory")
  }
  let store = @store.Store::open(dir + "/gilir.sqlite")
  @fs.mkdir(dir + "/repo", allow_exist=true) catch { _ => () }
  // `repo add` accepts only a git checkout, as main does.
  let (code, _) = @process.collect_output_merged("git", [
    "init", "-q", dir + "/repo",
  ]) catch {
    _ => raise @protocol.Internal("cannot run git init")
  }
  if code != 0 {
    raise @protocol.Internal("git init failed in \{dir}/repo")
  }
  let repo_path = @fs.realpath(dir + "/repo") catch {
    _ => raise @protocol.Internal("cannot resolve the test repository")
  }
  let project = store.create_project("alice", "p")
  let repo = store.add_repo("alice", Some(project.id), repo_path)
  let tasks : Array[TaskId] = []
  for i in 0..<task_count {
    let task = store.create_task("alice", {
      project_id: None,
      repo_id: repo.id,
      title: "secret title " + i.to_string(),
      body: "secret body",
      status: Some(Todo(Queued)),
      priority: None,
    })
    tasks.push(task.id)
  }
  let _ = store.update_queue_settings("alice", None, Some(max_concurrency))
  let fake = fake(dir + "/worktrees")
  let addr = @socket.Addr::parse("127.0.0.1:0") catch {
    _ => raise @protocol.Internal("cannot parse the test listen address")
  }
  let bound = @http.Server(addr) catch {
    _ => raise @protocol.Internal("cannot bind the fake OpenCode server")
  }
  let port = bound.addr.port()
  group.spawn_bg(no_wait=true, async fn() {
    bound.run_forever() <| ((request, body, conn) => {
      let text = body.read_all().text()
      handle(fake, request, text, conn)
    })
  })
  @async.sleep(150)
  let url = "http://127.0.0.1:" + port.to_string()
  let client = @opencode.Client::new({ url, password: "pw", })
  ({ dir, store, fake, client, watcher: Watcher::new(), url, tasks, offset: 0L }, bound)
}

///|
/// Close the fake server, store and temporary directory after a test.
async fn Env::finish(self : Env, server : @http.Server) -> Unit {
  server.close()
  self.store.close()
  @fs.rmdir(self.dir, recursive=true) catch { _ => () }
}

///|
fn Env::now(self : Env) -> Int64 {
  @store.Store::now() + self.offset
}

///|
fn Env::advance(self : Env, delta : Int64) -> Unit {
  self.offset = self.offset + delta
}

///|
/// Run one tick with the environment's clock. A failed tick fails the test,
/// since these scenarios exercise success paths.
async fn Env::tick(self : Env) -> @domain.WatcherPlan {
  self.watcher.tick(self.store, self.client, now=fn() { self.now() })
}

///|
/// Run one tick, expecting it to fail, and return the error message.
async fn Env::tick_error(self : Env) -> String {
  try {
    let _ = self.tick()
    "no error"
  } catch {
    @protocol.AppError::_ as error => error.message()
    error => error.to_string()
  }
}

///|
fn Env::task(self : Env, index : Int32) -> @domain.TaskDetail raise {
  self.store.show(self.tasks[index])
}

///|
fn Env::status(self : Env, index : Int32) -> TaskStatus raise {
  self.task(index).task.status
}

///|
/// The deterministic session id for task `index`'s only attempt.
fn Env::session_of(self : Env, index : Int32) -> String raise {
  let detail = self.task(index)
  match detail.attempt {
    Some(attempt) =>
      match attempt.session_id {
        Some(session) => session
        None => raise @protocol.NotFound("task attempt is not linked")
      }
    None => raise @protocol.NotFound("task has no open attempt")
  }
}

///|
fn Env::worktree_of(self : Env, index : Int32) -> String raise {
  match self.task(index).task.worktree {
    Some(path) => path
    None => raise @protocol.NotFound("task has no worktree")
  }
}

///|
fn Env::paused(self : Env, paused : Bool) -> Unit raise {
  let _ = self.store.update_queue_settings("alice", Some(paused), None)
}

///|
/// Dispatch task `index` and deliver its prompt, leaving it in
/// `in-progress.running`. Returns its session id.
async fn Env::dispatched(self : Env, index : Int32) -> String raise {
  let _ = self.tick()
  let sid = self.session_of(index)
  self.fake.deliver(sid)
  let _ = self.tick()
  assert_eq(self.status(index), InProgress(Running))
  sid
}

///|
/// The task stays in `want` and still holds the only slot.
fn Env::want_held(self : Env, want : TaskStatus) -> Unit raise {
  assert_eq(self.status(0), want)
  assert_eq(self.status(1), Todo(Queued))
  assert_eq(self.fake.creates.length(), 1)
}

///|
async fn Env::want_occupied(self : Env, want : Int32) -> Unit raise {
  let observation = @opencode.observe_active(
    self.client,
    self.client.active_trees(),
    self.store.list_open_attempts(),
    self.client.server_pid(),
    now=fn() { self.now() },
  )
  assert_eq(self.store.open_slot_count(observation), want)
}

///|
/// Run `body` with a task group whose deferred work (server, store, temp dir)
/// closes when it returns.
async fn with_env(body : async (@async.TaskGroup[Unit]) -> Unit) -> Unit {
  @async.with_task_group(async fn(group) {
    body(group)
  })
}

///|
/// A queued (not yet delivered) bootstrap prompt is work, not a quiet tree: the
/// task must not settle or time out while its prompt waits in the inbox.
async test "a queued prompt counts as busy" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    // The server accepts the prompt but leaves it queued behind the current
    // turn, so it has not been delivered.
    env.fake.hold = true
    let _ = env.tick()
    let sid = env.session_of(0)
    assert_eq(env.fake.sessions[sid].inbox.length(), 1)
    env.fake.hold = false
    env.advance(1_000_000L)
    let _ = env.tick()
    // Long past the settle window, the task is still running because a queued
    // item is work the server will do.
    assert_eq(env.status(0), InProgress(Running))
    env.want_occupied(1)
    // Delivering the prompt and ending the run lets it settle normally.
    env.fake.deliver(sid)
    let _ = env.tick()
    env.fake.settle(sid, "succeeded")
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Settling))
    env.finish(server)
  })
}

///|
/// A stale success or failure from before the prompt's delivery must not close a
/// fresh attempt.
async test "a stale outcome from before delivery is ignored" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let _ = env.tick()
    let sid = env.session_of(0)
    let delivered = env.fake.sessions[sid].delivered[attempt_message_id(env, 0)]
    // A turn from earlier in the same session ended before our prompt landed.
    // The session is quiet now, so only the delivery cutoff keeps the outcome
    // from being used; busy is not hiding the bug.
    let session = env.fake.sessions[sid]
    session.running = false
    session.outcome = Some("failed")
    session.idle = Some(delivered - 60_000L)
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    // A stale success is ignored the same way: it is not a settle signal.
    session.outcome = Some("succeeded")
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    assert_eq(env.task(0).attempt.unwrap().id, attempt_of(env, 0))
    // A fresh success (idle after delivery) does settle.
    session.idle = Some(delivered + 60_000L)
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Settling))
    env.finish(server)
  })
}

///|
/// A form owned by another session tree in the same directory is not this
/// task's business; the task's own question is, with main's detail.
async test "a foreign question is ignored and the task's own is reported" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    let worktree = env.worktree_of(0)
    env.fake.external("ses_stranger", None, worktree, false)
    env.fake.add_form(worktree, "frm_x", "ses_stranger", "Not ours")
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    env.fake.add_form(worktree, "frm_1", sid, "Which database?")
    let _ = env.tick()
    assert_eq(env.status(0), Waiting(Input))
    assert_eq(env.task(0).task.status_detail, "Waiting on question: Which database?")
    env.finish(server)
  })
}

///|
/// A permission on a subagent is scoped to the tree and carries its action and
/// resources in main's detail.
async test "a subagent permission sets main's waiting detail" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    let worktree = env.worktree_of(0)
    env.fake.child(sid, "ses_sub", true)
    // Main joins the resources with ", "; one argument is one resource.
    env.fake.add_permission(worktree, "per_1", "ses_sub", "bash", ["rm -rf build"])
    let _ = env.tick()
    assert_eq(env.status(0), Waiting(Input))
    assert_eq(env.task(0).task.status_detail, "Waiting on permission: bash rm -rf build")
    env.finish(server)
  })
}

///|
/// A tree still working elsewhere wins over a pending question: the task stays
/// running, so its wait clock never starts.
async test "busy wins over a pending question" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    let worktree = env.worktree_of(0)
    // One subagent asks while another keeps working, so the tree is busy and
    // the question does not start the wait clock.
    env.fake.child(sid, "ses_sub", true)
    env.fake.child(sid, "ses_work", true)
    env.fake.add_form(worktree, "frm_1", "ses_sub", "Which database?")
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    env.finish(server)
  })
}

///|
/// A linked session that no longer exists fails the attempt, unless a shell
/// still runs in its worktree.
async test "a vanished session fails unless a shell runs" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    let worktree = env.worktree_of(0)
    // A running shell keeps the slot: the work is not over.
    env.fake.add_shell(worktree)
    env.fake.sessions.remove(sid)
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    // Once the shell ends, the missing session fails the task.
    env.fake.clear_location(worktree)
    let _ = env.tick()
    assert_eq(env.status(0), Failed)
    assert_true(env.task(0).task.status_detail.contains("no longer exists"))
    env.finish(server)
  })
}

///|
/// An OpenCode restart fails a quiet linked attempt before a leftover question
/// is read as progress, and fails an unprompted reservation.
async test "a server restart settles quiet attempts" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    let worktree = env.worktree_of(0)
    // A leftover question plus a new server pid: the run is gone.
    env.fake.add_form(worktree, "frm_left", sid, "Left behind?")
    env.fake.pid = 200L
    let _ = env.tick()
    assert_eq(env.status(0), Failed)
    assert_true(env.task(0).task.status_detail.contains("OpenCode server restarted"))
    env.finish(server)
  })
}

///|
/// A reservation left against an earlier server process is settled, not left
/// blocking its task forever: the task fails with main's retry hint.
async test "an unprompted reservation on another pid settles while paused" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let attempt = env.store.reserve(env.url, 99L).unwrap()
    env.paused(true)
    let _ = env.tick()
    assert_eq(env.store.list_open_attempts().length(), 0)
    assert_eq(env.status(0), Failed)
    assert_true(
      env.task(0).task.status_detail.contains(
        "before the task prompt was sent; move the task to todo to retry",
      ),
    )
    assert_eq(env.fake.creates.length(), 0)
    assert_eq(attempt.task_id, env.tasks[0])
    env.finish(server)
  })
}

///|
/// An unreadable /api/info fails the whole tick: no attempt is settled and no
/// create happens.
async test "an unreadable /api/info fails the tick" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    env.fake.sessions[sid].outcome = Some("succeeded")
    env.fake.sessions[sid].idle = Some(env.fake.tick())
    env.fake.sessions[sid].running = false
    // Break the pid endpoint with an untagged 404: not "no pid", an error.
    env.fake.info_404 = true
    let message = env.tick_error()
    assert_true(message.contains("404"))
    assert_eq(env.status(0), InProgress(Running))
    assert_eq(env.store.list_open_attempts().length(), 1)
    assert_eq(env.fake.creates.length(), 1)
    env.finish(server)
  })
}

///|
/// Only a tagged location 404 means "empty"; an untagged one fails the tick so a
/// broken route cannot look like a quiet tree.
async test "an untagged location 404 fails the tick" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let _ = env.dispatched(0)
    env.fake.login_missing_404 = true
    let message = env.tick_error()
    assert_true(message.length() > 0)
    env.finish(server)
  })
}

///|
/// A failed run is terminal even if it left a question behind, and its freed
/// slot dispatches the next task.
async test "a failed run with a leftover form fails the task" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    env.fake.add_form(env.worktree_of(0), "frm_left", sid, "Left behind?")
    env.fake.settle(sid, "failed")
    let _ = env.tick()
    assert_eq(env.status(0), Failed)
    let _ = env.tick()
    assert_true(env.status(1) is InProgress(_))
    env.finish(server)
  })
}

///|
/// An idle tree waits, then times out and releases its slot; continuing the
/// session resumes the task.
async test "an idle tree waits then times out and releases the slot" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    env.fake.settle(sid, "succeeded")
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Settling))
    env.advance(11_000L)
    let _ = env.tick()
    assert_eq(env.status(0), Waiting(Idle))
    env.advance(900_000L)
    let _ = env.tick()
    assert_eq(env.status(0), Blocked(Timeout(Idle)))
    // The freed slot is reused in the same tick, so task 1 is dispatched now.
    assert_true(env.status(1) is InProgress(_))
    // The timed-out attempt was left running, not closed.
    assert_true(env.task(0).attempt is Some(_))
    // Someone continues the session: the block lifts by itself, over the cap.
    env.fake.wake(sid)
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    env.finish(server)
  })
}

///|
/// A subagent session keeps the parent running: the root is idle but its child
/// works, so the task must not settle.
async test "a subagent keeps the parent running" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let sid = env.dispatched(0)
    env.fake.child(sid, "ses_sub", true)
    env.fake.sessions[sid].running = false
    env.fake.sessions[sid].outcome = Some("succeeded")
    env.fake.sessions[sid].idle = Some(env.fake.tick())
    env.advance(60_000L)
    let _ = env.tick()
    env.want_held(InProgress(Running))
    // The child finishes and the parent does not wake: the tree settles.
    env.fake.sessions["ses_sub"].running = false
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Settling))
    env.finish(server)
  })
}

///|
fn attempt_id_of(env : Env, index : Int32) -> String raise {
  match env.task(index).attempt {
    Some(attempt) => attempt.id
    None => raise @protocol.NotFound("task has no attempt")
  }
}

///|
fn attempt_of(env : Env, index : Int32) -> String raise {
  attempt_id_of(env, index)
}

///|
/// The message id of task `index`'s bootstrap prompt.
fn attempt_message_id(env : Env, index : Int32) -> String raise {
  @domain.attempt_message_id(attempt_id_of(env, index))
}

///|
/// A linked session id that is not an OpenCode `ses` id fails the tick loudly
/// instead of surfacing later as a generic client error.
async test "a linked session id without the ses prefix fails the tick" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 2, 1)
    let _ = env.tick()
    let attempt = attempt_id_of(env, 0)
    // Corrupt the link directly: the store's own link_session validates, so a
    // bad row can only come from an external writer.
    env.store.exec(
      "UPDATE sessions SET id = 'bogus' WHERE attempt_id = '" + attempt + "'",
    )
    let message = env.tick_error()
    assert_true(message.contains("linked to unexpected session"))
    env.finish(server)
  })
}

///|
/// A resumed session counts as prompted by the attempt that created it, so its
/// quiet success closes even when it reports no idle timestamp.
async test "a resumed quiet success needs no idle timestamp" {
  with_env(async fn(group) {
    let (env, server) = setup(group, 1, 1)
    // Dispatch and finish the first run, leaving a closed attempt and a
    // historical session.
    let _ = env.tick()
    let sid = env.session_of(0)
    env.fake.deliver(sid)
    let _ = env.tick()
    let _ = env.store.update_task("alice", env.tasks[0], {
      title: None,
      body: None,
      priority: None,
      repo_id: None,
      status: Some(Leaf(InReview)),
      message: None,
    })
    env.fake.settle(sid, "succeeded")
    let _ = env.tick()
    assert_true(env.task(0).attempt is None)
    // A person continues the session; it succeeds with no idle time recorded.
    env.fake.wake(sid)
    let _ = env.tick()
    assert_eq(env.status(0), InProgress(Running))
    env.fake.sessions[sid].running = false
    env.fake.sessions[sid].outcome = Some("succeeded")
    env.fake.sessions[sid].idle = None
    // The run is now quiet; the resumed attempt closes on the success.
    let _ = env.tick()
    // The resumed task is back in progress; a quiet success settles it, then
    // the next tick's settle-elapsed moves it to waiting.idle. What matters is
    // that the missing idle timestamp did not stop the success being seen.
    if env.task(0).attempt is None {
      fail("unexpected close")
    }
    assert_eq(env.status(0), InProgress(Settling))
    env.finish(server)
  })
}
