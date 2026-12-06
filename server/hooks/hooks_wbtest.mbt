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
async test "a failed delivery does not advance the cursor" {
  let dir = @fs.tmpdir(prefix="gilir-hook-retry-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("user", "Retry")
  let repo = store.add_repo("user", Some(project.id), hook_repo(dir))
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
}

///|
async test "duplicate hook names are rejected" {
  let dir = @fs.tmpdir(prefix="gilir-hook-dup-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/hooks.json"
  @fs.write_file(
    path, "[{\"name\":\"same\",\"url\":\"https://example.test/a\"},{\"name\":\"same\",\"url\":\"https://example.test/b\"}]",
  )
  let refused = try {
    let _ = load_configs(path)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(refused)
  // Names are cursor keys, so they are compared after trimming: these two
  // would otherwise pass config loading and then share one cursor.
  @fs.write_file(
    path, "[{\"name\":\"deploy\",\"url\":\"https://example.test/a\"},{\"name\":\" deploy \",\"url\":\"https://example.test/b\"}]",
  )
  let trimmed_duplicate = try {
    let _ = load_configs(path)
    false
  } catch {
    @protocol.Invalid(_) => true
    _ => false
  }
  assert_true(trimmed_duplicate)
  @fs.write_file(
    path, "[{\"name\":\" deploy \",\"url\":\"https://example.test/a\"}]",
  )
  let configs = load_configs(path)
  assert_eq(configs[0].name, "deploy")
}
