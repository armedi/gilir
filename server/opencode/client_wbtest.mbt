/// Client behavior against an in-process fixture, following main's
/// `client_test.go` scenarios and asserting the observable answers.

///|
async test "a session decodes every reported field" {
  with_fixture(
    "",
    replies([
      ("GET /api/session/ses_a", session_json("ses_a", "ses_p", "succeeded")),
    ]),
    async fn(client, _seen, _base) {
      let info = client.session("ses_a")
      assert_eq(info.id, "ses_a")
      assert_eq(info.parent_id, Some("ses_p"))
      assert_eq(info.title, "T")
      assert_eq(info.directory, "/work/repo")
      assert_eq(info.outcome, Some("succeeded"))
      assert_eq(info.created_at, 1700000000000L)
      assert_eq(info.updated_at, 1700000000500L)
      assert_eq(info.busy_at, Some(1700000000100L))
      // The fractional idle timestamp truncates.
      assert_eq(info.idle_at, Some(1700000000400L))
    },
  )
}

///|
async test "malformed sessions are rejected" {
  let cases : Array[(String, String)] = [
    ("unknown outcome", session_json("ses_a", "", "exploded")),
    ("other id", session_json("ses_b", "", "")),
    ("missing data", "{}"),
    (
      "missing location", "{\"data\":{\"id\":\"ses_a\",\"time\":{\"created\":1,\"updated\":1}}}",
    ),
    (
      "missing time", "{\"data\":{\"id\":\"ses_a\",\"location\":{\"directory\":\"/w\"}}}",
    ),
    ("not json", "<html>"),
    (
      "bad parent", "{\"data\":{\"id\":\"ses_a\",\"parentID\":\"abc\",\"time\":{\"created\":1,\"updated\":1},\"location\":{\"directory\":\"/w\"}}}",
    ),
    (
      "negative time", "{\"data\":{\"id\":\"ses_a\",\"time\":{\"created\":-1,\"updated\":1},\"location\":{\"directory\":\"/w\"}}}",
    ),
  ]
  for entry in cases {
    let (_name, body) = entry
    let failed = (() => {
      with_fixture("", replies([("GET /api/session/ses_a", body)]), async fn(
        client,
        _seen,
        _base,
      ) {
        let _ = client.session("ses_a")
      })
      false
    })() catch {
      _ => true
    }
    assert_true(failed)
  }
}

///|
async test "an empty parentID is a root" {
  let body = "{\"data\":{\"id\":\"ses_a\",\"parentID\":\"\",\"time\":{\"created\":1,\"updated\":1},\"location\":{\"directory\":\"/w\"}}}"
  with_fixture("", replies([("GET /api/session/ses_a", body)]), async fn(
    client,
    _seen,
    _base,
  ) {
    let info = client.session("ses_a")
    assert_eq(info.parent_id, None)
  })
}

///|
async test "active trees group descendants under their root" {
  let active = "{\"data\":{\"ses_child\":{\"type\":\"running\"},\"ses_grand\":{\"type\":\"running\"},\"ses_other\":{\"type\":\"running\"}}}"
  with_fixture(
    "",
    replies([
      ("GET /api/session/active", active),
      ("GET /api/session/ses_root", session_json("ses_root", "", "succeeded")),
      ("GET /api/session/ses_child", session_json("ses_child", "ses_root", "")),
      ("GET /api/session/ses_grand", session_json("ses_grand", "ses_child", "")),
      ("GET /api/session/ses_other", session_json("ses_other", "", "")),
    ]),
    async fn(client, seen, _base) {
      let trees = client.active_trees()
      let root_members = trees.trees.get("ses_root").unwrap_or([])
      assert_eq(root_members.length(), 2)
      assert_eq(root_members[0], "ses_child")
      assert_eq(root_members[1], "ses_grand")
      let other_members = trees.trees.get("ses_other").unwrap_or([])
      assert_eq(other_members.length(), 1)
      assert_eq(trees.sessions.length(), 4)
      assert_eq(
        trees.sessions.get("ses_root").unwrap().outcome,
        Some("succeeded"),
      )
      assert_eq(
        trees.sessions.get("ses_grand").unwrap().parent_id,
        Some("ses_child"),
      )
      // Each session is fetched once even though two walks pass ses_child.
      let lookups : Map[String, Int32] = Map([])
      for request in seen {
        lookups[request.path] = lookups.get(request.path).unwrap_or(0) + 1
      }
      for id in ["ses_root", "ses_child", "ses_grand", "ses_other"] {
        assert_eq(lookups.get("/api/session/" + id).unwrap_or(0), 1)
      }
    },
  )
}

