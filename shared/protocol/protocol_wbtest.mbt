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
    task_id: @domain.TaskId::new(7).unwrap(),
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
