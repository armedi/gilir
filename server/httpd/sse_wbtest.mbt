///|
/// The SSE live-update stream: what it sends, when it wakes, resume and
/// shutdown. These drive a real server so they assert observable wire frames,
/// not internal state.
///
/// main has no streaming endpoint (its dashboard long-polls `web.changes`), so
/// there is no Go test to copy; the scenarios come from main's `changes.go` and
/// `App.jsx` change loop: a cursor resumes exactly after the last seen event, a
/// service change reaches an open stream without a poll, and a shutdown
/// releases open streams so `serve` exits fast.

///|
/// Read one SSE frame (a run of lines ending in a blank line) from a stream.
/// Returns `None` at EOF.
async fn read_frame(stream : &@io.Reader) -> String? {
  let lines : Array[String] = []
  for ;; {
    let line = stream.read_until("\n") catch { _ => return None }
    match line {
      None =>
        if lines.length() == 0 {
          return None
        } else {
          return Some(lines.join("\n"))
        }
      Some(text) =>
        if text == "" && lines.length() > 0 {
          return Some(lines.join("\n"))
        } else if text == "" {
          // Leading blank line between frames: keep reading.
          continue
        } else {
          lines.push(text)
        }
    }
  }
}

///|
/// Read frames until one satisfies `match`, within `attempts` frames. Keeps the
/// frames it read so a test can assert on the whole exchange.
async fn read_until(
  stream : &@io.Reader,
  wanted : (String) -> Bool,
  attempts : Int32,
) -> String? {
  for _ in 0..<attempts {
    match read_frame(stream) {
      Some(frame) => if wanted(frame) { return Some(frame) }
      None => return None
    }
  }
  None
}

///|
/// Start a server with a shared store and app, run `f` against its port. The
/// server runs as a task that `f` cancels before the group ends, so a failed
/// assertion propagates instead of being swallowed and nothing hangs.
async fn with_event_server(
  f : async (Int32, @store.Store, App) -> Unit,
) -> Unit {
  let dir = @fs.tmpdir(prefix="gilir-sse-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let app = App::new(store) catch { _ => fail("app") }
  let addr = @socket.Addr::parse("127.0.0.1:0") catch { _ => fail("addr") }
  let server = @http.Server::Server(addr, reuse_addr=true) catch {
    _ => fail("bind")
  }
  let port = server.addr.port()
  @async.with_task_group(async fn(group) {
    let serving = group.spawn(async fn() {
      server.run_forever((req, body, conn) => {
        handle(app, store, None, req, body, conn)
      }) catch {
        _ => ()
      }
    })
    f(port, store, app)
    serving.cancel()
  })
}

///|
/// An RPC call from the test, as the CLI would make it.
async fn rpc_call(
  port : Int32,
  command : String,
  args : @json.Json,
) -> Unit {
  let body = @json.Json::object({
    "command": @json.Json::string(command),
    "actor": @json.Json::string("test"),
    "args": args,
  }).stringify()
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  let (response, _) = @http.request(
    "http://127.0.0.1:\{port}/api/v1/rpc",
    Post,
    headers,
    @utf8.encode(body),
  ) catch {
    _ => fail("rpc " + command)
  }
  assert_eq(response.code, 200)
}

///|
/// The named `service` frame's data, decoded, or a failure.
fn service_frame_data(frame : String) -> @json.Json {
  let data = match frame.find("\ndata: ") {
    Some(at) => frame[at + 7:].to_owned()
    None => ""
  }
  @json.parse(data) catch { _ => @json.null }
}

///|
/// The live stream opens with the current service state, so a fresh dashboard
/// has the header without a poll and a reconnect sees the restart stamp.
async test "the stream opens with the service state" {
  with_event_server(async fn(port, _store, _app) {
    let (response, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
    ) catch {
      _ => fail("get stream")
    }
    assert_eq(response.code, 200)
    // The first frame is the retry hint; the second is the service state.
    let retry = read_frame(stream).unwrap()
    assert_true(retry.contains("retry:"))
    let service = read_until(stream, fn(frame) { frame.contains("event: service") }, 5).unwrap()
    let data = service_frame_data(service)
    match data {
      @json.Json::Object(fields) => {
        assert_eq(fields.get("paused"), Some(false))
        assert_eq(fields.get("max_concurrency"), Some(@json.Json::number(1.0)))
        // Before any watcher tick, health is unknown: main's "not yet polled".
        assert_eq(
          fields.get("watcher_error"),
          Some(@json.Json::string("not yet polled")),
        )
        assert_eq(fields.get("occupied"), Some(@json.Json::null()))
        // The start time lets a reconnect tell a restart from a reconnect.
        assert_true(fields.get("started_at") is Some(@json.Json::Number(_, ..)))
      }
      _ => fail("service data is an object")
    }
  })
}

///|
/// A CLI mutation reaches an open stream promptly, not at the next poll.
async test "a mutation reaches an open stream immediately" {
  with_event_server(async fn(port, _store, _app) {
    let (_, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
    ) catch {
      _ => fail("get stream")
    }
    // Drain the opening frames.
    let _ = read_until(stream, fn(frame) { frame.contains("event: service") }, 5)
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("alpha"),
    }))
    let event = read_until(stream, fn(frame) { frame.contains("project.created") }, 5).unwrap()
    assert_true(event.contains("\"type\":\"project.created\""))
    // A domain event frame carries an id so Last-Event-ID can resume it.
    assert_true(event.contains("id: 1"))
  })
}