///|
async test "active trees fail closed" {
  let active = "{\"data\":{\"ses_a\":{\"type\":\"running\"}}}"
  let cases : Array[(String, Map[String, Reply])] = [
    (
      "unknown state",
      Map([
        (
          "GET /api/session/active",
          Reply::ok("{\"data\":{\"ses_a\":{\"type\":\"paused\"}}}"),
        ),
      ]),
    ),
    (
      "bad id",
      Map([
        (
          "GET /api/session/active",
          Reply::ok("{\"data\":{\"xyz\":{\"type\":\"running\"}}}"),
        ),
      ]),
    ),
    ("missing data", Map([("GET /api/session/active", Reply::ok("{}"))])),
    (
      "active error",
      Map([("GET /api/session/active", Reply::status(500, "{}"))]),
    ),
    ("lookup missing", Map([("GET /api/session/active", Reply::ok(active))])),
    (
      "lookup error",
      Map([
        ("GET /api/session/active", Reply::ok(active)),
        ("GET /api/session/ses_a", Reply::status(502, "{}")),
      ]),
    ),
    (
      "missing ancestor",
      Map([
        ("GET /api/session/active", Reply::ok(active)),
        (
          "GET /api/session/ses_a",
          Reply::ok(session_json("ses_a", "ses_gone", "")),
        ),
      ]),
    ),
    (
      "parent cycle",
      Map([
        ("GET /api/session/active", Reply::ok(active)),
        (
          "GET /api/session/ses_a",
          Reply::ok(session_json("ses_a", "ses_b", "")),
        ),
        (
          "GET /api/session/ses_b",
          Reply::ok(session_json("ses_b", "ses_a", "")),
        ),
      ]),
    ),
    (
      "self parent",
      Map([
        ("GET /api/session/active", Reply::ok(active)),
        (
          "GET /api/session/ses_a",
          Reply::ok(session_json("ses_a", "ses_a", "")),
        ),
      ]),
    ),
  ]
  for entry in cases {
    let (_name, table) = entry
    let failed = (() => {
      with_fixture("", table, async fn(client, _seen, _base) {
        let _ = client.active_trees()
      })
      false
    })() catch {
      _ => true
    }
    assert_true(failed)
  }
}

///|
async test "a tagged 404 for an active session is a stale entry, not an error" {
  let active = "{\"data\":{\"ses_gone\":{\"type\":\"running\"},\"ses_live\":{\"type\":\"running\"}}}"
  let table : Map[String, Reply] = Map([
    ("GET /api/session/active", Reply::ok(active)),
    (
      "GET /api/session/ses_gone",
      Reply::status(
        404, "{\"_tag\":\"SessionNotFoundError\",\"message\":\"gone\"}",
      ),
    ),
    ("GET /api/session/ses_live", Reply::ok(session_json("ses_live", "", ""))),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    let trees = client.active_trees()
    assert_eq(trees.trees.length(), 1)
    assert_eq(trees.trees.get("ses_live").unwrap().length(), 1)
  })
}

///|
async test "a malformed tagged 404 is not a confirmed missing row" {
  // main drops both tag and message when either has the wrong type, so this is
  // an untagged 404: an empty location list would hide a broken server.
  let bad = "{\"_tag\":\"LocationNotFoundError\",\"message\":123}"
  let table : Map[String, Reply] = Map([
    ("GET /api/form", Reply::status(404, bad)),
  ])
  let failed = (() => {
    with_fixture("", table, async fn(client, _seen, _base) {
      let _ = client.location_forms("/w")
    })
    false
  })() catch {
    _ => true
  }
  assert_true(failed)
  // The same malformed body must not skip a stale active session either.
  let active = "{\"data\":{\"ses_a\":{\"type\":\"running\"}}}"
  let table : Map[String, Reply] = Map([
    ("GET /api/session/active", Reply::ok(active)),
    (
      "GET /api/session/ses_a",
      Reply::status(404, "{\"_tag\":\"SessionNotFoundError\",\"message\":[]}"),
    ),
  ])
  let tick_failed = (() => {
    with_fixture("", table, async fn(client, _seen, _base) {
      let _ = client.active_trees()
    })
    false
  })() catch {
    _ => true
  }
  assert_true(tick_failed)
}

///|
async test "a malformed pid is a malformed response" {
  let cases : Array[(String, String)] = [
    ("{\"pid\":7.5}", "malformed response"),
    ("{\"pid\":0.5}", "malformed response"),
    ("{\"pid\":-1}", "missing or invalid pid"),
    ("{\"pid\":0}", "missing or invalid pid"),
    ("{\"pid\":\"7\"}", "missing or invalid pid"),
    ("{}", "missing or invalid pid"),
    ("{\"data\":{\"pid\":7}}", "missing or invalid pid"),
  ]
  for entry in cases {
    let (body, want) = entry
    let message = (() => {
      with_fixture("", replies([("GET /api/info", body)]), async fn(
        client,
        _seen,
        _base,
      ) {
        let _ = client.server_pid()
      })
      ""
    })() catch {
      e => error_message(e)
    }
    assert_true(message.contains(want))
  }
  // An exact integer beyond 2^53 keeps its literal rather than rounding.
  with_fixture("", replies([("GET /api/info", "{\"pid\":9007199254740993}")]), async fn(
    client,
    _seen,
    _base,
  ) {
    assert_eq(client.server_pid(), 9007199254740993L)
  })
}

