///|
/// Client behavior the watcher's classification depends on: the wire error
/// carries OpenCode's `_tag` so a tagged 404 can be told from a broken route,
/// provenance text is rendered like main's, the message creation time is read,
/// and a pending permission keeps its resources. A small in-process HTTP
/// server stands in for OpenCode.
async fn with_observation_fixture(
  responses : Map[String, Reply],
  body : async (Client) -> Unit,
) -> Unit {
  with_fixture("", responses, (client, _, _) => body(client))
}

///|
/// Whether a session error establishes that the session is missing.
async fn session_error_kind(client : Client, id : String) -> String {
  try {
    let _ = client.session(id)
    "none"
  } catch {
    error => if is_session_not_found(error) { "not_found" } else { "error" }
  }
}

///|
async test "a tagged session 404 is NotFound but an untagged one is an error" {
  let responses : Map[String, Reply] = Map([])
  responses["GET /api/session/ses_tagged"] = Reply::status(
    404, "{\"_tag\":\"SessionNotFoundError\",\"message\":\"gone\"}",
  )
  responses["GET /api/session/ses_untagged"] = Reply::status(
    404, "{\"error\":\"NotFound\"}",
  )
  responses["GET /api/session/ses_other"] = Reply::status(
    404, "{\"_tag\":\"RouteNotFound\",\"message\":\"no route\"}",
  )
  with_observation_fixture(responses, async fn(client) {
    assert_eq(session_error_kind(client, "ses_tagged"), "not_found")
    // An untagged or differently-tagged 404 is not "this row is gone".
    assert_eq(session_error_kind(client, "ses_untagged"), "error")
    assert_eq(session_error_kind(client, "ses_other"), "error")
  })
}

///|
async test "a location 404 means empty only when tagged LocationNotFound" {
  let responses : Map[String, Reply] = Map([])
  responses["GET /api/form"] = Reply::status(
    404, "{\"_tag\":\"LocationNotFoundError\",\"message\":\"no such location\"}",
  )
  responses["GET /api/shell"] = Reply::status(404, "{\"error\":\"NotFound\"}")
  with_observation_fixture(responses, async fn(client) {
    // A directory OpenCode does not know has no pending items.
    assert_eq(client.location_forms("/tmp/unknown").length(), 0)
    // A broken route must fail rather than look quiet.
    try client.running_shells("/tmp/unknown") catch {
      Status(code=404, tag="", ..) => ()
      error => raise error
    } noraise {
      _ => fail("an untagged 404 must fail")
    }
  })
}

///|
async test "the message creation time distinguishes queued from delivered" {
  let responses : Map[String, Reply] = Map([])
  responses["GET /api/session/ses_a/message/msg_delivered"] = Reply::status(
    200, "{\"data\":{\"id\":\"msg_delivered\",\"type\":\"user\",\"time\":{\"created\":1700000000123}}}",
  )
  responses["GET /api/session/ses_a/message/msg_queued"] = Reply::status(
    404, "{\"_tag\":\"MessageNotFoundError\",\"message\":\"not delivered\"}",
  )
  with_observation_fixture(responses, async fn(client) {
    assert_eq(
      client.message_created_at("ses_a", "msg_delivered"),
      1700000000123L,
    )
    // Still queued: OpenCode answers a tagged MessageNotFound.
    try client.message_created_at("ses_a", "msg_queued") catch {
      error => assert_true(is_message_not_found(error))
    } noraise {
      _ => fail("a queued message must not have a delivery time")
    }
  })
}

///|
async test "a pending permission keeps its action and resources" {
  let responses : Map[String, Reply] = Map([])
  responses["GET /api/permission/request"] = Reply::status(
    200,
    "{\"location\":{\"directory\":\"/tmp/wt\"},\"data\":[" +
    "{\"id\":\"per_1\",\"sessionID\":\"ses_child\",\"action\":\"bash\",\"resources\":[\"rm\",\"-rf\",\"build\"]}" +
    "]}",
  )
  with_observation_fixture(responses, async fn(client) {
    let items = client.location_permissions("/tmp/wt")
    assert_eq(items.length(), 1)
    assert_eq(items[0].action, "bash")
    assert_eq(items[0].resources, ["rm", "-rf", "build"])
  })
}

///|
async test "a form with a non-session owner is skipped" {
  let responses : Map[String, Reply] = Map([])
  responses["GET /api/form"] = Reply::status(
    200,
    "{\"location\":{\"directory\":\"/tmp/wt\"},\"data\":[" +
    "{\"id\":\"frm_1\",\"sessionID\":\"global\",\"title\":\"MCP\"}," +
    "{\"id\":\"frm_2\",\"sessionID\":\"ses_1\",\"title\":\"Which database?\"}" +
    "]}",
  )
  with_observation_fixture(responses, async fn(client) {
    let items = client.location_forms("/tmp/wt")
    assert_eq(items.length(), 1)
    assert_eq(items[0].title, "Which database?")
  })
}

///|
/// The rendered text of a non-2xx answer, matching main's
/// `opencode: <METHOD> <path>: HTTP <code> <tag>: <message>`.
test "a failed exchange renders the tag and message" {
  assert_eq(
    error_message(
      Status(
        verb="POST",
        path="/api/worktree",
        code=400,
        tag="InvalidRequestError",
        detail="name required",
      ),
    ),
    "opencode: POST /api/worktree: HTTP 400 InvalidRequestError: name required",
  )
  assert_eq(
    error_message(
      Status(verb="GET", path="/api/info", code=503, tag="", detail=""),
    ),
    "opencode: GET /api/info: HTTP 503",
  )
}

///|
test "the error tag is read from an object and truncated" {
  let tagged = decode_status_body(
    "{\"_tag\":\"SessionNotFoundError\",\"message\":\"gone\"}",
  )
  assert_eq(tagged, ("SessionNotFoundError", "gone"))
  // A non-object body names nothing.
  assert_eq(decode_status_body("\"not an object\""), ("", ""))
}
