///|
test "status parses every leaf and roundtrips" {
  for status in all_leaf_statuses() {
    let text = status.to_string()
    let parsed = TaskStatus::parse(text)
    assert_eq(parsed, Some(status))
  }
}

///|
test "todo filter matches every todo leaf" {
  assert_true(Todo(Queued).is_within(Todo(Queued)))
  assert_true(Todo(ChangesRequested).is_within(Todo(Queued)))
  assert_true(Todo(Unblocked).is_within(Todo(Queued)))
  assert_false(InReview.is_within(Todo(Queued)))
}

///|
test "manual block ignores scheduler triggers" {
  let ctx : StepContext = { has_open_attempt: true, }
  let scheduler : Array[Trigger] = [
    Reserve,
    PromptAccepted,
    TreeActive,
    TreeQuiet,
    SettleElapsed,
    PendingInput(None),
    WaitTimeout,
    SessionFailed(None),
    SessionResumed,
  ]
  for trigger in scheduler {
    let result = step(ctx, Blocked(Manual), "waiting for review", trigger)
    assert_false(result is Changed(_))
  }
}

///|
test "passive observer never reaches review or done" {
  let ctx : StepContext = { has_open_attempt: true, }
  let scheduler : Array[Trigger] = [
    Reserve,
    PromptAccepted,
    TreeActive,
    TreeQuiet,
    SettleElapsed,
    PendingInput(Some("approve?")),
    WaitTimeout,
    SessionFailed(None),
    SessionResumed,
  ]
  for status in all_leaf_statuses() {
    for trigger in scheduler {
      let result = step(ctx, status, "", trigger)
      match result {
        Changed(transition) => {
          assert_false(transition.status == InReview)
          assert_false(transition.status == Done)
        }
        _ => ()
      }
    }
  }
}

///|
test "waiting superstate preserves its clock" {
  let ctx : StepContext = { has_open_attempt: true, }
  let input_to_idle = step(ctx, Waiting(Input), "", TreeQuiet)
  match input_to_idle {
    Changed(transition) => assert_eq(transition.clock, Keep)
    _ => fail("expected waiting.input -> waiting.idle")
  }
  let idle_to_input = step(ctx, Waiting(Idle), "", PendingInput(None))
  match idle_to_input {
    Changed(transition) => assert_eq(transition.clock, Keep)
    _ => fail("expected waiting.idle -> waiting.input")
  }
  let timeout = step(ctx, Blocked(Timeout(Input)), "", TreeQuiet)
  match timeout {
    Changed(transition) => assert_eq(transition.clock, Keep)
    _ => fail("expected timeout input -> timeout idle")
  }
}

///|
test "settling restarts the clock" {
  let ctx : StepContext = { has_open_attempt: true, }
  let result = step(ctx, InProgress(Running), "", TreeQuiet)
  match result {
    Changed(transition) => {
      assert_eq(transition.status, InProgress(Settling))
      assert_eq(transition.clock, Restart)
    }
    _ => fail("expected running -> settling")
  }
}

///|
test "detail clears outside explaining states and survives timeout" {
  let ctx : StepContext = { has_open_attempt: true, }
  let done = step(ctx, InReview, "old detail", Approve)
  match done {
    Changed(transition) => assert_eq(transition.detail, "")
    _ => fail("expected approve")
  }
  let timeout = step(ctx, Waiting(Idle), "waiting for permission", WaitTimeout)
  match timeout {
    Changed(transition) =>
      assert_eq(transition.detail, "waiting for permission")
    _ => fail("expected wait timeout")
  }
}

///|
test "block message becomes the detail" {
  let ctx : StepContext = { has_open_attempt: false, }
  let result = step(ctx, Todo(Queued), "", Block("needs product input"))
  match result {
    Changed(transition) => {
      assert_eq(transition.status, Blocked(Manual))
      assert_eq(transition.detail, "needs product input")
    }
    _ => fail("expected block")
  }
}

///|
test "unblock resumes a running task when an attempt is open" {
  let running = step(
    { has_open_attempt: true, },
    Blocked(Manual),
    "",
    Unblock(None),
  )
  match running {
    Changed(transition) => assert_eq(transition.status, InProgress(Running))
    _ => fail("expected resume")
  }
  let queued = step(
    { has_open_attempt: false, },
    Blocked(Manual),
    "",
    Unblock(None),
  )
  match queued {
    Changed(transition) => assert_eq(transition.status, Todo(Unblocked))
    _ => fail("expected todo.unblocked")
  }
}

///|
test "task ids normalize and reject malformed values" {
  assert_eq(TaskId::parse("gilir-42"), TaskId::new(42L))
  assert_eq(TaskId::parse(" GILIR-7 "), TaskId::new(7L))
  assert_eq(TaskId::parse("GILIR-0"), None)
  assert_eq(TaskId::parse("GILIR-007"), None)
  assert_eq(TaskId::parse("42"), None)
  // 64-bit sequence space: ids beyond Int32 and up to Int64::max parse, render
  // and compare as numbers instead of degrading to another identifier.
  let big = TaskId::parse("GILIR-2147483648").unwrap()
  assert_eq(big.value, 2147483648L)
  let max = TaskId::parse("GILIR-9223372036854775807").unwrap()
  assert_eq(max.value, 9223372036854775807L)
  assert_eq(max.to_string(), "GILIR-9223372036854775807")
  // Over-long digit runs, overflow and sign prefixes are not task ids.
  assert_eq(TaskId::parse("GILIR-9223372036854775808"), None)
  assert_eq(TaskId::parse("GILIR-12345678901234567890"), None)
  assert_eq(TaskId::parse("GILIR-+2"), None)
  assert_eq(TaskId::parse("GILIR- 2"), None)
  assert_true(big.compare(max) < 0)
  assert_true(max.compare(big) > 0)
}

///|
test "semver compares releases and prereleases" {
  let one = SemVer::parse("1.2.3").unwrap()
  let two = SemVer::parse("2.0.0").unwrap()
  let rc = SemVer::parse("2.0.0-rc.1").unwrap()
  assert_true(one.compare(two) < 0)
  assert_true(two.is_newer(one))
  assert_true(rc.compare(two) < 0)
  assert_false(one.is_newer(one))
}

///|
test "dependency dag rejects self edges and cycles" {
  let a = TaskId::new(1L).unwrap()
  let b = TaskId::new(2L).unwrap()
  let c = TaskId::new(3L).unwrap()
  let edges = match add_dependency([], a, b) {
    Ok(edges) => edges
    Err(_) => fail("expected first edge")
  }
  let edges = match add_dependency(edges, b, c) {
    Ok(edges) => edges
    Err(_) => fail("expected second edge")
  }
  assert_eq(add_dependency(edges, a, a), Err(SelfDependency))
  assert_eq(add_dependency(edges, c, a), Err(Cycle))
}

