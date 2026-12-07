/// The watcher shell: fail-closed behavior, the server-URL identity check, the
/// 401 retry, and password redaction in the published error.

///|
/// A store with one project, repository and task in `status`, for tick tests.
async fn watcher_store(
  dir : String,
  status : @domain.TaskStatus,
) -> @store.Store {
  let repo_dir = dir + "/repo"
  let (code, output) = @process.collect_output_merged("git", [
    "init", "-q", repo_dir,
  ])
  assert_eq(code, 0, msg=output.text())
  let store = @store.Store::open(dir + "/store.sqlite")
  let project = store.create_project("user", "Watcher")
  let repo = store.add_repo("user", Some(project.id), repo_dir)
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "queued",
    body: "",
    status: Some(status),
    priority: None,
  })
  store
}

///|
/// A canned reply for the watcher fixture.
struct WatchReply {
  status : Int32
  body : String
}

///|
fn ok(body : String) -> WatchReply {
  { status: 200, body, }
}

///|
/// Run `body` with a minimal OpenCode fixture. `password` is the only accepted
/// Basic auth password when non-empty.
async fn with_watcher_fixture(
  password : String,
  routes : Map[String, WatchReply],
  body : async (String, Ref[Int32]) -> Unit,
) -> Unit {
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let port = server.addr.port()
  let base = "http://127.0.0.1:" + port.to_string()
  let active_reads : Ref[Int32] = Ref(0)
  @async.with_task_group(async fn(group) {
    group.spawn_bg(no_wait=true, async fn() {
      server.run_forever(async fn(request, _request_body, connection) {
        let mut path = request.path
        match path.find("?") {
          Some(index) => path = path[:index].to_owned()
          None => ()
        }
        // Any request carrying the known-good password is authorized.
        let auth = request.headers
          .get(@http.CaseInsensitiveString("authorization"))
          .unwrap_or("")
        let expected = "Basic " +
          @opencode.base64_encode("opencode:" + password)
        let reply = if auth == expected {
          // Every authorized request is counted, so a test can prove the
          // refreshed password was actually used.
          active_reads.val = active_reads.val + 1
          match routes.get(path) {
            Some(reply) => reply
            None => { status: 404, body: "{\"_tag\":\"RouteNotFound\"}", }
          }
        } else {
          {
            status: 401,
            body: "{\"_tag\":\"UnauthorizedError\",\"message\":\"bad\"}",
          }
        }
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        headers[@http.CaseInsensitiveString("content-type")] = "application/json"
        connection.send_response(reply.status, "X", extra_headers=headers)
        connection..write(reply.body).end_response() catch {
          _ => ()
        }
      }) catch {
        _ => ()
      }
    })
    body(base, active_reads)
    server.close()
  })
}

///|
/// A connector over explicit discovery closures, counting password reads.
fn watch_connector(
  base : Ref[String],
  password : Ref[String],
  password_reads : Ref[Int32],
) -> @opencode.Connector raise Error {
  let discovery : @opencode.Discovery = {
    url: () => base.val,
    password: () => {
      password_reads.val = password_reads.val + 1
      password.val
    },
  }
  @opencode.Connector::new(Some(discovery), { url: None, password: None, })
}

///|
async test "a tick against an unreadable OpenCode fails closed" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-closed-")
  let cleanup = () => @fs.rmdir(dir, recursive=true) catch { _ => () }
  defer cleanup()
  let store = watcher_store(dir, @domain.Todo(@domain.Queued)) catch {
    _ => fail("store")
  }
  defer store.close()
  // Port 1 is not listening; a fixed endpoint means no re-discovery.
  let connector = @opencode.Connector::new(None, {
    url: Some("http://127.0.0.1:1"),
    password: Some("pw"),
  }) catch {
    _ => fail("connector")
  }
  let status = Watcher::new().tick_once(store, connector)
  assert_eq(status.occupied, None)
  assert_eq(
    status.error,
    "OpenCode is not reachable: the service may not be running",
  )
  // No task was reserved: the tick failed before any write.
  assert_eq(store.list_open_attempts().length(), 0)
}

