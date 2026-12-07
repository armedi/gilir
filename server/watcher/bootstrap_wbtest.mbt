///|
/// Watcher bootstrap scenario tests against an in-process fake OpenCode. They
/// mirror main's `watcher_test.go` cases, asserting the port's observable
/// outcomes: what was sent, what the task became, and what the next tick did.

///|
/// A store with one project and a real repository directory, plus the fake
/// server serving it.
pub(all) struct WatcherEnv {
  store : @store.Store
  oc : FakeOC
  repo : String
  tasks : Array[@domain.TaskId]
}

///|
async fn watcher_env(
  dir : String,
  task_count : Int32,
  max_concurrency : Int32,
) -> WatcherEnv raise Error {
  make_directory(dir + "/repo")
  let (code, output) = @process.collect_output_merged("git", [
    "init",
    "-q",
    dir + "/repo",
  ])
  assert_eq(code, 0, msg=output.text())
  let store = @store.Store::open(dir + "/store.sqlite")
  let project = store.create_project("user", "W")
  let repo = store.add_repo("user", Some(project.id), dir + "/repo")
  let tasks : Array[@domain.TaskId] = []
  for i = 0; i < task_count; i = i + 1 {
    let task = store.create_task("user", {
      project_id: None,
      repo_id: repo.id,
      title: "secret title " + i.to_string(),
      body: "secret body",
      status: Some(@domain.Todo(@domain.Queued)),
      priority: None,
    })
    tasks.push(task.id)
  }
  let _ = store.update_queue_settings("user", None, Some(max_concurrency))
  let oc = FakeOC::new(dir + "/worktrees", repo.path)
  make_directory(dir + "/worktrees")
  return { store, oc, repo: repo.path, tasks, }
}

///|
/// Run `body` with the fake server listening and a client bound to it. The
/// client is passed in because `Client` is built once per tick in production;
/// tests rebuild it against the fake's address.
async fn with_fake(
  env : WatcherEnv,
  body : async (@opencode.Client) -> Unit,
) -> Unit {
  let oc = env.oc
  let server = @http.Server::Server(@socket.Addr::parse("127.0.0.1:0"))
  let port = server.addr.port()
  let base = "http://127.0.0.1:" + port.to_string()
  @async.with_task_group(async fn(group) {
    group.spawn_bg(no_wait=true, async fn() {
      server.run_forever(async fn(request, request_body, connection) {
        let text = match (Some(request_body.read_all()) catch { _ => None }) {
          Some(data) => data.text() catch { _ => "" }
          None => ""
        }
        let payload = if text.trim().length() > 0 {
          @json.parse(text) catch {
            _ => @json.null
          }
        } else {
          @json.null
        }
        let (code, reply) = oc.handle(
          method_name(request.meth),
          request.path,
          payload,
        )
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        headers[@http.CaseInsensitiveString("content-type")] = "application/json"
        connection.send_response(code, "X", extra_headers=headers)
        connection..write(reply.stringify()).end_response() catch {
          _ => ()
        }
      }) catch {
        _ => ()
      }
    })
    let client = @opencode.Client::new(base, "")
    body(client)
    server.close()
  })
}

///|
fn method_name(verb : @http.RequestMethod) -> String {
  match verb {
    Get => "GET"
    Post => "POST"
    Put => "PUT"
    Patch => "PATCH"
    Delete => "DELETE"
    Head => "HEAD"
    Options => "OPTIONS"
    Connect => "CONNECT"
    Trace => "TRACE"
  }
}

///|
async fn run_tick(
  watcher : Watcher,
  env : WatcherEnv,
  client : @opencode.Client,
) -> @domain.WatcherPlan raise Error {
  watcher.tick(env.store, client)
}

///|
fn env_status(
  env : WatcherEnv,
  index : Int32,
) -> @domain.TaskStatus raise Error {
  env.store.show(env.tasks[index]).task.status
}

