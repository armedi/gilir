///|
/// Client behavior the watcher's classification depends on: the wire error
/// carries OpenCode's `_tag` so a tagged 404 can be told from a broken route,
/// provenance text is rendered like main's, the message creation time is read,
/// and a pending permission keeps its resources. A small in-process HTTP
/// server stands in for OpenCode.
///|
/// One canned answer keyed by `"<METHOD> <path>"` without the query string.
struct StubResponse {
  code : Int32
  body : String
}

///|
/// Start a stub OpenCode server, run `body` against a client pointed at it, and
/// return once the server is closed.
async fn
with_stub(
  responses : Map[String, StubResponse],
  body : async (Client) -> Unit,
) -> Unit {
  // A bound ephemeral server's port is available before `run_forever`.
  let mut port : Int32 = 0
  let mut failure : String? = None
  @async.with_task_group(async fn(group) {
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    port = server.addr.port()
    group.spawn_bg(no_wait=true, async fn() {
      server.run_forever() <| ((request, _body, conn) => {
        let key = method_name(request.meth) + " " + request.path.split("?").to_array()[0].to_owned()
        let answer = match responses.get(key) {
          Some(value) => value
          None => { code: 404, body: "{\"_tag\":\"RouteNotFound\"}", }
        }
        conn.send_response(answer.code, "stub", extra_headers=Map([]))
        conn.write_string(answer.body)
      })
    })
    @async.sleep(150)
    let client = Client::new({
      url: "http://127.0.0.1:" + port.to_string(),
      password: "",
    })
    body(client) catch {
      error => failure = Some(error.to_string())
    }
    server.close()
  })
  match failure {
    Some(message) => fail(message)
    None => ()
  }
}

///|
fn stub(code : Int32, body : String) -> StubResponse {
  { code, body }
}

///|
/// The variant name of the `AppError` a session call raises.
async fn session_error_kind(client : Client, id : String) -> String {
  try {
    let _ = client.session(id)
    "none"
  } catch {
    @protocol.NotFound(_) => "not_found"
    @protocol.Invalid(_) => "invalid"
    @protocol.Conflict(_) => "conflict"
    @protocol.Internal(_) => "internal"
  }
}

///|
async test "a tagged session 404 is NotFound but an untagged one is an error" {
  let responses : Map[String, StubResponse] = Map([])
  responses["GET /api/session/ses_tagged"] = stub(
    404,
    "{\"_tag\":\"SessionNotFoundError\",\"message\":\"gone\"}",
  )
  responses["GET /api/session/ses_untagged"] = stub(404, "{\"error\":\"NotFound\"}")
  responses["GET /api/session/ses_other"] = stub(
    404,
    "{\"_tag\":\"RouteNotFound\",\"message\":\"no route\"}",
  )
  with_stub(responses, async fn(client) {
    assert_eq(session_error_kind(client, "ses_tagged"), "not_found")
    // An untagged or differently-tagged 404 is not "this row is gone".
    assert_eq(session_error_kind(client, "ses_untagged"), "internal")
    assert_eq(session_error_kind(client, "ses_other"), "internal")
  })
}

///|
async test "a location 404 means empty only when tagged LocationNotFound" {
  let responses : Map[String, StubResponse] = Map([])
  responses["GET /api/form"] = stub(
    404,
    "{\"_tag\":\"LocationNotFoundError\",\"message\":\"no such location\"}",
  )
  responses["GET /api/shell"] = stub(404, "{\"error\":\"NotFound\"}")
  with_stub(responses, async fn(client) {
    // A directory OpenCode does not know has no pending items.
    assert_eq(client.location_forms("/tmp/unknown").length(), 0)
    // A broken route must fail rather than look quiet.
    let kind = try {
      let _ = client.running_shells("/tmp/unknown")
      "none"
    } catch {
      @protocol.NotFound(_) => "not_found"
      @protocol.Invalid(_) => "invalid"
      @protocol.Conflict(_) => "conflict"
      @protocol.Internal(_) => "internal"
    }
    assert_eq(kind, "internal")
  })
}

///|
async test "the message creation time distinguishes queued from delivered" {
  let responses : Map[String, StubResponse] = Map([])
  responses["GET /api/session/ses_a/message/msg_delivered"] = stub(
    200,
    "{\"data\":{\"id\":\"msg_delivered\",\"type\":\"user\",\"time\":{\"created\":1700000000123}}}",
  )
  responses["GET /api/session/ses_a/message/msg_queued"] = stub(
    404,
    "{\"_tag\":\"MessageNotFoundError\",\"message\":\"not delivered\"}",
  )
  with_stub(responses, async fn(client) {
    assert_eq(
      client.message_created_at("ses_a", "msg_delivered"),
      Some(1700000000123L),
    )
    // Still queued: OpenCode answers a tagged MessageNotFound.
    assert_eq(client.message_created_at("ses_a", "msg_queued"), None)
  })
}

///|
async test "a pending permission keeps its action and resources" {
  let responses : Map[String, StubResponse] = Map([])
  responses["GET /api/permission/request"] = stub(
    200,
    "{\"location\":{\"directory\":\"/tmp/wt\"},\"data\":[" +
    "{\"id\":\"per_1\",\"sessionID\":\"ses_child\",\"action\":\"bash\",\"resources\":[\"rm\",\"-rf\",\"build\"]}" +
    "]}",
  )
  with_stub(responses, async fn(client) {
    let items = client.location_permissions("/tmp/wt")
    assert_eq(items.length(), 1)
    assert_eq(items[0].action, "bash")
    assert_eq(items[0].resources, ["rm", "-rf", "build"])
  })
}

///|
async test "a form with a non-session owner is skipped" {
  let responses : Map[String, StubResponse] = Map([])
  responses["GET /api/form"] = stub(
    200,
    "{\"location\":{\"directory\":\"/tmp/wt\"},\"data\":[" +
    "{\"id\":\"frm_1\",\"sessionID\":\"global\",\"title\":\"MCP\"}," +
    "{\"id\":\"frm_2\",\"sessionID\":\"ses_1\",\"title\":\"Which database?\"}" +
    "]}",
  )
  with_stub(responses, async fn(client) {
    let items = client.location_forms("/tmp/wt")
    assert_eq(items.length(), 1)
    assert_eq(items[0].title, "Which database?")
  })
}

///|
/// The rendered text of a non-2xx answer, matching main's
/// `opencode: <METHOD> <path>: HTTP <code> <tag>: <message>`.
test "a failed exchange renders the tag and message" {
  let response : HttpResponse = {
    code: 400,
    tag: "InvalidRequestError",
    message: "name required",
    body: @json.null,
  }
  assert_eq(
    describe_http(@http.RequestMethod::Post, "/api/worktree", response),
    "OpenCode POST /api/worktree: HTTP 400 InvalidRequestError: name required",
  )
  let bare : HttpResponse = {
    code: 503,
    tag: "",
    message: "",
    body: @json.null,
  }
  assert_eq(
    describe_http(@http.RequestMethod::Get, "/api/info", bare),
    "OpenCode GET /api/info: HTTP 503",
  )
}

///|
test "the error tag is read from an object and truncated" {
  let tagged = @json.parse(
    "{\"_tag\":\"SessionNotFoundError\",\"message\":\"gone\"}",
  ) catch {
    _ => fail("bad json")
  }
  assert_eq(error_tag(tagged).0, "SessionNotFoundError")
  assert_eq(error_tag(tagged).1, "gone")
  // A non-object body names nothing.
  let plain = @json.parse("\"not json\"") catch { _ => fail("bad json") }
  assert_eq(error_tag(plain), ("", ""))
}
