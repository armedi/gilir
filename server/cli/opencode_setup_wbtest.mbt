/// Startup wiring: env overrides, invalid-URL failure, and the warning line.

///|
test "overrides distinguish an unset variable from an empty one" {
  let env : Map[String, String] = Map([])
  let overrides = opencode_overrides(fn(name) { env.get(name) })
  assert_eq(overrides.url, None)
  assert_eq(overrides.password, None)
  let env : Map[String, String] = Map([
    ("GILIR_OPENCODE_URL", ""),
    ("OPENCODE_PASSWORD", ""),
  ])
  let overrides = opencode_overrides(fn(name) { env.get(name) })
  assert_eq(overrides.url, Some(""))
  assert_eq(overrides.password, Some(""))
}

///|
test "the endpoint text never contains the password" {
  let overrides : @opencode.Overrides = {
    url: None,
    password: Some("secret"),
  }
  assert_eq(
    opencode_endpoint(overrides),
    "auto-discovered from the managed opencode service",
  )
  let explicit : @opencode.Overrides = {
    url: Some("http://127.0.0.1:4096"),
    password: Some("secret"),
  }
  let text = opencode_endpoint(explicit)
  assert_eq(text, "http://127.0.0.1:4096")
  assert_false(text.contains("secret"))
}

///|
async test "an invalid explicit URL fails startup" {
  let cases : Array[(String, String)] = [
    ("http://example.com:4096", "GILIR_OPENCODE_URL: opencode: server host \"example.com\" is not loopback"),
    ("http://127.0.0.1/api", "GILIR_OPENCODE_URL: opencode: server URL must not contain a path, query or fragment"),
    ("ftp://127.0.0.1", "GILIR_OPENCODE_URL: opencode: server URL scheme must be http or https, got \"ftp\""),
    ("foo", "GILIR_OPENCODE_URL: opencode: server URL scheme must be http or https, got \"\""),
    ("", "GILIR_OPENCODE_URL: opencode: server URL scheme must be http or https, got \"\""),
  ]
  for entry in cases {
    let (url, want) = entry
    let discovery : @opencode.Discovery = {
      url: () => "http://127.0.0.1:1",
      password: () => "pw",
    }
    let message = (() => {
      let _ = connect_opencode({ url: Some(url), password: None }, discovery)
      ""
    })() catch {
      e => e.message()
    }
    assert_eq(message, want)
  }
}

///|
async test "a stopped service warns and still starts" {
  let discovery : @opencode.Discovery = {
    url: () => raise @opencode.ServiceStopped,
    password: () => "pw",
  }
  let startup = connect_opencode({ url: None, password: None }, discovery) catch {
    _ => fail("startup must not fail on discovery")
  }
  assert_eq(
    startup.warning,
    Some("gilir: warning: OpenCode is not running: start it with \"opencode service start\""),
  )
  // The connector is returned even when discovery failed, so the watcher can
  // retry once the service starts.
  ignore(startup.connector)
}

///|
async test "a password echoed in the warning is redacted" {
  // The URL read fails while quoting the explicit password, which the
  // connector knows and must scrub.
  let discovery : @opencode.Discovery = {
    url: () => raise @opencode.Failure("opencode: probing with sekret failed"),
    password: () => "ignored",
  }
  let startup = connect_opencode(
    { url: None, password: Some("sekret") },
    discovery,
  ) catch {
    _ => fail("startup must not fail on discovery")
  }
  match startup.warning {
    Some(line) => {
      assert_true(line.contains("[redacted]"))
      assert_false(line.contains("sekret"))
    }
    None => fail("expected a warning")
  }
}
