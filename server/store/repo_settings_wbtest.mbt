///|
/// Per-repository settings: defaults, setting/replacing/clearing every field,
/// path and number validation, cascade removal, persistence, and the rule that
/// env file contents never leave the explicit settings read.

///|
fn settings_repo(
  store : Store,
  project_id : Int64,
  path : String,
) -> Repo raise @protocol.AppError {
  store.register_repo_root("user", Some(project_id), path)
}

///|
fn settings_error(f : () -> Unit raise @protocol.AppError) -> @protocol.AppError? {
  f() catch {
    error => return Some(error)
  }
  None
}

///|
fn settings_activity(
  store : Store,
  kind : String,
) -> Array[@domain.Activity] raise @protocol.AppError {
  store.activity_after(0L, 1000).filter(fn(item) { item.kind == kind })
}

///|
test "repository settings set, replace and clear every field" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "Settings")
  let repo = settings_repo(store, project.id, "/srv/settings")

  let initial = store.repo_settings(repo.id)
  assert_eq(initial.setup, "")
  assert_eq(initial.cpu, None)
  assert_eq(initial.memory, None)
  assert_eq(initial.disk, None)
  assert_eq(initial.env_files.length(), 0)

  let set : @domain.RepoSettingsPatch = {
    setup: @domain.SetTo("make setup"),
    cpu: @domain.SetTo(2.0),
    memory: @domain.SetTo(4.5),
    disk: @domain.SetTo(20.0),
    env_files: [
      { path: "./apps//api/.env", content: "PORT=3000\n" },
      { path: ".env", content: "KEY=one\n" },
    ],
    remove_env_files: [],
  }
  store.update_repo_settings("user", repo.id, set)
  let stored = store.repo_settings(repo.id)
  assert_eq(stored.setup, "make setup")
  assert_eq(stored.cpu, Some(2.0))
  assert_eq(stored.memory, Some(4.5))
  assert_eq(stored.disk, Some(20.0))
  assert_eq(stored.env_files.map(fn(file) { file.path }), [
    ".env", "apps/api/.env",
  ])
  assert_eq(stored.env_files[0].content, "KEY=one\n")
  assert_eq(stored.env_files[1].content, "PORT=3000\n")
  let events = settings_activity(store, "repo.settings_changed")
  assert_eq(events.length(), 1)
  assert_eq(
    events[0].data,
    @json.Json::object({
      "repo_id": @json.Json::number(repo.id.to_double()),
      "fields": @json.Json::array([
        @json.Json::string("cpu"),
        @json.Json::string("disk"),
        @json.Json::string("env_files"),
        @json.Json::string("memory"),
        @json.Json::string("setup"),
      ]),
      "env_paths": @json.Json::array([
        @json.Json::string(".env"),
        @json.Json::string("apps/api/.env"),
      ]),
    }),
  )

  let replace : @domain.RepoSettingsPatch = {
    setup: @domain.SetTo("make dev"),
    cpu: @domain.SetTo(1.5),
    memory: @domain.SetTo(8.0),
    disk: @domain.SetTo(40.0),
    env_files: [
      { path: ".env", content: "KEY=two\n" },
      { path: "apps/api/.env", content: "PORT=4000\n" },
    ],
    remove_env_files: [],
  }
  store.update_repo_settings("user", repo.id, replace)
  let replaced = store.repo_settings(repo.id)
  assert_eq(replaced.setup, "make dev")
  assert_eq(replaced.cpu, Some(1.5))
  assert_eq(replaced.memory, Some(8.0))
  assert_eq(replaced.disk, Some(40.0))
  assert_eq(replaced.env_files[0].content, "KEY=two\n")
  assert_eq(replaced.env_files[1].content, "PORT=4000\n")
  assert_eq(settings_activity(store, "repo.settings_changed").length(), 2)

  // Re-sending identical values is a silent no-op without an event.
  let cursor = store.latest_activity_id()
  let noop : @domain.RepoSettingsPatch = {
    setup: @domain.Keep,
    cpu: @domain.Keep,
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [
      { path: ".env", content: "KEY=two\n" },
      { path: "apps/api/.env", content: "PORT=4000\n" },
    ],
    remove_env_files: ["missing.env"],
  }
  store.update_repo_settings("user", repo.id, noop)
  assert_eq(store.latest_activity_id(), cursor)

  // Clearing each scalar independently leaves the others alone.
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Clear,
    cpu: @domain.Keep,
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [],
    remove_env_files: [],
  })
  assert_eq(store.repo_settings(repo.id).setup, "")
  assert_eq(store.repo_settings(repo.id).cpu, Some(1.5))
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Keep,
    cpu: @domain.Clear,
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [],
    remove_env_files: [],
  })
  assert_eq(store.repo_settings(repo.id).cpu, None)
  assert_eq(store.repo_settings(repo.id).memory, Some(8.0))
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Keep,
    cpu: @domain.Keep,
    memory: @domain.Clear,
    disk: @domain.Keep,
    env_files: [],
    remove_env_files: [],
  })
  assert_eq(store.repo_settings(repo.id).memory, None)
  assert_eq(store.repo_settings(repo.id).disk, Some(40.0))
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Keep,
    cpu: @domain.Keep,
    memory: @domain.Keep,
    disk: @domain.Clear,
    env_files: [],
    remove_env_files: [],
  })
  let cleared = store.repo_settings(repo.id)
  assert_eq(cleared.disk, None)
  assert_eq(cleared.env_files.length(), 2)

  // Env paths clear one at a time, and the last removal leaves no row.
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Keep,
    cpu: @domain.Keep,
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [],
    remove_env_files: [".env"],
  })
  assert_eq(store.repo_settings(repo.id).env_files.map(fn(file) {
    file.path
  }), ["apps/api/.env"])
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Keep,
    cpu: @domain.Keep,
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [],
    remove_env_files: ["apps/api/.env"],
  })
  assert_eq(store.repo_settings(repo.id).env_files.length(), 0)
  // The optional scalar row is removed once every scalar is clear too.
  store.update_repo_settings("user", repo.id, {
    setup: @domain.Clear,
    cpu: @domain.Clear,
    memory: @domain.Clear,
    disk: @domain.Clear,
    env_files: [],
    remove_env_files: [],
  })
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM repo_settings WHERE repo_id = " +
      repo.id.to_string(),
      "scalar row",
    ),
    0L,
  )
  assert_eq(store.repo_settings(repo.id), @domain.empty_repo_settings(repo.id))
}

