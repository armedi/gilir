///|
/// Command-client tests against a real loopback socket, mirroring main's
/// `command_client_test.go`: the request shape, the exact-int argument
/// encoding, the response faults, the endpoint validation, and the fact that a
/// mutation is sent exactly once and never retried.

///|
/// One canned HTTP response a fake service returns.
struct FakeResponse {
  status : Int32
  reason : String
  headers : Array[(String, String)]
  body : String
}

///|
/// A loopback HTTP service for one test. It counts accepted connections and
/// records the first request line and body so a test can assert the wire
/// shape. The response can be a fixed body or a raw status line.
struct FakeService {
  server : @socket.TcpServer
  port : Int32
  responses : Array[FakeResponse]
  mut accepts : Int32
  mut first_request : String
  mut first_body : String
}

///|
async fn FakeService::start(responses : Array[FakeResponse]) -> FakeService {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0")) catch {
    _ => fail("cannot bind the fake service")
  }
  let port = server.addr.port()
  let service = {
    server,
    port,
    responses,
    accepts: 0,
    first_request: "",
    first_body: "",
  }
  service
}

///|
async fn FakeService::run(service : FakeService) -> Unit noraise {
  for ;; {
    let connection = service.server.accept() catch { _ => return }
    let (tcp, _) = connection
    service.accepts = service.accepts + 1
    let index = if service.accepts - 1 < service.responses.length() {
      service.accepts - 1
    } else {
      service.responses.length() - 1
    }
    let response = service.responses[index]
    let request = read_request_text(tcp)
    if service.first_request.length() == 0 {
      service.first_request = request.head
      service.first_body = request.body
    }
    write_raw_response(tcp, response)
    tcp.close()
  }
}

///|
struct RawRequest {
  head : String
  body : String
}

///|
/// Read one HTTP request off a raw socket: headers up to the blank line, then
/// exactly `Content-Length` body bytes.
async fn read_request_text(connection : @socket.Tcp) -> RawRequest noraise {
  let mut head = ""
  let mut content_length = 0
  for ;; {
    let line = connection.read_until("\r\n") catch { _ => break }
    match line {
      Some(text) => {
        if text == "" {
          break
        }
        let lower = text.to_lower()
        if lower.has_prefix("content-length:") {
          content_length = @string.parse_int(text[15:].trim()) catch { _ => 0 }
        }
        head = head + text + "\r\n"
      }
      None => break
    }
  }
  // Count bytes, not UTF-16 units: a non-ASCII body has fewer string units
  // than Content-Length bytes.
  let buffer : Array[Byte] = []
  let mut remaining = content_length
  while remaining > 0 {
    let chunk = connection.read_some(max_len=remaining) catch { _ => break }
    match chunk {
      Some(bytes) => {
        if bytes.length() == 0 {
          break
        }
        for i = 0; i < bytes.length(); i = i + 1 {
          buffer.push(bytes[i])
        }
        remaining = remaining - bytes.length()
      }
      None => break
    }
  }
  let body = @utf8.decode(Bytes::from_array(buffer)[:]) catch { _ => "" }
  { head, body, }
}

///|
async fn write_raw_response(connection : @socket.Tcp, response : FakeResponse) -> Unit noraise {
  let mut text = "HTTP/1.1 " +
    response.status.to_string() +
    " " +
    response.reason +
    "\r\n"
  for (name, value) in response.headers {
    text = text + name + ": " + value + "\r\n"
  }
  text = text +
    "Content-Length: " +
    @utf8.encode(response.body).length().to_string() +
    "\r\nConnection: close\r\n\r\n" +
    response.body
  connection.write(text) catch { _ => () }
}

///|
fn json_response(body : String) -> FakeResponse {
  {
    status: 200,
    reason: "OK",
    headers: [("Content-Type", "application/json")],
    body,
  }
}

///|
fn endpoint_for(port : Int32) -> CommandEndpoint {
  {
    origin: "http://127.0.0.1:" + port.to_string(),
    url: "http://127.0.0.1:" + port.to_string() + COMMAND_PATH,
  }
}

///|
/// Run `body` against a fake service and stop the service afterwards.
async fn with_fake_service(
  responses : Array[FakeResponse],
  body : async (FakeService) -> Unit,
) -> Unit {
  @async.with_task_group(async fn(group) {
    let service = FakeService::start(responses)
    group.spawn_bg(async fn() { service.run() })
    body(service)
    group.return_immediately(())
  })
}