///|
async test "an untagged 404 for an active session fails the tick" {
  let active = "{\"data\":{\"ses_a\":{\"type\":\"running\"}}}"
  let table : Map[String, Reply] = Map([
    ("GET /api/session/active", Reply::ok(active)),
    (
      "GET /api/session/ses_a",
      Reply::status(
        404, "{\"_tag\":\"RouteNotFound\",\"message\":\"no route\"}",
      ),
    ),
  ])
  let failed = (() => {
    with_fixture("", table, async fn(client, _seen, _base) {
      let _ = client.active_trees()
    })
    false
  })() catch {
    _ => true
  }
  assert_true(failed)
}

///|
async test "session root walks and memoises" {
  with_fixture(
    "",
    replies([
      ("GET /api/session/ses_root", session_json("ses_root", "", "")),
      ("GET /api/session/ses_child", session_json("ses_child", "ses_root", "")),
    ]),
    async fn(client, seen, _base) {
      let cache : Map[String, SessionInfo] = Map([])
      for i = 0; i < 2; i = i + 1 {
        let root = client.session_root("ses_child", cache)
        assert_eq(root, "ses_root")
      }
      assert_eq(seen.length(), 2)
      let empty : Map[String, SessionInfo] = Map([])
      assert_eq(client.session_root("ses_root", empty), "ses_root")
      let missing = (() => {
        let cache : Map[String, SessionInfo] = Map([])
        let _ = client.session_root("ses_missing", cache)
        false
      })() catch {
        e => is_not_found(e)
      }
      assert_true(missing)
    },
  )
}

///|
async test "location lists parse and scope to the cleaned directory" {
  with_fixture(
    "",
    replies([
      (
        "GET /api/form", "{\"location\":{\"directory\":\"/work/tree\"},\"data\":[{\"id\":\"frm_1\",\"sessionID\":\"ses_a\",\"title\":\"Pick a database\",\"fields\":[{\"key\":\"db\",\"type\":\"string\"}]},{\"id\":\"frm_2\",\"sessionID\":\"global\",\"title\":\"MCP login\",\"fields\":[{\"key\":\"x\",\"type\":\"string\"}]}]}",
      ),
      (
        "GET /api/permission/request", "{\"location\":{\"directory\":\"/work/tree\"},\"data\":[{\"id\":\"per_1\",\"sessionID\":\"ses_b\",\"action\":\"bash\",\"resources\":[\"rm -rf build\"],\"message\":\"Run it?\"}]}",
      ),
      (
        "GET /api/shell", "{\"location\":{\"directory\":\"/work/tree\"},\"data\":[{\"id\":\"sh_1\",\"status\":\"running\",\"command\":\"go test ./...\",\"cwd\":\"/work/tree\"},{\"id\":\"sh_2\",\"status\":\"exited\",\"command\":\"ls\",\"cwd\":\"/work/tree\"}]}",
      ),
    ]),
    async fn(client, seen, _base) {
      let forms = client.location_forms("/work/tree/")
      assert_eq(forms.length(), 1)
      assert_eq(forms[0].id, "frm_1")
      assert_eq(forms[0].session_id, "ses_a")
      assert_eq(forms[0].title, "Pick a database")
      let permissions = client.location_permissions("/work/tree")
      assert_eq(permissions.length(), 1)
      assert_eq(permissions[0].action, "bash")
      assert_eq(permissions[0].message, "Run it?")
      let shells = client.running_shells("/work/tree")
      assert_eq(shells.length(), 1)
      assert_eq(shells[0], "sh_1")
      for request in seen {
        assert_eq(request.verb, "GET")
        assert_eq(request.query, "location%5Bdirectory%5D=%2Fwork%2Ftree")
      }
      let relative = (() => {
        let _ = client.running_shells("relative")
        false
      })() catch {
        _ => true
      }
      assert_true(relative)
    },
  )
}

///|
async test "an unknown location is an empty list" {
  let table : Map[String, Reply] = Map([
    (
      "GET /api/form",
      Reply::status(
        404, "{\"_tag\":\"LocationNotFoundError\",\"message\":\"no such directory\"}",
      ),
    ),
    (
      "GET /api/permission/request",
      Reply::status(
        404, "{\"_tag\":\"LocationNotFoundError\",\"message\":\"no\"}",
      ),
    ),
    (
      "GET /api/shell",
      Reply::status(
        404, "{\"_tag\":\"LocationNotFoundError\",\"message\":\"no\"}",
      ),
    ),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    assert_eq(client.location_forms("/gone").length(), 0)
    assert_eq(client.location_permissions("/gone").length(), 0)
    assert_eq(client.running_shells("/gone").length(), 0)
  })
}

