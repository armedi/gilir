///|
/// Codec tests for the OpenCode V2 wire shapes.
///
/// These pin the exact envelopes the reference V2 client used, because a
/// plausible-looking but wrong shape (a string pid, an array of active
/// sessions, a flat create response) silently makes every watcher tick fail
/// closed. The HTTP round trip itself is covered by `scripts/e2e-opencode.sh`,
/// which runs against a mock server.
test "V2 object responses are wrapped in data" {
  let info = @json.parse("{\"pid\":4242}") catch { _ => fail("bad json") }
  assert_eq(json_int(info, "pid"), Some(4242L))
  let wrapped = @json.parse("{\"data\":{\"id\":\"ses_1\"}}") catch {
    _ => fail("bad json")
  }
  assert_eq(json_string(data_of(wrapped), "id"), Some("ses_1"))
}

///|
test "active sessions are a map of id to state" {
  let value = @json.parse(
    "{\"data\":{\"ses_a\":{\"type\":\"running\"},\"ses_b\":{\"type\":\"running\"}}}",
  ) catch {
    _ => fail("bad json")
  }
  let ids : Array[String] = []
  match field(value, "data") {
    Some(@json.Json::Object(entries)) =>
      for entry in entries {
        if json_string(entry.1, "type") == Some("running") {
          ids.push(entry.0)
        }
      }
    _ => fail("active sessions must be an object")
  }
  ids.sort()
  assert_eq(ids.length(), 2)
  assert_eq(ids[0], "ses_a")
  // An array shape, which is what a naive client might assume, is not V2.
  let wrong = @json.parse("{\"data\":[{\"id\":\"ses_a\"}]}") catch {
    _ => fail("bad json")
  }
  // `Wrong` parses fine as JSON, but its `data` is an array, which the V2
  // client rejects when it expects an object.
  match field(wrong, "data") {
    Some(@json.Json::Array(_)) => ()
    _ => fail("test fixture should be an array")
  }
}

///|
test "prompt request and response carry the caller-chosen ids" {
  let request = @json.Json::object({
    "id": @json.Json::string("msg_gilir_att-1"),
    "text": @json.Json::string("brief"),
  })
  assert_eq(json_string(request, "id"), Some("msg_gilir_att-1"))
  let response = @json.parse(
    "{\"data\":{\"id\":\"msg_gilir_att-1\",\"sessionID\":\"ses_gilir_att-1\",\"type\":\"user\"}}",
  ) catch {
    _ => fail("bad json")
  }
  let data = data_of(response)
  assert_eq(json_string(data, "id"), Some("msg_gilir_att-1"))
  assert_eq(json_string(data, "sessionID"), Some("ses_gilir_att-1"))
  assert_eq(json_string(data, "type"), Some("user"))
}

///|
test "location responses must resolve the exact directory" {
  let value = @json.parse(
    "{\"directory\":\"/tmp/repo\",\"project\":{\"id\":\"prj_1\"}}",
  ) catch {
    _ => fail("bad json")
  }
  assert_eq(json_string(value, "directory"), Some("/tmp/repo"))
  match field(value, "project") {
    Some(project) => assert_eq(json_string(project, "id"), Some("prj_1"))
    None => fail("project is required")
  }
}

///|
test "session links use the base64 origin and the session id" {
  let client = Client::new({ url: "http://127.0.0.1:44547", password: "", })
  let link = client.link("ses_abc")
  assert_true(link.has_prefix("http://127.0.0.1:44547/server/"))
  assert_true(link.has_suffix("/session/ses_abc"))
  // The origin component is standard padded base64, not raw.
  let expected = base64_encode("http://127.0.0.1:44547")
  assert_true(link.contains(expected))
}

///|
test "base64 and percent encoding are exact" {
  assert_eq(base64_encode("a"), "YQ==")
  assert_eq(base64_encode("ab"), "YWI=")
  assert_eq(base64_encode("abc"), "YWJj")
  assert_eq(encode_query("/tmp/x y"), "%2Ftmp%2Fx%20y")
  assert_eq(encode_path("/tmp/ses_1"), "/tmp/ses_1")
  assert_eq(encode_path("ses 1"), "ses%201")
}

///|
test "UTF-8 lengths and encodings count bytes, not code units" {
  // `String::length()` counts UTF-16 units; the HTTP layer needs bytes.
  assert_eq(utf8_length("café"), 5)
  assert_eq(utf8_length("details: café"), 14)
  assert_eq(utf8_length("日本"), 6)
  assert_eq(utf8_length("😀"), 4)
  assert_eq(utf8_length("plain"), 5)
  // Percent encoding escapes the UTF-8 bytes of é (0xC3 0xA9).
  assert_eq(encode_query("café"), "caf%C3%A9")
  assert_eq(encode_path("/tmp/café"), "/tmp/caf%C3%A9")
  // Base64 is over bytes: "é" is two bytes, so one padded quantum.
  assert_eq(base64_encode("é"), "w6k=")
}
