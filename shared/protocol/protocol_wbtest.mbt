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

///|
test "sessions and the open attempt decode from task.show" {
  let session : @domain.Session = {
    id: "ses_gilir_abc",
    url: "http://127.0.0.1:4096/session/ses_gilir_abc",
    state: "running",
    attempt_id: "attempt-1",
    worktree: Some("/tmp/worktree"),
    created_at: 1700L,
  }
  let decoded = session_from_json(session_json(session)) catch {
    _ => fail("session decode")
  }
  assert_eq(decoded.id, "ses_gilir_abc")
  assert_eq(decoded.url, session.url)
  assert_eq(decoded.state, "running")
  assert_eq(decoded.attempt_id, "attempt-1")
  assert_eq(decoded.worktree, Some("/tmp/worktree"))
  assert_eq(decoded.created_at, 1700L)
  let attempt : @domain.DispatchAttempt = {
    id: "attempt-1",
    task_id: @domain.TaskId::new(7L).unwrap(),
    repo_path: "/repo",
    worktree: Some("/tmp/worktree"),
    server_url: "http://127.0.0.1:4096",
    server_pid: 42L,
    state: @domain.Reserved,
    outcome: None,
    detail: "",
    session_id: Some("ses_gilir_abc"),
    created_at: 1700L,
    finished_at: None,
    prompt_claimed: true,
    task_status: @domain.InProgress(@domain.Running),
    task_status_detail: "",
    task_status_since: 1700L,
  }
  let decoded = attempt_from_json(attempt_json(attempt)) catch {
    _ => fail("attempt decode")
  }
  assert_eq(decoded.id, "attempt-1")
  assert_eq(decoded.task_id.to_string(), "GILIR-7")
  assert_eq(decoded.state, @domain.Reserved)
  assert_eq(decoded.session_id, Some("ses_gilir_abc"))
  assert_eq(decoded.task_status, @domain.InProgress(@domain.Running))
  assert_true(decoded.prompt_claimed)
}

///|
test "an unknown or missing attempt state is rejected rather than read as live" {
  for payload in [
    "{\"id\":\"a1\",\"task_id\":\"GILIR-1\",\"state\":\"bogus\",\"task_status\":\"blocked.manual\"}",
    "{\"id\":\"a1\",\"task_id\":\"GILIR-1\",\"task_status\":\"blocked.manual\"}",
  ] {
    let args = @json.parse(payload) catch { _ => fail("bad json") }
    let rejected = try {
      ignore(attempt_from_json(args))
      false
    } catch {
      Invalid(_) => true
      _ => false
    }
    assert_true(rejected)
  }
}

///|
/// IDs above 2^53 must decode and encode exactly. A `Double`-only decode would
/// turn `9223372036854775807` into `9223372036854776000`.
test "large integer ids decode and encode exactly" {
  let parsed = @json.parse(
    "{\"project_id\":9223372036854775807}",
    preserve_number_repr=true,
  ) catch {
    _ => fail("bad json")
  }
  let command = Command::from_wire("task.list", parsed) catch {
    _ => fail("decode")
  }
  match command {
    TaskList(project_id~, ..) => assert_eq(project_id, Some(9223372036854775807L))
    _ => fail("wrong command")
  }
  let project : @domain.Project = { id: 9223372036854775807L, name: "Big", }
  assert_eq(
    project_json(project).stringify(),
    "{\"id\":9223372036854775807,\"name\":\"Big\"}",
  )
}