///|
test "repository settings reject bad paths and numbers without partial writes" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "Validation")
  let repo = settings_repo(store, project.id, "/srv/validation")
  store.update_repo_settings("user", repo.id, {
    setup: @domain.SetTo("make dev"),
    cpu: @domain.SetTo(2.0),
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [{ path: ".env", content: "A=1\n" }],
    remove_env_files: [],
  })
  let before = store.repo_settings(repo.id)
  let cursor = store.latest_activity_id()

  // A valid scalar alongside an unsafe path writes neither.
  for bad in [
    "/etc/passwd", "../outside.env", "a/../../outside.env", "C:/env",
    "a\\b.env", ".", "", "   ", "dir/", "a/.",
  ] {
    let refused = settings_error(() => {
      store.update_repo_settings("user", repo.id, {
        setup: @domain.SetTo("changed"),
        cpu: @domain.SetTo(99.0),
        memory: @domain.Keep,
        disk: @domain.Keep,
        env_files: [{ path: bad, content: "BAD=1\n" }],
        remove_env_files: [],
      })
    })
    assert_true(
      refused is Some(@protocol.Invalid(_)),
      msg="expected path to be rejected: \{bad}",
    )
  }
  for bad in ["", "/abs", "../up", "C:/drive", "dir/"] {
    let refused = settings_error(() => {
      store.update_repo_settings("user", repo.id, {
        setup: @domain.Keep,
        cpu: @domain.Keep,
        memory: @domain.Keep,
        disk: @domain.Keep,
        env_files: [],
        remove_env_files: [bad],
      })
    })
    assert_true(
      refused is Some(@protocol.Invalid(_)),
      msg="expected remove path to be rejected: \{bad}",
    )
  }
  assert_true(
    settings_error(() => {
      store.update_repo_settings("user", repo.id, {
        setup: @domain.Keep,
        cpu: @domain.SetTo(0.0),
        memory: @domain.Keep,
        disk: @domain.Keep,
        env_files: [],
        remove_env_files: [],
      })
    })
      is Some(@protocol.Invalid("cpu must be a positive number")),
  )
  assert_true(
    settings_error(() => {
      store.update_repo_settings("user", repo.id, {
        setup: @domain.Keep,
        cpu: @domain.Keep,
        memory: @domain.SetTo(-1.0),
        disk: @domain.Keep,
        env_files: [],
        remove_env_files: [],
      })
    })
      is Some(@protocol.Invalid("memory must be a positive number")),
  )
  assert_true(
    settings_error(() => {
      store.update_repo_settings("user", repo.id, {
        setup: @domain.Keep,
        cpu: @domain.Keep,
        memory: @domain.Keep,
        disk: @domain.SetTo(0.25),
        env_files: [{ path: ".env", content: "A=1\n" }],
        remove_env_files: [".env"],
      })
    })
      is Some(@protocol.Invalid(message)) && message.contains("both set and removed"),
  )
  assert_true(
    settings_error(() => {
      store.update_repo_settings("user", repo.id, {
        setup: @domain.Keep,
        cpu: @domain.Keep,
        memory: @domain.Keep,
        disk: @domain.Keep,
        env_files: [
          { path: ".env", content: "A=1\n" },
          { path: "./.env", content: "A=2\n" },
        ],
        remove_env_files: [],
      })
    })
      is Some(@protocol.Invalid(message)) && message.contains("duplicate env file path"),
  )
  assert_true(
    settings_error(() => {
      store.update_repo_settings(" ", repo.id, {
        setup: @domain.Keep,
        cpu: @domain.Keep,
        memory: @domain.Keep,
        disk: @domain.Keep,
        env_files: [],
        remove_env_files: [],
      })
    })
      is Some(@protocol.Invalid("actor must be non-empty")),
  )
  assert_eq(store.repo_settings(repo.id), before)
  assert_eq(store.latest_activity_id(), cursor)
}