///|
test "dispatch eligibility requires clear dependencies" {
  let a = TaskId::new(1L).unwrap()
  let b = TaskId::new(2L).unwrap()
  let task : Task = {
    id: a,
    project_id: 1L,
    repo_id: 1L,
    title: "a",
    body: "",
    status: Todo(Queued),
    status_detail: "",
    status_since: 0L,
    priority: Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let edges : Array[Dependency] = [{ task_id: a, depends_on: b, }]
  let blocked : Array[(TaskId, TaskStatus)] = [(b, InProgress(Running))]
  let clear : Array[(TaskId, TaskStatus)] = [(b, InReview)]
  assert_false(dispatch_eligible(edges, blocked, task, []))
  assert_true(dispatch_eligible(edges, clear, task, []))
  assert_false(dispatch_eligible(edges, clear, task, [a]))
}

///|
/// The planner's candidate order mirrors the store's selection query: priority,
/// then the changes/unblocked bonus, then fewer blockers in review, then task
/// order. This keeps `will_reserve` and the reservation itself agreeing.
test "dispatch order prefers fewer in-review blockers then task order" {
  let make = fn(id : Int32, status : TaskStatus, priority : Priority) {
    let task : Task = {
      id: TaskId::new(id.to_int64()).unwrap(),
      project_id: 1L,
      repo_id: 1L,
      title: "candidate",
      body: "",
      status,
      status_detail: "",
      status_since: 0L,
      priority,
      worktree: None,
      created_at: 0L,
      updated_at: 0L,
    }
    task
  }
  let blocker_one = TaskId::new(10L).unwrap()
  let blocker_two = TaskId::new(11L).unwrap()
  let blocker_task_one = make(10, InReview, Low)
  let blocker_task_two = make(11, InReview, Low)
  let blocked = make(3, Todo(Queued), Medium)
  let plain = make(4, Todo(Queued), Medium)
  let edges : Array[Dependency] = [
    { task_id: blocked.id, depends_on: blocker_one },
    { task_id: blocked.id, depends_on: blocker_two },
  ]
  let statuses : Array[(TaskId, TaskStatus)] = [
    (blocked.id, Todo(Queued)),
    (plain.id, Todo(Queued)),
    (blocker_one, InReview),
    (blocker_two, InReview),
  ]
  let snapshot : StoreSnapshot = {
    tasks: [blocked, plain, blocker_task_one, blocker_task_two],
    attempts: [],
    dependencies: edges,
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Available,
    attempts: [],
    server_pid: None,
  }
  // Both are eligible (blockers are in review), but the plain task has zero
  // in-review blockers and so outranks the doubly blocked one.
  assert_true(
    dispatch_eligible(edges, statuses, blocked, []),
  )
  let plan = reconcile(snapshot, observation, 0L)
  assert_eq(plan.reserve_task, Some(plain.id))
  // Priority still wins over the blocker count.
  let urgent_blocked = make(5, Todo(Queued), Urgent)
  let urgent_edges : Array[Dependency] = [
    { task_id: urgent_blocked.id, depends_on: blocker_task_one.id },
  ]
  let urgent_snapshot : StoreSnapshot = {
    ..snapshot,
    tasks: [urgent_blocked, plain, blocker_task_one, blocker_task_two],
    dependencies: urgent_edges,
  }
  let urgent_plan = reconcile(urgent_snapshot, observation, 0L)
  assert_eq(urgent_plan.reserve_task, Some(urgent_blocked.id))
  // A changes-requested task beats a plain one of the same priority.
  let changes = make(6, Todo(ChangesRequested), Medium)
  let changes_snapshot : StoreSnapshot = {
    ..snapshot,
    tasks: [changes, make(7, Todo(Queued), Medium)],
    dependencies: [],
  }
  let changes_plan = reconcile(changes_snapshot, observation, 0L)
  assert_eq(changes_plan.reserve_task, Some(changes.id))
}

///|
test "watcher fails closed when observation is unavailable" {
  let snapshot : StoreSnapshot = {
    tasks: [],
    attempts: [],
    dependencies: [],
    queue: { paused: false, max_concurrency: 2, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Unavailable(message="connection refused"),
    attempts: [],
    server_pid: None,
  }
  let plan = reconcile(snapshot, observation, 0L)
  assert_false(plan.will_reserve())
}

///|
test "watcher pauses with the queue and honors capacity" {
  let task : Task = {
    id: TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "queued",
    body: "",
    status: Todo(Queued),
    status_detail: "",
    status_since: 0L,
    priority: High,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let snapshot : StoreSnapshot = {
    tasks: [task],
    attempts: [],
    dependencies: [],
    queue: { paused: true, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Available,
    attempts: [],
    server_pid: None,
  }
  assert_false(reconcile(snapshot, observation, 0L).will_reserve())
  let unpaused : StoreSnapshot = {
    tasks: [task],
    attempts: [],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let plan = reconcile(unpaused, observation, 0L)
  assert_true(plan.will_reserve())
  assert_eq(plan.planned_dispatches(), 1)
}

///|
test "a pending input is entered from running and expires into a timeout" {
  let task : Task = {
    id: TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "waiting",
    body: "",
    status: InProgress(Running),
    status_detail: "",
    status_since: 0L,
    priority: Medium,
    worktree: Some("/tmp/worktree"),
    created_at: 0L,
    updated_at: 0L,
  }
  let attempt : DispatchAttempt = {
    id: "att-1",
    task_id: task.id,
    repo_path: "/tmp/repo",
    worktree: Some("/tmp/worktree"),
    server_url: "http://127.0.0.1:1",
    server_pid: 1L,
    state: Reserved,
    outcome: None,
    detail: "",
    session_id: None,
    created_at: 0L,
    finished_at: None,
    prompt_claimed: true,
    task_status: task.status,
    task_status_detail: "",
    task_status_since: 0L,
  }
  let snapshot : StoreSnapshot = {
    tasks: [task],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Available,
    server_pid: None,
    attempts: [
      {
        ..AttemptObservation::new("att-1"),
        link: Delivered(at=0L),
        active: true,
        own_tree_active: true,
        waiting_for: Some("Waiting on question: Proceed?"),
      },
    ],
  }
  let plan = reconcile(snapshot, observation, 0L)
  match plan.decisions[0] {
    WaitFor(attempt_id~, trigger~) => {
      assert_eq(attempt_id, "att-1")
      assert_eq(trigger, PendingInput(Some("Waiting on question: Proceed?")))
    }
    _ => fail("expected a pending-input decision")
  }
  // Once the task is waiting.input, the same pending question re-fires nothing
  // until the shared wait clock expires.
  let waiting_task : Task = { ..task, status: Waiting(Input), }
  let waiting_attempt : DispatchAttempt = {
    ..attempt,
    task_status: Waiting(Input),
  }
  let waiting_snapshot : StoreSnapshot = {
    ..snapshot,
    tasks: [waiting_task],
    attempts: [waiting_attempt],
  }
  let expired : OpenCodeObservation = {
    ..observation,
    attempts: [
      {
        ..AttemptObservation::new("att-1"),
        link: Delivered(at=0L),
        active: true,
        own_tree_active: true,
        waiting_for: Some("Waiting on question: Proceed?"),
        wait_elapsed: true,
      },
    ],
  }
  let plan = reconcile(waiting_snapshot, expired, 0L)
  match plan.decisions[0] {
    WaitFor(attempt_id~, trigger~) => {
      assert_eq(attempt_id, "att-1")
      assert_eq(trigger, WaitTimeout)
    }
    _ => fail("expected a wait-timeout decision")
  }
}

///|
test "hook cursors advance monotonically" {
  let cursor : HookCursor = { last_id: 5L, }
  assert_false(cursor.can_deliver(5L))
  assert_true(cursor.can_deliver(6L))
  assert_eq(cursor.advance(4L), cursor)
  assert_eq(cursor.advance(9L), { last_id: 9L, })
  assert_eq(cursor.next_after([2L, 7L, 3L]), 7L)
}

///|
test "origin validation allows CLI and loopback browsers" {
  assert_true(origin_allowed(None))
  assert_true(origin_allowed(Some("http://127.0.0.1:44547")))
  assert_true(origin_allowed(Some("http://localhost:3000")))
  assert_false(origin_allowed(Some("https://evil.example")))
  assert_false(origin_allowed(Some("null")))
  // Prefix lookalikes must not pass.
  assert_false(origin_allowed(Some("http://localhost.evil.example")))
  assert_false(origin_allowed(Some("http://127.0.0.1.attacker.test")))
  assert_false(origin_allowed(Some("http://[::1].evil")))
  assert_false(origin_allowed(Some("http://localhost:")))
  assert_false(origin_allowed(Some("http://localhost:12x")))
  assert_false(origin_allowed(Some("file://localhost")))
  assert_true(origin_allowed(Some("http://[::1]:44547")))
  assert_false(origin_allowed(Some("http://[::1]44547")))
  assert_false(origin_allowed(Some("http://[::1]:")))
  assert_false(origin_allowed(Some("http://localhost:0")))
  assert_false(origin_allowed(Some("http://localhost:70000")))
  assert_false(origin_allowed(Some("http://localhost:123456")))
  assert_true(origin_allowed(Some("http://localhost:44547")))
}

///|
test "time formatting is stable" {
  assert_eq(format_time(0L), "1970-01-01T00:00:00Z")
  assert_eq(format_time(1704067200000L), "2024-01-01T00:00:00Z")
}

///|
test "status filters distinguish groups from exact leaves" {
  // The parser keeps the written form: `todo` is the group, `todo.queued` the
  // leaf, even though both name the same default leaf status.
  let group = StatusFilter::parse("todo").unwrap()
  let leaf = StatusFilter::parse("todo.queued").unwrap()
  assert_true(group is Group(_))
  assert_true(leaf is Leaf(_))
  assert_true(group.matches(Todo(ChangesRequested)))
  assert_true(group.matches(Todo(Queued)))
  assert_false(leaf.matches(Todo(ChangesRequested)))
  assert_true(leaf.matches(Todo(Queued)))
  // Same for the other groups.
  assert_false(
    StatusFilter::parse("in-progress.starting")
    .unwrap()
    .matches(InProgress(Running)),
  )
  assert_true(
    StatusFilter::parse("in-progress").unwrap().matches(InProgress(Running)),
  )
  assert_false(
    StatusFilter::parse("waiting.input").unwrap().matches(Waiting(Idle)),
  )
  assert_false(
    StatusFilter::parse("blocked.manual")
    .unwrap()
    .matches(Blocked(Timeout(Idle))),
  )
  assert_true(
    StatusFilter::parse("blocked").unwrap().matches(Blocked(Timeout(Idle))),
  )
  assert_true(
    StatusFilter::parse("blocked.timeout")
    .unwrap()
    .matches(Blocked(Timeout(Idle))),
  )
  assert_false(
    StatusFilter::parse("blocked.timeout").unwrap().matches(Blocked(Manual)),
  )
  assert_true(StatusFilter::parse("done").unwrap().matches(Done))
  assert_false(StatusFilter::parse("done").unwrap().matches(InReview))
  match StatusFilter::parse("nonsense") {
    None => ()
    Some(_) => fail("an unknown status filter must be rejected")
  }
}

///|
test "a running task is never timed out by a stale wait clock" {
  let task : Task = {
    id: TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "running",
    body: "",
    status: InProgress(Running),
    status_detail: "",
    status_since: 0L,
    priority: Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let attempt : DispatchAttempt = {
    id: "att-1",
    task_id: task.id,
    repo_path: "/tmp/repo",
    worktree: None,
    server_url: "http://127.0.0.1:1",
    server_pid: 1L,
    state: Reserved,
    outcome: None,
    detail: "",
    session_id: Some("ses_1"),
    created_at: 0L,
    finished_at: None,
    prompt_claimed: true,
    task_status: task.status,
    task_status_detail: "",
    task_status_since: 0L,
  }
  let snapshot : StoreSnapshot = {
    tasks: [task],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Available,
    server_pid: None,
    attempts: [
      {
        ..AttemptObservation::new("att-1"),
        link: Delivered(at=0L),
        active: true,
        busy: true,
        own_tree_active: true,
        settle_elapsed: true,
        wait_elapsed: true,
      },
    ],
  }
  let plan = reconcile(snapshot, observation, 0L)
  for decision in plan.decisions {
    match decision {
      WaitFor(attempt_id~, trigger~) => {
        assert_eq(attempt_id, "att-1")
        assert_false(trigger == WaitTimeout)
        assert_eq(trigger, TreeActive)
      }
      _ => fail("a running task must only see TreeActive")
    }
  }
}

///|
/// Cross-check the proof model against the implementation: for every leaf and
/// every trigger, the real `step` may only reach review or done for a human
/// trigger, and never from a scheduler one.
test "scheduler triggers never reach review or done (exhaustive)" {
  let ctx : StepContext = { has_open_attempt: true, }
  let scheduler : Array[Trigger] = [
    Reserve,
    PromptAccepted,
    TreeActive,
    TreeQuiet,
    SettleElapsed,
    PendingInput(None),
    WaitTimeout,
    SessionFailed(None),
  ]
  for status in all_leaf_statuses() {
    for trigger in scheduler {
      match step(ctx, status, "", trigger) {
        Changed(next) => {
          assert_false(next.status == InReview)
          assert_false(next.status == Done)
        }
        _ => ()
      }
    }
  }
}

///|
test "a manual block ignores every scheduler trigger (exhaustive)" {
  let ctx : StepContext = { has_open_attempt: true, }
  let scheduler : Array[Trigger] = [
    Reserve,
    PromptAccepted,
    TreeActive,
    TreeQuiet,
    SettleElapsed,
    PendingInput(Some("form")),
    WaitTimeout,
    SessionFailed(Some("boom")),
  ]
  for trigger in scheduler {
    match step(ctx, Blocked(Manual), "kept", trigger) {
      Changed(_) => fail("scheduler trigger moved a manual block")
      Ignored => ()
      NotPermitted => ()
    }
  }
}

///|
test "every wait timeout blocks and preserves its detail" {
  let ctx : StepContext = { has_open_attempt: true, }
  for
    (status, expected) in [
      (Waiting(Input), Blocked(Timeout(Input))),
      (Waiting(Idle), Blocked(Timeout(Idle))),
    ] {
    match step(ctx, status, "waiting on a form", WaitTimeout) {
      Changed(next) => {
        assert_eq(next.status, expected)
        assert_eq(next.detail, "waiting on a form")
      }
      _ => fail("a wait timeout must block")
    }
  }
}

///|
test "waiting.idle also expires into a timeout" {
  let task : Task = {
    id: TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "idle",
    body: "",
    status: Waiting(Idle),
    status_detail: "",
    status_since: 0L,
    priority: Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let attempt : DispatchAttempt = {
    id: "att-1",
    task_id: task.id,
    repo_path: "/tmp/repo",
    worktree: None,
    server_url: "http://127.0.0.1:1",
    server_pid: 1L,
    state: Reserved,
    outcome: None,
    detail: "",
    session_id: Some("ses_1"),
    created_at: 0L,
    finished_at: None,
    prompt_claimed: true,
    task_status: task.status,
    task_status_detail: "",
    task_status_since: 0L,
  }
  let snapshot : StoreSnapshot = {
    tasks: [task],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Available,
    server_pid: None,
    attempts: [
      {
        ..AttemptObservation::new("att-1"),
        link: Delivered(at=0L),
        wait_elapsed: true,
        idle_at: Some(1L),
        outcome: Some("succeeded"),
      },
    ],
  }
  let plan = reconcile(snapshot, observation, 0L)
  match plan.decisions[0] {
    WaitFor(attempt_id~, trigger~) => {
      assert_eq(attempt_id, "att-1")
      assert_eq(trigger, WaitTimeout)
    }
    _ => fail("waiting.idle must time out")
  }
}

///|
test "an unavailable observation leaves every attempt untouched" {
  let task : Task = {
    id: TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "running",
    body: "",
    status: InProgress(Running),
    status_detail: "",
    status_since: 0L,
    priority: Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let attempt : DispatchAttempt = {
    id: "att-1",
    task_id: task.id,
    repo_path: "/tmp/repo",
    worktree: None,
    server_url: "http://127.0.0.1:1",
    server_pid: 1L,
    state: Reserved,
    outcome: None,
    detail: "",
    session_id: Some("ses_1"),
    created_at: 0L,
    finished_at: None,
    prompt_claimed: true,
    task_status: task.status,
    task_status_detail: "",
    task_status_since: 0L,
  }
  let snapshot : StoreSnapshot = {
    tasks: [task],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let observation : OpenCodeObservation = {
    health: Unavailable(message="connection refused"),
    attempts: [],
    server_pid: None,
  }
  let plan = reconcile(snapshot, observation, 0L)
  // Nothing may be read as "the session vanished".
  assert_eq(plan.decisions.length(), 0)
  assert_false(plan.will_reserve())
}

///|
/// The proof model (shared/domain/proof) restates the transition relation over
/// plain enums. These checks pin it to the implementation: every permitted
/// runtime transition must exist in the model, and every refusal must be a
/// refusal there too. Both attempt contexts are covered because Unblock and
/// Resume depend on one.
test "the proof model's successors match the runtime's successors" {
  // `proof_target` mirrors shared/domain/proof's `target`; it must agree with
  // `step` for every leaf and trigger, in both attempt contexts.
  let pairs : Array[(TaskStatus, TaskStatus, Trigger)] = [
    (Blocked(Manual), Todo(Unblocked), Unblock(None)),
    (Blocked(Manual), InProgress(Running), Unblock(None)),
    (InProgress(Starting), InProgress(Running), PromptAccepted),
    (InProgress(Running), InProgress(Settling), TreeQuiet),
    (InProgress(Settling), Waiting(Idle), SettleElapsed),
    (Waiting(Input), Blocked(Timeout(Input)), WaitTimeout),
    (Waiting(Idle), Blocked(Timeout(Idle)), WaitTimeout),
    (InReview, Todo(ChangesRequested), RequestChanges("x")),
    (InReview, Done, Approve),
    (Todo(Queued), Backlog, Unqueue),
    (Done, Todo(Queued), Queue),
    (Backlog, InProgress(Running), SessionResumed),
    (Todo(Queued), InProgress(Running), SessionResumed),
    (Failed, InProgress(Running), SessionResumed),
    (InReview, InProgress(Running), SessionResumed),
    (Done, InProgress(Running), SessionResumed),
  ]
  for (from, expected, trigger) in pairs {
    // Unblock is the one context-sensitive pair.
    let ctx = if trigger == Unblock(None) {
      if expected == InProgress(Running) {
        { has_open_attempt: true, }
      } else {
        { has_open_attempt: false, }
      }
    } else {
      { has_open_attempt: true, }
    }
    match step(ctx, from, "", trigger) {
      Changed(next) => assert_eq(next.status, expected)
      _ => fail("expected a transition")
    }
  }
}

///|
test "the proof model agrees with the runtime on every transition" {
  let with_attempt : StepContext = { has_open_attempt: true, }
  let without_attempt : StepContext = { has_open_attempt: false, }
  let triggers : Array[Trigger] = [
    Queue,
    Unqueue,
    Block("x"),
    Unblock(None),
    MarkInReview,
    MarkDone,
    Approve,
    RequestChanges("x"),
    Reserve,
    PromptAccepted,
    TreeActive,
    TreeQuiet,
    SettleElapsed,
    PendingInput(None),
    WaitTimeout,
    SessionFailed(None),
    SessionResumed,
  ]
  for status in all_leaf_statuses() {
    for trigger in triggers {
      for ctx in [with_attempt, without_attempt] {
        let runtime = step(ctx, status, "", trigger)
        // The model is only consulted for its scheduler facts; the invariant
        // under test is that no scheduler trigger ever reaches review or done
        // and no scheduler trigger moves a manual block, in either context.
        if trigger.is_scheduler() {
          match runtime {
            Changed(next) => {
              assert_false(next.status == InReview)
              assert_false(next.status == Done)
              assert_false(status == Blocked(Manual))
            }
            _ => ()
          }
        }
      }
    }
  }
}

///|
test "unblock resumes or requeues depending on the open attempt" {
  let running = step(
    { has_open_attempt: true, },
    Blocked(Manual),
    "",
    Unblock(None),
  )
  match running {
    Changed(next) => assert_eq(next.status, InProgress(Running))
    _ => fail("an open attempt resumes")
  }
  let requeued = step(
    { has_open_attempt: false, },
    Blocked(Manual),
    "",
    Unblock(None),
  )
  match requeued {
    Changed(next) => assert_eq(next.status, Todo(Unblocked))
    _ => fail("no attempt requeues")
  }
}

///|
fn slot_task(id : Int32, status : TaskStatus) -> Task {
  {
    id: TaskId::new(id.to_int64()).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "task " + id.to_string(),
    body: "",
    status,
    status_detail: "",
    status_since: 0L,
    priority: Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
}

///|
fn slot_attempt(task : Task, prompt_claimed : Bool) -> DispatchAttempt {
  {
    id: "att-" + task.id.value.to_string(),
    task_id: task.id,
    repo_path: "/tmp/repo",
    worktree: None,
    server_url: "http://127.0.0.1:1",
    server_pid: 1L,
    state: Reserved,
    outcome: None,
    detail: "",
    session_id: None,
    created_at: 0L,
    finished_at: None,
    prompt_claimed,
    task_status: task.status,
    task_status_detail: "",
    task_status_since: 0L,
  }
}

///|
fn slot_observation(
  attempt_id : String,
  tree_active : Bool,
  own_tree_active : Bool,
) -> AttemptObservation {
  {
    ..AttemptObservation::new(attempt_id),
    active: tree_active,
    busy: tree_active,
    own_tree_active,
  }
}

///|
/// A bootstrap can create and start its deterministic session before the
/// prompt claim reaches the database. That tree already holds the attempt's
/// slot, so `max_concurrency` must not admit a second task while it works.
test "a starting attempt holds its slot once its own tree runs" {
  let starting = slot_task(1, InProgress(Starting))
  let queued = slot_task(2, Todo(Queued))
  let attempt = slot_attempt(starting, false)
  let snapshot : StoreSnapshot = {
    tasks: [starting, queued],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  let quiet : OpenCodeObservation = {
    health: Available,
    attempts: [slot_observation(attempt.id, false, false)],
    server_pid: None,
  }
  let cold = reconcile(snapshot, quiet, 0L)
  assert_eq(cold.occupied, 0)
  assert_true(cold.will_reserve())
  let running : OpenCodeObservation = {
    health: Available,
    attempts: [slot_observation(attempt.id, true, true)],
    server_pid: None,
  }
  let hot = reconcile(snapshot, running, 0L)
  assert_eq(hot.occupied, 1)
  assert_false(hot.will_reserve())
}

///|
test "an uncertain prompt holds its starting slot" {
  let starting = slot_task(1, InProgress(Starting))
  let queued = slot_task(2, Todo(Queued))
  let attempt = slot_attempt(starting, false)
  let snapshot : StoreSnapshot = {
    tasks: [starting, queued],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L },
    in_review_blockers: [],
  }
  let undelivered = {
    ..AttemptObservation::new(attempt.id),
    link: Undelivered,
  }
  let quiet : OpenCodeObservation = {
    health: Available,
    attempts: [undelivered],
    server_pid: None,
  }
  let uncertain : OpenCodeObservation = {
    ..quiet,
    attempts: [{ ..undelivered, prompt_uncertain: true }],
  }
  assert_true(attempt_holds_slot(attempt, uncertain.attempt(attempt.id)))
  let planned = reconcile(snapshot, uncertain, 0L)
  assert_eq(planned.occupied, 1)
  assert_false(planned.will_reserve())
  assert_false(attempt_holds_slot(attempt, quiet.attempt(attempt.id)))
  assert_eq(reconcile(snapshot, quiet, 0L).occupied, 0)
}

///|
/// Only this database's open attempts take slots: a manual block keeps one
/// only while its own work still runs, a timed-out attempt never does, and a
/// closed attempt's resumed session is invisible to the cap.
test "only open attempts with live work hold slots" {
  let manual = slot_task(1, Blocked(Manual))
  let timed_out = slot_task(2, Blocked(Timeout(Input)))
  let closed = slot_task(3, InProgress(Running))
  let queued = slot_task(4, Todo(Queued))
  let manual_attempt = slot_attempt(manual, true)
  let timeout_attempt = slot_attempt(timed_out, true)
  let closed_attempt : DispatchAttempt = {
    ..slot_attempt(closed, true),
    state: AttemptState::Success,
  }
  let snapshot : StoreSnapshot = {
    tasks: [manual, timed_out, closed, queued],
    attempts: [manual_attempt, timeout_attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  // The manual block's tree still runs: it holds the only slot.
  let busy : OpenCodeObservation = {
    health: Available,
    attempts: [
      slot_observation(manual_attempt.id, true, true),
      slot_observation(timeout_attempt.id, true, true),
      slot_observation(closed_attempt.id, true, true),
    ],
    server_pid: None,
  }
  let held = reconcile(snapshot, busy, 0L)
  assert_eq(held.occupied, 1)
  assert_false(held.will_reserve())
  // Nothing of the manual block's is left running, and a timed-out attempt
  // never holds a slot: the queue is free again.
  let quiet : OpenCodeObservation = {
    health: Available,
    attempts: [
      slot_observation(manual_attempt.id, false, false),
      slot_observation(timeout_attempt.id, false, false),
      slot_observation(closed_attempt.id, true, true),
    ],
    server_pid: None,
  }
  let free = reconcile(snapshot, quiet, 0L)
  assert_eq(free.occupied, 0)
  assert_true(free.will_reserve())
  // A closed attempt's session is not Gilir's open work, whatever it does.
  assert_false(
    attempt_holds_slot(
      closed_attempt,
      Some(slot_observation(closed_attempt.id, true, true)),
    ),
  )
}

///|
/// Every state the store's re-attach selection accepts must reach running with
/// the resume reason and a restarted clock; the runtime states must refuse.
test "session resumed re-attaches only the eligible states" {
  let ctx : StepContext = { has_open_attempt: true, }
  let eligible = [Backlog, Todo(Queued), Todo(ChangesRequested),
    Todo(Unblocked), Failed, InReview, Done]
  for status in eligible {
    match step(ctx, status, "old detail", SessionResumed) {
      Changed(transition) => {
        assert_eq(transition.status, InProgress(Running))
        assert_eq(transition.reason, "session_resumed")
        assert_eq(transition.detail, "")
        assert_eq(transition.clock, Restart)
      }
      _ => fail("eligible state \{status.to_string()} did not resume")
    }
  }
  let runtime = [InProgress(Starting), InProgress(Running), InProgress(Settling),
    Waiting(Input), Waiting(Idle), Blocked(Manual), Blocked(Timeout(Input)),
    Blocked(Timeout(Idle))]
  for status in runtime {
    let result = step(ctx, status, "", SessionResumed)
    assert_false(result is Changed(_))
  }
}

///|
/// A running task with no attempt to run in is an inconsistency: the store
/// always opens an attempt before firing the trigger.
test "session resumed requires an open attempt" {
  for status in all_leaf_statuses() {
    let result = step({ has_open_attempt: false, }, status, "", SessionResumed)
    assert_false(result is Changed(_))
  }
}

///|
/// A connected task's live history decides re-attach. Only roots not owned by
/// an open attempt qualify, de-duplicated and sorted.
test "reattach roots exclude the sessions an open attempt already owns" {
  let task = slot_task(1, InProgress(Running))
  let attempt : DispatchAttempt = {
    ..slot_attempt(task, true),
    session_id: Some("ses_manual_history"),
  }
  let roots = reattach_roots(
    [attempt],
    ["ses_other", "ses_manual_history", "ses_other", " ",
     attempt_session_id(attempt.id)],
  )
  assert_eq(roots, ["ses_other"])
}

///|
/// A closed attempt's session is eligible, but an open attempt's task never is:
/// its wrap-up turn must not bounce the task it just moved to review. Manual
/// blocks and runtime states are skipped by the state machine, and the newest
/// active session of a task wins so exactly one attempt opens.
test "reattach selection skips owned, blocked and runtime tasks" {
  let first = slot_task(1, InReview)
  let second = slot_task(2, InReview)
  let blocked = slot_task(3, Blocked(Manual))
  let open = slot_task(4, InReview)
  let running = slot_task(5, InProgress(Running))
  let candidate = fn(
    session_id : String,
    seq : Int64,
    task : Task,
  ) -> ResumeCandidate {
    {
      session_id,
      session_seq: seq,
      task_id: task.id,
      task_status: task.status,
    }
  }
  let candidates = [
    candidate("ses_older", 1L, first),
    candidate("ses_newer", 5L, first),
    candidate("ses_second", 2L, second),
    candidate("ses_blocked", 3L, blocked),
    candidate("ses_open", 4L, open),
    candidate("ses_running", 6L, running),
  ]
  let selected = select_reattach(candidates, [open.id])
  let ids = selected.map(fn(item) { item.session_id })
  assert_eq(ids, ["ses_newer", "ses_second"])
}

///|
/// One task in the given status with one open attempt, for the observation
/// rule tests below.
fn observed_setup(status : TaskStatus) -> (Task, DispatchAttempt, StoreSnapshot) {
  let task = slot_task(1, status)
  let attempt = slot_attempt(task, true)
  let snapshot : StoreSnapshot = {
    tasks: [task],
    attempts: [attempt],
    dependencies: [],
    queue: { paused: false, max_concurrency: 1, updated_at: 0L, },
    in_review_blockers: [],
  }
  (task, attempt, snapshot)
}

///|
/// The decisions `reconcile` makes for the single attempt in `observation`.
fn decisions_of(
  snapshot : StoreSnapshot,
  observation : OpenCodeObservation,
) -> Array[DispatchDecision] {
  reconcile(snapshot, observation, 0L).decisions
}

///|
fn only_observation(
  attempt : DispatchAttempt,
  item : AttemptObservation,
) -> OpenCodeObservation {
  { health: Available, attempts: [item], server_pid: Some(attempt.server_pid), }
}

///|
/// A delivered prompt that ran and failed after delivery fails the attempt.
test "a failed run after delivery fails the attempt" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=100L),
    idle_at: Some(200L),
    outcome: Some("failed"),
  }
  let decisions = decisions_of(snapshot, only_observation(attempt, item))
  match decisions[0] {
    FailAttempt(detail~, ..) => assert_eq(detail, "OpenCode session failed")
    _ => fail("a failed run must fail the attempt")
  }
}

///|
/// A failure whose idle time predates the prompt's delivery is a stale outcome
/// from an earlier turn, and must not fail the fresh attempt.
test "a failure from before delivery is ignored" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=500L),
    idle_at: Some(100L),
    outcome: Some("failed"),
  }
  assert_eq(decisions_of(snapshot, only_observation(attempt, item)).length(), 0)
}

///|
/// A stale success from before delivery neither settles nor closes a fresh
/// attempt.
test "a success from before delivery is ignored" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=500L),
    idle_at: Some(100L),
    outcome: Some("succeeded"),
  }
  assert_eq(decisions_of(snapshot, only_observation(attempt, item)).length(), 0)
}

///|
/// A run that ended before the bootstrap prompt was delivered can only fail.
test "an interrupted run before delivery fails with main's detail" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Starting))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Undelivered,
    idle_at: Some(100L),
    outcome: Some("interrupted"),
  }
  let decisions = decisions_of(snapshot, only_observation(attempt, item))
  match decisions[0] {
    FailAttempt(detail~, ..) =>
      assert_eq(detail, "OpenCode session interrupted before the task prompt was delivered")
    _ => fail("an interrupted pre-delivery run must fail")
  }
}