///|
/// A fractional or out-of-range number is not an id, so it is refused rather
/// than truncated into `1` or wrapped.
test "fractional and out-of-range integers are rejected" {
  for text in [
    "{\"id\":1.5}", "{\"id\":1e3}", "{\"id\":1.0}", "{\"id\":9223372036854775808}",
  ] {
    let parsed = @json.parse(text, preserve_number_repr=true) catch {
      _ => fail("bad json")
    }
    let refused = try {
      ignore(Command::from_wire("project.remove", parsed))
      false
    } catch {
      Invalid(_) => true
      _ => false
    }
    assert_true(refused)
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
    "unsupported task status \"\"",
  )
  assert_eq(
    command_error("task.update", "{\"id\":\"GILIR-1\",\"priority\":\"\"}"),
    "unsupported task priority \"\"",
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
test "task ids decode across int64 while malformed ones are invalid" {
  assert_eq(command_error("task.show", "{\"id\":\"GILIR-3000000000\"}"), "")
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
    command_error("task.list", "{\"project_id\":0,\"statuses\":[\"bogus\"]}"),
    "project_id must be a positive ID",
  )
}

///|
test "task.list decodes scope, statuses, search and limit" {
  let args = @json.parse(
    "{\"project_id\":3,\"repo_id\":4,\"statuses\":[\"waiting\",\"todo.changes_requested\"],\"include_all\":true,\"priority\":\"high\",\"search\":\"  ledger  \",\"limit\":0}",
  ) catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.list", args) {
    TaskList(project_id~, repo_id~, statuses~, include_all~, priority~, search~, limit~) => {
      assert_eq(project_id, Some(3L))
      assert_eq(repo_id, Some(4L))
      assert_eq(statuses.length(), 2)
      assert_true(statuses[0] is Group(_))
      assert_true(statuses[1] is Leaf(_))
      assert_true(include_all)
      assert_eq(priority, Some(@domain.High))
      assert_eq(search, Some("ledger"))
      assert_eq(limit, 0)
    }
    _ => fail("wrong command")
  }
  let defaults = @json.parse("{}") catch { _ => fail("bad json") }
  match Command::from_wire("task.list", defaults) {
    TaskList(project_id~, repo_id~, statuses~, include_all~, priority~, search~, limit~) => {
      assert_eq(project_id, None)
      assert_eq(repo_id, None)
      assert_eq(statuses.length(), 0)
      assert_false(include_all)
      assert_eq(priority, None)
      assert_eq(search, None)
      assert_eq(limit, 30)
    }
    _ => fail("wrong command")
  }
  let blank = @json.parse("{\"search\":\"  \\n \",\"statuses\":[],\"limit\":null}") catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.list", blank) {
    TaskList(statuses~, search~, limit~, ..) => {
      assert_eq(statuses.length(), 0)
      assert_eq(search, None)
      assert_eq(limit, 30)
    }
    _ => fail("wrong command")
  }
  let null_statuses = @json.parse("{\"statuses\":null}") catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.list", null_statuses) {
    TaskList(statuses~, ..) => assert_eq(statuses.length(), 0)
    _ => fail("wrong command")
  }
}

///|
test "task.list rejects invalid statuses, search types and limits" {
  assert_eq(
    command_error("task.list", "{\"status\":\"todo\"}"),
    "unknown field \"status\"",
  )
  assert_eq(
    command_error("task.list", "{\"statuses\":\"todo\"}"),
    "statuses must be an array",
  )
  assert_eq(
    command_error("task.list", "{\"statuses\":[1]}"),
    "statuses must be an array of strings",
  )
  assert_eq(
    command_error("task.list", "{\"statuses\":[\"\"]}"),
    "unsupported task status \"\"",
  )
  assert_eq(
    command_error("task.list", "{\"statuses\":[\"  \"]}"),
    "unsupported task status \"  \"",
  )
  assert_eq(
    command_error("task.list", "{\"statuses\":[\"bogus\"]}"),
    "unsupported task status \"bogus\"",
  )
  assert_eq(
    command_error("task.list", "{\"search\":7}"),
    "search must be a string",
  )
  assert_eq(
    command_error("task.list", "{\"limit\":-1}"),
    "limit must be a non-negative integer",
  )
  assert_eq(
    command_error("task.list", "{\"limit\":1.5}"),
    "limit must be an integer",
  )
  assert_eq(
    command_error("task.list", "{\"limit\":3000000000}"),
    "limit must be a 32-bit integer",
  )
}

