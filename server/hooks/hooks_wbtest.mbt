///|
/// Each recorded webhook request together with the hook cursor observed when it
/// arrived. The cursor reading is what proves an unacknowledged event is never
/// skipped.
priv struct Seen {
  event_id : String
  content_type : String
  body : String
  cursor : Int64
}

///|
priv struct WebhookLog {
  requests : Array[Seen]
  mut statuses : Array[Int32]
  store : @store.Store
  hook : String
}

///|
fn header(request : @http.Request, name : String) -> String {
  match request.headers.get(@http.CaseInsensitiveString(name)) {
    Some(value) => value
    None => ""
  }
}

///|
async fn record_webhook(
  log : WebhookLog,
  request : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit {
  let text = body.read_all().text() catch { _ => "" }
  let cursor = try {
    let (cursor, _) = log.store.hook_cursor(log.hook)
    cursor
  } catch {
    _ => -1L
  }
  log.requests.push(
    {
      event_id: header(request, "x-gilir-event-id"),
      content_type: header(request, "content-type"),
      body: text,
      cursor,
    },
  )
  let status = if log.statuses.length() > 0 {
    log.statuses.remove(0)
  } else {
    200
  }
  let reason = match status {
    200 => "OK"
    302 => "Found"
    500 => "Internal Server Error"
    _ => "Status"
  }
  conn.send_response(status, reason)
  if status != 200 {
    // A server-controlled body must never be echoed into a retry report.
    conn.write_string("reflected secret")
  }
  conn.end_response()
}

///|
fn new_log(store : @store.Store, hook : String) -> WebhookLog {
  { requests: [], statuses: [], store, hook }
}

///|
async fn eventually(what : String, cond : () -> Bool) -> Unit {
  let mut waited = 0
  while !cond() {
    if waited >= 5000 {
      fail("timed out waiting for \{what}")
    }
    @async.sleep(10)
    waited = waited + 10
  }
}

///|
/// A fresh Git work tree for the store's canonical repository checks. The
/// hooks tests only need *a* repo row, but `add_repo` now requires a real work
/// tree. Returns the symlink-resolved root, which is what the store records.
async fn hook_repo(dir : String) -> String raise @protocol.AppError {
  let root = dir + "/hook-repo"
  @fs.mkdir(root + "/sub", permission=0o755, recursive=true, allow_exist=true) catch {
    _ => raise @protocol.Internal("cannot create \{root}")
  }
  let (code, output) = @process.collect_output_merged("git", [
    "init", "-q", root,
  ]) catch { _ => raise @protocol.Internal("cannot run git init") }
  if code != 0 {
    let detail : String = output.text() catch { _ => "" }
    raise @protocol.Internal("git init failed: " + detail)
  }
  @fs.realpath(root) catch {
    _ => raise @protocol.Internal("cannot resolve \{root}")
  }
}

///|
async fn seeded_store(prefix : String) -> (@store.Store, @domain.Task) raise {
  let dir = @fs.tmpdir(prefix=prefix)
  let store = @store.Store::open(dir + "/store.sqlite")
  let project = store.create_project("user", "Hooks")
  let repo = store.add_repo("user", Some(project.id), hook_repo(dir))
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "hooked",
    body: "",
    status: None,
    priority: None,
  })
  (store, task)
}

///|
async fn drive(
  store : @store.Store,
  configs : Array[HookConfig],
  service_url : String,
  report : (String) -> Unit,
  body : async () -> Unit,
) -> Unit {
  @async.with_timeout(10_000, async fn() {
    @async.with_task_group(async fn(group) {
      group.spawn_bg(no_wait=true, () => {
        run(store, configs, service_url, report)
      })
      body()
    })
  })
}