///|
/// A pause or concurrency edit is a service change, so the header updates
/// without waiting for a watcher tick.
async test "a queue change reaches an open stream immediately" {
  with_event_server(async fn(port, _store, _app) {
    let (_, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
    ) catch {
      _ => fail("get stream")
    }
    let _ = read_until(stream, fn(frame) { frame.contains("event: service") }, 5)
    rpc_call(port, "service.update", @json.Json::object({
      "paused": @json.Json::boolean(true),
    }))
    let paused = read_until(
      stream,
      fn(frame) {
        frame.contains("event: service") && frame.contains("\"paused\":true")
      },
      10,
    )
    assert_true(paused is Some(_))
    // The cursor does not move for a service frame: it carries no id.
    let frame = paused.unwrap()
    assert_false(frame.contains("id: "))
  })
}

///|
/// Both channels of the feed: a stream started with `Last-Event-ID` replays only
/// what came after it. This is main's cursor resume, in the port's transport.
async test "Last-Event-ID resumes after the cursor" {
  with_event_server(async fn(port, store, _app) {
    // Two events before connecting; a resumed stream must see only the second.
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("first"),
    }))
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("second"),
    }))
    let latest = store.latest_activity_id()
    assert_eq(latest, 2L)
    let headers : Map[@http.CaseInsensitiveString, String] = Map([])
    headers[@http.CaseInsensitiveString("last-event-id")] = "1"
    let (_, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
      headers~,
    ) catch {
      _ => fail("get stream")
    }
    // The first domain event frame must be id 2. Matching a later frame would
    // let a wrong replay of event 1 slip through.
    let first = read_until(stream, fn(frame) { frame.contains("project.created") }, 5).unwrap()
    assert_true(first.contains("id: 2"))
    assert_true(first.contains("second"))
    assert_false(first.contains("\"id\":1,"))
  })
}

///|
/// A fresh stream starts at the live edge: it does not replay the whole event
/// history, matching main's `After == nil` live-edge poll.
async test "a fresh stream starts at the live edge" {
  with_event_server(async fn(port, _store, _app) {
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("before"),
    }))
    let (_, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
    ) catch {
      _ => fail("get stream")
    }
    let _ = read_until(stream, fn(frame) { frame.contains("event: service") }, 5)
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("after"),
    }))
    let event = read_until(stream, fn(frame) { frame.contains("project.created") }, 5).unwrap()
    assert_true(event.contains("after"))
    assert_false(event.contains("before"))
  })
}

