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
/// A tiny helper: decode a request body text and return the error message of
/// the first `Invalid`, or `""` when the body decodes.
fn request_error(text : String) -> String {
  let request = RpcRequest::parse(text) catch {
    (error : AppError) => return error.message()
  }
  ignore(request)
  ""
}

///|
fn command_error(command : String, args : String) -> String {
  let args = @json.parse(args, preserve_number_repr=true) catch {
    _ => return "bad json"
  }
  ignore(Command::from_wire(command, args)) catch {
    (error : AppError) => return error.message()
  }
  ""
}

///|
test "RPC requests require a JSON object and ignore nothing" {
  assert_eq(request_error(""), "request body is empty")
  assert_eq(request_error("  \n\t"), "request body is empty")
  assert_eq(request_error("{\"command\":"), "request body must be valid JSON")
  assert_eq(
    request_error("{\"command\":\"project.list\"}{\"command\":\"project.list\"}"),
    "request body must be valid JSON",
  )
  assert_eq(request_error("[]"), "request body must be a JSON object")
  assert_eq(request_error("null"), "request body must be a JSON object")
  assert_eq(request_error("\"x\""), "request body must be a JSON object")
  assert_eq(
    request_error("{\"command\":\"project.list\",\"extra\":true}"),
    "unknown field \"extra\"",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"aaa\":1,\"zzz\":2}"),
    "unknown field \"aaa\"",
  )
}

///|
test "RPC requests validate command, actor and args" {
  assert_eq(request_error("{}"), "command is required")
  assert_eq(request_error("{\"command\":\"\"}"), "command must be a non-empty string")
  assert_eq(
    request_error("{\"command\":\"  \"}"),
    "command must be a non-empty string",
  )
  assert_eq(request_error("{\"command\":null}"), "command is required")
  assert_eq(
    request_error("{\"command\":7}"),
    "command must be a non-empty string",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"actor\":\"\"}"),
    "actor must be a non-empty string",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"actor\":\"  \"}"),
    "actor must be a non-empty string",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"actor\":null}"),
    "actor must be a non-empty string",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"actor\":7}"),
    "actor must be a non-empty string",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"args\":null}"),
    "args must be a JSON object",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"args\":[]}"),
    "args must be a JSON object",
  )
  assert_eq(
    request_error("{\"command\":\"project.list\",\"args\":\"x\"}"),
    "args must be a JSON object",
  )
}

///|
/// A missing `args` member means `{}` (R6), and an absent actor defaults to
/// `user`; a long non-blank actor is kept verbatim (R8).
test "RPC defaults args to an empty object and keeps long actors" {
  let request = RpcRequest::parse("{\"command\":\"project.create\",\"args\":{\"name\":\"x\"}}") catch {
    _ => fail("decode")
  }
  assert_eq(request.actor, "user")
  let no_args = RpcRequest::parse("{\"command\":\"project.list\"}") catch {
    _ => fail("decode")
  }
  match Command::from_wire(no_args.command, no_args.args) {
    ProjectList => ()
    _ => fail("wrong command")
  }
  let long_actor = "a".repeat(200)
  let long = RpcRequest::parse(
    "{\"command\":\"project.list\",\"actor\":\"" + long_actor + "\"}",
  ) catch {
    _ => fail("decode")
  }
  assert_eq(long.actor.length(), 200)
}

///|
test "unknown args fields are rejected per command" {
  assert_eq(
    command_error("project.create", "{\"name\":\"x\",\"bogus\":1}"),
    "unknown field \"bogus\"",
  )
  assert_eq(command_error("project.list", "{\"zz\":1}"), "unknown field \"zz\"")
  assert_eq(
    command_error("task.show", "{\"id\":\"GILIR-1\",\"zz\":1}"),
    "unknown field \"zz\"",
  )
  assert_eq(
    command_error("service.update", "{\"paused\":true,\"zz\":1}"),
    "unknown field \"zz\"",
  )
  // An unknown key is reported before a type problem in a known key.
  assert_eq(
    command_error("project.rename", "{\"id\":1.5,\"zz\":1,\"name\":\"x\"}"),
    "unknown field \"zz\"",
  )
}

///|
test "explicit null and non-positive ids are invalid where main validates them" {
  for args in [
    "{\"project_id\":null}",
    "{\"project_id\":0}",
    "{\"project_id\":-1}",
  ] {
    assert_eq(
      command_error("task.list", args),
      "project_id must be a positive ID",
    )
    assert_eq(
      command_error("repo.list", args),
      "project_id must be a positive ID",
    )
    let combined = "{\"repo_id\":1,\"title\":\"x\"," + args[1:].to_owned()
    assert_eq(
      command_error("task.create", combined),
      "project_id must be a positive ID",
    )
  }
  assert_eq(
    command_error("repo.link", "{\"repo_id\":1}"),
    "project_id must be a positive ID",
  )
  // task.list's repo filter is a Go *int64: null means absent, but zero is not.
  assert_eq(command_error("task.list", "{\"repo_id\":null}"), "")
  assert_eq(
    command_error("task.list", "{\"repo_id\":0}"),
    "repo_id must be a positive ID",
  )
  assert_eq(
    command_error("task.depend", "{\"id\":\"GILIR-1\",\"blocker_id\":\"GILIR-2\",\"present\":null}"),
    "present is required",
  )
  assert_eq(
    command_error("task.review", "{\"id\":\"GILIR-1\",\"approve\":null}"),
    "approve is required",
  )
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"title\":null}"),
    "",
  )
}