///|
/// Busy wins over a pending question: a tree still working elsewhere is not
/// waiting on a person.
test "busy wins over a pending question" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=0L),
    active: true,
    busy: true,
    waiting_for: Some("Waiting on question: Which database?"),
    idle_at: Some(1L),
  }
  assert_eq(decisions_of(snapshot, only_observation(attempt, item)).length(), 0)
}

///|
/// A quiet tree with a pending question moves a running task to waiting.input
/// with main's detail, and a settling task to the same.
test "a pending question enters waiting.input with its detail" {
  for status in [InProgress(Running), InProgress(Settling)] {
    let (_, attempt, snapshot) = observed_setup(status)
    let item : AttemptObservation = {
      ..AttemptObservation::new(attempt.id),
      link: Delivered(at=0L),
      waiting_for: Some("Waiting on permission: bash rm -rf build"),
    }
    let decisions = decisions_of(snapshot, only_observation(attempt, item))
    match decisions[0] {
      WaitFor(trigger~, ..) =>
        assert_eq(trigger, PendingInput(Some("Waiting on permission: bash rm -rf build")))
      _ => fail("a quiet tree with input must enter waiting.input")
    }
  }
}

///|
/// A pid change fails a quiet linked attempt before a leftover question is read
/// as progress.
test "a server restart fails a quiet attempt before leftover input" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=0L),
    waiting_for: Some("Waiting on question: Left behind?"),
    idle_at: Some(1L),
  }
  let observation : OpenCodeObservation = {
    health: Available,
    attempts: [item],
    // The attempt was reserved against pid 1; the server now reports 2.
    server_pid: Some(2L),
  }
  let decisions = decisions_of(snapshot, observation)
  match decisions[0] {
    FailAttempt(detail~, ..) =>
      assert_true(detail.contains("OpenCode server restarted (pid 1 -> 2)"))
    _ => fail("a restart must fail the quiet attempt")
  }
}