///|
/// A malformed resume cursor is a 400, not a silent replay from zero, matching
/// main's strict `after` decoding.
async test "a malformed cursor is rejected" {
  with_event_server(async fn(port, _store, _app) {
    let headers : Map[@http.CaseInsensitiveString, String] = Map([])
    headers[@http.CaseInsensitiveString("last-event-id")] = "not-a-number"
    let (response, body) = @http.request(
      "http://127.0.0.1:\{port}/api/v1/events",
      Get,
      headers,
      b"",
    ) catch {
      _ => fail("request")
    }
    assert_eq(response.code, 400)
    let text = body.text() catch { _ => "" }
    assert_true(text.contains("Last-Event-ID"))
  })
}

///|
/// Shutdown releases an open stream. main's `StopPolling` closes its long-poll
/// wait so `serve` exits fast; here the stream is a task, and cancelling the
/// server task must stop it without waiting for a write timeout. A bounded wait
/// proves the shutdown does not hang on the open connection.
async test "cancelling the server releases an open stream" {
  let dir = @fs.tmpdir(prefix="gilir-sse-shutdown-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let app = App::new(store) catch { _ => fail("app") }
  let addr = @socket.Addr::parse("127.0.0.1:0") catch { _ => fail("addr") }
  let server = @http.Server::Server(addr, reuse_addr=true) catch {
    _ => fail("bind")
  }
  let port = server.addr.port()
  let stopped = @async.with_timeout_opt(3000, async fn() {
    @async.with_task_group(async fn(group) {
      let serving = group.spawn(async fn() {
        server.run_forever((req, body, conn) => {
          handle(app, store, None, req, body, conn)
        }) catch {
          _ => ()
        }
      })
      let (_, stream) = @http.get_stream(
        "http://127.0.0.1:\{port}/api/v1/events",
      ) catch {
        _ => fail("get stream")
      }
      // The stream is open and idle, waiting for a change. Cancelling the
      // server must end it; the group cannot return until it does.
      let _ = read_until(stream, fn(frame) { frame.contains("event: service") }, 5)
      serving.cancel()
    })
    true
  })
  assert_eq(stopped, Some(true))
}

///|
/// The `?last_event_id=` query form: a client that owns its reconnect policy
/// (backoff and hidden-tab pause) cannot use the browser's automatic resume, so
/// it passes the cursor explicitly.
async test "the query cursor resumes like the header" {
  with_event_server(async fn(port, store, _app) {
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("first"),
    }))
    let latest = store.latest_activity_id()
    let (_, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events?last_event_id=\{latest}",
    ) catch {
      _ => fail("get stream")
    }
    let _ = read_until(stream, fn(frame) { frame.contains("event: service") }, 5)
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("second"),
    }))
    let event = read_until(stream, fn(frame) { frame.contains("project.created") }, 5).unwrap()
    // The cursor was the latest id, so only the new event arrives.
    assert_true(event.contains("second"))
    assert_eq(event.contains("first"), false)
  })
}