///|
async test "location lists reject malformed responses" {
  let cases : Array[(String, String, String)] = [
    ("form missing data", "/api/form", "{\"location\":{}}"),
    (
      "form bad id", "/api/form", "{\"data\":[{\"id\":\"x\",\"sessionID\":\"ses_a\",\"title\":\"t\"}]}",
    ),
    ("form not array", "/api/form", "{\"data\":{}}"),
    (
      "permission bad session", "/api/permission/request", "{\"data\":[{\"id\":\"per_1\",\"sessionID\":\"x\",\"action\":\"a\"}]}",
    ),
    (
      "permission no action", "/api/permission/request", "{\"data\":[{\"id\":\"per_1\",\"sessionID\":\"ses_a\"}]}",
    ),
    (
      "permission bad id", "/api/permission/request", "{\"data\":[{\"id\":\"x\",\"sessionID\":\"ses_a\",\"action\":\"a\"}]}",
    ),
    (
      "shell unknown status", "/api/shell", "{\"data\":[{\"id\":\"sh_1\",\"status\":\"paused\"}]}",
    ),
    (
      "shell bad id", "/api/shell", "{\"data\":[{\"id\":\"x\",\"status\":\"running\"}]}",
    ),
    ("shell missing data", "/api/shell", "{\"data\":null}"),
    ("form untagged not found", "/api/form", ""),
  ]
  for entry in cases {
    let (name, route, body) = entry
    let status = if name == "form untagged not found" { 404 } else { 200 }
    let table : Map[String, Reply] = Map([
      ("GET " + route, Reply::status(status, body)),
    ])
    let failed = (() => {
      with_fixture("", table, async fn(client, _seen, _base) {
        match route {
          "/api/form" => ignore(client.location_forms("/w"))
          "/api/permission/request" => ignore(client.location_permissions("/w"))
          _ => ignore(client.running_shells("/w"))
        }
      })
      false
    })() catch {
      _ => true
    }
    assert_true(failed)
  }
}

///|
async test "create sends a stable id and verifies the result" {
  with_fixture(
    "",
    replies([("POST /api/session", session_json("ses_new", "", ""))]),
    async fn(client, seen, _base) {
      let session = client.create_session("ses_new", "Task 1", "/work/repo")
      assert_eq(session.id, "ses_new")
      assert_eq(session.directory, "/work/repo")
      assert_eq(seen.length(), 1)
      assert_eq(seen[0].content_type, "application/json")
      let body = @json.parse(seen[0].body) catch { _ => fail("body not json") }
      assert_eq(optional_string(body, "id").unwrap(), "ses_new")
      assert_eq(optional_string(body, "title").unwrap(), "Task 1")
      let location = require_object(body, "location")
      assert_eq(optional_string(location, "directory").unwrap(), "/work/repo")
    },
  )
}

///|
async test "create cleans both the requested and returned directory" {
  let unclean = "{\"data\":{\"id\":\"ses_new\",\"location\":{\"directory\":\"/work/repo/\"},\"time\":{\"created\":1,\"updated\":1}}}"
  with_fixture("", replies([("POST /api/session", unclean)]), async fn(
    client,
    seen,
    _base,
  ) {
    let _ = client.create_session("ses_new", "Task 1", "/work/./repo//")
    let body = @json.parse(seen[0].body) catch { _ => fail("body not json") }
    let location = require_object(body, "location")
    assert_eq(optional_string(location, "directory").unwrap(), "/work/repo")
  })
}

///|
async test "create rejects a wrong id, a child, and another directory" {
  let other_id = (() => {
    with_fixture(
      "",
      replies([("POST /api/session", session_json("ses_other", "", ""))]),
      async fn(client, _seen, _base) {
        let _ = client.create_session("ses_new", "Task 1", "/work/repo")
      },
    )
    false
  })() catch {
    e => session_directory_mismatch(e) == None
  }
  assert_true(other_id)
  let child = (() => {
    with_fixture(
      "",
      replies([("POST /api/session", session_json("ses_new", "ses_p", ""))]),
      async fn(client, _seen, _base) {
        let _ = client.create_session("ses_new", "Task 1", "/work/repo")
      },
    )
    false
  })() catch {
    e => session_directory_mismatch(e) == None
  }
  assert_true(child)
  let other_dir = "{\"data\":{\"id\":\"ses_new\",\"location\":{\"directory\":\"/elsewhere\"},\"time\":{\"created\":1,\"updated\":1}}}"
  let mismatch = (() => {
    with_fixture("", replies([("POST /api/session", other_dir)]), async fn(
      client,
      _seen,
      _base,
    ) {
      let _ = client.create_session("ses_new", "Task 1", "/work/repo")
    })
    ""
  })() catch {
    e => session_directory_mismatch(e).unwrap_or("none")
  }
  assert_eq(mismatch, "/elsewhere")
}