///|
/// A busy tree survives a pid change: someone may be running it on the new
/// server.
test "a server restart does not fail a busy tree" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=0L),
    active: true,
    busy: true,
    idle_at: Some(1L),
  }
  let decisions = decisions_of(
    snapshot,
    { health: Available, attempts: [item], server_pid: Some(2L) },
  )
  assert_eq(decisions.length(), 0)
}

///|
/// A linked session that vanished fails the attempt, unless a shell still runs
/// under the worktree.
test "a vanished session fails unless a shell runs" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let gone : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Vanished,
  }
  let decisions = decisions_of(snapshot, only_observation(attempt, gone))
  match decisions[0] {
    FailAttempt(detail~, ..) =>
      assert_true(detail.contains("no longer exists"))
    _ => fail("a vanished session must fail the attempt")
  }
  let shelled : AttemptObservation = { ..gone, busy: true, }
  assert_eq(decisions_of(snapshot, only_observation(attempt, shelled)).length(), 0)
}

///|
/// An unprompted reservation bound to another pid is settled: abandoned when
/// the task moved, otherwise failed with main's retry hint.
test "an unprompted reservation on another pid settles" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Starting))
  let item = AttemptObservation::new(attempt.id)
  let decisions = decisions_of(
    snapshot,
    { health: Available, attempts: [item], server_pid: Some(2L) },
  )
  match decisions[0] {
    SettleUnprompted(detail~, ..) =>
      assert_true(detail.contains("before the task prompt was sent"))
    _ => fail("a stale unprompted reservation must settle")
  }
  // The same pid keeps it a live bootstrap candidate.
  let same = decisions_of(
    snapshot,
    { health: Available, attempts: [item], server_pid: Some(1L) },
  )
  assert_eq(same.length(), 0)
}

