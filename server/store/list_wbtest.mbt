///|
async test "task list summaries filter, search, cap and resolve blockers" {
  let dir = @fs.tmpdir(prefix="gilir-list-summaries-")
  defer @fs.rmdir(dir, recursive=true)
  let store = Store::open(dir + "/store.sqlite")
  defer store.close()
  let project = store.create_project("alice", "payments")
  let repo = store.register_repo_root("alice", Some(project.id), "/srv/payments/")
  let target = store.create_task("alice", {
    project_id: None,
    repo_id: repo.id,
    title: "Fix ledger rounding",
    body: "migration plan",
    status: Some(Todo),
    priority: Some(High),
  })
  let blocker_todo = store.create_task("alice", {
    project_id: None,
    repo_id: repo.id,
    title: "Unresolved blocker",
    body: "",
    status: Some(Todo),
    priority: Some(Medium),
  })
  let blocker_review = store.create_task("alice", {
    project_id: None,
    repo_id: repo.id,
    title: "Review blocker",
    body: "",
    status: Some(InReview),
    priority: Some(Medium),
  })
  let blocker_done = store.create_task("alice", {
    project_id: None,
    repo_id: repo.id,
    title: "Done blocker",
    body: "",
    status: Some(Done),
    priority: Some(Medium),
  })
  let backlog = store.create_task("alice", {
    project_id: None,
    repo_id: repo.id,
    title: "Backlog ledger task",
    body: "",
    status: None,
    priority: Some(Low),
  })
  let done = store.create_task("alice", {
    project_id: None,
    repo_id: repo.id,
    title: "Finished ledger task",
    body: "",
    status: Some(Done),
    priority: Some(Low),
  })
  assert_eq(done.status, Done)
  for blocker in [blocker_review.id, blocker_done.id, blocker_todo.id] {
    store.set_dependency("alice", target.id, blocker, true)
  }
  store.set_dependency("alice", backlog.id, blocker_todo.id, true)

  let default_query : @domain.TaskListQuery = {
    project_id: None,
    repo_id: None,
    statuses: [],
    include_all: false,
    ready: false,
    priority: None,
    search: None,
    limit: 30,
  }
  let active = store.list_task_summaries(default_query)
  // Active tasks: target, blocker_todo and blocker_review; the backlog and both
  // done tasks are hidden.
  assert_eq(active.total, 3)
  assert_eq(active.tasks.length(), 3)
  assert_eq(active.truncated, 0)
  assert_eq(active.hidden.get("backlog"), Some(1))
  assert_eq(active.hidden.get("done"), Some(2))
  assert_eq(active.group_totals.get("todo"), Some(2))
  assert_eq(active.group_totals.get("in-review"), Some(1))
  let target_summary = active.tasks.filter(fn(task) {
    task.id == target.id
  })[0]
  assert_eq(target_summary.project, "payments")
  assert_eq(target_summary.repo, "payments")
  assert_eq(target_summary.status, Todo)
  assert_eq(target_summary.blocked_by.map(fn(id) { id.to_string() }), [
    blocker_todo.id.to_string(),
    blocker_review.id.to_string(),
  ])
  // The completed blocker is still a direct dependency, so the graph keeps
  // its edge even though it no longer blocks the task.
  assert_eq(target_summary.depends_on.map(fn(id) { id.to_string() }), [
    blocker_todo.id.to_string(),
    blocker_review.id.to_string(),
    blocker_done.id.to_string(),
  ])
  // Only the blocker itself can be claimed; the others wait on it.
  let ready = store.list_task_summaries({ ..default_query, ready: true, })
  assert_eq(ready.tasks.map(fn(task) { task.id }), [blocker_todo.id])

  // Search keeps all statuses, matches title/body and still resolves blockers
  // from the complete task set even when the blocker is not matched.
  let searched = store.list_task_summaries({
    ..default_query,
    search: Some("ledger rounding"),
  })
  assert_eq(searched.total, 1)
  assert_eq(searched.hidden.length(), 0)
  assert_eq(searched.tasks[0].id, target.id)

  let all_matches = store.list_task_summaries({
    ..default_query,
    include_all: true,
    search: Some("ledger"),
    limit: 0,
  })
  assert_eq(all_matches.total, 3)
  let backlog_summary = all_matches.tasks.filter(fn(task) {
    task.id == backlog.id
  })[0]
  assert_eq(backlog_summary.blocked_by.length(), 1)
  assert_eq(backlog_summary.blocked_by[0], blocker_todo.id)
  assert_eq(backlog_summary.depends_on, [blocker_todo.id])

  // Add enough queued tasks to exercise the default cap and the exact
  // pre-limit group totals.
  for i = 0; i < 35; i = i + 1 {
    let _ = store.create_task("alice", {
      project_id: None,
      repo_id: repo.id,
      title: "extra " + i.to_string(),
      body: "",
      status: Some(Todo),
      priority: Some(Low),
    })
  }
  let capped = store.list_task_summaries(default_query)
  assert_eq(capped.total, 38)
  assert_eq(capped.tasks.length(), 30)
  assert_eq(capped.truncated, 8)
  assert_eq(capped.group_totals.get("todo"), Some(37))
  assert_eq(capped.group_totals.get("in-review"), Some(1))
  // The least urgent todo tail is what gets cut: in-review survives and
  // the total invariant holds.
  assert_eq(
    capped.tasks.length().to_int64() + capped.truncated.to_int64(),
    capped.total.to_int64(),
  )
  assert_true(capped.tasks.any(fn(task) { task.status == InReview }))
  let unlimited = store.list_task_summaries({
    ..default_query,
    limit: 0,
  })
  assert_eq(unlimited.tasks.length(), 38)
  assert_eq(unlimited.truncated, 0)
}