///|
async test "a bootstrap links before prompting and sends main's prompt" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-boot-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 1)
    let prompt = env.oc.prompts[0]
    // The message id is derived from the attempt id, i.e. the session id
    // without its `ses_gilir_` prefix.
    assert_eq(
      prompt.message_id,
      "msg_gilir_" + prompt.session_id[10:].to_owned(),
    )
    // The prompt links the agent's actor and points at the session, not at
    // any server URL.
    assert_true(
      prompt.text.contains(
        "Work on GILIR-1. Run `gilir skill` before starting.",
      ),
    )
    assert_true(prompt.text.contains("<task id=\"GILIR-1\">"))
    assert_true(prompt.text.contains("--actor \"agent:ses_gilir_"))
    assert_false(prompt.text.contains("GILIR_URL="))
    // The session title is Gilir's, and the session is already linked.
    let session = env.oc.sessions.get(prompt.session_id).unwrap()
    assert_eq(session.title, "Gilir task GILIR-1")
  })
}

///|
async test "an uncertain prompt retries the same message id and holds its slot" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-uncertain-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 2, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    env.oc.prompt_fault = "503"
    let failed = try {
      let _ = run_tick(watcher, env, client)
      false
    } catch {
      _ => true
    }
    assert_true(failed)
    // The task stays starting and the attempt is uncertain, holding the slot.
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Starting))
    assert_eq(env.oc.prompts.length(), 0)
    assert_true(watcher.uncertain.length() == 1)
    // The second task never starts while the slot is held.
    let _ = run_tick(watcher, env, client) catch { _ => fail("retry") }
    assert_eq(env.oc.prompts.length(), 1)
    assert_eq(env.oc.prompt_attempts, 2)
    assert_eq(
      env.oc.prompts[0].message_id,
      "msg_gilir_" + env.oc.prompts[0].session_id[10:].to_owned(),
    )
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Running))
    assert_true(watcher.uncertain.length() == 0)
  })
}

///|
async test "a definitive prompt refusal fails the task" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-refused-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    env.oc.prompt_fault = "400"
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env_status(env, 0), @domain.Failed)
    let detail = env.store.show(env.tasks[0]).task.status_detail
    assert_true(detail.contains("OpenCode rejected send prompt"))
  })
}

///|
async test "an auth or rate-limit refusal is retried, not failed" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-retry-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    for fault in ["401", "429"] {
      env.oc.prompt_fault = fault
      let _ = try {
        let _ = run_tick(watcher, env, client)
        Some(())
      } catch {
        _ => None
      }
      assert_eq(env_status(env, 0), @domain.InProgress(@domain.Starting))
    }
    let _ = run_tick(watcher, env, client) catch { _ => fail("retry") }
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Running))
  })
}

///|
async test "a prompt 401 refreshes credentials and retries the same bootstrap" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-prompt-auth-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1)
  defer env.store.close()
  with_fake(env, async fn(client) {
    let reads = Ref(0)
    let discovery : @opencode.Discovery = {
      url: () => client.url(),
      password: () => {
        reads.val = reads.val + 1
        if reads.val == 1 {
          "old"
        } else {
          "new"
        }
      },
    }
    let connector = @opencode.Connector::new(Some(discovery), {
      url: None,
      password: None,
    })
    env.oc.prompt_fault = "401"
    let status = Watcher::new().tick_once(env.store, connector)
    assert_eq(status.error, "")
    assert_eq(reads.val, 2)
    assert_eq(env.oc.prompt_attempts, 2)
    assert_eq(env.oc.worktree_requests.length(), 1)
    assert_eq(env.oc.sessions.length(), 1)
    let attempt = env.store.list_open_attempts()[0]
    assert_eq(
      env.oc.prompts[0].message_id,
      @domain.attempt_message_id(attempt.id),
    )
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Running))
  })
}

///|
async test "a pre-existing session in another directory fails closed" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-dirmismatch-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  let attempt = env.store.reserve("http://placeholder", 4242L).unwrap()
  let session_id = @domain.attempt_session_id(attempt.id)
  env.oc.sessions[session_id] = {
    id: session_id,
    parent: "",
    title: "old",
    directory: "/somewhere/else",
    running: false,
    idle_at: 0L,
    outcome: "",
    delivered: Map([]),
    inbox: [],
  }
  with_fake(env, async fn(client) {
    // The reserved attempt is bound to the fake's pid and URL, so re-point it.
    let _ = env.store.exec(
      "UPDATE dispatch_attempts SET server_url = '" +
      client.url() +
      "' WHERE id = '" +
      attempt.id +
      "'",
    )
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    let detail = env.store.show(env.tasks[0])
    assert_eq(detail.task.status, @domain.Failed)
    assert_true(detail.task.status_detail.contains("exists in"))
    assert_eq(env.oc.prompts.length(), 0)
  })
}