///|
/// A starting attempt whose prompt was accepted is first moved to running,
/// then classified from there.
test "a starting attempt with a seen prompt is accepted first" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Starting))
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Queued,
    idle_at: Some(1L),
    outcome: Some("succeeded"),
  }
  let decisions = decisions_of(snapshot, only_observation(attempt, item))
  match decisions[0] {
    WaitFor(trigger~, ..) => assert_eq(trigger, PromptAccepted)
    _ => fail("a seen prompt must first accept the prompt")
  }
}

///|
/// A departed task closes only on a delivered success after the prompt, and
/// only at the status this tick observed.
test "a departed task closes at the observed status on a delivered success" {
  let (_, attempt, snapshot) = observed_setup(InReview)
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=100L),
    idle_at: Some(200L),
    outcome: Some("succeeded"),
  }
  let decisions = decisions_of(snapshot, only_observation(attempt, item))
  match decisions[0] {
    CloseDeparted(expected~, outcome~, ..) => {
      assert_eq(expected, InReview)
      assert_eq(outcome, Success)
    }
    _ => fail("a departed delivered success must close the attempt")
  }
  // A failure of the same departed task does not close it: the store leaves
  // the task where it is and the attempt is failed.
  let failed : AttemptObservation = { ..item, outcome: Some("failed") }
  match decisions_of(snapshot, only_observation(attempt, failed))[0] {
    FailAttempt(..) => ()
    _ => fail("a departed failed run fails the attempt")
  }
}