///|
async test "a command posts one JSON request to /api/v1/rpc" {
  with_fake_service([json_response("{\"ok\":true,\"result\":{\"id\":1}}")], async fn(service) {
    let result = send_command(
      endpoint_for(service.port),
      "agent:env",
      "project.create",
      @json.Json::object({
        "name": @json.Json::string("Payments"),
      }),
    )
    assert_eq(result.stringify(), "{\"id\":1}")
    assert_eq(service.accepts, 1)
    let head = service.first_request
    assert_true(head.has_prefix("POST /api/v1/rpc HTTP/1.1"))
    assert_true(head.to_lower().contains("content-type: application/json"))
    let body = service.first_body
    assert_true(body.contains("\"command\":\"project.create\""))
    assert_true(body.contains("\"actor\":\"agent:env\""))
    assert_true(body.contains("\"name\":\"Payments\""))
  })
}

///|
async test "the trailing slash of GILIR_URL does not double the path" {
  with_fake_service([json_response("{\"ok\":true,\"result\":[]}")], async fn(service) {
    let endpoint = command_endpoint(
      "http://127.0.0.1:" + service.port.to_string() + "/",
    ) catch {
      _ => fail("a trailing slash must be accepted")
    }
    let _ = send_command(endpoint, "user", "project.list", @json.Json::object({}))
    assert_true(service.first_request.has_prefix("POST /api/v1/rpc HTTP/1.1"))
    assert_false(service.first_request.contains("//api"))
  })
}

///|
async test "large ids cross the wire as exact integers" {
  with_fake_service([json_response("{\"ok\":true,\"result\":[]}")], async fn(service) {
    let max = 9223372036854775807L
    let _ = send_command(
      endpoint_for(service.port),
      "agent:env",
      "task.list",
      @json.Json::object({ "project_id": @domain.int64_json(max) }),
    )
    assert_true(service.first_body.contains("\"project_id\":9223372036854775807"))
  })
}

///|
async test "an exact int64 result survives JSON output" {
  with_fake_service([json_response("{\"ok\":true,\"result\":{\"id\":9223372036854775807,\"repo_ids\":[3]}}")], async fn(service) {
    let result = send_command(
      endpoint_for(service.port),
      "user",
      "task.list",
      @json.Json::object({}),
    )
    assert_eq(
      result.stringify(),
      "{\"id\":9223372036854775807,\"repo_ids\":[3]}",
    )
  })
}

///|
async test "broken responses report distinct faults" {
  let cases : Array[(String, String)] = [
    (
      "{\"ok\":true,\"result\":{\"id\":1}}garbage",
      "with trailing data after the command response",
    ),
    (
      "{\"ok\":true,\"result\":{\"id\":1}}{\"ok\":true}",
      "with trailing data after the command response",
    ),
    ("", "without a valid command response"),
    ("{\"ok\":true,\"result\":{\"id\":", "without a valid command response"),
    (
      "{\"ok\":true}",
      "returned HTTP 200 without command data",
    ),
  ]
  for (body, message) in cases {
    with_fake_service([json_response(body)], async fn(service) {
      let outcome = try {
        Ok(
          send_command(
            endpoint_for(service.port),
            "user",
            "task.list",
            @json.Json::object({}),
          ),
        )
      } catch {
        error => Err(error)
      }
      match outcome {
        Ok(_) => fail("\{body} must not succeed")
        Err(error) => {
          if !error.message().contains(message) {
            fail("\{body}: \{error.message()}")
          }
        }
      }
      assert_eq(service.accepts, 1)
    })
  }
}

///|
async test "a null result is still command data" {
  with_fake_service([json_response("{\"ok\":true,\"result\":null}")], async fn(service) {
    let result = send_command(
      endpoint_for(service.port),
      "user",
      "task.list",
      @json.Json::object({}),
    )
    assert_eq(result.stringify(), "null")
  })
}

///|
async test "a server error keeps its code and message" {
  let response : FakeResponse = {
    status: 404,
    reason: "Not Found",
    headers: [("Content-Type", "application/json")],
    body: "{\"ok\":false,\"error\":{\"code\":\"not_found\",\"message\":\"task GILIR-9 not found\"}}",
  }
  with_fake_service([response], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.show",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a not-found error must not succeed")
      Err(error) =>
        match error {
          @protocol.NotFound(message) =>
            assert_eq(message, "task GILIR-9 not found")
          _ => fail("expected NotFound, got \{error.message()}")
        }
    }
  })
}

///|
async test "a status without a message uses the status text" {
  let make = fn(code : Int32, reason : String) -> FakeResponse {
    { status: code, reason, headers: [], body: "{}" }
  }
  with_fake_service([make(502, "Bad Gateway")], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.list",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("502 must not succeed")
      Err(error) =>
        assert_true(
          error.message().contains("returned HTTP 502: Bad Gateway"),
        )
    }
  })
  with_fake_service([make(599, "Unknown")], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.list",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("599 must not succeed")
      Err(error) =>
        assert_true(
          error.message().contains("returned HTTP 599: command failed"),
        )
    }
  })
}

