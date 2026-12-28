///|
/// A queue row for tests, with the fields the sidebar reads.
fn queue_task(
  id : Int32,
  status : String,
  priority : String,
  updated_at : Int64,
) -> QueueTask {
  let key = "GILIR-" + id.to_string()
  {
    id: key,
    project_id: Some(1L),
    repo_id: Some(1L),
    title: "First",
    status,
    status_detail: "",
    status_since: Some(0L),
    blocked_by: [],
    priority,
    updated_at: if updated_at > 0L { Some(updated_at) } else { None },
    worktree: None,
  }
}

///|
fn named_queue_task(id : Int32, title : String, status : String) -> QueueTask {
  let task = queue_task(id, status, "medium", 0L)
  { ..task, title }
}

///|
fn queue_task_ids(tasks : Array[QueueTask]) -> Array[String] {
  tasks.map(fn(task) { task.id })
}

///|
test "sort order is priority, then updated_at descending, then id" {
  let tasks = [
    queue_task(1, "todo", "low", 100L),
    queue_task(2, "todo", "urgent", 5L),
    queue_task(3, "todo", "medium", 200L),
    queue_task(4, "todo", "medium", 300L),
    queue_task(5, "todo", "medium", 200L),
  ]
  assert_eq(queue_task_ids(sort_queue_tasks(tasks)), [
    "GILIR-2",
    "GILIR-4",
    "GILIR-5",
    "GILIR-3",
    "GILIR-1",
  ])
}

///|
test "an unknown priority sorts last" {
  let tasks = [
    queue_task(1, "todo", "critical", 999L),
    queue_task(2, "todo", "low", 0L),
    queue_task(3, "todo", "medium", 0L),
  ]
  // Both known priorities come before the unknown one, whatever their times.
  assert_eq(queue_task_ids(sort_queue_tasks(tasks)), ["GILIR-3", "GILIR-2", "GILIR-1"])
}

///|
test "time alone decides order at equal priority, unknown last" {
  let tasks = [
    queue_task(1, "todo", "medium", 100L),
    queue_task(2, "todo", "medium", 300L),
    queue_task(3, "todo", "medium", 0L),
  ]
  // 300 > 100 > unknown(0): time is the only difference.
  assert_eq(queue_task_ids(sort_queue_tasks(tasks)), ["GILIR-2", "GILIR-1", "GILIR-3"])
}

///|
test "ids sort numerically, so GILIR-10 comes before GILIR-9" {
  let tasks = [
    queue_task(9, "todo", "medium", 10L),
    queue_task(10, "todo", "medium", 10L),
  ]
  assert_eq(queue_task_ids(sort_queue_tasks(tasks)), ["GILIR-10", "GILIR-9"])
}

///|
test "groups follow the queue order, drop empty ones and unknown statuses" {
  let groups = group_queue_tasks([
    queue_task(1, "done", "medium", 1L),
    queue_task(2, "todo", "medium", 1L),
    queue_task(3, "todo", "medium", 1L),
    queue_task(4, "mystery", "medium", 1L),
    queue_task(5, "in-review", "medium", 1L),
  ])
  assert_eq(groups.map(fn(group) { group.status }), ["in-review", "todo", "done"])
  assert_eq(queue_task_ids(groups[1].tasks), ["GILIR-3", "GILIR-2"])
}

///|
test "only a todo task reports readiness, naming what it waits on" {
  let todo = queue_task(1, "todo", "medium", 1L)
  assert_eq(todo.readiness(), Some(("ready", "Ready")))
  assert_eq(
    { ..todo, blocked_by: ["GILIR-2"] }.readiness(),
    Some(("waits", "Waits on GILIR-2")),
  )
  assert_eq(
    { ..todo, blocked_by: ["GILIR-2", "GILIR-3", "GILIR-4"] }.readiness(),
    Some(("waits", "Waits on GILIR-2 +2")),
  )
  assert_eq(queue_task(1, "backlog", "medium", 1L).readiness(), None)
  assert_eq(queue_task(1, "in-progress", "medium", 1L).readiness(), None)
}

///|
test "only Done starts collapsed, and filtering to Done expands it" {
  let overrides : Map[String, Bool] = Map([])
  assert_true(group_collapsed(overrides, "done", ""))
  assert_false(group_collapsed(overrides, "done", "done"))
  assert_false(group_collapsed(overrides, "todo", ""))
  let open : Map[String, Bool] = Map([("done", false)])
  assert_false(group_collapsed(open, "done", ""))
  let closed : Map[String, Bool] = Map([("todo", true)])
  assert_true(group_collapsed(closed, "todo", ""))
}