///|
async test "a manual move before the prompt abandons the attempt" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-moved-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    // Move the task to backlog at the moment the session is created: the
    // bootstrap's second gate must see it and abandon before prompting.
    let hook : (String) -> Unit = fn(path) {
      if path == "/api/session" {
        let _ = try {
          let _ = env.store.update_task("alice", env.tasks[0], {
            title: None,
            body: None,
            priority: None,
            repo_id: None,
            status: Some(Leaf(@domain.Backlog)),
            message: None,
          })
          Some(())
        } catch {
          _ => None
        }
      }
    }
    env.oc.on_request = hook
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 0)
    assert_eq(env_status(env, 0), @domain.Backlog)
    assert_eq(env.store.list_open_attempts().length(), 0)
  })
}

///|
async test "a paused queue is re-checked before the prompt" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-paused-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let hook : (String) -> Unit = fn(path) {
      if path == "/api/session" {
        let _ = try {
          let _ = env.store.update_queue_settings("alice", Some(true), None)
          Some(())
        } catch {
          _ => None
        }
      }
    }
    env.oc.on_request = hook
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 0)
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Starting))
    // Unpausing resumes the same attempt and sends.
    let _ = env.store.update_queue_settings("alice", Some(false), None)
    env.oc.on_request = fn(_path) { () }
    let _ = run_tick(watcher, env, client) catch { _ => fail("resume") }
    assert_eq(env.oc.prompts.length(), 1)
  })
}

///|
async test "a running session is followed, not prompted or recreated" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-busy-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  // A task whose recorded worktree already holds a running session from an
  // earlier attempt: the tick must observe it, not create another worktree,
  // session or prompt.
  make_directory(dir + "/repo/wt")
  let attempt = env.store.reserve("http://placeholder", 4242L).unwrap()
  let _ = env.store.set_task_worktree(attempt.id, dir + "/repo/wt")
  let session_id = @domain.attempt_session_id(attempt.id)
  // The session was created and linked before this tick, and is already
  // running: the bootstrap must follow it rather than send a second prompt.
  let _ = env.store.link_session(
    attempt.id,
    session_id,
    "http://oc/session/" + session_id,
    dir + "/repo/wt",
  )
  env.oc.sessions[session_id] = {
    id: session_id,
    parent: "",
    title: "started early",
    directory: dir + "/repo/wt",
    running: true,
    idle_at: 0L,
    outcome: "",
    delivered: Map([]),
    inbox: [],
  }
  env.oc.active[session_id] = true
  with_fake(env, async fn(client) {
    let _ = env.store.exec(
      "UPDATE dispatch_attempts SET server_url = '" +
      client.url() +
      "' WHERE id = '" +
      attempt.id +
      "'",
    )
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 0)
    assert_eq(env.oc.worktree_requests.length(), 0)
    // Exactly the one session the test seeded; nothing new was created.
    assert_eq(env.oc.sessions.length(), 1)
    // A running tree without a receipt is someone else's turn. It holds the
    // slot but does not acknowledge the task prompt.
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Starting))
  })
}

///|
async test "a tree that starts during bootstrap is seen before the prompt" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-active-race-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1)
  defer env.store.close()
  with_fake(env, async fn(client) {
    env.oc.on_request = fn(path) {
      if path == "/api/session/active" {
        for id, session in env.oc.sessions {
          session.running = true
          env.oc.active[id] = true
        }
      }
    }
    let _ = run_tick(Watcher::new(), env, client)
    assert_eq(env.oc.sessions.length(), 1)
    assert_eq(env.oc.prompt_attempts, 0)
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Starting))
  })
}

///|
async test "worktree creation sends the repository as from" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-from-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.worktree_requests.length(), 1)
    assert_eq(env.oc.worktree_requests[0].from, env.repo)
  })
}

