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
/// The error a command raised, or `None` when it returned a result.
async fn execute_error(
  app : App,
  command : @protocol.Command,
) -> @protocol.AppError? {
  let _ = app.execute("alice", command) catch {
    error => return Some(error)
  }
  None
}

///|
/// The command layer rejects a blank project name and repository path with its
/// own short wording before the store's longer messages are reached.
async test "project and repo commands reject blank names and paths" {
  let store = @store.Store::open(":memory:")
  defer store.close()
  let app = App::new(store)
  let blank_name = execute_error(app, @protocol.ProjectCreate(name="   "))
  assert_true(blank_name is Some(@protocol.Invalid("name is required")))
  let blank_rename = execute_error(
    app,
    @protocol.ProjectRename(id=1L, name="  "),
  )
  assert_true(blank_rename is Some(@protocol.Invalid("name is required")))
  let blank_path = execute_error(
    app,
    @protocol.RepoAdd(path="  ", project_id=None),
  )
  assert_true(blank_path is Some(@protocol.Invalid("path is required")))
  // A real project name reaches the store unchanged.
  let created = app.execute("alice", @protocol.ProjectCreate(name="Core"))
  assert_true(created is @protocol.Project(_))
}

///|
/// Before the watcher's first tick the service status must not claim a known,
/// healthy count: it reports "not yet polled", exactly as main does, so the
/// dashboard shows the unknown state rather than a false zero.
async test "service status reports not yet polled before the first tick" {
  let store = @store.Store::open(":memory:")
  defer store.close()
  let app = App::new(store)
  match app.execute("user", @protocol.ServiceStatus) {
    @protocol.Status(status) => {
      assert_eq(status.occupied, None)
      assert_eq(status.watcher_error, "not yet polled")
    }
    _ => fail("ServiceStatus returned the wrong result")
  }
  // A tick that knows the count publishes it with no error.
  app.set_runtime(Some(1), "")
  match app.execute("user", @protocol.ServiceStatus) {
    @protocol.Status(status) => {
      assert_eq(status.occupied, Some(1))
      assert_eq(status.watcher_error, "")
    }
    _ => fail("ServiceStatus returned the wrong result")
  }
}