///|
async test "a POST sends a byte-count content-length" {
  with_fixture(
    "",
    replies([("POST /api/session", session_json("ses_new", "", ""))]),
    async fn(client, seen, _base) {
      let _ = client.create_session("ses_new", "café 日本", "/work/repo")
      // The length must be the UTF-8 byte count of the complete payload, which
      // contains two multi-byte characters.
      let expected = @utf8.encode(seen[0].body).length()
      assert_eq(seen[0].content_length, expected.to_string())
      assert_eq(seen[0].body.contains("café 日本"), true)
      assert_true(expected > seen[0].body.length())
    },
  )
}

///|
async test "prompt sends only the id and text" {
  let ok = "{\"data\":{\"id\":\"msg_1\",\"sessionID\":\"ses_a\",\"time\":{\"created\":5},\"type\":\"user\"}}"
  with_fixture("", replies([("POST /api/session/ses_a/prompt", ok)]), async fn(
    client,
    seen,
    _base,
  ) {
    client.prompt("ses_a", "msg_1", "do it")
    let body = @json.parse(seen[0].body) catch { _ => fail("body not json") }
    assert_eq(optional_string(body, "id").unwrap(), "msg_1")
    assert_eq(optional_string(body, "text").unwrap(), "do it")
  })
}

///|
async test "prompt rejects a response for another message" {
  let ok = "{\"data\":{\"id\":\"msg_2\",\"sessionID\":\"ses_a\",\"time\":{\"created\":5},\"type\":\"user\"}}"
  let failed = (() => {
    with_fixture("", replies([("POST /api/session/ses_a/prompt", ok)]), async fn(
      client,
      _seen,
      _base,
    ) {
      client.prompt("ses_a", "msg_1", "do it")
    })
    false
  })() catch {
    _ => true
  }
  assert_true(failed)
}

///|
async test "a prompt conflict keeps its tag and status" {
  let table : Map[String, Reply] = Map([
    (
      "POST /api/session/ses_a/prompt",
      Reply::status(
        409, "{\"_tag\":\"ConflictError\",\"message\":\"id reused\"}",
      ),
    ),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    let (code, tag) = (() => {
      client.prompt("ses_a", "msg_1", "do it")
      (0, "")
    })() catch {
      e =>
        match e {
          Status(code~, tag~, ..) => (code, tag)
          _ => (-1, "")
        }
    }
    assert_eq(code, 409)
    assert_eq(tag, "ConflictError")
  })
}

///|
async test "message_created_at distinguishes a queued message" {
  let table : Map[String, Reply] = Map([
    (
      "GET /api/session/ses_a/message/msg_1",
      Reply::ok(
        "{\"data\":{\"id\":\"msg_1\",\"time\":{\"created\":1700000000123},\"text\":\"x\",\"type\":\"user\"}}",
      ),
    ),
    (
      "GET /api/session/ses_a/message/msg_q",
      Reply::status(
        404, "{\"_tag\":\"MessageNotFoundError\",\"sessionID\":\"ses_a\",\"messageID\":\"msg_q\",\"message\":\"not found\"}",
      ),
    ),
    ("GET /api/session/ses_a/message/msg_s", Reply::status(500, "{}")),
    (
      "GET /api/session/ses_a/message/msg_a",
      Reply::ok(
        "{\"data\":{\"id\":\"msg_a\",\"time\":{\"created\":1},\"type\":\"assistant\"}}",
      ),
    ),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    assert_eq(client.message_created_at("ses_a", "msg_1"), 1700000000123L)
    let queued = (() => {
      let _ = client.message_created_at("ses_a", "msg_q")
      ""
    })() catch {
      e =>
        if is_message_not_found(e) &&
          is_not_found(e) &&
          !is_session_not_found(e) {
          "queued"
        } else {
          "wrong"
        }
    }
    assert_eq(queued, "queued")
    let server_error = (() => {
      let _ = client.message_created_at("ses_a", "msg_s")
      false
    })() catch {
      e => !is_not_found(e)
    }
    assert_true(server_error)
    let assistant = (() => {
      let _ = client.message_created_at("ses_a", "msg_a")
      false
    })() catch {
      _ => true
    }
    assert_true(assistant)
  })
}