///|
test "env file contents stay out of repo list, task show, feeds and raw rows" {
  let store = Store::open(":memory:")
  defer store.close()
  let project = store.create_project("user", "Privacy")
  let repo = settings_repo(store, project.id, "/srv/privacy")
  let task = store.create_task("user", {
    project_id: None,
    repo_id: repo.id,
    title: "Uses settings",
    body: "body",
    status: Some(Todo),
    priority: None,
  })
  let sentinel = "GILIR70_CONTENT_SENTINEL_8f31"
  store.update_repo_settings("user", repo.id, {
    setup: @domain.SetTo("setup " + sentinel),
    cpu: @domain.SetTo(2.0),
    memory: @domain.SetTo(4.0),
    disk: @domain.SetTo(20.0),
    env_files: [
      { path: ".env", content: "API_KEY=" + sentinel + "\n" },
      { path: "apps/api/.env", content: "TOKEN=" + sentinel + "\n" },
    ],
    remove_env_files: [],
  })
  // The explicit settings read is the one place the contents appear.
  let settings_text = @domain.repo_settings_json(
    store.repo_settings(repo.id),
  ).stringify()
  assert_true(settings_text.contains(sentinel))

  // Repository list output is unchanged and carries no settings.
  let repos_text = @json.Json::array(
    store.list_repos(None).map(fn(item) { @domain.repo_json(item) }),
  ).stringify()
  assert_false(repos_text.contains(sentinel))
  assert_false(repos_text.contains("API_KEY"))

  // Task show and list output stay content-free.
  let detail_text = @protocol.task_detail_json(store.show(task.id)).stringify()
  assert_false(detail_text.contains(sentinel))
  let task_text = @domain.task_json(store.task_by_id(task.id)).stringify()
  assert_false(task_text.contains(sentinel))

  // Activity and SSE envelopes contain no contents.
  let activity = store.activity_after(0L, 1000)
  let settings_events = activity.filter(fn(item) {
    item.kind == "repo.settings_changed"
  })
  assert_eq(settings_events.length(), 1)
  assert_true(settings_events[0].data.stringify().contains(".env"))
  for item in activity {
    assert_false(@domain.activity_json(item).stringify().contains(sentinel))
    assert_false(item.data.stringify().contains(sentinel))
  }
  for envelope in store.event_envelopes(0L, 1000) {
    assert_false(envelope.stringify().contains(sentinel))
  }

  // Raw persisted rows cannot hide a read-time filter leak.
  for table in ["activity", "events"] {
    let stmt = store.prepare("SELECT data FROM " + table)
    let failure = try {
      while stmt.step() {
        let data = column_text(stmt, 0)
        if data.contains(sentinel) {
          fail("sentinel persisted in " + table)
        }
      }
      None
    } catch {
      error => Some(error)
    }
    Store::finalize(stmt)
    match failure {
      Some(error) => raise error
      None => ()
    }
  }
}