///|
test "humanize splits separators and capitalises" {
  assert_eq(humanize("changes_requested"), "Changes requested")
  assert_eq(humanize("in-progress"), "In progress")
  assert_eq(humanize(""), "Unknown")
}

///|
test "unknown status and priority give neutral tones" {
  assert_eq(known_status("todo"), "todo")
  assert_eq(known_status("mystery"), "neutral")
  assert_eq(known_priority("critical"), "neutral")
  assert_eq(known_priority("urgent"), "urgent")
  assert_eq(priority_rank_text("critical"), 4)
  assert_eq(priority_bars_text("critical"), 0)
  assert_eq(priority_label_text("critical"), "Critical")
}

///|
fn repo(id : Int64, path : String, projects : Array[Int64]) -> Repo {
  { id, path, project_ids: projects }
}

///|
fn project(id : Int64, name : String) -> Project {
  { id, name }
}

///|
test "repoGroups lists ungrouped repos for a selected project" {
  let repos = [repo(1L, "/a", [10L, 20L]), repo(2L, "/b", [20L])]
  let projects = [project(10L, "alpha"), project(20L, "beta")]
  let (grouped, groups) = repo_groups(projects, repos, "10")
  assert_false(grouped)
  assert_eq(groups.length(), 1)
  assert_eq(groups[0].repos.length(), 1)
  assert_eq(groups[0].repos[0].id, 1L)
}

///|
test "repoGroups groups by project and lists unlinked repositories once" {
  let repos = [repo(1L, "/a", [10L, 20L]), repo(2L, "/b", [20L]), repo(3L, "/c", [])]
  let projects = [project(10L, "alpha"), project(20L, "beta")]
  let (grouped, groups) = repo_groups(projects, repos, "")
  assert_true(grouped)
  assert_eq(groups.length(), 3)
  // A multi-project repo appears once under each project.
  assert_eq(groups[0].repos.map(fn(item) { item.id }), [1L])
  assert_eq(groups[1].repos.map(fn(item) { item.id }), [1L, 2L])
  assert_eq(groups[2].label, "Unlinked repositories")
  assert_eq(groups[2].repos.map(fn(item) { item.id }), [3L])
}

///|
test "filter hygiene clears a repo not linked to the project" {
  let repos = [repo(1L, "/a", [10L]), repo(2L, "/b", [20L])]
  let projects = [project(10L, "alpha"), project(20L, "beta")]
  let filters : QueueFilters = {
    project: "10",
    repo: "2",
    status: "",
    priority: "",
  }
  let next = sanitize_filters(filters, projects, repos, true, true)
  assert_eq(next.repo, "")
  assert_eq(next.project, "10")
}

///|
test "filter hygiene drops a project or repo that disappeared" {
  let repos = [repo(1L, "/a", [10L])]
  let projects = [project(10L, "alpha")]
  let filters : QueueFilters = {
    project: "99",
    repo: "1",
    status: "",
    priority: "",
  }
  let next = sanitize_filters(filters, projects, repos, true, true)
  assert_eq(next.project, "")
  // An unloaded list must not wipe a chosen project, and with a project and
  // repo both set, an unknown repo is cleared by the linkage rule either way.
  let kept = sanitize_filters(filters, [], [], false, false)
  assert_eq(kept.project, "99")
  assert_eq(kept.repo, "")
}

///|
test "the decoder keeps unknown status and priority and invalid timestamps" {
  let encoded = @json.parse(
    "{\"id\":\"GILIR-7\",\"project_id\":1,\"repo_id\":2,\"title\":\"Odd\",\"status\":\"mystery\",\"priority\":\"critical\",\"updated_at\":0}",
  ) catch {
    _ => fail("fixture must parse")
  }
  let task = queue_task_from_json(encoded).unwrap()
  assert_eq(task.status, "mystery")
  assert_eq(task.priority, "critical")
  assert_eq(task.updated_at, None)
  assert_eq(task.project_id, Some(1L))
}

///|
test "the decoder canonicalises ids and drops only non-objects" {
  let lower = @json.parse("{\"id\":\"gilir-5\",\"status\":\"done\"}") catch {
    _ => fail("fixture must parse")
  }
  assert_eq(queue_task_from_json(lower).unwrap().id, "GILIR-5")
  assert_true(queue_task_from_json(@json.Json::string("nope")) is None)
  // An id above the TaskId range still keeps its canonical spelling.
  let huge = @json.parse("{\"id\":\"GILIR-9999999999999999999\",\"status\":\"done\"}") catch {
    _ => fail("fixture must parse")
  }
  assert_eq(queue_task_from_json(huge).unwrap().id, "GILIR-9999999999999999999")
}