///|
async test "a mutation is never retried" {
  let response : FakeResponse = {
    status: 500,
    reason: "Internal Server Error",
    headers: [("Content-Type", "application/json")],
    body: "{\"ok\":false,\"error\":{\"code\":\"internal_error\",\"message\":\"store failed\"}}",
  }
  with_fake_service([response], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.update",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a failed mutation must not succeed")
      Err(error) => assert_true(error.message().contains("store failed"))
    }
    assert_eq(service.accepts, 1)
  })
}

///|
async test "an unreachable service names the origin and the fix" {
  let endpoint : CommandEndpoint = {
    origin: "http://127.0.0.1:1",
    url: "http://127.0.0.1:1/api/v1/rpc",
  }
  let outcome = try {
    Ok(
      send_command_with(
        endpoint,
        "user",
        "project.create",
        @json.Json::object({}),
        2000,
        4000,
      ),
    )
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => fail("127.0.0.1:1 must be unreachable")
    Err(error) => {
      let message = error.message()
      assert_true(message.contains("http://127.0.0.1:1"))
      assert_true(message.contains("gilir service start"))
      assert_true(message.contains("GILIR_URL"))
    }
  }
}

///|
async test "a stalled server times out instead of hanging the CLI" {
  // A listener that accepts but never answers forces the total timeout.
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0")) catch {
    _ => fail("cannot bind")
  }
  let port = server.addr.port()
  @async.with_task_group(async fn(group) {
    group.spawn_bg(async fn() {
      for ;; {
        let accepted = server.accept() catch { _ => return }
        let (tcp, _) = accepted
        defer tcp.close()
        @async.sleep(10000)
      }
    })
    let endpoint = endpoint_for(port)
    let outcome = try {
      Ok(
        send_command_with(
          endpoint,
          "user",
          "task.list",
          @json.Json::object({}),
          200,
          300,
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a stalled server must time out")
      Err(error) => {
        let message = error.message()
        assert_true(message.contains("cannot reach Gilir service"))
        assert_true(message.contains("timed out"))
        assert_true(message.contains("a mutation may have been applied"))
      }
    }
    group.return_immediately(())
  })
}

///|
async test "a redirect is not followed" {
  @async.with_task_group(async fn(group) {
    let target = FakeService::start([json_response("{\"ok\":true,\"result\":[]}")])
    group.spawn_bg(async fn() { target.run() })
    let redirect : FakeResponse = {
      status: 302,
      reason: "Found",
      headers: [
        (
          "Location",
          "http://127.0.0.1:" + target.port.to_string() + "/api/v1/rpc",
        ),
      ],
      body: "",
    }
    let redirector = FakeService::start([redirect])
    group.spawn_bg(async fn() { redirector.run() })
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(redirector.port),
          "user",
          "task.list",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a 302 must not be treated as success")
      Err(error) =>
        assert_true(
          error.message().contains(
            "returned HTTP 302 without a valid command response",
          ),
        )
    }
    assert_eq(redirector.accepts, 1)
    // The redirect target must never be contacted.
    assert_eq(target.accepts, 0)
    group.return_immediately(())
  })
}

///|
async test "a task id at Int64 max round-trips through the client" {
  with_fake_service([json_response("{\"ok\":true,\"result\":{\"task\":{\"id\":\"GILIR-9223372036854775807\"}}}")], async fn(service) {
    @env.set_env_var("GILIR_URL", "http://127.0.0.1:" + service.port.to_string() + "/")
    defer @env.unset_env_var("GILIR_URL")
    let result = rpc(
      "user",
      "task.show",
      @json.Json::object({
        "id": @json.Json::string("GILIR-9223372036854775807"),
      }),
    )
    assert_true(service.first_body.contains("\"id\":\"GILIR-9223372036854775807\""))
    // `GILIR_URL` with a trailing slash still posts to the single command path.
    assert_true(service.first_request.has_prefix("POST /api/v1/rpc HTTP/1.1"))
    assert_eq(
      result.stringify(),
      "{\"task\":{\"id\":\"GILIR-9223372036854775807\"}}",
    )
  })
}

///|
/// Numeric ids are parsed by the command builder, not the transport: a
/// positive decimal Int64 with no sign, fraction or separator, so an id above
/// 2^31 is addressable and one above Int64 is refused.
test "numeric ids are positive Int64 values" {
  assert_eq(parse_id("id", "1"), 1L)
  assert_eq(parse_id("id", "9223372036854775807"), 9223372036854775807L)
  for value in [
    "", "0", "-1", "+5", "1_0", "0x10", " 1", "1 ", "1.0", "9223372036854775808",
  ] {
    let refused = try {
      ignore(parse_id("id", value))
      false
    } catch {
      UsageError(_) => true
    }
    assert_true(refused, msg=value)
  }
}