///|
async test "a missing recorded worktree fails closed with the restore hint" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-nomissing-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  // Dispatch once so a worktree is recorded, then delete it.
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    let worktree = env.store.task_worktree(env.tasks[0]).unwrap()
    // Let the first run finish so the next tick does not re-attach its session.
    let sid = env.oc.prompts[0].session_id
    env.oc.active[sid] = false
    env.oc.sessions[sid].running = false
    @fs.rmdir(worktree, recursive=true) catch {
      _ => ()
    }
    // Close the run and requeue the task, as a completed review cycle does, so
    // a fresh attempt reuses the recorded worktree and finds it gone.
    let task = env.store.show(env.tasks[0])
    let attempt = task.attempt.unwrap()
    ignore(
      env.store.update_task("alice", task.task.id, {
        title: None,
        body: None,
        priority: None,
        repo_id: None,
        status: Some(Leaf(@domain.InReview)),
        message: None,
      }),
    )
    env.store.finish_attempt(attempt.id, Success, "OpenCode session finished")
    ignore(env.store.review("alice", task.task.id, false, Some("try again")))
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick2") }
    let detail = env.store.show(env.tasks[0])
    assert_eq(detail.task.status, @domain.Failed)
    assert_true(detail.task.status_detail.contains(worktree))
    assert_true(detail.task.status_detail.contains("worktree add --detach"))
  })
}

///|
async test "two stranded attempts are recovered one per tick and only unpaused" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-recovery-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 2, 2) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    // Two reservations bound to this server, as a crash between reserve and
    // prompt would leave them.
    let first = env.store.reserve(client.url(), env.oc.pid).unwrap()
    let second = env.store.reserve(client.url(), env.oc.pid).unwrap()
    assert_true(first.id != second.id)
    let _ = env.store.update_queue_settings("alice", Some(true), None)
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("paused tick") }
    assert_eq(env.oc.worktree_requests.length(), 0)
    // Unpaused, at most one is bootstrapped per tick.
    let _ = env.store.update_queue_settings("alice", Some(false), None)
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick2") }
    assert_eq(env.oc.prompts.length(), 1)
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick3") }
    assert_eq(env.oc.prompts.length(), 2)
  })
}

///|
async test "a stale prompt claim from an earlier process is resent" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-stale-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let attempt = env.store.reserve(client.url(), env.oc.pid).unwrap()
    // A crash after claiming but before sending leaves the claim set. Resending
    // the same message id is idempotent, so the attempt must not stall.
    assert_true(env.store.claim_prompt(attempt.id))
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 1)
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Running))
  })
}

///|
async test "a real unblock carries its note into the next prompt" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-unblock-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  // Block the queued task, then unblock it with a note: the dispatcher must
  // carry exactly that note, through the port's real comment/status ordering.
  let _ = env.store.block("alice", env.tasks[0], "hold for a decision")
  let _ = env.store.unblock(
    "alice",
    env.tasks[0],
    Some("Use <new-api> & keep going"),
  )
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 1)
    let text = env.oc.prompts[0].text
    assert_true(
      text.contains(
        "<unblock_note>\nUse &lt;new-api> &amp; keep going\n</unblock_note>",
      ),
    )
    assert_false(text.contains("hold for a decision"))
  })
}

///|
async test "an unblock without a note sends no unblock tag" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-unblock-empty-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  let _ = env.store.block("alice", env.tasks[0], "hold")
  let _ = env.store.unblock("alice", env.tasks[0], None)
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick") }
    assert_eq(env.oc.prompts.length(), 1)
    assert_false(env.oc.prompts[0].text.contains("<unblock_note>"))
  })
}

///|
async test "a prompt that landed despite a lost response becomes running" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-landed-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 2, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    env.oc.prompt_fault = "503-after"
    let _ = try {
      let _ = run_tick(watcher, env, client)
      Some(())
    } catch {
      _ => None
    }
    // The first send failed, but the server actually accepted the message and
    // the session is running: the next tick must follow it, not resend or
    // leave the task stuck in starting.
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick2") }
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Running))
    assert_eq(env.oc.prompt_attempts, 1)
    assert_true(watcher.uncertain.length() == 0)
  })
}

///|
async test "a human move after an unconfirmed delivery keeps the live attempt" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-lost-move-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1)
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    env.oc.prompt_fault = "503-after"
    try run_tick(watcher, env, client) catch {
      @opencode.OpenCodeError::Status(code=503, ..) => ()
      error => raise error
    } noraise {
      _ => fail("expected a lost response")
    }
    let task_id = env.tasks[0]
    let attempt_id = env.store.show(task_id).attempt.unwrap().id
    let _ = env.store.block("alice", task_id, "wait for a person")
    let _ = run_tick(watcher, env, client)
    let detail = env.store.show(task_id)
    assert_eq(detail.task.status, @domain.Blocked(@domain.Manual))
    assert_eq(detail.attempt.unwrap().id, attempt_id)
    assert_eq(env.oc.prompt_attempts, 1)
  })
}