///|
test "task.list arguments always include the full queue, and status uses statuses" {
  let empty = empty_filters()
  let empty_text = empty.args().stringify()
  assert_true(empty_text.contains("\"include_all\":true"))
  assert_true(empty_text.contains("\"limit\":0"))
  assert_false(empty_text.contains("project_id"))
  assert_false(empty_text.contains("repo_id"))
  assert_false(empty_text.contains("statuses"))
  let filters : QueueFilters = {
    project: "3",
    repo: "4",
    status: "todo",
    priority: "high",
  }
  let text = filters.args().stringify()
  assert_true(text.contains("\"project_id\":3"))
  assert_true(text.contains("\"repo_id\":4"))
  assert_true(text.contains("\"statuses\":[\"todo\"]"))
  assert_false(text.contains("\"status\":"))
  assert_true(text.contains("\"priority\":\"high\""))
  assert_true(text.contains("\"include_all\":true"))
  assert_true(text.contains("\"limit\":0"))
}

///|
test "queue_tasks reads the envelope tasks array and drops non-envelopes" {
  let payload = @json.parse(
    "{\"tasks\":[{\"id\":\"GILIR-2\",\"project_id\":1,\"repo_id\":1,\"title\":\"B\",\"status\":\"todo\",\"status_detail\":\"why\",\"blocked_by\":[\"GILIR-9\"],\"priority\":\"high\",\"status_since\":5,\"updated_at\":20},{\"id\":\"GILIR-1\",\"project_id\":1,\"repo_id\":1,\"title\":\"A\",\"status\":\"todo\",\"priority\":\"low\",\"updated_at\":10}],\"total\":2,\"hidden\":{\"done\":3},\"truncated\":0}",
  ) catch {
    _ => fail("fixture must parse")
  }
  let rows = queue_tasks(payload, ["GILIR-1"])
  assert_eq(queue_task_ids(rows), ["GILIR-2"])
  assert_eq(rows[0].status, "todo")
  assert_eq(rows[0].status_detail, "why")
  assert_eq(rows[0].blocked_by, ["GILIR-9"])
  let legacy_array = @json.parse(
    "[{\"id\":\"GILIR-1\",\"status\":\"todo\"}]",
  ) catch {
    _ => fail("fixture must parse")
  }
  assert_eq(queue_tasks(legacy_array, []).length(), 0)
}

///|
test "humanize and basename handle non-BMP characters" {
  assert_eq(humanize("🚀-urgent"), "🚀 urgent")
  assert_eq(basename("/src/🚀-repo"), "🚀-repo")
  assert_eq(basename("/src/🚀-repo/"), "🚀-repo")
}

///|
test "an out-of-range timestamp is treated as unknown" {
  let encoded = @json.parse(
    "{\"id\":\"GILIR-1\",\"status\":\"done\",\"updated_at\":9000000000000000}",
  ) catch {
    _ => fail("fixture must parse")
  }
  assert_eq(queue_task_from_json(encoded).unwrap().updated_at, None)
  let ok = @json.parse("{\"id\":\"GILIR-1\",\"status\":\"done\",\"updated_at\":1700000000000}") catch {
    _ => fail("fixture must parse")
  }
  assert_eq(queue_task_from_json(ok).unwrap().updated_at, Some(1700000000000L))
}

///|
test "projects and repos are ordered by id for the option lists" {
  let projects = [project(9L, "zeta"), project(2L, "alpha")]
  assert_eq(projects_in_id_order(projects).map(fn(p) { p.id }), [2L, 9L])
  let repos = [repo(5L, "/z", []), repo(1L, "/a", [])]
  assert_eq(repos_in_id_order(repos).map(fn(r) { r.id }), [1L, 5L])
}

///|
test "rpc arguments round-trip through the request envelope" {
  let filters : QueueFilters = {
    project: "2",
    repo: "",
    status: "in-review",
    priority: "",
  }
  let body = rpc_request("task.list", filters.args()).stringify()
  // The dashboard speaks as main's `user` actor and sends the envelope scope.
  assert_true(body.contains("\"actor\":\"user\""))
  assert_true(body.contains("\"project_id\":2"))
  assert_true(body.contains("\"statuses\":[\"in-review\"]"))
  assert_true(body.contains("\"include_all\":true"))
  assert_true(body.contains("\"limit\":0"))
  assert_false(body.contains("repo_id"))
  assert_false(body.contains("priority"))
}