///|
test "hook configs reject invalid files" {
  let cases : Array[(String, String, String)] = [
    ("empty array", "[]", ""),
    ("not array", "{\"name\":\"a\",\"url\":\"http://x\"}", "JSON array"),
    ("null", "null", "JSON array"),
    ("trailing data", "[] []", "after JSON array"),
    (
      "unknown field",
      "[{\"name\":\"a\",\"url\":\"http://x\",\"shell\":\"echo\"}]",
      "unknown field",
    ),
    ("no destination", "[{\"name\":\"a\"}]", "exactly one"),
    (
      "both destinations",
      "[{\"name\":\"a\",\"url\":\"http://x\",\"command\":[\"true\"]}]",
      "exactly one",
    ),
    ("empty command", "[{\"name\":\"a\",\"command\":[]}]", "non-empty argv"),
    ("empty program", "[{\"name\":\"a\",\"command\":[\"\"]}]", "non-empty argv"),
    ("bad name", "[{\"name\":\"a b\",\"url\":\"http://x\"}]", "invalid name"),
    ("missing name", "[{\"url\":\"http://x\"}]", "invalid name"),
    (
      "duplicate name",
      "[{\"name\":\"a\",\"url\":\"http://x\"},{\"name\":\"a\",\"command\":[\"true\"]}]",
      "duplicate name",
    ),
    (
      "credentials",
      "[{\"name\":\"a\",\"url\":\"https://user:secret@example.test/\"}]",
      "credentials",
    ),
    (
      "scheme",
      "[{\"name\":\"a\",\"url\":\"file:///etc/passwd\"}]",
      "http or https",
    ),
    ("no host", "[{\"name\":\"a\",\"url\":\"http:///path\"}]", "host"),
    (
      "port without host",
      "[{\"name\":\"a\",\"url\":\"http://:8080/path\"}]",
      "host",
    ),
    (
      "empty port",
      "[{\"name\":\"a\",\"url\":\"http://example.test:/path\"}]",
      "port must not be empty",
    ),
    (
      "malformed path",
      "[{\"name\":\"a\",\"url\":\"https://example.test/secret%zz\"}]",
      "not a valid URL",
    ),
    (
      "malformed port",
      "[{\"name\":\"a\",\"url\":\"https://example.test:secret/\"}]",
      "not a valid URL",
    ),
    (
      "empty event",
      "[{\"name\":\"a\",\"url\":\"http://x\",\"events\":[\"\"]}]",
      "empty event",
    ),
  ]
  for case in cases {
    let (name, text, want) = case
    let message = try {
      let _ = parse_configs("/x/hooks.json", text)
      None
    } catch {
      @protocol.AppError::Invalid(message) => Some(message)
      _ => Some("unexpected error variant")
    }
    if want.length() == 0 {
      assert_true(message is None, msg="\{name}: expected a valid config")
    } else {
      match message {
        None => fail("\{name}: expected an error containing \{want}")
        Some(message) => {
          assert_true(
            message.contains(want),
            msg="\{name}: \{message} does not contain \{want}",
          )
          assert_false(
            message.contains("secret"),
            msg="\{name}: error leaks credentials: \{message}",
          )
        }
      }
    }
  }
}

///|
test "hook configs parse events and destinations" {
  let configs = parse_configs(
    "/x/hooks.json",
    "[{\"name\":\"notify\",\"events\":[\"task.commented\"],\"url\":\"https://example.test/hook\"},{\"name\":\"local.sh\",\"command\":[\"/bin/echo\",\"$HOME\"]}]",
  )
  assert_eq(configs.length(), 2)
  assert_eq(configs[0].name, "notify")
  assert_eq(configs[0].events.length(), 1)
  match configs[0].destination {
    Webhook(url) => assert_eq(url, "https://example.test/hook")
    Command(_) => fail("notify must be a webhook")
  }
  assert_eq(configs[1].name, "local.sh")
  match configs[1].destination {
    Command(argv) => {
      assert_eq(argv.length(), 2)
      assert_eq(argv[1], "$HOME")
    }
    Webhook(_) => fail("local.sh must be a command")
  }
}