///|
async test "a human move during the prompt wins over its acknowledgement" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-ack-move-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1)
  defer env.store.close()
  with_fake(env, async fn(client) {
    let task_id = env.tasks[0]
    env.oc.on_request = fn(path) {
      if path.has_suffix("/prompt") {
        ignore(try! env.store.block("alice", task_id, "wait for a person"))
      }
    }
    let _ = run_tick(Watcher::new(), env, client)
    let detail = env.store.show(task_id)
    assert_eq(detail.task.status, @domain.Blocked(@domain.Manual))
    assert_true(detail.attempt is Some(_))
    assert_eq(env.oc.prompts.length(), 1)
  })
}

///|
async test "an uncertain attempt on a foreign server releases its slot" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-foreign-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 2, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    env.oc.prompt_fault = "503"
    let _ = try {
      let _ = run_tick(watcher, env, client)
      Some(())
    } catch {
      _ => None
    }
    assert_true(watcher.uncertain.length() == 1)
    // The OpenCode server restarts (pid changes) under the uncertain attempt.
    // The reservation no longer belongs to this server, so it must stop
    // holding a slot instead of wedging the queue until Gilir restarts.
    env.oc.pid = 9999L
    let plan = run_tick(watcher, env, client) catch { _ => fail("tick2") }
    assert_true(watcher.uncertain.length() == 0)
    assert_eq(plan.occupied, 0)
  })
}

///|
async test "a newer uncertain candidate retries behind a capacity-blocked older one" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-behind-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 2, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    // Two reserved, unprompted attempts. Task 1's send is uncertain (it holds
    // the only slot); task 0 is an older candidate that capacity blocks.
    let older = env.store.reserve(client.url(), env.oc.pid).unwrap()
    let newer = env.store.reserve(client.url(), env.oc.pid).unwrap()
    let watcher = Watcher::new()
    watcher.uncertain.insert(newer.id)
    let before = env.oc.prompt_attempts
    let plan = run_tick(watcher, env, client) catch { _ => fail("tick") }
    // The older candidate was skipped (capacity), so the newer uncertain one
    // retried its same message id instead of being starved.
    assert_true(env.oc.prompt_attempts > before)
    assert_eq(env.oc.prompts.length(), 1)
    assert_eq(
      env.oc.prompts[0].message_id,
      @domain.attempt_message_id(newer.id),
    )
    assert_true(older.id != newer.id)
    // The retry kept the slot it already held.
    assert_eq(plan.occupied, 1)
  })
}

///|
async test "a worktree 503 is retried without failing the task" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-wt503-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 1, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    let watcher = Watcher::new()
    env.oc.worktree_fault = "503"
    let _ = try {
      let _ = run_tick(watcher, env, client)
      Some(())
    } catch {
      _ => None
    }
    // Transient: the task stays starting and a later tick creates the worktree.
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Starting))
    let _ = run_tick(watcher, env, client) catch { _ => fail("retry") }
    assert_eq(env_status(env, 0), @domain.InProgress(@domain.Running))
    assert_eq(env.oc.prompts.length(), 1)
  })
}

///|
async test "two stranded attempts with one slot recover one at a time" {
  let dir = @fs.tmpdir(prefix="gilir-watcher-two-")
  defer @fs.rmdir(dir, recursive=true)
  let env = watcher_env(dir, 2, 1) catch { _ => fail("setup") }
  defer env.store.close()
  with_fake(env, async fn(client) {
    // Two stranded attempts, as a crash after reserving twice would leave.
    let first = env.store.reserve(client.url(), env.oc.pid).unwrap()
    let second = env.store.reserve(client.url(), env.oc.pid).unwrap()
    assert_true(first.id != second.id)
    let watcher = Watcher::new()
    let _ = run_tick(watcher, env, client) catch { _ => fail("tick1") }
    // Only one dispatch fits the single slot; the other waits.
    assert_eq(env.oc.prompts.length(), 1)
    let plan = run_tick(watcher, env, client) catch { _ => fail("tick2") }
    // The slot is full, so the second stranded attempt is not sent.
    assert_eq(env.oc.prompts.length(), 1)
    assert_true(plan.occupied >= 1)
  })
}