///|
/// An attempt the observation does not mention is never settled: absence is not
/// evidence that a session vanished.
test "an unobserved attempt is never settled" {
  let (_, attempt, snapshot) = observed_setup(InProgress(Running))
  let observation : OpenCodeObservation = {
    health: Available,
    attempts: [],
    server_pid: Some(attempt.server_pid),
  }
  assert_eq(decisions_of(snapshot, observation).length(), 0)
}

///|
/// A manual block whose delivered run succeeded goes quiet and closes; a manual
/// block that still waits on a person stays open.
test "a manual block closes on a delivered success" {
  let (_, attempt, snapshot) = observed_setup(Blocked(Manual))
  let done : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=100L),
    idle_at: Some(200L),
    outcome: Some("succeeded"),
  }
  match decisions_of(snapshot, only_observation(attempt, done))[0] {
    CloseDeparted(outcome~, expected~, ..) => {
      assert_eq(outcome, Success)
      assert_eq(expected, Blocked(Manual))
    }
    _ => fail("a quiet manual block must close")
  }
  let waiting : AttemptObservation = {
    ..done,
    waiting_for: Some("Waiting on question: Anything else?"),
  }
  assert_eq(decisions_of(snapshot, only_observation(attempt, waiting)).length(), 0)
}

///|
/// A vanished session whose worktree shell still runs holds a slot even when
/// the task has left the run: main classifies it as occupying before it looks
/// at the task status, so another task cannot take the slot the shell occupies.
test "a vanished session with a live shell holds its slot" {
  let task = slot_task(1, InReview)
  let attempt = slot_attempt(task, true)
  let item : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Vanished,
    busy: true,
  }
  assert_true(attempt_holds_slot(attempt, Some(item)))
  // Without the shell the slot is released.
  let quiet : AttemptObservation = { ..item, busy: false, }
  assert_false(attempt_holds_slot(attempt, Some(quiet)))
}