///|
test "captured output is capped and reports truncation" {
  let cases : Array[(Array[String], String)] = [
    (["abcd"], "abcd"),
    (["ab", "cd"], "abcd"),
    (["abcde"], "abcd...(truncated)"),
    (["abcd", "e"], "abcd...(truncated)"),
    (["abc", "de", "f"], "abcd...(truncated)"),
  ]
  for case in cases {
    let (writes, want) = case
    let capture = OutputCapture::new(4)
    for text in writes {
      let bytes = @utf8.encode(text)
      capture.push(bytes.to_fixedarray(), bytes.length())
    }
    assert_eq(capture.text(), want)
  }
}

///|
async test "webhook delivers payload skipping self and unlisted events" {
  let (store, task) = seeded_store("gilir-hook-webhook-")
  let log = new_log(store, "notify")
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let url = "http://127.0.0.1:" + server.addr.port().to_string()
  // Read the whole feed so the test decides which events are interesting.
  store.save_hook_cursor("notify", 0L)
  let _ = store.comment("hook:notify", task.id, "own write")
  let own = store.latest_activity_id()
  let _ = store.comment("agent:example", task.id, "delivered")
  let agent = store.latest_activity_id()
  let _ = store.comment("hook:other", task.id, "other hook")
  let other = store.latest_activity_id()
  let config : HookConfig = {
    name: "notify",
    events: ["task.commented"],
    destination: Webhook(url),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    @async.with_task_group(async fn(group) {
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((request, body, conn) => {
          record_webhook(log, request, body, conn)
        })
      })
      group.spawn_bg(no_wait=true, () => {
        run(store, [config], "", fn(message) { reports.push(message) })
      })
      eventually("cursor to reach the last comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("notify")
        } catch {
          _ => (0L, false)
        }
        cursor == other
      })
    })
  })
  assert_eq(log.requests.length(), 2)
  assert_eq(log.requests[0].event_id, agent.to_string())
  assert_eq(log.requests[1].event_id, other.to_string())
  assert_eq(log.requests[0].content_type, "application/json")
  assert_true(log.requests[0].body.contains("delivered"))
  assert_true(log.requests[1].body.contains("other hook"))
  // The hook's own write never comes back to it.
  for seen in log.requests {
    assert_false(seen.event_id == own.to_string())
  }
  assert_eq(reports.length(), 0)
}

///|
async test "failed delivery retries before later events and holds cursor" {
  let (store, task) = seeded_store("gilir-hook-retry-")
  let log = new_log(store, "notify")
  log.statuses = [302, 500]
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let url = "http://127.0.0.1:" + server.addr.port().to_string()
  store.save_hook_cursor("notify", 0L)
  // The cursor starts at the beginning, so the setup events read first are
  // skipped by the filter and only the two comments need delivery.
  let _ = store.comment("user", task.id, "one")
  let first = store.latest_activity_id()
  let _ = store.comment("user", task.id, "two")
  let second = store.latest_activity_id()
  let config : HookConfig = {
    name: "notify",
    events: ["task.commented"],
    destination: Webhook(url),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    @async.with_task_group(async fn(group) {
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((request, body, conn) => {
          record_webhook(log, request, body, conn)
        })
      })
      group.spawn_bg(no_wait=true, () => {
        run(store, [config], "", fn(message) { reports.push(message) })
      })
      eventually("cursor to reach the second comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("notify")
        } catch {
          _ => (0L, false)
        }
        cursor == second
      })
    })
  })
  let ids = log.requests.map(fn(seen) { seen.event_id })
  assert_eq(ids, [first.to_string(), first.to_string(), first.to_string(), second.to_string()])
  // The cursor never moves past an undelivered event.
  for seen in log.requests {
    if seen.event_id == first.to_string() {
      assert_true(
        seen.cursor < first,
        msg="cursor advanced to \{seen.cursor} before event \{first} was acknowledged",
      )
    }
  }
  let (cursor, _) = store.hook_cursor("notify")
  assert_eq(cursor, second)
  assert_eq(reports.length(), 2)
  assert_true(reports[0].contains("status 302"))
  assert_true(reports[1].contains("status 500"))
  for report in reports {
    assert_false(report.contains("reflected"))
  }
}