///|
/// The service view before the first tick reports unknown health, like main's
/// `Snapshot{Error: "not yet polled"}`.
async test "the service view starts unknown" {
  let dir = @fs.tmpdir(prefix="gilir-sse-view-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let app = App::new(store) catch { _ => fail("app") }
  let view = app.service_view() catch { _ => fail("view") }
  assert_eq(view.occupied, None)
  assert_eq(view.watcher_error, "not yet polled")
  assert_eq(view.revision, 0L)
  assert_eq(view.paused, false)
  assert_eq(view.max_concurrency, 1)
}

///|
/// A repeated tick is not a change; a real one advances the revision. The view
/// and the tracker therefore agree on when a stream has something to send.
async test "set_runtime only publishes a real change" {
  let dir = @fs.tmpdir(prefix="gilir-sse-runtime-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let app = App::new(store) catch { _ => fail("app") }
  // The first tick from "not yet polled" to a known zero is a change.
  app.set_runtime(Some(0), "", 1L)
  assert_eq(app.service_view().revision, 1L)
  assert_eq(app.service_view().occupied, Some(0))
  // The same observation is not: the revision stays put.
  app.set_runtime(Some(0), "", 2L)
  assert_eq(app.service_view().revision, 1L)
  // An outage is a change, and the count becomes unknown.
  app.set_runtime(None, "cannot read OpenCode sessions", 2L)
  assert_eq(app.service_view().revision, 2L)
  assert_eq(app.service_view().occupied, None)
  assert_eq(
    app.service_view().watcher_error,
    "cannot read OpenCode sessions",
  )
}

///|
/// Two dashboards on one server both see a mutation. The change signal is a
/// broadcast, not a queue one reader consumes, so a second stream is not
/// starved by the first.
async test "two streams both receive the same event" {
  with_event_server(async fn(port, _store, _app) {
    let (_, first) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
    ) catch {
      _ => fail("first stream")
    }
    let (_, second) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
    ) catch {
      _ => fail("second stream")
    }
    let _ = read_until(first, fn(frame) { frame.contains("event: service") }, 5)
    let _ = read_until(second, fn(frame) { frame.contains("event: service") }, 5)
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("shared"),
    }))
    let a = read_until(first, fn(frame) { frame.contains("project.created") }, 5)
    let b = read_until(second, fn(frame) { frame.contains("project.created") }, 5)
    assert_true(a is Some(_))
    assert_true(b is Some(_))
  })
}

///|
/// A resume cursor above this database's newest event (a restart on a different
/// database) would silence the stream forever. It starts at the live edge
/// instead, and the client reloads from the changed `started_at`.
async test "a cursor above the newest event resumes at the live edge" {
  with_event_server(async fn(port, store, _app) {
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("one"),
    }))
    assert_eq(store.latest_activity_id(), 1L)
    let headers : Map[@http.CaseInsensitiveString, String] = Map([])
    headers[@http.CaseInsensitiveString("last-event-id")] = "999"
    let (response, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events",
      headers~,
    ) catch {
      _ => fail("get stream")
    }
    assert_eq(response.code, 200)
    let _ = read_until(stream, fn(frame) { frame.contains("event: service") }, 5)
    rpc_call(port, "project.create", @json.Json::object({
      "name": @json.Json::string("two"),
    }))
    let event = read_until(stream, fn(frame) { frame.contains("project.created") }, 5).unwrap()
    // Only the new event arrives; the pre-cursor history does not replay.
    assert_true(event.contains("two"))
    assert_false(event.contains("one"))
  })
}

///|
/// A backlog over one batch drains without waiting for the keepalive: resuming
/// from zero with 250 events must reach the newest one promptly.
async test "a long backlog drains in one idle stream" {
  with_event_server(async fn(port, store, _app) {
    // Each create appends one event; 250 crosses the 200-row batch size.
    for index in 0..<250 {
      rpc_call(port, "project.create", @json.Json::object({
        "name": @json.Json::string("p" + index.to_string()),
      }))
    }
    let latest = store.latest_activity_id()
    assert_eq(latest, 250L)
    let (_, stream) = @http.get_stream(
      "http://127.0.0.1:\{port}/api/v1/events?last_event_id=0",
    ) catch {
      _ => fail("get stream")
    }
    // Read up to the newest id without any new mutation: the drain loop must
    // not wait 15 s between batches.
    let mut seen_newest = false
    for _ in 0..<400 {
      match read_frame(stream) {
        Some(frame) =>
          if frame.contains("id: 250") {
            seen_newest = true
            break
          }
        None => break
      }
    }
    assert_true(seen_newest)
  })
}
