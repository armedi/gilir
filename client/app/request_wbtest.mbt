///|
/// Request-layer scenarios from main's `api.js`: a timeout and a network
/// failure are distinct, HTTP status codes survive, and a non-JSON body or a
/// bare-string `error` is handled like main.
test "a timeout is reported as its own error" {
  assert_eq(
    classify_reply("timeout", 0, ""),
    Err({
      code: "timeout",
      message: "The Gilir API did not respond in time.",
      status: 0,
    }),
  )
}

///|
test "a transport failure is a network error" {
  let expected : Result[@json.Json, RpcError] = Err({
    code: "network_error",
    message: "Cannot reach the Gilir API.",
    status: 0,
  })
  assert_eq(classify_reply("network", 0, ""), expected)
  assert_eq(classify_reply("bogus", 200, "{}"), expected)
}

///|
test "a successful reply yields its result" {
  let ok = classify_reply(
    "response",
    200,
    "{\"id\":\"web\",\"ok\":true,\"result\":[1]}",
  )
  assert_eq(ok, Ok(@json.Json::array([@json.Json::number(1.0)])))
  // A reply with no result falls back to the empty success object.
  let empty = classify_reply("response", 200, "{\"ok\":true}")
  assert_eq(empty, Ok(@json.Json::object({ "ok": @json.Json::boolean(true) })))
}

///|
test "a server error keeps its code, message and status" {
  assert_eq(
    classify_reply(
      "response",
      404,
      "{\"ok\":false,\"error\":{\"code\":\"not_found\",\"message\":\"task GILIR-9 not found\"}}",
    ),
    Err({ code: "not_found", message: "task GILIR-9 not found", status: 404 }),
  )
  assert_eq(
    classify_reply(
      "response",
      400,
      "{\"ok\":false,\"error\":{\"code\":\"invalid\",\"message\":\"bad id\"}}",
    ),
    Err({ code: "invalid", message: "bad id", status: 400 }),
  )
}

///|
test "an unreadable body is classified by status" {
  assert_eq(
    classify_reply("response", 502, "<html>Bad gateway</html>"),
    Err({ code: "http_502", message: "Request failed (502).", status: 502 }),
  )
  assert_eq(
    classify_reply("response", 200, "not json"),
    Err({
      code: "invalid_response",
      message: "The Gilir API returned an unreadable response.",
      status: 200,
    }),
  )
  // A valid but non-object body is equally unreadable.
  assert_eq(
    classify_reply("response", 200, "[1,2]"),
    Err({
      code: "invalid_response",
      message: "The Gilir API returned an unreadable response.",
      status: 200,
    }),
  )
}

///|
test "a bare-string error is accepted like main" {
  assert_eq(
    classify_reply("response", 500, "{\"ok\":false,\"error\":\"database is locked\"}"),
    Err({ code: "http_500", message: "database is locked", status: 500 }),
  )
  // A bare JSON string is not the envelope either.
  assert_eq(
    classify_reply("response", 500, "\"oops\""),
    Err({ code: "http_500", message: "Request failed (500).", status: 500 }),
  )
}

///|
test "blank or missing error fields fall back to the status" {
  assert_eq(
    classify_reply(
      "response",
      409,
      "{\"ok\":false,\"error\":{\"code\":\"\",\"message\":\" \"}}",
    ),
    Err({ code: "http_409", message: "Request failed (409).", status: 409 }),
  )
  assert_eq(
    classify_reply("response", 200, "{\"ok\":false}"),
    Err({ code: "http_200", message: "Request failed (200).", status: 200 }),
  )
}

///|
test "an empty message falls back to Something went wrong." {
  assert_eq(error_text(""), "Something went wrong.")
  assert_eq(error_text("  "), "Something went wrong.")
  assert_eq(error_text("boom"), "boom")
}

///|
test "the dashboard speaks as the user actor" {
  let request = rpc_request("task.list", @json.Json::object({}))
  guard request is @json.Json::Object(fields) else { fail("not an object") }
  assert_eq(fields.get("actor"), Some(@json.Json::string("user")))
  assert_eq(fields.get("command"), Some(@json.Json::string("task.list")))
  assert_eq(DASHBOARD_ACTOR, "user")
}
