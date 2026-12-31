///|
/// Application-service coverage for repository settings: the update command is
/// an acknowledgement, the read returns contents, and the emitted event carries
/// paths only.

///|
async test "repo settings commands return contents only on read" {
  let store = @store.Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "HTTP")
  store.exec("INSERT INTO repos (path) VALUES ('/srv/http-settings')")
  let repo = store.list_repos(None)[0]
  store.exec(
    "INSERT INTO project_repos (project_id, repo_id) VALUES (" +
    project.id.to_string() +
    ", " +
    repo.id.to_string() +
    ")",
  )
  let app = App::new(store)
  let sentinel = "GILIR70_HTTP_SENTINEL_6193"

  let update_args = @json.parse(
    "{\"repo_id\":\{repo.id},\"setup\":\"make dev\",\"cpu\":2,\"env_files\":[{\"path\":\".env\",\"content\":\"SECRET=" +
    sentinel +
    "\"}]}",
  ) catch {
    _ => fail("bad update args")
  }
  let update_cmd = @protocol.Command::from_wire("repo.settings.update", update_args) catch {
    _ => fail("update command should decode")
  }
  let update_result = app.execute("user", update_cmd)
  assert_eq(update_result.to_json().stringify(), "{\"ok\":true}")
  assert_false(update_result.to_json().stringify().contains(sentinel))

  let read_args = @json.parse("{\"repo_id\":\{repo.id}}") catch {
    _ => fail("bad read args")
  }
  let read_cmd = @protocol.Command::from_wire("repo.settings", read_args) catch {
    _ => fail("read command should decode")
  }
  let read_result = app.execute("user", read_cmd)
  let read_text = read_result.to_json().stringify()
  assert_true(read_text.contains(sentinel))
  assert_true(read_text.contains(".env"))

  let envelopes = store.event_envelopes(0L, 100)
  let last = envelopes[envelopes.length() - 1].stringify()
  assert_true(last.contains("repo.settings_changed"))
  assert_true(last.contains(".env"))
  assert_false(last.contains(sentinel))
}