///|
async test "inbox returns the queued ids" {
  let table : Map[String, Reply] = Map([
    (
      "GET /api/session/ses_a/inbox",
      Reply::ok(
        "{\"data\":[{\"id\":\"msg_1\",\"type\":\"user\"},{\"id\":\"msg_2\",\"type\":\"synthetic\"}]}",
      ),
    ),
    (
      "GET /api/session/ses_b/inbox",
      Reply::ok("{\"data\":[{\"type\":\"user\"}]}"),
    ),
    (
      "GET /api/session/ses_gone/inbox",
      Reply::status(
        404, "{\"_tag\":\"SessionNotFoundError\",\"sessionID\":\"ses_gone\",\"message\":\"gone\"}",
      ),
    ),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    let ids = client.inbox("ses_a")
    assert_eq(ids.length(), 2)
    assert_eq(ids[0], "msg_1")
    assert_eq(ids[1], "msg_2")
    let missing = (() => {
      let _ = client.inbox("ses_b")
      false
    })() catch {
      _ => true
    }
    assert_true(missing)
    let gone = (() => {
      let _ = client.inbox("ses_gone")
      ""
    })() catch {
      e =>
        if is_session_not_found(e) && !is_message_not_found(e) {
          "session"
        } else {
          "wrong"
        }
    }
    assert_eq(gone, "session")
    let untagged = (() => {
      let _ = client.inbox("ses_missing")
      ""
    })() catch {
      e =>
        if is_not_found(e) &&
          !is_session_not_found(e) &&
          !is_message_not_found(e) {
          "untagged"
        } else {
          "wrong"
        }
    }
    assert_eq(untagged, "untagged")
  })
}

///|
async test "project_id resolves the cleaned absolute directory" {
  with_fixture(
    "",
    replies([
      (
        "GET /api/location", "{\"directory\":\"/work/repo\",\"project\":{\"id\":\"prj_1\",\"directory\":\"/work/repo\"}}",
      ),
    ]),
    async fn(client, seen, _base) {
      assert_eq(client.project_id("/work/repo/"), "prj_1")
      assert_eq(seen[0].query, "location%5Bdirectory%5D=%2Fwork%2Frepo")
    },
  )
}

///|
async test "project_id rejects malformed responses" {
  let cases : Array[(String, String)] = [
    ("no project", "{\"directory\":\"/work/repo\"}"),
    (
      "blank project", "{\"directory\":\"/work/repo\",\"project\":{\"id\":\"\"}}",
    ),
    (
      "other directory", "{\"directory\":\"/work/other\",\"project\":{\"id\":\"prj_1\"}}",
    ),
    ("missing dir", "{\"project\":{\"id\":\"prj_1\"}}"),
  ]
  for entry in cases {
    let (_name, body) = entry
    let failed = (() => {
      with_fixture("", replies([("GET /api/location", body)]), async fn(
        client,
        _seen,
        _base,
      ) {
        let _ = client.project_id("/work/repo")
      })
      false
    })() catch {
      _ => true
    }
    assert_true(failed)
  }
  let relative = (() => {
    with_fixture("", replies([]), async fn(client, _seen, _base) {
      let _ = client.project_id("relative/repo")
    })
    false
  })() catch {
    _ => true
  }
  assert_true(relative)
}

///|
async test "worktree lists reject bad directories" {
  with_fixture(
    "",
    replies([
      (
        "GET /api/worktree", "[{\"directory\":\"/work/main\"},{\"directory\":\"/work/wt\",\"strategy\":\"git\"}]",
      ),
    ]),
    async fn(client, seen, _base) {
      let worktrees = client.list_worktrees("prj_1")
      assert_eq(worktrees.length(), 2)
      assert_eq(worktrees[0].directory, "/work/main")
      assert_eq(worktrees[1].strategy, "git")
      assert_eq(seen[0].query, "projectID=prj_1")
      let blank = (() => {
        let _ = client.list_worktrees("  ")
        false
      })() catch {
        _ => true
      }
      assert_true(blank)
    },
  )
  let cases : Array[(String, String)] = [
    ("relative", "[{\"directory\":\"work/wt\"}]"),
    ("missing", "[{\"strategy\":\"git\"}]"),
    ("not list", "{\"directory\":\"/work/wt\"}"),
  ]
  for entry in cases {
    let (_name, body) = entry
    let failed = (() => {
      with_fixture("", replies([("GET /api/worktree", body)]), async fn(
        client,
        _seen,
        _base,
      ) {
        let _ = client.list_worktrees("prj_1")
      })
      false
    })() catch {
      _ => true
    }
    assert_true(failed)
  }
}

