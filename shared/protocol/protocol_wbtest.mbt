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
/// IDs above 2^53 must decode and encode exactly. A `Double`-only decode would
/// turn `9223372036854775807` into `9223372036854775808`.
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
