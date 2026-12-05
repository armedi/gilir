///|
test "listener authorities include loopback and the configured listen address" {
  let local = allowed_authorities("127.0.0.1", 44547, [])
  assert_true(local.contains("localhost:44547"))
  assert_true(local.contains("[::1]:44547"))
  assert_false(local.contains("unlisted.example:44547"))
  let lan = allowed_authorities("192.0.2.2", 80, ["Gilir.lan"])
  assert_true(lan.contains("192.0.2.2"))
  assert_true(lan.contains("gilir.lan"))
}

///|
test "forwarded HTTPS is trusted only from loopback" {
  let headers : Map[@http.CaseInsensitiveString, String] = Map::new()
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