///|
async test "create_worktree passes the name and returns the directory" {
  with_fixture(
    "",
    replies([
      (
        "POST /api/worktree", "{\"directory\":\"/work/gilir-1\",\"strategy\":\"git\"}",
      ),
    ]),
    async fn(client, seen, _base) {
      let worktree = client.create_worktree("prj_1", "gilir-1")
      assert_eq(worktree.directory, "/work/gilir-1")
      assert_eq(worktree.strategy, "git")
      let body = @json.parse(seen[0].body) catch { _ => fail("body not json") }
      assert_eq(optional_string(body, "projectID").unwrap(), "prj_1")
      assert_eq(optional_string(body, "name").unwrap(), "gilir-1")
      assert_eq(optional_string(body, "from"), None)
      let _ = client.create_worktree("prj_1", "gilir-1", from="/work//repo/./")
      let with_source = @json.parse(seen[1].body)
      assert_eq(optional_string(with_source, "from"), Some("/work/repo"))
    },
  )
  let blank_id = (() => {
    with_fixture("", replies([]), async fn(client, _seen, _base) {
      let _ = client.create_worktree("", "gilir-1")
    })
    false
  })() catch {
    _ => true
  }
  assert_true(blank_id)
  let blank_name = (() => {
    with_fixture("", replies([]), async fn(client, _seen, _base) {
      let _ = client.create_worktree("prj_1", "  ")
    })
    false
  })() catch {
    _ => true
  }
  assert_true(blank_name)
  let relative = (() => {
    with_fixture(
      "",
      replies([("POST /api/worktree", "{\"directory\":\"relative\"}")]),
      async fn(client, _seen, _base) {
        let _ = client.create_worktree("prj_1", "gilir-1")
      },
    )
    false
  })() catch {
    _ => true
  }
  assert_true(relative)
  let refusal = (() => {
    with_fixture(
      "",
      Map([
        (
          "POST /api/worktree",
          Reply::status(
            400, "{\"_tag\":\"WorktreeError\",\"data\":{\"message\":\"not a git repository\"}}",
          ),
        ),
      ]),
      async fn(client, _seen, _base) {
        let _ = client.create_worktree("prj_1", "gilir-1")
      },
    )
    -1
  })() catch {
    e =>
      match e {
        Status(code~, ..) => code
        _ => -2
      }
  }
  assert_eq(refusal, 400)
}

///|
async test "server_pid reads the top-level pid only" {
  with_fixture(
    "",
    replies([
      (
        "GET /api/info", "{\"version\":\"2.4.1\",\"pid\":4242,\"urls\":[],\"paths\":{\"tmp\":\"/tmp\"}}",
      ),
    ]),
    async fn(client, _seen, _base) { assert_eq(client.server_pid(), 4242L) },
  )
  let wrapped = (() => {
    with_fixture(
      "",
      replies([("GET /api/info", "{\"data\":{\"pid\":4242}}")]),
      async fn(client, _seen, _base) { let _ = client.server_pid() },
    )
    false
  })() catch {
    _ => true
  }
  assert_true(wrapped)
}

///|
async test "auth, redirects and response bounds" {
  with_fixture(
    "hunter2",
    Map([
      (
        "GET /api/info",
        Reply::status(
          401, "{\"_tag\":\"UnauthorizedError\",\"message\":\"bad\"}",
        ),
      ),
    ]),
    async fn(client, seen, _base) {
      let message = (() => {
        let _ = client.server_pid()
        ""
      })() catch {
        e => error_message(e)
      }
      assert_eq(seen[0].auth, "Basic b3BlbmNvZGU6aHVudGVyMg==")
      assert_true(message.length() > 0)
      assert_false(message.contains("hunter2"))
      assert_false(message.contains("b3BlbmNvZGU6"))
      let unauthorized = (() => {
        let _ = client.server_pid()
        false
      })() catch {
        e => is_unauthorized(e)
      }
      assert_true(unauthorized)
    },
  )
  with_fixture("", replies([("GET /api/info", "{\"pid\":1}")]), async fn(
    client,
    seen,
    _base,
  ) {
    let _ = client.server_pid()
    assert_eq(seen[0].auth, "")
  })
  with_fixture("", Map([("GET /api/info", Reply::status(302, ""))]), async fn(
    client,
    seen,
    _base,
  ) {
    let failed = (() => {
      let _ = client.server_pid()
      false
    })() catch {
      _ => true
    }
    assert_true(failed)
    assert_eq(seen.length(), 1)
  })
  let big = "{\"pid\":1,\"version\":\"" + "x".repeat(8388608) + "\"}"
  with_fixture("", replies([("GET /api/info", big)]), async fn(
    client,
    _seen,
    _base,
  ) {
    let message = (() => {
      let _ = client.server_pid()
      ""
    })() catch {
      e => error_message(e)
    }
    assert_true(message.contains("exceeds"))
  })
}

///|
async test "the response cap is exact" {
  let at_limit = "x".repeat(8388608)
  with_fixture("", replies([("GET /api/info", at_limit)]), async fn(
    client,
    _seen,
    _base,
  ) {
    // At exactly the cap the body is read, then rejected as not JSON: the read
    // itself must not fail with "exceeds".
    let message = (() => {
      let _ = client.server_pid()
      ""
    })() catch {
      e => error_message(e)
    }
    assert_true(message.contains("malformed response"))
    assert_false(message.contains("exceeds"))
  })
}