///|
async test "a bare null response is treated as data-less, not malformed" {
  with_fake_service([json_response("null")], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.list",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a null envelope must not succeed")
      Err(error) =>
        assert_true(
          error.message().contains("returned HTTP 200 without command data"),
        )
    }
  })
}

///|
async test "headers without a body are a broken response, not unreachable" {
  // Accept, send a 200 header with a large Content-Length, then stall. The
  // request already reached the service, so the fault is the response, not
  // reachability.
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0")) catch {
    _ => fail("cannot bind")
  }
  let port = server.addr.port()
  @async.with_task_group(async fn(group) {
    group.spawn_bg(async fn() {
      let accepted = server.accept() catch { _ => return }
      let (tcp, _) = accepted
      defer tcp.close()
      let _ = read_request_text(tcp)
      tcp.write(
        "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nContent-Type: application/json\r\n\r\n",
      ) catch {
        _ => ()
      }
      @async.sleep(10000)
    })
    let outcome = try {
      Ok(
        send_command_with(
          endpoint_for(port),
          "user",
          "task.list",
          @json.Json::object({}),
          2000,
          300,
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a stalled body must not succeed")
      Err(error) =>
        assert_true(
          error.message().contains(
            "returned HTTP 200 without a valid command response",
          ),
        )
    }
    group.return_immediately(())
  })
}

///|
/// A non-BMP character (an emoji is a surrogate pair) must not abort the
/// decoder. Scanning UTF-16 code units keeps the scan total.
async test "a response with an emoji decodes without panicking" {
  with_fake_service([json_response("{\"ok\":true,\"result\":{\"title\":\"🚀 launch\"}}")], async fn(service) {
    let result = send_command(
      endpoint_for(service.port),
      "user",
      "task.show",
      @json.Json::object({}),
    )
    assert_true(result.stringify().contains("🚀 launch"))
  })
}

///|
/// A request whose argument contains an emoji must send the right UTF-8
/// Content-Length, so the server reads the whole body.
async test "a non-ASCII argument is framed by its UTF-8 byte count" {
  with_fake_service([json_response("{\"ok\":true,\"result\":{}}")], async fn(service) {
    let _ = send_command(
      endpoint_for(service.port),
      "user",
      "task.create",
      @json.Json::object({
        "title": @json.Json::string("🚀 launch"),
      }),
    )
    // The whole JSON must arrive: a short Content-Length would truncate it.
    assert_true(service.first_body.has_suffix("}}"))
    assert_true(service.first_body.contains("🚀 launch"))
  })
}

///|
async test "an error null is not an error envelope" {
  with_fake_service([json_response("{\"ok\":true,\"error\":null,\"result\":{\"id\":1}}")], async fn(service) {
    let result = send_command(
      endpoint_for(service.port),
      "user",
      "task.list",
      @json.Json::object({}),
    )
    assert_eq(result.stringify(), "{\"id\":1}")
  })
}

///|
async test "a non-object error is a malformed response" {
  with_fake_service([json_response("{\"ok\":false,\"error\":\"boom\"}")], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.list",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a string error must not succeed")
      Err(error) =>
        assert_true(
          error.message().contains("without a valid command response"),
        )
    }
  })
}

///|
async test "a connection reset is not reported as a timeout" {
  // Read the request, then close without a response: the request reached the
  // service, but nothing timed out, so no mutation warning applies.
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0")) catch {
    _ => fail("cannot bind")
  }
  let port = server.addr.port()
  @async.with_task_group(async fn(group) {
    group.spawn_bg(async fn() {
      let accepted = server.accept() catch { _ => return }
      let (tcp, _) = accepted
      let _ = read_request_text(tcp)
      tcp.close()
    })
    let outcome = try {
      Ok(
        send_command_with(
          endpoint_for(port),
          "user",
          "task.update",
          @json.Json::object({}),
          2000,
          5000,
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a reset must not succeed")
      Err(error) => {
        let message = error.message()
        assert_true(message.contains("connection failed"))
        assert_false(message.contains("timed out"))
        assert_false(message.contains("a mutation may have been applied"))
      }
    }
    group.return_immediately(())
  })
}

///|
async test "a malformed object is invalid, not trailing data" {
  with_fake_service([json_response("{\"ok\":}x")], async fn(service) {
    let outcome = try {
      Ok(
        send_command(
          endpoint_for(service.port),
          "user",
          "task.list",
          @json.Json::object({}),
        ),
      )
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => fail("a malformed object must not succeed")
      Err(error) =>
        assert_true(
          error.message().contains("without a valid command response"),
        )
    }
  })
}