///|
async test "a new hook starts at the latest event" {
  let (store, task) = seeded_store("gilir-hook-fresh-")
  let log = new_log(store, "fresh")
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let url = "http://127.0.0.1:" + server.addr.port().to_string()
  let config : HookConfig = {
    name: "fresh",
    events: [],
    destination: Webhook(url),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    @async.with_task_group(async fn(group) {
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((request, body, conn) => {
          record_webhook(log, request, body, conn)
        })
      })
      group.spawn_bg(no_wait=true, () => {
        run(store, [config], "", fn(message) { reports.push(message) })
      })
      eventually("cursor initialization", () => {
        let (_, initialized) = try {
          store.hook_cursor("fresh")
        } catch {
          _ => (0L, false)
        }
        initialized
      })
      let _ = store.comment("user", task.id, "after startup")
      let event = store.latest_activity_id()
      eventually("cursor to reach the new comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("fresh")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
      assert_eq(log.requests.length(), 1)
      assert_eq(log.requests[0].event_id, event.to_string())
    })
  })
  assert_eq(reports.length(), 0)
}

///|
async test "command receives argv stdin and hook environment" {
  let (store, task) = seeded_store("gilir-hook-command-")
  let dir = @fs.tmpdir(prefix="gilir-hook-env-")
  let out = dir + "/out"
  let script = "printf '%s|%s|%s|%s|' \"$1\" \"$GILIR_ACTOR\" \"$GILIR_EVENT_ID\" \"${GILIR_URL-unset}\" > \"$2\"; cat >> \"$2\""
  @env.set_env_var("GILIR_ACTOR", "user")
  @env.set_env_var("GILIR_EVENT_ID", "999")
  @env.set_env_var("GILIR_URL", "http://inherited.invalid")
  store.save_hook_cursor("local", 0L)
  let _ = store.comment("agent:x", task.id, "payload")
  let event = store.latest_activity_id()
  let config : HookConfig = {
    name: "local",
    events: ["task.commented"],
    destination: Command(["/bin/sh", "-c", script, "sh", "$HOME;x", out]),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    drive(store, [config], "", fn(message) { reports.push(message) }, async fn() {
      eventually("cursor to reach the comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("local")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
    })
  })
  let payload = match store.activity_after(event - 1L, 1) {
    [activity] => @domain.activity_json(activity).stringify()
    _ => fail("cannot read the delivered activity")
  }
  let seen = @fs.read_file(out).text() catch { _ => "" }
  let expected = "$HOME;x|hook:local|\{event}|unset|" + payload
  assert_eq(seen, expected)
  assert_eq(reports.length(), 0)
  @env.unset_env_var("GILIR_ACTOR")
  @env.unset_env_var("GILIR_EVENT_ID")
  @env.unset_env_var("GILIR_URL")
}

///|
async test "command failure is reported and retried" {
  let (store, task) = seeded_store("gilir-hook-fail-")
  let marker = @fs.tmpdir(prefix="gilir-hook-marker-") + "/marker"
  let script = "if [ -e \"$1\" ]; then exit 0; fi; : > \"$1\"; echo boom >&2; exit 3"
  store.save_hook_cursor("local", 0L)
  let _ = store.comment("user", task.id, "trigger")
  let event = store.latest_activity_id()
  let config : HookConfig = {
    name: "local",
    events: ["task.commented"],
    destination: Command(["/bin/sh", "-c", script, "sh", marker]),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    drive(store, [config], "", fn(message) { reports.push(message) }, async fn() {
      eventually("cursor to reach the comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("local")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
    })
  })
  assert_eq(reports.length(), 1)
  assert_true(reports[0].contains("exit status 3"))
  assert_true(reports[0].contains("boom"))
  assert_true(reports[0].contains("retrying in"))
}

///|
/// Whether `pid` has exited. A zombie (exited but not yet reaped) counts as
/// gone, so a container init that does not reap cannot flake the test.
async fn process_gone(pid : Int32) -> Bool {
  if !@sys.signal_process(pid, 0) {
    return true
  }
  let stat = try {
    @fs.read_file("/proc/\{pid}/stat").text()
  } catch {
    _ => ""
  }
  stat.contains(") Z ")
}