///|
async test "a body one byte over the cap is refused" {
  let over = "{\"pid\":1}" + "x".repeat(8388608)
  with_fixture("", replies([("GET /api/info", over)]), async fn(
    client,
    _seen,
    _base,
  ) {
    let message = (() => {
      let _ = client.server_pid()
      ""
    })() catch {
      e => error_message(e)
    }
    assert_true(message.contains("exceeds"))
  })
}

///|
async test "a Content-Length response body is decoded" {
  // The fixture always sends a Content-Length; chunked, close-delimited and
  // bodiless framing are exercised against a raw peer in `wire_wbtest.mbt`.
  let body = "{\"pid\":4242}"
  with_fixture("", replies([("GET /api/info", body)]), async fn(
    client,
    _seen,
    _base,
  ) {
    assert_eq(client.server_pid(), 4242L)
  })
}

///|
async test "a 403 is a plain server error, not an auth failure" {
  with_fixture(
    "",
    Map([
      (
        "GET /api/info",
        Reply::status(403, "{\"_tag\":\"Forbidden\",\"message\":\"no\"}"),
      ),
    ]),
    async fn(client, _seen, _base) {
      let not_auth = (() => {
        let _ = client.server_pid()
        false
      })() catch {
        e => !is_unauthorized(e) && is_not_found(e) == false
      }
      assert_true(not_auth)
    },
  )
}

///|
async test "a 200 with a non-JSON body is a malformed response" {
  with_fixture("", replies([("GET /api/info", "<html>not json</html>")]), async fn(
    client,
    _seen,
    _base,
  ) {
    let message = (() => {
      let _ = client.server_pid()
      ""
    })() catch {
      e => error_message(e)
    }
    assert_true(message.contains("malformed response"))
  })
}

///|
async test "a slow reply trips the timeout" {
  let table : Map[String, Reply] = Map([
    ("GET /api/info", { status: 200, body: "{\"pid\":1}", delay_ms: 400, }),
  ])
  with_fixture("", table, async fn(client, _seen, _base) {
    let fast : Client = { ..client, timeout_ms: 50, }
    let was_unreachable = (() => {
      let _ = fast.server_pid()
      false
    })() catch {
      e => is_unreachable(e)
    }
    assert_true(was_unreachable)
  })
}

///|
test "the loopback guard refuses any non-loopback candidate" {
  let good = @socket.Addr::parse("127.0.0.1:4096") catch { _ => fail("parse") }
  let also_good = @socket.Addr::parse("[::1]:4096") catch { _ => fail("parse") }
  let bad = @socket.Addr::parse("10.0.0.1:4096") catch { _ => fail("parse") }
  // All loopback: admitted.
  let admitted = admit_loopback_candidates(
    [good, also_good],
    "GET",
    "/api/info",
  ) catch {
    _ => fail("all-loopback set was refused")
  }
  assert_eq(admitted.length(), 2)
  // One public address in the set refuses the whole set, even when a loopback
  // address comes first: the guard does not just check the first candidate.
  let refused = (() => {
    let _ = admit_loopback_candidates([good, bad], "GET", "/api/info")
    false
  })() catch {
    e => error_message(e).contains("refusing non-loopback address 10.0.0.1")
  }
  assert_true(refused)
}

///|
async test "a closed port is unreachable" {
  // Bind then immediately resolve a port no one listens on.
  let client = Client::new("http://127.0.0.1:1", "") catch {
    _ => fail("build")
  }
  let was_unreachable = (() => {
    let _ = client.server_pid()
    false
  })() catch {
    e => is_unreachable(e)
  }
  assert_true(was_unreachable)
}

///|
async test "GET requests carry no body headers" {
  with_fixture("", replies([("GET /api/info", "{\"pid\":1}")]), async fn(
    client,
    seen,
    _base,
  ) {
    let _ = client.server_pid()
    assert_eq(seen[0].content_type, "")
    assert_eq(seen[0].content_length, "")
    assert_eq(seen[0].verb, "GET")
  })
}

///|
async test "requests reach a lowercase loopback origin and carry its host" {
  with_fixture("", replies([("GET /api/info", "{\"pid\":7}")]), async fn(
    client,
    seen,
    base,
  ) {
    // The same fixture, addressed through an upper-case URL.
    let authority = base[7:].to_owned()
    let port = match authority.find(":") {
      Some(index) => authority[index + 1:].to_owned()
      None => fail("bad base")
    }
    let upper = Client::new("HTTP://127.0.0.1:" + port, "") catch {
      _ => fail("upper-case URL rejected")
    }
    assert_eq(upper.url(), base)
    assert_eq(upper.server_pid(), 7L)
    assert_eq(seen.length(), 1)
    assert_eq(seen[0].host, "127.0.0.1:" + port)
    ignore(client)
  })
}
