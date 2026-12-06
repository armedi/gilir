///|
/// `GILIR_URL` validation: the accepted origins become
/// `<origin>/api/v1/rpc`, and each rejected value reports the same reason main
/// reports, never echoing the value itself.

///|
fn endpoint_or_error(value : String) -> String {
  let endpoint = command_endpoint(value) catch {
    (error : @protocol.AppError) => return error.message()
  }
  endpoint.url
}

///|
test "the default endpoint is loopback 44547" {
  inspect(endpoint_or_error(""), content="http://127.0.0.1:44547/api/v1/rpc")
}

///|
test "http and https origins are accepted with or without a slash" {
  let cases : Array[(String, String)] = [
    (
      "http://127.0.0.1:9000",
      "http://127.0.0.1:9000/api/v1/rpc",
    ),
    (
      "http://127.0.0.1:9000/",
      "http://127.0.0.1:9000/api/v1/rpc",
    ),
    (
      "https://gilir.example.test",
      "https://gilir.example.test/api/v1/rpc",
    ),
    ("http://[::1]:44547", "http://[::1]:44547/api/v1/rpc"),
    ("http://localhost:8080", "http://localhost:8080/api/v1/rpc"),
  ]
  for (value, want) in cases {
    // A trailing slash must not become `//api/v1/rpc`.
    inspect(endpoint_or_error(value), content=want)
  }
}

///|
test "the trailing slash case is the reported regression" {
  let endpoint = try {
    command_endpoint("http://127.0.0.1:44547/")
  } catch {
    _ => fail("a trailing slash must be accepted")
  }
  inspect(endpoint.origin, content="http://127.0.0.1:44547")
  assert_false(endpoint.url.contains("//api"))
}

///|
test "malformed GILIR_URL values report a specific reason" {
  let cases : Array[(String, String)] = [
    ("127.0.0.1:44547", "it is not a valid URL"),
    ("ftp://127.0.0.1:44547", "it must start with http:// or https://"),
    ("http://", "it must include a host"),
    ("http:///path", "it must include a host"),
    ("http://:44547", "it must include a host"),
    ("http://user:pass@127.0.0.1:44547", "it must not contain credentials"),
    ("http://127.0.0.1:44547/path", "it must not contain a path"),
    ("http://127.0.0.1:44547?x=1", "it must not contain a query"),
    ("http://127.0.0.1:44547#fragment", "it must not contain a fragment"),
    ("http://127.0.0.1:44547#", "it must not contain a fragment"),
    ("http://::1", "an IPv6 address must be enclosed in brackets"),
    ("http://[::1", "it is not a valid URL"),
    (
      "http://127.0.0.1:044547",
      "its port must be written without leading zeros",
    ),
    ("http://127.0.0.1:44547/ ", "it must not contain surrounding whitespace"),
    ("http://127.0.0.1:", "its port must not be empty"),
    ("http://127.0.0.1:0", "its port must be a number from 1 to 65535"),
    ("http://127.0.0.1:65536", "its port must be a number from 1 to 65535"),
    ("http://127.0.0.1:http", "it is not a valid URL"),
    ("http://127.0.0.1:+1", "it is not a valid URL"),
    ("http://127.0.0.1:-1", "it is not a valid URL"),
    (" http://127.0.0.1:44547", "it must not contain surrounding whitespace"),
    ("http://127.0.0.1:44547 ", "it must not contain surrounding whitespace"),
    ("http:", "it must include a host"),
    ("http:/", "it must include a host"),
    ("https://", "it must include a host"),
    (":44547", "it is not a valid URL"),
    ("http:127.0.0.1:44547", "it must be an http:// or https:// origin"),
    ("http://127.0.0.1:4294967296", "its port must be a number from 1 to 65535"),
    ("foo/bar:baz", "it must start with http:// or https://"),
  ]
  for (value, reason) in cases {
    let message = endpoint_or_error(value)
    if !message.has_prefix("invalid GILIR_URL: " + reason) {
      fail("\{value}: \{message}")
    }
    // A malformed value may carry credentials; the error must not repeat it.
    assert_false(message.contains("pass@"))
  }
}
