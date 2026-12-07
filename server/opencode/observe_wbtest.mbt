/// Observation over a fixture: tagged vs untagged 404s, the pid it is handed,
/// and the number of `/api/info` round trips.

///|
fn draft_attempt(
  directory : String,
  session_id : String?,
  prompt_claimed : Bool,
) -> @domain.DispatchAttempt {
  {
    id: "att-1",
    task_id: @domain.TaskId::new(1L).unwrap(),
    repo_path: directory,
    worktree: None,
    server_url: "http://127.0.0.1:1",
    server_pid: 1L,
    state: @domain.AttemptState::Reserved,
    outcome: None,
    detail: "",
    created_at: 1L,
    finished_at: None,
    prompt_claimed,
    session_id,
    task_status: @domain.InProgress(@domain.Running),
    task_status_detail: "",
    task_status_since: 1L,
  }
}

///|
async test "an observed attempt uses the pid it is given" {
  with_fixture(
    "",
    replies([
      ("GET /api/session/active", "{\"data\":{}}"),
      ("GET /api/session/ses_a/inbox", "{\"data\":[]}"),
      (
        "GET /api/session/ses_a", "{\"data\":{\"id\":\"ses_a\",\"time\":{\"created\":1,\"updated\":1},\"location\":{\"directory\":\"/work/repo\"}}}",
      ),
      ("GET /api/form", "{\"data\":[]}"),
      ("GET /api/permission/request", "{\"data\":[]}"),
      ("GET /api/shell", "{\"data\":[]}"),
    ]),
    async fn(client, seen, _base) {
      let active = client.active_trees()
      let attempt = draft_attempt("/work/repo", Some("ses_a"), true)
      let observation = observe_active(client, active, [attempt], 4242L)
      assert_eq(observation.server_pid, Some(4242L))
      assert_eq(observation.attempts.length(), 1)
      assert_false(observation.attempts[0].tree_active())
      // The observation itself never asks for the pid again.
      for request in seen {
        assert_false(request.path == "/api/info")
      }
    },
  )
}

///|
async test "a tagged session-not-found leaves no session info" {
  let table : Map[String, Reply] = Map([
    ("GET /api/session/active", Reply::ok("{\"data\":{}}")),
    (
      "GET /api/session/ses_gone/inbox",
      Reply::status(
        404, "{\"_tag\":\"SessionNotFoundError\",\"message\":\"gone\"}",
      ),
    ),
    ("GET /api/form", Reply::ok("{\"data\":[]}")),
    ("GET /api/permission/request", Reply::ok("{\"data\":[]}")),
    ("GET /api/shell", Reply::ok("{\"data\":[]}")),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    let active = client.active_trees()
    let attempt = draft_attempt("/work/repo", Some("ses_gone"), true)
    let observation = observe_active(client, active, [attempt], 7L)
    assert_eq(observation.attempts[0].link, @domain.Vanished)
    assert_eq(observation.attempts[0].outcome, None)
    assert_eq(observation.attempts[0].idle_at, None)
  })
}

///|
async test "an untagged 404 fails the observation" {
  let table : Map[String, Reply] = Map([
    ("GET /api/session/active", Reply::ok("{\"data\":{}}")),
    (
      "GET /api/session/ses_gone/inbox",
      Reply::status(404, "{\"message\":\"no route\"}"),
    ),
    ("GET /api/form", Reply::ok("{\"data\":[]}")),
    ("GET /api/permission/request", Reply::ok("{\"data\":[]}")),
    ("GET /api/shell", Reply::ok("{\"data\":[]}")),
  ])
  let failed = (() => {
    with_fixture("", table, async fn(client, _seen, _base) {
      let active = client.active_trees()
      let attempt = draft_attempt("/work/repo", Some("ses_gone"), true)
      let _ = observe_active(client, active, [attempt], 7L)
    })
    false
  })() catch {
    _ => true
  }
  assert_true(failed)
}

///|
async test "observe asks for the pid once" {
  with_fixture(
    "",
    replies([
      ("GET /api/info", "{\"pid\":99}"),
      ("GET /api/session/active", "{\"data\":{}}"),
      ("GET /api/session/ses_a/inbox", "{\"data\":[]}"),
      (
        "GET /api/session/ses_a", "{\"data\":{\"id\":\"ses_a\",\"time\":{\"created\":1,\"updated\":1},\"location\":{\"directory\":\"/work/repo\"}}}",
      ),
      ("GET /api/form", "{\"data\":[]}"),
      ("GET /api/permission/request", "{\"data\":[]}"),
      ("GET /api/shell", "{\"data\":[]}"),
    ]),
    async fn(client, seen, _base) {
      let attempt = draft_attempt("/work/repo", Some("ses_a"), true)
      let observation = observe(client, [attempt])
      assert_eq(observation.server_pid, Some(99L))
      let mut info_calls = 0
      for request in seen {
        if request.path == "/api/info" {
          info_calls = info_calls + 1
        }
      }
      assert_eq(info_calls, 1)
    },
  )
}

///|
async test "a running tree keeps the attempt active" {
  with_fixture(
    "",
    replies([
      (
        "GET /api/session/active", "{\"data\":{\"ses_a\":{\"type\":\"running\"}}}",
      ),
      ("GET /api/session/ses_a/inbox", "{\"data\":[]}"),
      ("GET /api/session/ses_a", session_json("ses_a", "", "")),
      ("GET /api/form", "{\"data\":[]}"),
      ("GET /api/permission/request", "{\"data\":[]}"),
      ("GET /api/shell", "{\"data\":[]}"),
    ]),
    async fn(client, _seen, _base) {
      let active = client.active_trees()
      let attempt = draft_attempt("/work/repo", Some("ses_a"), true)
      let observation = observe_active(client, active, [attempt], 7L)
      assert_true(observation.attempts[0].tree_active())
      assert_true(observation.attempts[0].own_tree_active)
      assert_true(observation.attempts[0].busy)
    },
  )
}

///|
async test "a pending form counts as waiting for a person" {
  with_fixture(
    "",
    replies([
      ("GET /api/session/active", "{\"data\":{}}"),
      ("GET /api/session/ses_a/inbox", "{\"data\":[]}"),
      (
        "GET /api/session/ses_a", "{\"data\":{\"id\":\"ses_a\",\"time\":{\"created\":1,\"updated\":1},\"location\":{\"directory\":\"/work/repo\"}}}",
      ),
      (
        "GET /api/form", "{\"data\":[{\"id\":\"frm_1\",\"sessionID\":\"ses_a\",\"title\":\"Pick\"}]}",
      ),
      ("GET /api/permission/request", "{\"data\":[]}"),
      ("GET /api/shell", "{\"data\":[]}"),
    ]),
    async fn(client, _seen, _base) {
      let active = client.active_trees()
      let attempt = draft_attempt("/work/repo", Some("ses_a"), true)
      let observation = observe_active(client, active, [attempt], 7L)
      assert_eq(
        observation.attempts[0].waiting_for,
        Some("Waiting on question: Pick"),
      )
      assert_false(observation.attempts[0].busy)
    },
  )
}