///|
fn list_summary_json_fixture() -> @json.Json {
  let page : @domain.TaskListPage = {
    tasks: [
      {
        id: @domain.TaskId::new(42L).unwrap(),
        project_id: 1L,
        project: "payments",
        repo_id: 1L,
        repo: "payments",
        title: "Fix ledger rounding",
        status: @domain.Waiting(@domain.Input),
        status_detail: "Approve migration?",
        priority: @domain.High,
        blocked_by: [@domain.TaskId::new(12L).unwrap()],
        status_since: 1765859800000L,
        updated_at: 1765859800001L,
      },
      {
        id: @domain.TaskId::new(43L).unwrap(),
        project_id: 1L,
        project: "payments",
        repo_id: 1L,
        repo: "payments",
        title: "Minimal",
        status: @domain.Todo(@domain.Queued),
        status_detail: "",
        priority: @domain.Medium,
        blocked_by: [],
        status_since: 1765859800000L,
        updated_at: 1765859800000L,
      },
    ],
    total: 2,
    hidden: Map([]),
    truncated: 0,
    group_totals: Map([("waiting", 1), ("todo", 1)]),
  }
  @domain.task_list_page_json(page)
}

///|
test "task list envelope JSON omits empty optional fields and untruncated totals" {
  let json = list_summary_json_fixture()
  match json {
    @json.Json::Object(fields) => {
      assert_eq(fields.get("total"), Some(@json.Json::number(2.0)))
      assert_eq(fields.get("hidden"), Some(@json.Json::object(Map([]))))
      assert_eq(fields.get("truncated"), Some(@json.Json::number(0.0)))
      assert_eq(fields.get("group_totals"), None)
      match fields.get("tasks") {
        Some(@json.Json::Array(items)) => {
          assert_eq(items.length(), 2)
          match items[0] {
            @json.Json::Object(task) => {
              assert_eq(
                task.get("id"),
                Some(@json.Json::string("GILIR-42")),
              )
              assert_eq(
                task.get("status_detail"),
                Some(@json.Json::string("Approve migration?")),
              )
              assert_eq(
                task.get("blocked_by"),
                Some(@json.Json::array([@json.Json::string("GILIR-12")])),
              )
              assert_eq(task.get("body"), None)
              assert_eq(task.get("worktree"), None)
              assert_eq(task.get("created_at"), None)
            }
            _ => fail("task row must be an object")
          }
          match items[1] {
            @json.Json::Object(task) => {
              assert_eq(task.get("status_detail"), None)
              assert_eq(task.get("blocked_by"), None)
            }
            _ => fail("task row must be an object")
          }
        }
        _ => fail("tasks must be an array")
      }
    }
    _ => fail("page must be an object")
  }
}

///|
test "task list envelope JSON includes hidden counts and group totals when cut" {
  let page : @domain.TaskListPage = {
    tasks: [],
    total: 45,
    hidden: Map([("backlog", 14), ("done", 182)]),
    truncated: 15,
    group_totals: Map([("waiting", 1), ("in-review", 2), ("todo", 42)]),
  }
  let json = @domain.task_list_page_json(page)
  match json {
    @json.Json::Object(fields) => {
      match fields.get("hidden") {
        Some(@json.Json::Object(hidden)) => {
          assert_eq(hidden.get("backlog"), Some(@json.Json::number(14.0)))
          assert_eq(hidden.get("done"), Some(@json.Json::number(182.0)))
        }
        _ => fail("hidden must be an object")
      }
      match fields.get("group_totals") {
        Some(@json.Json::Object(totals)) => {
          assert_eq(totals.get("waiting"), Some(@json.Json::number(1.0)))
          assert_eq(totals.get("in-review"), Some(@json.Json::number(2.0)))
          assert_eq(totals.get("todo"), Some(@json.Json::number(42.0)))
          assert_eq(totals.get("done"), None)
        }
        _ => fail("truncated page must carry group_totals")
      }
    }
    _ => fail("page must be an object")
  }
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
    "repository must be a positive ID",
  )
}

///|
test "task ids above Int32 decode from the wire" {
  let args = @json.parse("{\"id\":\"GILIR-9223372036854775807\"}") catch {
    _ => fail("bad json")
  }
  let command = Command::from_wire("task.show", args) catch {
    _ => fail("decode")
  }
  match command {
    TaskShow(id~) =>
      assert_eq(id.to_string(), "GILIR-9223372036854775807")
    _ => fail("wrong command")
  }
}