///|
async test "a 401 refreshes the password and retries the tick at once" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-401-")
  let cleanup = () => @fs.rmdir(dir, recursive=true) catch { _ => () }
  defer cleanup()
  let store = watcher_store(dir, @domain.Todo(@domain.Queued)) catch {
    _ => fail("store")
  }
  defer store.close()
  let _ = store.update_queue_settings("user", Some(true), None)
  let base = Ref("http://127.0.0.1:1")
  let password = Ref("old")
  let reads : Ref[Int32] = Ref(0)
  with_watcher_fixture(
    "new",
    Map([
      ("/api/info", ok("{\"pid\":5}")),
      ("/api/session/active", ok("{\"data\":{}}")),
      ("/api/form", ok("{\"data\":[]}")),
      ("/api/permission/request", ok("{\"data\":[]}")),
      ("/api/shell", ok("{\"data\":[]}")),
    ]),
    async fn(fixture_url, active_reads) {
      base.val = fixture_url
      // First read returns the expired password, the refresh returns the new
      // one, so the immediate retry succeeds.
      let discovery : @opencode.Discovery = {
        url: () => base.val,
        password: () => {
          reads.val = reads.val + 1
          if reads.val > 1 {
            password.val = "new"
          }
          password.val
        },
      }
      let connector = @opencode.Connector::new(Some(discovery), {
        url: None,
        password: None,
      }) catch {
        _ => fail("connector")
      }
      let status = Watcher::new().tick_once(store, connector)
      assert_eq(status.error, "")
      // One discovery at the first resolve and one refresh after the 401.
      assert_eq(reads.val, 2)
      // The retry was authorized: it read `/api/info` and the active tree with
      // the refreshed password. The first attempt was rejected at `/api/info`,
      // so these are the retry's own requests.
      assert_true(active_reads.val >= 2)
    },
  )
}

///|
async test "a repeated 401 publishes the auth error and stops discovering" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-401b-")
  let cleanup = () => @fs.rmdir(dir, recursive=true) catch { _ => () }
  defer cleanup()
  let store = watcher_store(dir, @domain.Todo(@domain.Queued)) catch {
    _ => fail("store")
  }
  defer store.close()
  let base = Ref("http://127.0.0.1:1")
  let password = Ref("wrong")
  let reads : Ref[Int32] = Ref(0)
  with_watcher_fixture("right", Map([("/api/info", ok("{\"pid\":5}"))]), async fn(
    fixture_url,
    _authorized,
  ) {
    base.val = fixture_url
    let connector = watch_connector(base, password, reads)
    let watcher = Watcher::new()
    let status = watcher.tick_once(store, connector)
    assert_eq(
      status.error,
      "cannot authenticate to OpenCode: check OPENCODE_PASSWORD or the managed service password",
    )
    assert_eq(status.occupied, None)
    // First resolve plus the one immediate refresh, and no third read in the
    // same tick.
    assert_eq(reads.val, 2)
    // A second tick backs off rather than reading the CLI again.
    let again = watcher.tick_once(store, connector)
    assert_eq(again.error, status.error)
    assert_eq(reads.val, 2)
  })
}

