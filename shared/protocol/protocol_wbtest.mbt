///|
test "command decoding validates required fields" {
  let args = @json.parse("{\"name\":\"Core\"}") catch { _ => fail("bad json") }
  let command = Command::from_wire("project.create", args) catch {
    _ => fail("decode")
  }
  match command {
    ProjectCreate(name~) => assert_eq(name, "Core")
    _ => fail("wrong command")
  }
  let bad = @json.parse("{}") catch { _ => fail("bad json") }
  let refused = try {
    ignore(Command::from_wire("project.create", bad))
    false
  } catch {
    Invalid(_) => true
    _ => false
  }
  assert_true(refused)
}

///|
test "task ids roundtrip through the wire codec" {
  let args = @json.parse("{\"id\":\"GILIR-12\"}") catch {
    _ => fail("bad json")
  }
  let command = Command::from_wire("task.show", args) catch {
    _ => fail("decode")
  }
  match command {
    TaskShow(id~) => assert_eq(id.to_string(), "GILIR-12")
    _ => fail("wrong command")
  }
}

///|
test "unknown commands are rejected" {
  let args = @json.parse("{}") catch { _ => fail("bad json") }
  let refused = try {
    ignore(Command::from_wire("task.teleport", args))
    false
  } catch {
    Invalid(_) => true
    _ => false
  }
  assert_true(refused)
}

///|
test "rpc responses carry typed results" {
  let project : @domain.Project = { id: 1L, name: "Core", }
  let response : RpcResponse = {
    id: "r1",
    result: Some(Project(project)),
    error: None,
  }
  let json = response.to_json()
  let text = json.stringify()
  assert_true(text.contains("\"ok\":true"))
  assert_true(text.contains("\"name\":\"Core\""))
}

///|
test "app errors map to HTTP statuses" {
  let not_found : AppError = NotFound("x")
  assert_eq(not_found.http_status(), 404)
  let invalid : AppError = Invalid("x")
  assert_eq(invalid.http_status(), 400)
  let conflict : AppError = Conflict("x")
  assert_eq(conflict.http_status(), 409)
  let internal : AppError = Internal("x")
  assert_eq(internal.http_status(), 500)
}

///|
/// `service.status` reports exactly one slot count. `occupied` is always
/// present: `null` means watcher health is unknown, which is different from a
/// healthy worker with no slots in use.
test "service status reports occupied as the only slot count" {
  let known : ServiceStatus = {
    running: true,
    paused: false,
    max_concurrency: 2,
    occupied: Some(1),
    watcher_error: "",
    instance: "inst-1",
  }
  match status_json(known) {
    @json.Json::Object(fields) => {
      assert_eq(fields.length(), 6)
      assert_eq(fields.get("occupied"), Some(@json.Json::number(1.0)))
      assert_eq(fields.get("active_parents"), None)
    }
    _ => fail("status must encode as an object")
  }
  let unknown : ServiceStatus = {
    ..known,
    occupied: None,
    watcher_error: "OpenCode is not reachable",
  }
  match status_json(unknown) {
    @json.Json::Object(fields) => {
      assert_eq(fields.get("occupied"), Some(@json.Json::null()))
      assert_eq(
        fields.get("watcher_error"),
        Some(@json.Json::string("OpenCode is not reachable")),
      )
    }
    _ => fail("status must encode as an object")
  }
}

///|
/// Decode `command` with `args` and return the raised error, if any.
fn decode_error(command : String, args : String) -> AppError? {
  let parsed = @json.parse(args) catch { _ => return None }
  try {
    ignore(Command::from_wire(command, parsed))
    None
  } catch {
    error => Some(error)
  }
}

///|
/// `task.update` treats an empty status or priority as a value to validate, as
/// main's `*string` patch fields do, and quotes the offending value.
test "task update rejects empty status and priority" {
  let status = decode_error("task.update", "{\"id\":\"GILIR-1\",\"status\":\"\"}")
  match status {
    Some(error) => {
      assert_eq(error.code(), "invalid")
      assert_eq(error.message(), "unsupported task status \"\"")
    }
    None => fail("empty status must be rejected")
  }
  let priority = decode_error(
    "task.update",
    "{\"id\":\"GILIR-1\",\"priority\":\"\"}",
  )
  match priority {
    Some(error) => {
      assert_eq(error.code(), "invalid")
      assert_eq(error.message(), "unsupported task priority \"\"")
    }
    None => fail("empty priority must be rejected")
  }
  let bogus = decode_error(
    "task.update",
    "{\"id\":\"GILIR-1\",\"status\":\"bogus\"}",
  )
  match bogus {
    Some(error) => assert_eq(error.message(), "unsupported task status \"bogus\"")
    None => fail("unknown status must be rejected")
  }
}

///|
/// A group name stays a `Group` so the store can treat an already-held
/// superstate as a no-op; a leaf name stays a `Leaf`.
test "task update keeps group and leaf status distinct" {
  let args = @json.parse("{\"id\":\"GILIR-1\",\"status\":\"todo\"}") catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.update", args) {
    TaskUpdate(status~, ..) =>
      assert_eq(status, Some(Group(Todo(Queued))))
    _ => fail("wrong command")
  }
  let leaf = @json.parse("{\"id\":\"GILIR-1\",\"status\":\"todo.queued\"}") catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.update", leaf) {
    TaskUpdate(status~, ..) =>
      assert_eq(status, Some(Leaf(Todo(Queued))))
    _ => fail("wrong command")
  }
}

///|
/// `task.create` defaults an empty status to backlog, rejects a blank title,
/// and echoes an un-creatable status exactly as typed.
test "task create validates title and creatable status" {
  let defaulted = @json.parse(
    "{\"repo_id\":1,\"title\":\"x\",\"status\":\"\"}",
  ) catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.create", defaulted) {
    TaskCreate(status~, ..) => assert_eq(status, None)
    _ => fail("wrong command")
  }
  let blank = decode_error("task.create", "{\"repo_id\":1,\"title\":\"  \"}")
  match blank {
    Some(error) => {
      assert_eq(error.code(), "invalid")
      assert_eq(error.message(), "title is required")
    }
    None => fail("blank title must be rejected")
  }
  let uncreatable = decode_error(
    "task.create",
    "{\"repo_id\":1,\"title\":\"x\",\"status\":\"bogus\"}",
  )
  match uncreatable {
    Some(error) =>
      assert_eq(
        error.message(),
        "a task cannot be created as \"bogus\"; use backlog, todo, in-review or done",
      )
    None => fail("unknown create status must be rejected")
  }
}

///|
/// The quote helper mirrors Go's `%q` for the values main echoes back.
test "quote matches go percent q for plain and escaped values" {
  assert_eq(quote("bogus"), "\"bogus\"")
  assert_eq(quote(""), "\"\"")
  assert_eq(quote("a\"b"), "\"a\\\"b\"")
  assert_eq(quote("a\nb"), "\"a\\nb\"")
}

///|
/// A block with no message key is the same as a blank message, as main decodes
/// a plain string, and reports the block-specific wording.
test "task block without a message is refused with the block wording" {
  for args in ["{\"id\":\"GILIR-1\"}", "{\"id\":\"GILIR-1\",\"message\":\"  \"}"] {
    let refused = decode_error("task.block", args)
    match refused {
      Some(error) => {
        assert_eq(error.code(), "invalid")
        assert_eq(error.message(), "message is required when blocking a task")
      }
      None => fail("a block without a message must be refused")
    }
  }
}
