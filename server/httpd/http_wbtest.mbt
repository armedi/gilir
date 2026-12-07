///|
test "listener authorities include loopback and the configured listen address" {
  let loopback = allowed_authorities("127.0.0.1", 44547, [])
  assert_true(loopback.contains("localhost:44547"))
  assert_true(loopback.contains("[::1]:44547"))
  assert_false(loopback.contains("unlisted.example:44547"))
  let lan = allowed_authorities("192.0.2.2", 80, ["Gilir.lan"])
  assert_true(lan.contains("192.0.2.2"))
  assert_true(lan.contains("gilir.lan"))
}

///|
test "IPv6 authorities match in any spelling" {
  inspect(normalize_authority("[0:0:0:0:0:0:0:1]:44547"), content="[::1]:44547")
  inspect(
    normalize_authority("[2001:DB8:0:0:0:0:0:1]"),
    content="[2001:db8::1]",
  )
  inspect(
    normalize_authority("[::ffff:127.0.0.1]:80"),
    content="[::ffff:7f00:1]:80",
  )
  inspect(normalize_authority("Gilir.LAN:80"), content="gilir.lan:80")
  inspect(normalize_authority("[not-an-ip]:80"), content="[not-an-ip]:80")
  // A listener configured with an expanded address accepts the URL authority a
  // browser sends for it, and the port check still applies.
  let expanded = allowed_authorities("[2001:db8:0:0:0:0:0:1]", 44547, [
    "[0:0:0:0:0:0:0:2]:8080",
  ])
  assert_true(expanded.contains(normalize_authority("[2001:db8::1]:44547")))
  assert_false(expanded.contains(normalize_authority("[2001:db8::1]:44548")))
  assert_true(expanded.contains(normalize_authority("[::2]:8080")))
  // An expanded wildcard bind is not itself an allowed authority.
  let wildcard = allowed_authorities("[0:0:0:0:0:0:0:0]", 44547, [])
  assert_false(wildcard.contains("[::]:44547"))
}

///|
test "forwarded HTTPS is trusted only from loopback" {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("host")] = "gilir.example.ts.net"
  headers[@http.CaseInsensitiveString("origin")] = "https://gilir.example.ts.net"
  headers[@http.CaseInsensitiveString("x-forwarded-proto")] = "https"
  let req : @http.Request = { meth: Post, path: "/api/v1/rpc", headers, }
  assert_true(valid_origin(req, @socket.Addr::parse("127.0.0.1:1234")))
  assert_true(valid_origin(req, @socket.Addr::parse("[::1]:1234")))
  assert_true(valid_origin(req, @socket.Addr::parse("[::ffff:127.0.0.1]:1234")))
  assert_false(valid_origin(req, @socket.Addr::parse("192.0.2.1:1234")))
  headers[@http.CaseInsensitiveString("x-forwarded-proto")] = "https,https"
  assert_false(valid_origin(req, @socket.Addr::parse("127.0.0.1:1234")))
}

///|
/// The static policy allows the vendored fonts and a WOFF2 body gets the right
/// content type, so the browser fetches and applies them.
test "static responses allow same-origin fonts" {
  let headers = security_headers(true)
  match headers.get("content-security-policy") {
    Some(policy) => assert_true(policy.contains("font-src 'self'"))
    None => fail("static responses must carry a CSP")
  }
  assert_eq(
    content_type_for("/assets/instrument-sans-latin-wght-normal.woff2"),
    "font/woff2",
  )
}