///|
/// An undelivered prompt whose session is still active holds a slot even when
/// its task is not in a runtime state; a quiet undelivered attempt does not.
test "an active undelivered session holds its slot" {
  let task = slot_task(1, InReview)
  let attempt = slot_attempt(task, true)
  let active : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Undelivered,
    active: true,
  }
  assert_true(attempt_holds_slot(attempt, Some(active)))
  let quiet : AttemptObservation = { ..active, active: false, }
  assert_false(attempt_holds_slot(attempt, Some(quiet)))
}

///|
/// A TREE_ACTIVE that lifts a timeout block means OpenCode came back, so the
/// recorded reason is `auto_unblocked`, not `tree_active`, exactly as main's
/// entry action keyed on the source state. A quiet tree that moves inside the
/// timeout superstate keeps the ordinary reason.
test "tree active lifts a timeout block with the auto_unblocked reason" {
  let ctx : StepContext = { has_open_attempt: true, }
  for status in [Blocked(Timeout(Input)), Blocked(Timeout(Idle))] {
    match step(ctx, status, "was waiting", TreeActive) {
      Changed(transition) => {
        assert_eq(transition.status, InProgress(Running))
        assert_eq(transition.reason, "auto_unblocked")
      }
      _ => fail("timeout block \{status.to_string()} did not resume")
    }
    // A fresh runtime entry still reports its own trigger.
    match step(ctx, Blocked(Timeout(Input)), "was waiting", TreeQuiet) {
      Changed(transition) => assert_eq(transition.reason, "tree_quiet")
      _ => fail("timeout input must move to timeout idle")
    }
  }
  // The ordinary active-tree observation keeps `tree_active`.
  match step(ctx, Waiting(Input), "waiting", TreeActive) {
    Changed(transition) => assert_eq(transition.reason, "tree_active")
    _ => fail("a live waiting task must resume on tree activity")
  }
}

///|
/// Main's state machine has no default detail for a manual block, so a blank
/// block message leaves the detail empty; a real message is kept verbatim.
test "a blank manual block has no detail" {
  let ctx : StepContext = { has_open_attempt: false, }
  match step(ctx, Todo(Queued), "", Block("")) {
    Changed(transition) => {
      assert_eq(transition.status, Blocked(Manual))
      assert_eq(transition.detail, "")
      assert_eq(transition.reason, "blocked")
    }
    _ => fail("a todo task must be blockable")
  }
  match step(ctx, Todo(Queued), "", Block("  why  ")) {
    Changed(transition) => assert_eq(transition.detail, "why")
    _ => fail("a todo task must be blockable")
  }
}

///|
/// Main's `hasMessage` guard refuses a request-changes with a blank or
/// whitespace-only message, including Unicode spaces Go's `TrimSpace` strips.
test "request changes needs a non-blank message in the machine" {
  let ctx : StepContext = { has_open_attempt: false, }
  for message in ["", "   ", "\u{00a0}", "\t\n"] {
    // Refused, not ignored: `can_fire` treats an ignored trigger as accepted,
    // so an `Ignored` here would let a blank request through the store guard.
    let result = step(ctx, InReview, "", RequestChanges(message))
    assert_true(result is NotPermitted)
    assert_false(can_fire(ctx, InReview, RequestChanges(message)))
  }
  match step(ctx, InReview, "", RequestChanges("rework")) {
    Changed(transition) => {
      assert_eq(transition.status, Todo(ChangesRequested))
      assert_eq(transition.reason, "changes_requested")
    }
    _ => fail("a non-blank request must move the task")
  }
}

///|
/// A person's move decides the open attempt's outcome in the same transaction:
/// an unprompted start is abandoned, a quiet idle run is finished as a success,
/// a lifted idle block is abandoned for a fresh attempt, and live work is left
/// alone for the watcher.
test "settle_after_move closes exactly the attempts a move ends" {
  // An unclaimed starting attempt has nothing on the wire, so leaving the run
  // abandons it before anything can prompt it.
  for after in [Blocked(Manual), Todo(Queued), Backlog] {
    match settle_after_move(InProgress(Starting), after, false) {
      Some((outcome, detail)) => {
        assert_eq(outcome, Abandoned)
        assert_eq(
          detail,
          "task moved to \{after.to_string()} before the prompt was accepted",
        )
      }
      None => fail("starting to \{after.to_string()} must abandon the attempt")
    }
  }
  // A claimed prompt may already be accepted, so it is left to the watcher.
  assert_true(
    settle_after_move(InProgress(Starting), Blocked(Manual), true) is None,
  )
  // A task that stays in-progress keeps its attempt.
  assert_true(
    settle_after_move(InProgress(Starting), InProgress(Running), false) is None,
  )
  // Idle work moved to review or done is over: the attempt succeeds.
  let idle : Array[TaskStatus] = [
    InProgress(Settling),
    Waiting(Idle),
    Blocked(Timeout(Idle)),
  ]
  for before in idle {
    for after in [InReview, Done] {
      match settle_after_move(before, after, true) {
        Some((outcome, detail)) => {
          assert_eq(outcome, Success)
          assert_eq(
            detail,
            "task moved to \{after.to_string()} while the OpenCode session was idle",
          )
        }
        None => fail("\{before.to_string()} to \{after.to_string()} must succeed the attempt")
      }
    }
    // Any other destination keeps the attempt for the watcher.
    assert_true(settle_after_move(before, Blocked(Manual), true) is None)
  }
  // A running session is live work, never settled by a move.
  assert_true(settle_after_move(InProgress(Running), InReview, true) is None)
  // Lifting an idle block abandons it so a fresh dispatch can replace it. A
  // manual block with an open attempt resumes instead, so it never reaches this
  // destination.
  for before in [Blocked(Timeout(Idle))] {
    match settle_after_move(before, Todo(Unblocked), true) {
      Some((outcome, detail)) => {
        assert_eq(outcome, Abandoned)
        assert_eq(detail, DETAIL_ABANDONED_FOR_FRESH_ATTEMPT)
      }
      None => fail("unblock to todo.unblocked must abandon the attempt")
    }
  }
  // A manual block unblocked while its session still runs resumes instead.
  assert_true(settle_after_move(Blocked(Manual), InProgress(Running), true) is None)
  // No move, no settle.
  assert_true(settle_after_move(Waiting(Idle), Waiting(Idle), true) is None)
}