///|
test "numbers must be exact integers for ids and counts" {
  for value in ["1.5", "1.0", "1e2", "1e19", "9223372036854775808", "-9223372036854775809"] {
    assert_eq(
      command_error("task.create", "{\"repo_id\":" + value + ",\"title\":\"x\"}"),
      "repo_id must be an integer",
    )
  }
  assert_eq(
    command_error("task.create", "{\"repo_id\":9223372036854775807,\"title\":\"x\"}"),
    "",
  )
  assert_eq(
    command_error("task.comment.remove", "{\"id\":\"GILIR-1\",\"comment_id\":2.5}"),
    "comment_id must be an integer",
  )
  assert_eq(
    command_error("service.update", "{\"max_concurrency\":1.5}"),
    "max_concurrency must be an integer",
  )
  // A JSON number built directly (the CLI) is accepted when it is integral.
  let args = @json.Json::object({
    "max_concurrency": @json.Json::number(2.0),
  })
  match Command::from_wire("service.update", args) {
    ServiceUpdate(max_concurrency~, ..) => assert_eq(max_concurrency, Some(2))
    _ => fail("wrong command")
  }
  // and rejected when it is not.
  let fractional = @json.Json::object({
    "max_concurrency": @json.Json::number(2.5),
  })
  ignore(Command::from_wire("service.update", fractional)) catch {
    (error : AppError) =>
      assert_eq(error.message(), "max_concurrency must be an integer")
  }
}

///|
test "service.update type-checks its members" {
  assert_eq(
    command_error("service.update", "{\"paused\":\"true\"}"),
    "paused must be a boolean",
  )
  assert_eq(
    command_error("service.update", "{\"paused\":1}"),
    "paused must be a boolean",
  )
  assert_eq(
    command_error("service.update", "{\"max_concurrency\":\"2\"}"),
    "max_concurrency must be an integer",
  )
  assert_eq(
    command_error("service.update", "{\"max_concurrency\":true}"),
    "max_concurrency must be an integer",
  )
  assert_eq(
    command_error("service.update", "{\"max_concurrency\":3000000000}"),
    "max_concurrency must be a 32-bit integer",
  )
  assert_eq(command_error("service.update", "{\"paused\":null}"), "")
}

///|
test "task.update rejects a stray message and empty status" {
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"message\":\"note\"}"),
    "",
  )
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"message\":\"  \"}"),
    "",
  )
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"status\":\"\"}"),
    "unsupported task status ",
  )
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"priority\":\"\"}"),
    "unsupported task priority ",
  )
  // task.create treats an empty status as absent, as main's plain-string field does.
  assert_eq(
    command_error("task.create", "{\"repo_id\":1,\"title\":\"x\",\"status\":\"\"}"),
    "",
  )
}

///|
test "task.review requires a message when requesting changes" {
  assert_eq(
    command_error("task.review", "{\"id\":\"GILIR-1\",\"approve\":false}"),
    "message is required when requesting changes",
  )
  assert_eq(
    command_error(
      "task.review",
      "{\"id\":\"GILIR-1\",\"approve\":false,\"message\":\"  \"}",
    ),
    "message is required when requesting changes",
  )
  assert_eq(
    command_error(
      "task.review",
      "{\"id\":\"GILIR-1\",\"approve\":false,\"message\":\"fix it\"}",
    ),
    "",
  )
  assert_eq(
    command_error("task.review", "{\"id\":\"GILIR-1\",\"approve\":true}"),
    "",
  )
}

///|
test "task ids outside the port sequence are not-found, malformed ones invalid" {
  assert_eq(
    command_error("task.show", "{\"id\":\"GILIR-3000000000\"}"),
    "task GILIR-3000000000",
  )
  // decode reports not-found through a different error class; check it.
  let args = @json.parse("{\"id\":\"GILIR-3000000000\"}", preserve_number_repr=true) catch {
    _ => fail("json")
  }
  ignore(Command::from_wire("task.show", args)) catch {
    (error : AppError) =>
      match error {
        NotFound(message) => assert_eq(message, "task GILIR-3000000000")
        _ => fail("expected not found")
      }
  }
  assert_eq(
    command_error("task.show", "{\"id\":\"GILIR-0\"}"),
    "id must look like GILIR-42",
  )
  assert_eq(
    command_error("task.show", "{\"id\":\"GILIR-01\"}"),
    "id must look like GILIR-42",
  )
  assert_eq(
    command_error("task.show", "{\"id\":\"GILIR-9223372036854775808\"}"),
    "id must look like GILIR-42",
  )
  assert_eq(command_error("task.show", "{\"id\":\"gilir-7\"}"), "")
}

///|
test "unknown commands are rejected by name" {
  assert_eq(
    command_error("bogus.command", "{}"),
    "unknown command \"bogus.command\"",
  )
}

///|
/// A Go decode failure surfaces before a command's own validation, so a type
/// error in one field beats a value error in another even when the value error
/// field is read first.
test "a type error beats a semantic error from another field" {
  assert_eq(
    command_error("task.list", "{\"project_id\":0,\"repo_id\":1.5}"),
    "repo_id must be an integer",
  )
  assert_eq(
    command_error("task.list", "{\"project_id\":0,\"status\":\"bogus\"}"),
    "project_id must be a positive ID",
  )
}

///|
/// `task.update`'s optional fields are Go pointers: `null` clears them to
/// absent rather than erroring, unlike the `optionalIDValue` fields.
test "task.update optional fields treat null as absent" {
  for args in [
    "{\"id\":\"GILIR-1\",\"title\":null,\"body\":null,\"repo_id\":null,\"message\":null}",
    "{\"id\":\"GILIR-1\",\"priority\":null,\"status\":null}",
  ] {
    assert_eq(command_error("task.update", args), "")
  }
  // but a present zero/negative repo_id is still invalid.
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"repo_id\":0}"),
    "repo_id must be a positive ID",
  )
}