///|
test "repository settings cascade on removal and survive failed removal" {
  let store = Store::open(":memory:")
  defer store.close()
  let project_a = store.create_project("user", "A")
  let project_b = store.create_project("user", "B")
  let repo = settings_repo(store, project_a.id, "/srv/cascade")
  let _ = store.link_repo("user", repo.id, project_b.id)
  store.update_repo_settings("user", repo.id, {
    setup: @domain.SetTo("make dev"),
    cpu: @domain.SetTo(2.0),
    memory: @domain.Keep,
    disk: @domain.Keep,
    env_files: [{ path: ".env", content: "A=1\n" }],
    remove_env_files: [],
  })
  // Settings belong to the repository, so both projects see the same values.
  assert_eq(store.list_repos(Some(project_a.id))[0].id, repo.id)
  assert_eq(store.list_repos(Some(project_b.id))[0].id, repo.id)

  let task = store.create_task("user", {
    project_id: Some(project_a.id),
    repo_id: repo.id,
    title: "blocks removal",
    body: "",
    status: None,
    priority: None,
  })
  assert_true(
    settings_error(() => { store.remove_repo("user", repo.id) })
      is Some(@protocol.Conflict(_)),
  )
  assert_eq(store.repo_settings(repo.id).setup, "make dev")
  assert_eq(store.repo_settings(repo.id).env_files.length(), 1)

  store.delete_task("user", task.id)
  store.remove_repo("user", repo.id)
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM repo_settings WHERE repo_id = " + repo.id.to_string(),
      "scalar rows",
    ),
    0L,
  )
  assert_eq(
    store.query_int(
      "SELECT count(*) FROM repo_env_files WHERE repo_id = " + repo.id.to_string(),
      "env rows",
    ),
    0L,
  )
  assert_true(
    settings_error(() => { ignore(store.repo_settings(repo.id)) })
      is Some(@protocol.NotFound(_)),
  )
}

///|
async test "repository settings persist across reopen" {
  let dir = @fs.tmpdir(prefix="gilir-settings-persist-")
  defer @fs.rmdir(dir, recursive=true)
  let path = dir + "/store.sqlite"
  let store = Store::open(path)
  let project = store.create_project("user", "Persist")
  let repo = settings_repo(store, project.id, "/srv/persist")
  store.update_repo_settings("user", repo.id, {
    setup: @domain.SetTo("bun install"),
    cpu: @domain.SetTo(1.5),
    memory: @domain.SetTo(8.0),
    disk: @domain.SetTo(30.0),
    env_files: [{ path: "apps/api/.env", content: "PORT=3000\r\n" }],
    remove_env_files: [],
  })
  store.close()
  let reopened = Store::open(path)
  defer reopened.close()
  let stored = reopened.repo_settings(repo.id)
  assert_eq(stored.setup, "bun install")
  assert_eq(stored.cpu, Some(1.5))
  assert_eq(stored.memory, Some(8.0))
  assert_eq(stored.disk, Some(30.0))
  assert_eq(stored.env_files.length(), 1)
  assert_eq(stored.env_files[0].path, "apps/api/.env")
  assert_eq(stored.env_files[0].content, "PORT=3000\r\n")
}