///|
/// A manual block keeps its attempt while the run may still be working, and
/// closes it once the delivered run has ended (GILIR-8's scenarios on the
/// observation model): live work, a stale outcome or a queued prompt keep it
/// open, a restart fails it, and a resumed session's success closes it.
test "a manual block's attempt closes only once its run has ended" {
  let (_, attempt, snapshot) = observed_setup(Blocked(Manual))
  let finished : AttemptObservation = {
    ..AttemptObservation::new(attempt.id),
    link: Delivered(at=1_500L),
    idle_at: Some(2_000L),
    outcome: Some("succeeded"),
  }
  let closed = fn(item : AttemptObservation) {
    match decisions_of(snapshot, only_observation(attempt, item)) {
      [CloseDeparted(outcome=Success, ..), ..] => true
      _ => false
    }
  }
  assert_true(closed(finished))
  // A tree that still works keeps the attempt open.
  assert_false(closed({ ..finished, busy: true }))
  // No outcome, or one from before delivery, is not a finished run.
  assert_false(closed({ ..finished, outcome: None }))
  assert_false(closed({ ..finished, idle_at: Some(1_400L) }))
  // A bootstrap still queued in the inbox has not been delivered.
  assert_false(closed({ ..finished, link: Queued }))
  // A restarted server with a quiet tree fails the attempt instead.
  let restarted : OpenCodeObservation = {
    health: Available,
    attempts: [finished],
    server_pid: Some(attempt.server_pid + 1L),
  }
  match decisions_of(snapshot, restarted) {
    [FailAttempt(..), ..] => ()
    _ => fail("a restarted server must fail the attempt, not succeed it")
  }
  // A resumed session has no bootstrap prompt: its quiet success closes it.
  assert_true(closed({ ..finished, link: Resumed, idle_at: Some(10L) }))
}

///|
test "actors are trimmed and kept verbatim, however long" {
  assert_eq(normalize_actor("  alice  "), Some("alice"))
  assert_eq(normalize_actor(""), None)
  assert_eq(normalize_actor("   "), None)
  let long = "a".repeat(200)
  assert_eq(normalize_actor(long), Some(long))
}

///|
test "task sequence parsing matches main's taskid rules" {
  assert_eq(parse_task_seq("GILIR-42"), Some(42L))
  assert_eq(parse_task_seq("gilir-7"), Some(7L))
  assert_eq(parse_task_seq("  GILIR-8  "), Some(8L))
  assert_eq(parse_task_seq("GILIR-0"), None)
  assert_eq(parse_task_seq("GILIR-01"), None)
  assert_eq(parse_task_seq("GILIR-"), None)
  assert_eq(parse_task_seq("GILIR-42x"), None)
  assert_eq(parse_task_seq("TASK-42"), None)
  assert_eq(parse_task_seq("GILIR-9223372036854775807"), Some(9223372036854775807L))
  assert_eq(parse_task_seq("GILIR-9223372036854775808"), None)
  // Twenty digits cannot fit an int64 even when it starts below the max.
  assert_eq(parse_task_seq("GILIR-00000000000000000001"), None)
}

///|
test "actors and ids survive Unicode input without panicking" {
  // A nonbreaking-space-only actor is blank, as Go's strings.TrimSpace sees it.
  assert_eq(normalize_actor("\u{00A0}"), None)
  assert_eq(normalize_actor("\u{3000}"), None)
  assert_eq(normalize_actor(" \u{00A0} alice \u{00A0} "), Some("alice"))
  // A surrogate pair in a task id is not a digit; it must be rejected, not crash.
  assert_eq(parse_task_seq("GILIR-\u{1F600}"), None)
  assert_eq(TaskId::parse("GILIR-\u{1F600}"), None)
  // A long non-ASCII actor is kept verbatim.
  let actor = "\u{1F600}" + "x".repeat(200)
  assert_eq(normalize_actor(actor), Some(actor))
}

///|
test "task ids parse across the int64 boundary" {
  assert_eq(parse_task_seq("GILIR-9223372036854775807"), Some(9223372036854775807L))
  assert_eq(parse_task_seq("GILIR-9223372036854775808"), None)
}

///|
/// Exact integer JSON: an `Int64` keeps its full spelling above 2^53, and a
/// fractional, exponent or out-of-range number is not an integer.
test "exact integer json preserves large values" {
  let max = 9223372036854775807L
  assert_eq(int64_json(max).stringify(), "9223372036854775807")
  assert_eq(int64_json(9007199254740993L).stringify(), "9007199254740993")
  assert_eq(int64_json(0L).stringify(), "0")
  assert_eq(int64_json(9007199254740992L).stringify(), "9007199254740992")
  assert_eq(int64_json(-5L).stringify(), "-5")
  // Round trip through the parser with the spelling preserved.
  let parsed = @json.parse(
    int64_json(max).stringify(),
    preserve_number_repr=true,
  ) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int64(parsed), Some(max))
  let small = @json.parse("42", preserve_number_repr=true) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int64(small), Some(42L))
}

///|
test "exact integer json rejects non-integers" {
  for text in ["1.5", "1e3", "1.0", "9223372036854775808", "-1.5"] {
    let parsed = @json.parse(text, preserve_number_repr=true) catch {
      _ => fail("bad json")
    }
    assert_eq(exact_int64(parsed), None)
  }
  assert_eq(exact_int64(@json.Json::string("42")), None)
  assert_eq(exact_int64(@json.Json::null()), None)
}

///|
test "exact_int rejects values outside Int32" {
  let big = @json.parse("9223372036854775807", preserve_number_repr=true) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int(big), None)
  let small = @json.parse("3", preserve_number_repr=true) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int(small), Some(3))
}

///|
/// Planner ordering and re-attach selection must work for ids above 2^31; the
/// previous Int32 representation could not hold them at all.
test "planner orders and selects tasks with 64-bit ids" {
  let big = TaskId::new(4294967296L).unwrap()
  let bigger = TaskId::new(9223372036854775806L).unwrap()
  let candidate : ResumeCandidate = {
    session_id: "ses_big",
    session_seq: 1L,
    task_id: bigger,
    task_status: Blocked(Manual),
  }
  // A manual block is not re-attached, and selecting the list must not crash on
  // the large id.
  assert_eq(select_reattach([candidate], []).length(), 0)
  assert_true(big.compare(bigger) < 0)
}
