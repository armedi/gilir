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
test "service status is liveness and identity" {
  let status : ServiceStatus = { running: true, instance: "inst-1", }
  assert_eq(
    status_json(status).stringify(),
    "{\"running\":true,\"instance\":\"inst-1\"}",
  )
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
test "a task detail decodes to what was encoded" {
  let id = @domain.TaskId::new(7L).unwrap()
  let detail : @domain.TaskDetail = {
    task: {
      id,
      project_id: 1L,
      repo_id: 2L,
      title: "Fix",
      body: "body",
      status: @domain.Blocked,
      status_detail: "why",
      status_since: 3L,
      priority: @domain.High,
      worktree: Some("/tmp/wt"),
      created_at: 1L,
      updated_at: 3L,
    },
    repo_path: "/srv/repo",
    blockers: [@domain.TaskId::new(5L).unwrap()],
    sessions: [
      {
        id: "s1",
        url: Some("http://localhost/s1"),
        worktree: Some("/tmp/wt"),
        created_at: 4L,
      },
      { id: "s2", url: None, worktree: None, created_at: 5L, },
    ],
    activity: [],
    comments: [
      { id: 9L, task_id: id, actor: "a", message: "m", created_at: 6L, edited_at: None, },
    ],
  }
  let json = task_detail_json(detail)
  assert_eq(task_detail_json(task_detail_from_json(json)), json)
  // A harness without links or worktrees sends neither key.
  assert_eq(
    @domain.session_json(detail.sessions[1]).stringify(),
    "{\"id\":\"s2\",\"created_at\":5}",
  )
}

///|
test "claim and session add decode optional run metadata" {
  let args = @json.parse(
    "{\"id\":\"GILIR-7\",\"session_id\":\" s1 \",\"worktree\":\"/wt\",\"url\":\"\"}",
  )
  match Command::from_wire("task.claim", args) {
    TaskClaim(id~, session_id~, worktree~, url~) => {
      assert_eq(id.value, 7L)
      assert_eq(session_id, Some("s1"))
      assert_eq(worktree, Some("/wt"))
      assert_eq(url, None)
    }
    _ => fail("wrong command")
  }
  assert_eq(command_error("task.claim", "{\"id\":\"GILIR-7\"}"), "")
  assert_eq(
    command_error("task.session.add", "{\"id\":\"GILIR-7\",\"session_id\":\" \"}"),
    "session_id is required",
  )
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
  // A JSON number built directly (the CLI) is accepted only when integral.
  let limit = fn(value : Double) { @json.Json::object({ "limit": @json.Json::number(value) }) }
  match Command::from_wire("task.list", limit(2.0)) {
    TaskList(limit~, ..) => assert_eq(limit, 2)
    _ => fail("wrong command")
  }
  assert_eq(
    command_error("task.list", limit(2.5).stringify()),
    "limit must be an integer",
  )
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
    "{\"project_id\":3,\"repo_id\":4,\"statuses\":[\"in-review\",\"todo\"],\"include_all\":true,\"priority\":\"high\",\"search\":\"  ledger  \",\"limit\":0}",
  ) catch {
    _ => fail("bad json")
  }
  match Command::from_wire("task.list", args) {
    TaskList(project_id~, repo_id~, statuses~, include_all~, ready~, priority~, search~, limit~) => {
      assert_eq(project_id, Some(3L))
      assert_eq(repo_id, Some(4L))
      assert_eq(statuses, [@domain.InReview, @domain.Todo])
      assert_true(include_all)
      assert_false(ready)
      assert_eq(priority, Some(@domain.High))
      assert_eq(search, Some("ledger"))
      assert_eq(limit, 0)
    }
    _ => fail("wrong command")
  }
  let defaults = @json.parse("{}") catch { _ => fail("bad json") }
  match Command::from_wire("task.list", defaults) {
    TaskList(project_id~, repo_id~, statuses~, include_all~, ready~, priority~, search~, limit~) => {
      assert_eq(project_id, None)
      assert_eq(repo_id, None)
      assert_eq(statuses.length(), 0)
      assert_false(include_all)
      assert_false(ready)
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
  assert_eq(
    command_error("task.list", "{\"statuses\":null}"),
    "statuses must be an array",
  )
}

///|
test "ready is its own scope" {
  match Command::from_wire("task.list", @json.parse("{\"ready\":true,\"repo_id\":4}")) {
    TaskList(ready~, repo_id~, ..) => {
      assert_true(ready)
      assert_eq(repo_id, Some(4L))
    }
    _ => fail("wrong command")
  }
  for args in ["\"include_all\":true", "\"statuses\":[\"todo\"]"] {
    assert_eq(
      command_error("task.list", "{\"ready\":true," + args + "}"),
      "ready cannot be combined with statuses or include_all",
    )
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
    command_error("task.list", "{\"statuses\":[\"todo.queued\"]}"),
    "unsupported task status \"todo.queued\"",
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
        status: @domain.Blocked,
        status_detail: "Approve migration?",
        priority: @domain.High,
        depends_on: [
          @domain.TaskId::new(12L).unwrap(),
          @domain.TaskId::new(13L).unwrap(),
        ],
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
        status: @domain.Todo,
        status_detail: "",
        priority: @domain.Medium,
        depends_on: [],
        blocked_by: [],
        status_since: 1765859800000L,
        updated_at: 1765859800000L,
      },
    ],
    total: 2,
    hidden: Map([]),
    truncated: 0,
    group_totals: Map([("blocked", 1), ("todo", 1)]),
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
                task.get("depends_on"),
                Some(
                  @json.Json::array([
                    @json.Json::string("GILIR-12"),
                    @json.Json::string("GILIR-13"),
                  ]),
                ),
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
              assert_eq(task.get("depends_on"), None)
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
    group_totals: Map([("blocked", 1), ("in-review", 2), ("todo", 42)]),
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
          assert_eq(totals.get("blocked"), Some(@json.Json::number(1.0)))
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

///|
test "repo.settings decodes and round-trips a repository settings read" {
  let args = @json.parse("{\"repo_id\":7}") catch { _ => fail("bad json") }
  match Command::from_wire("repo.settings", args) {
    RepoGetSettings(repo_id~) => assert_eq(repo_id, 7L)
    _ => fail("wrong command")
  }
  assert_eq(command_error("repo.settings", "{\"repo_id\":0}"), "repo_id must be a positive ID")
  assert_eq(command_error("repo.settings", "{\"repo_id\":1,\"x\":1}"), "unknown field \"x\"")

  let settings : @domain.RepoSettings = {
    repo_id: 7L,
    setup: "bun install",
    cpu: Some(2.0),
    memory: Some(8.5),
    disk: None,
    env_files: [
      { path: ".env", content: "A=1\n" },
      { path: "apps/api/.env", content: "" },
    ],
  }
  let json = repo_settings_json(settings)
  assert_eq(repo_settings_from_json(json), settings)
  assert_true(
    CommandResult::Settings(settings).to_json().stringify().contains("A=1"),
  )
  let empty : @domain.RepoSettings = {
    repo_id: 7L,
    setup: "",
    cpu: None,
    memory: None,
    disk: None,
    env_files: [],
  }
  assert_eq(
    repo_settings_from_json(repo_settings_json(empty)),
    empty,
  )
}

///|
test "repo.settings.update decodes keep, clear, set and env arrays" {
  let args = @json.parse(
    "{\"repo_id\":7,\"setup\":null,\"cpu\":1.5,\"memory\":null,\"env_files\":[{\"path\":\"./.env\",\"content\":\"A=1\\n\"}],\"remove_env_files\":[\"apps/api/.env\"]}",
  ) catch {
    _ => fail("bad json")
  }
  let command = Command::from_wire("repo.settings.update", args) catch {
    _ => fail("decode")
  }
  match command {
    RepoUpdateSettings(repo_id~, patch~) => {
      assert_eq(repo_id, 7L)
      assert_eq(patch.setup, @domain.Clear)
      assert_eq(patch.cpu, @domain.SetTo(1.5))
      assert_eq(patch.memory, @domain.Clear)
      assert_eq(patch.disk, @domain.Keep)
      assert_eq(patch.env_files.length(), 1)
      assert_eq(patch.env_files[0].path, ".env")
      assert_eq(patch.env_files[0].content, "A=1\n")
      assert_eq(patch.remove_env_files, ["apps/api/.env"])
    }
    _ => fail("wrong command")
  }
  // Missing fields are keeps; empty content is still present content.
  let sparse = @json.parse(
    "{\"repo_id\":7,\"env_files\":[{\"path\":\".env\",\"content\":\"\"}]}",
  ) catch {
    _ => fail("bad json")
  }
  match Command::from_wire("repo.settings.update", sparse) {
    RepoUpdateSettings(patch~, ..) => {
      assert_eq(patch.setup, @domain.Keep)
      assert_eq(patch.cpu, @domain.Keep)
      assert_eq(patch.memory, @domain.Keep)
      assert_eq(patch.disk, @domain.Keep)
      assert_eq(patch.env_files[0].content, "")
    }
    _ => fail("wrong command")
  }
  // Every scalar field distinguishes keep, clear and set, and env files replace
  // whole contents for a destination.
  let all_states = @json.parse(
    "{\"repo_id\":7,\"setup\":\"make\",\"cpu\":null,\"memory\":2.5,\"disk\":null,\"env_files\":[{\"path\":\".env\",\"content\":\"NEW=1\\n\"}],\"remove_env_files\":[\"apps/api/.env\"]}",
  ) catch {
    _ => fail("bad json")
  }
  match Command::from_wire("repo.settings.update", all_states) {
    RepoUpdateSettings(patch~, ..) => {
      assert_eq(patch.setup, @domain.SetTo("make"))
      assert_eq(patch.cpu, @domain.Clear)
      assert_eq(patch.memory, @domain.SetTo(2.5))
      assert_eq(patch.disk, @domain.Clear)
      assert_eq(patch.env_files[0].content, "NEW=1\n")
      assert_eq(patch.remove_env_files, ["apps/api/.env"])
    }
    _ => fail("wrong command")
  }
  assert_eq(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"env_files\":[{\"path\":\".env\",\"content\":\"x\"}],\"remove_env_files\":[\"./.env\"]}",
    )
    .contains("both set and removed"),
    true,
  )
  // An update result is only an acknowledgement, never the contents.
  let ack = CommandResult::Ok.to_json().stringify()
  assert_eq(ack, "{\"ok\":true}")
  assert_eq(
    Command::from_wire("repo.settings.update", @json.parse("{\"repo_id\":7}"))
    is RepoUpdateSettings(repo_id=7, patch={
      setup: @domain.Keep,
      cpu: @domain.Keep,
      memory: @domain.Keep,
      disk: @domain.Keep,
      env_files: [],
      remove_env_files: [],
    }),
    true,
  )
}

///|
test "repo.settings.update rejects bad paths, numbers and malformed arrays" {
  for args in [
    "{\"repo_id\":7,\"env_files\":[{\"path\":\"/etc/passwd\",\"content\":\"x\"}]}",
    "{\"repo_id\":7,\"env_files\":[{\"path\":\"../up\",\"content\":\"x\"}]}",
    "{\"repo_id\":7,\"env_files\":[{\"path\":\"a/../../up\",\"content\":\"x\"}]}",
    "{\"repo_id\":7,\"remove_env_files\":[\"/abs\"]}",
    "{\"repo_id\":7,\"remove_env_files\":[\"../up\"]}",
  ] {
    let message = command_error("repo.settings.update", args)
    assert_true(
      message.contains("env file path must be relative to the repository root"),
      msg=message,
    )
  }
  for args in [
    "{\"repo_id\":7,\"cpu\":0}",
    "{\"repo_id\":7,\"memory\":-1}",
    "{\"repo_id\":7,\"disk\":-0.5}",
  ] {
    assert_true(
      command_error("repo.settings.update", args).contains("must be a positive number"),
    )
  }
  assert_true(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"cpu\":\"two\"}",
    )
    .contains("cpu must be a number"),
  )
  assert_true(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"env_files\":null}",
    )
    .contains("env_files must be an array"),
  )
  assert_true(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"env_files\":[{\"path\":\".env\",\"content\":\"x\",\"extra\":1}]}",
    )
    .contains("unknown field \"extra\" in env file"),
  )
  assert_true(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"env_files\":[{\"path\":\".env\"}]}",
    )
    .contains("env file content is required"),
  )
  assert_true(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"env_files\":[{\"path\":\".env\",\"content\":\"x\"},{\"path\":\"./.env\",\"content\":\"y\"}]}",
    )
    .contains("duplicate env file path"),
  )
  assert_true(
    command_error(
      "repo.settings.update",
      "{\"repo_id\":7,\"env_files\":[{\"path\":\".env\",\"content\":\"x\"}],\"remove_env_files\":[\".env\"]}",
    )
    .contains("both set and removed"),
  )
}