///|
async test "a cancelled command kills its descendants" {
  let (store, task) = seeded_store("gilir-hook-tree-")
  let dir = @fs.tmpdir(prefix="gilir-hook-tree-pid-")
  let pidfile = dir + "/pid"
  // The backgrounded sleep inherits the output pipe and would outlive a kill
  // of the shell alone.
  let script = "sleep 60 & echo $! > \"$1\"; wait"
  store.save_hook_cursor("local", 0L)
  let _ = store.comment("user", task.id, "trigger")
  let event = store.latest_activity_id()
  let config : HookConfig = {
    name: "local",
    events: ["task.commented"],
    destination: Command(["/bin/sh", "-c", script, "sh", pidfile]),
  }
  let reports : Array[String] = []
  let mut descendant = 0
  let mut elapsed = 0L
  @async.with_timeout(20_000, async fn() {
    @async.with_task_group(async fn(group) {
      let worker = group.spawn(() => {
        run(store, [config], "", fn(message) { reports.push(message) })
      })
      let mut waited = 0
      while descendant == 0 {
        if waited >= 5000 {
          fail("timed out waiting for the descendant to start")
        }
        let text = try {
          @fs.read_file(pidfile).text()
        } catch {
          _ => ""
        }
        descendant = @string.parse_int(text.trim()) catch { _ => 0 }
        if descendant == 0 {
          @async.sleep(10)
        }
        waited = waited + 10
      }
      let began = @async.now()
      worker.cancel()
      worker.wait() catch { _ => () }
      elapsed = @async.now() - began
    })
  })
  // A kill of the direct child alone would leave the reader waiting for the
  // inherited pipe, which is bounded by the wait delay; the group kill must
  // stop the delivery immediately.
  assert_true(
    elapsed < 4_000L,
    msg="cancellation took \{elapsed}ms; descendants held it until the wait delay",
  )
  let mut waited = 0
  while !process_gone(descendant) {
    if waited >= 5000 {
      fail("the descendant outlived the delivery")
    }
    @async.sleep(10)
    waited = waited + 10
  }
  let (cursor, _) = store.hook_cursor("local")
  assert_true(
    cursor < event,
    msg="cursor advanced for an interrupted delivery",
  )
  assert_eq(reports.length(), 0)
}

///|
test "hook configs accept non-BMP characters" {
  // A scan over indices must not unwrap the halves of a surrogate pair, and an
  // emoji in argv or in a URL path is perfectly valid configuration.
  let configs = parse_configs(
    "/x/hooks.json",
    "[{\"name\":\"n\",\"command\":[\"notify-send\",\"🚀 done\"]},{\"name\":\"w\",\"url\":\"https://example.test/🚀\"}]",
  )
  assert_eq(configs.length(), 2)
  match configs[0].destination {
    Command(argv) => assert_eq(argv[1], "🚀 done")
    Webhook(_) => fail("n must be a command")
  }
  match configs[1].destination {
    Webhook(url) => assert_eq(url, "https://example.test/🚀")
    Command(_) => fail("w must be a webhook")
  }
}