///|
async test "an attempt that belongs to another server fails the tick" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-url-")
  let cleanup = () => @fs.rmdir(dir, recursive=true) catch { _ => () }
  defer cleanup()
  let store = watcher_store(dir, @domain.Todo(@domain.Queued)) catch {
    _ => fail("store")
  }
  defer store.close()
  // Reserve the task against a different origin.
  let task_id = store.list_tasks({
      project_id: None,
      repo_id: None,
      status: None,
      priority: None,
    })[0].id
  let attempt = store.reserve("http://127.0.0.1:9", 1L) catch { _ => None }
  let attempt = match attempt {
    Some(found) => found
    None => fail("reservation")
  }
  with_watcher_fixture(
    "pw",
    Map([
      ("/api/info", ok("{\"pid\":5}")),
      ("/api/session/active", ok("{\"data\":{}}")),
      ("/api/form", ok("{\"data\":[]}")),
      ("/api/permission/request", ok("{\"data\":[]}")),
      ("/api/shell", ok("{\"data\":[]}")),
    ]),
    async fn(fixture_url, _authorized) {
      let base = Ref(fixture_url)
      let password = Ref("pw")
      let reads : Ref[Int32] = Ref(0)
      let connector = watch_connector(base, password, reads)
      let status = Watcher::new().tick_once(store, connector)
      assert_eq(status.occupied, None)
      let expected = "watcher: attempt " +
        attempt.id +
        " for task " +
        task_id.to_string() +
        " belongs to OpenCode server http://127.0.0.1:9, not " +
        fixture_url
      assert_eq(status.error, expected)
      // The attempt is still open; the tick refused to steer it.
      assert_eq(store.list_open_attempts().length(), 1)
    },
  )
}

///|
async test "a historical URL spelling still names the same OpenCode server" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-canonical-url-")
  defer @fs.rmdir(dir, recursive=true)
  let store = watcher_store(dir, @domain.Todo(@domain.Queued))
  defer store.close()
  with_watcher_fixture(
    "pw",
    Map([
      ("/api/info", ok("{\"pid\":5}")),
      ("/api/session/active", ok("{\"data\":{}}")),
    ]),
    async fn(fixture_url, _) {
      let historical = "HTTP" + fixture_url[4:].to_owned() + "/"
      let attempt = store.reserve(historical, 5L).unwrap()
      let _ = store.update_queue_settings("user", Some(true), None)
      let connector = @opencode.Connector::new(None, {
        url: Some(fixture_url),
        password: Some("pw"),
      })
      let status = Watcher::new().tick_once(store, connector)
      assert_eq(status.error, "")
      assert_eq(status.occupied, Some(0))
      assert_eq(store.list_open_attempts()[0].id, attempt.id)
    },
  )
}

///|
async test "a stopped service publishes the actionable text" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-stopped-")
  let cleanup = () => @fs.rmdir(dir, recursive=true) catch { _ => () }
  defer cleanup()
  let store = watcher_store(dir, @domain.Todo(@domain.Queued)) catch {
    _ => fail("store")
  }
  defer store.close()
  let discovery : @opencode.Discovery = {
    url: () => raise @opencode.ServiceStopped,
    password: () => "pw",
  }
  let connector = @opencode.Connector::new(Some(discovery), {
    url: None,
    password: None,
  }) catch {
    _ => fail("connector")
  }
  let status = Watcher::new().tick_once(store, connector)
  assert_eq(status.occupied, None)
  assert_eq(
    status.error,
    "OpenCode is not running: start it with \"opencode service start\"",
  )
  assert_eq(store.list_open_attempts().length(), 0)
}

///|
async test "a password echoed by the server is redacted from the error" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-redact-")
  let cleanup = () => @fs.rmdir(dir, recursive=true) catch { _ => () }
  defer cleanup()
  let store = watcher_store(dir, @domain.Todo(@domain.Queued)) catch {
    _ => fail("store")
  }
  defer store.close()
  // The server quotes the password back in its error message.
  with_watcher_fixture(
    "sekret",
    Map([
      (
        "/api/info",
        {
          status: 500,
          body: "{\"_tag\":\"Boom\",\"message\":\"the token sekret is invalid\"}",
        },
      ),
    ]),
    async fn(fixture_url, _authorized) {
      let connector = @opencode.Connector::new(None, {
        url: Some(fixture_url),
        password: Some("sekret"),
      }) catch {
        _ => fail("connector")
      }
      let status = Watcher::new().tick_once(store, connector)
      assert_true(status.error.contains("[redacted]"))
      assert_false(status.error.contains("sekret"))
    },
  )
}
