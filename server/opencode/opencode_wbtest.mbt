///|
async test "V2 object responses are wrapped in data" {
  with_fixture(
    "",
    replies([
      ("GET /api/info", "{\"pid\":4242}"),
      ("GET /api/session/ses_1", session_json("ses_1", "", "")),
    ]),
    async fn(client, _, _) {
      assert_eq(client.server_pid(), 4242L)
      assert_eq(client.session("ses_1").id, "ses_1")
    },
  )
}

///|
async test "active sessions are a map of id to state" {
  let routes = replies([
    (
      "GET /api/session/active", "{\"data\":{\"ses_b\":{\"type\":\"running\"},\"ses_a\":{\"type\":\"running\"}}}",
    ),
  ])
  with_fixture("", routes, async fn(client, _, _) {
    assert_eq(client.active_sessions(), ["ses_a", "ses_b"])
    routes["GET /api/session/active"] = Reply::ok(
      "{\"data\":[{\"id\":\"ses_a\"}]}",
    )
    try client.active_sessions() catch {
      Failure(message) => assert_true(message.contains("missing data"))
      error => raise error
    } noraise {
      _ => fail("an array is not an active-session map")
    }
  })
}

///|
async test "prompt request and response carry the caller-chosen ids" {
  let routes = replies([
    (
      "POST /api/session/ses_gilir_att-1/prompt", "{\"data\":{\"id\":\"msg_gilir_att-1\",\"sessionID\":\"ses_gilir_att-1\",\"type\":\"user\"}}",
    ),
  ])
  with_fixture("", routes, async fn(client, seen, _) {
    client.prompt("ses_gilir_att-1", "msg_gilir_att-1", "brief")
    let request = @json.parse(seen[0].body)
    assert_eq(optional_string(request, "id"), Some("msg_gilir_att-1"))
    assert_eq(optional_string(request, "text"), Some("brief"))
  })
}

///|
async test "location responses must resolve the exact directory" {
  let routes = replies([
    (
      "GET /api/location", "{\"directory\":\"/tmp/repo\",\"project\":{\"id\":\"prj_1\"}}",
    ),
  ])
  with_fixture("", routes, async fn(client, _, _) {
    assert_eq(client.project_id("/tmp//repo"), "prj_1")
    try client.project_id("/tmp/other") catch {
      Failure(message) =>
        assert_true(
          message.contains("resolved \"/tmp/repo\", want \"/tmp/other\""),
        )
      error => raise error
    } noraise {
      _ => fail("the project belongs to a different directory")
    }
  })
}

///|
test "session links use the base64 origin and the session id" {
  let client = Client::new("http://127.0.0.1:44547", "")
  assert_eq(
    client.link("ses_abc"),
    "http://127.0.0.1:44547/server/aHR0cDovLzEyNy4wLjAuMTo0NDU0Nw/session/ses_abc",
  )
}

///|
test "base64 and percent encoding are exact" {
  assert_eq(base64_encode("a"), "YQ==")
  assert_eq(base64_encode("ab"), "YWI=")
  assert_eq(base64_encode("abc"), "YWJj")
  assert_eq(query_escape("/tmp/x y"), "%2Ftmp%2Fx+y")
  assert_eq(escape_segment("/tmp/ses_1"), "%2Ftmp%2Fses_1")
  assert_eq(escape_segment("ses 1"), "ses%201")
}

///|
test "UTF-8 lengths and encodings count bytes, not code units" {
  assert_eq(@utf8.encode("café").length(), 5)
  assert_eq(@utf8.encode("details: café").length(), 14)
  assert_eq(@utf8.encode("日本").length(), 6)
  assert_eq(@utf8.encode("😀").length(), 4)
  assert_eq(@utf8.encode("plain").length(), 5)
  assert_eq(query_escape("café"), "caf%C3%A9")
  assert_eq(escape_segment("/tmp/café"), "%2Ftmp%2Fcaf%C3%A9")
  assert_eq(base64_encode("é"), "w6k=")
}
