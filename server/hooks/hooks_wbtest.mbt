///|
test "hook cursors follow the shared event feed" {
  let path = "/tmp/opencode/gilir-hooks-test-" +
    @env.now().to_string() +
    ".sqlite"
  let store = @store.Store::open(path)
  let project = store.create_project("user", "Hooks")
  let repo = store.add_repo("user", Some(project.id), "/tmp/opencode/hook-repo")
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "hooked",
    body: "",
    status: None,
    priority: None,
  })
  let latest = store.latest_event_id()
  assert_true(latest > 0L)
  let events = store.activity_after(0L, 100)
  assert_true(events.length() > 0)
  // The newest delivered activity id equals the event cursor, so a hook that
  // acks it never re-delivers and never skips.
  assert_eq(events[events.length() - 1].id, latest)
  let stale = store.activity_after(latest, 100)
  assert_eq(stale.length(), 0)
  store.close()
}

///|
async test "a failed delivery does not advance the cursor" {
  let path = "/tmp/opencode/gilir-hook-retry-" +
    @env.now().to_string() +
    ".sqlite"
  let store = @store.Store::open(path)
  let project = store.create_project("user", "Retry")
  let repo = store.add_repo(
    "user",
    Some(project.id),
    "/tmp/opencode/retry-repo",
  )
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "first",
    body: "",
    status: None,
    priority: None,
  })
  let config : HookConfig = {
    name: "failing",
    events: [],
    command: ["sh", "-c", "exit 1"],
    url: None,
  }
  initialize_cursor(store, config)
  let (start, _) = store.hook_cursor("failing")
  // A new event the failing hook selects.
  let _ = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "second",
    body: "",
    status: None,
    priority: None,
  })
  let delivered = pump(store, [config], "http://127.0.0.1:1") catch { _ => 0 }
  assert_eq(delivered, 0)
  let (after, _) = store.hook_cursor("failing")
  assert_eq(after, start)
  // Once the event exists, the same payload is still pending for a retry.
  let pending = store.activity_after(start, 100)
  assert_true(pending.length() > 0)
  store.close()
}

///|
async test "duplicate hook names are rejected" {
  let path = "/tmp/opencode/gilir-hook-dup-" + @env.now().to_string() + ".json"
  @fs.write_file(
    path, "[{\"name\":\"same\",\"url\":\"https://example.test/a\"},{\"name\":\"same\",\"url\":\"https://example.test/b\"}]",
  ) catch {
    _ => fail("cannot write hooks file")
  }
  let refused = try {
    let _ = load_configs(path)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  @fs.remove(path, allow_missing=true) catch {
    _ => ()
  }
  assert_true(refused)
}