///|
test "hook configs match main's decoder" {
  // Go's decoder matches keys case-insensitively and accepts an escaped query.
  let configs = parse_configs(
    "/x/hooks.json",
    "[{\"Name\":\"upper\",\"URL\":\"https://example.test/signed?sig=%zz\"}]",
  )
  assert_eq(configs.length(), 1)
  assert_eq(configs[0].name, "upper")
  // Space in a host name is a syntax error, as in Go's url.Parse.
  let refused = try {
    let _ = parse_configs(
      "/x/hooks.json",
      "[{\"name\":\"a\",\"url\":\"http://h ost/\"}]",
    )
    false
  } catch {
    @protocol.AppError::Invalid(message) => message.contains("not a valid URL")
    _ => false
  }
  assert_true(refused)
  // Names are cursor keys, so a padded name is refused rather than trimmed
  // into another hook's cursor.
  let padded = try {
    let _ = parse_configs(
      "/x/hooks.json",
      "[{\"name\":\" deploy \",\"url\":\"https://example.test/a\"}]",
    )
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(padded)
}

///|
test "webhook urls are normalized for the http client" {
  assert_eq(request_url("https://example.test/hook"), "https://example.test/hook")
  // The client matches the scheme case-sensitively.
  assert_eq(request_url("HTTPS://example.test/hook"), "https://example.test/hook")
  // Everything up to the first `/` is the host to the client.
  assert_eq(request_url("http://h?x=1"), "http://h/?x=1")
  assert_eq(request_url("http://h#frag"), "http://h/")
  assert_eq(request_url("http://h?a=1#frag"), "http://h/?a=1")
  assert_eq(request_url("http://h"), "http://h/")
}

///|
async test "a large payload does not hang a hook that stops reading stdin" {
  // The payload outgrows the pipe buffer and the descendant escapes the process
  // group while holding stdin open. The leader exits 0, so the delivery must
  // succeed once instead of being reported as a timeout and repeated.
  let (store, task) = seeded_store("gilir-hook-stdin-")
  let dir = @fs.tmpdir(prefix="gilir-hook-stdin-ran-")
  let marker = dir + "/ran"
  let script = "if [ -e \"$1\" ]; then exit 0; fi; : > \"$1\"; exec 3<&0; setsid sh -c 'exec sleep 20' <&3 >/dev/null 2>&1 & exit 0"
  store.save_hook_cursor("esc", 0L)
  let big = "x".repeat(120 * 1024)
  let _ = store.comment("user", task.id, big)
  let event = store.latest_activity_id()
  let config : HookConfig = {
    name: "esc",
    events: ["task.commented"],
    destination: Command(["/bin/sh", "-c", script, "sh", marker]),
  }
  let reports : Array[String] = []
  let began = @async.now()
  @async.with_timeout(20_000, async fn() {
    drive(store, [config], "", fn(message) { reports.push(message) }, async fn() {
      eventually("cursor to reach the comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("esc")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
    })
  })
  let elapsed = @async.now() - began
  assert_eq(reports.length(), 0)
  assert_true(
    elapsed < 10_000L,
    msg="delivery took \{elapsed}ms; the stdin writer was joined",
  )
}

///|
async test "captured output is truncated through a real command" {
  let (store, task) = seeded_store("gilir-hook-truncate-")
  // 10 KiB of stderr on a failing hook: only the first 4 KiB is reported, with
  // the truncation marker.
  let marker = @fs.tmpdir(prefix="gilir-hook-truncate-ran-") + "/ran"
  let script = "if [ -e \"$1\" ]; then exit 0; fi; : > \"$1\"; head -c 10240 /dev/zero | tr '\\0' 'y' >&2; exit 7"
  store.save_hook_cursor("chatty", 0L)
  let _ = store.comment("user", task.id, "trigger")
  let event = store.latest_activity_id()
  let config : HookConfig = {
    name: "chatty",
    events: ["task.commented"],
    destination: Command(["/bin/sh", "-c", script, "sh", marker]),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    drive(store, [config], "", fn(message) { reports.push(message) }, async fn() {
      eventually("cursor to reach the comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("chatty")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
    })
  })
  assert_eq(reports.length(), 1)
  assert_true(reports[0].contains("exit status 7"))
  assert_true(reports[0].contains("...(truncated)"))
  // The report carries the capped output, not all 10 KiB.
  assert_true(
    reports[0].length() < 5000,
    msg="report was not capped: \{reports[0].length()} characters",
  )
}

///|
async test "a hook that writes its own event is not delivered to itself" {
  // The exact acceptance case: a command hook writes an event as
  // `hook:<name>` (what `gilir comment` from the hook would do). That event is
  // skipped, so the hook runs once instead of looping on its own write.
  let (store, task) = seeded_store("gilir-hook-self-")
  let dir = @fs.tmpdir(prefix="gilir-hook-self-runs-")
  let runs = dir + "/runs"
  let script = "echo run >> \"$1\""
  store.save_hook_cursor("self", 0L)
  let _ = store.comment("user", task.id, "trigger")
  let event = store.latest_activity_id()
  let config : HookConfig = {
    name: "self",
    events: ["task.commented"],
    destination: Command(["/bin/sh", "-c", script, "sh", runs]),
  }
  let reports : Array[String] = []
  @async.with_timeout(10_000, async fn() {
    drive(store, [config], "", fn(message) { reports.push(message) }, async fn() {
      eventually("cursor to reach the comment", () => {
        let (cursor, _) = try {
          store.hook_cursor("self")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
      // The hook's own write lands after the trigger and must be skipped.
      let _ = store.comment("hook:self", task.id, "hook wrote")
      let own = store.latest_activity_id()
      eventually("cursor to pass the hook's own write", () => {
        let (cursor, _) = try {
          store.hook_cursor("self")
        } catch {
          _ => (0L, false)
        }
        cursor == own
      })
    })
  })
  let seen = try {
    @fs.read_file(runs).text()
  } catch {
    _ => ""
  }
  assert_eq(seen, "run\n")
  assert_eq(reports.length(), 0)
}

///|
async test "hook cursors follow the shared event feed" {
  let dir = @fs.tmpdir(prefix="gilir-hooks-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Hooks")
  let repo = store.add_repo("user", Some(project.id), hook_repo(dir))
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "hooked",
    body: "",
    status: None,
    priority: None,
  })
  let latest = store.latest_activity_id()
  assert_true(latest > 0L)
  let events = store.activity_after(0L, 100)
  assert_true(events.length() > 0)
  // The newest delivered activity id equals the event cursor, so a hook that
  // acks it never re-delivers and never skips.
  assert_eq(events[events.length() - 1].id, latest)
  let stale = store.activity_after(latest, 100)
  assert_eq(stale.length(), 0)
}

///|
async test "load_dir_configs reads single-object json drop-ins and ignores other files" {
  let root = @fs.tmpdir(prefix="gilir-hooks-dir-")
  defer @fs.rmdir(root, recursive=true)
  // Missing directory yields no hooks.
  let missing = load_dir_configs(root + "/missing")
  assert_eq(missing.length(), 0)
  let hooks_dir = root + "/hooks"
  @fs.mkdir(hooks_dir, permission=0o755)
  @fs.mkdir(hooks_dir + "/subdir.json", permission=0o755)
  @fs.write_file(hooks_dir + "/helper.sh", "#!/bin/sh\nexit 0\n")
  @fs.write_file(hooks_dir + "/notes.log", "ignored\n")
  @fs.write_file(
    hooks_dir + "/b-second.json",
    "{\"name\":\"second\",\"events\":[\"task.status_changed\"],\"command\":[\"/bin/true\"]}\n",
  )
  @fs.write_file(
    hooks_dir + "/a-first.json",
    "{\"name\":\"first\",\"url\":\"http://127.0.0.1:9000/hook\"}\n",
  )
  let configs = load_dir_configs(hooks_dir)
  assert_eq(configs.length(), 2)
  assert_eq(configs[0].name, "first")
  assert_eq(configs[1].name, "second")
  // An array in a drop-in file is rejected.
  @fs.write_file(
    hooks_dir + "/c-bad.json",
    "[{\"name\":\"arr\",\"command\":[\"/bin/true\"]}]\n",
  )
  let array_err = try {
    let _ = load_dir_configs(hooks_dir)
    ""
  } catch {
    error => error.message()
  }
  assert_true(array_err.contains("must be a JSON object"), msg=array_err)
  @fs.remove(hooks_dir + "/c-bad.json")
  // Duplicate hook names across files fail validation.
  @fs.write_file(
    hooks_dir + "/c-dup.json",
    "{\"name\":\"first\",\"command\":[\"/bin/true\"]}\n",
  )
  let dup_err = try {
    let _ = load_dir_configs(hooks_dir)
    ""
  } catch {
    error => error.message()
  }
  assert_true(dup_err.contains("duplicate name \"first\""), msg=dup_err)
}

///|
async test "run_reloadable adds, updates and removes hooks without restarting" {
  let (store, task) = seeded_store("gilir-hook-reload-")
  defer store.close()
  let log_a = new_log(store, "hook-a")
  let log_b = new_log(store, "hook-b")
  let server_a = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let server_b = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let url_a = "http://127.0.0.1:\{server_a.addr.port()}/a"
  let url_b = "http://127.0.0.1:\{server_b.addr.port()}/b"
  let config_a : HookConfig = {
    name: "hook-a",
    events: ["task.commented"],
    destination: Webhook(url_a),
  }
  let config_b : HookConfig = {
    name: "hook-b",
    events: ["task.commented"],
    destination: Webhook(url_b),
  }
  let reloader = Reloader::new()
  let reports : Array[String] = []
  @async.with_task_group(async fn(group) {
    group.spawn_bg(no_wait=true, () => {
      server_a.run_forever((req, body, conn) => {
        record_webhook(log_a, req, body, conn)
      })
    })
    group.spawn_bg(no_wait=true, () => {
      server_b.run_forever((req, body, conn) => {
        record_webhook(log_b, req, body, conn)
      })
    })
    group.spawn_bg(no_wait=true, () => {
      run_reloadable(store, [config_a], "http://127.0.0.1:1", reloader, fn(m) {
        reports.push(m)
      })
    })
    eventually("hook-a cursor initialized", () => {
      let (_, ok) = store.hook_cursor("hook-a") catch { _ => (0L, false) }
      ok
    })
    let _ = store.comment("agent:test", task.id, "before-reload")
    eventually("hook-a receives first comment", () => log_a.requests.length() == 1)
    assert_eq(log_b.requests.length(), 0)
    // Reload: remove hook-a, add hook-b (starts at latest event, no replay).
    let names = reloader.reload([config_b])
    assert_eq(names, ["hook-b"])
    let _ = store.comment("agent:test", task.id, "after-reload")
    eventually("hook-b receives second comment", () => log_b.requests.length() == 1)
    assert_true(log_b.requests[0].body.contains("after-reload"))
    assert_false(log_b.requests[0].body.contains("before-reload"))
    // hook-a was cancelled and must not have received the second comment.
    assert_eq(log_a.requests.length(), 1)
  })
  assert_eq(reports.length(), 0)
}

///|
async test "settings change hooks receive paths but never env contents" {
  let (store, task) = seeded_store("gilir-hook-settings-")
  let log = new_log(store, "settings-hook")
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let url = "http://127.0.0.1:" + server.addr.port().to_string()
  store.save_hook_cursor("settings-hook", 0L)
  let config : HookConfig = {
    name: "settings-hook",
    events: ["repo.settings_changed"],
    destination: Webhook(url),
  }
  let reports : Array[String] = []
  let sentinel = "GILIR70_HOOK_SENTINEL_4117"
  let mut event = 0L
  @async.with_timeout(10_000, async fn() {
    @async.with_task_group(async fn(group) {
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((request, body, conn) => {
          record_webhook(log, request, body, conn)
        })
      })
      group.spawn_bg(no_wait=true, () => {
        run(store, [config], "", fn(message) { reports.push(message) })
      })
      store.update_repo_settings("user", task.repo_id, {
        setup: @domain.SetTo("make dev"),
        cpu: @domain.SetTo(2.0),
        memory: @domain.Keep,
        disk: @domain.Keep,
        env_files: [{ path: ".env", content: "SECRET=" + sentinel + "\n" }],
        remove_env_files: [],
      })
      event = store.latest_activity_id()
      eventually("cursor to reach the settings event", () => {
        let (cursor, _) = try {
          store.hook_cursor("settings-hook")
        } catch {
          _ => (0L, false)
        }
        cursor == event
      })
    })
  })
  assert_eq(reports.length(), 0)
  assert_eq(log.requests.length(), 1)
  let body = log.requests[0].body
  assert_true(body.contains("repo.settings_changed"))
  assert_true(body.contains(".env"))
  assert_false(body.contains(sentinel))
  assert_false(body.contains("SECRET="))
}
