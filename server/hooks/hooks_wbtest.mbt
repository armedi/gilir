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
