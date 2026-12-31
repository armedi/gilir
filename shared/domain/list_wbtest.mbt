///|
fn list_task(
  id : Int32,
  status : TaskStatus,
  priority : Priority,
  updated_at : Int64,
  title~ : String = "task",
  body~ : String = "",
  detail~ : String = "",
  project_id~ : Int64 = 1L,
  repo_id~ : Int64 = 1L,
  status_since~ : Int64 = 1L,
) -> Task {
  {
    id: TaskId::new(id.to_int64()).unwrap(),
    project_id,
    repo_id,
    title,
    body,
    status,
    status_detail: detail,
    status_since,
    priority,
    worktree: None,
    created_at: 1L,
    updated_at,
  }
}

///|
fn list_query(
  project_id~ : Int64? = None,
  repo_id~ : Int64? = None,
  statuses~ : Array[TaskStatus] = [],
  include_all~ : Bool = false,
  ready~ : Bool = false,
  priority~ : Priority? = None,
  search~ : String? = None,
  limit~ : Int32 = 0,
) -> TaskListQuery {
  {
    project_id,
    repo_id,
    statuses,
    include_all,
    ready,
    priority,
    search,
    limit,
  }
}

///|
fn list_page(
  tasks : Array[Task],
  projects : Array[Project],
  repos : Array[Repo],
  dependencies : Array[Dependency],
  query : TaskListQuery,
) -> TaskListPage {
  build_task_list_page(tasks, projects, repos, dependencies, query)
}

///|
fn list_ids(page : TaskListPage) -> Array[String] {
  page.tasks.map(fn(task) { task.id.to_string() })
}

///|
test "list text helpers collapse, truncate and take repo basenames" {
  assert_eq(collapse_whitespace("  a\n\n b\t c  "), "a b c")
  assert_eq(collapse_whitespace("   \n\t "), "")
  assert_eq(truncate_with_ellipsis("abcdef", 5), "abcd…")
  assert_eq(truncate_with_ellipsis("abcde", 5), "abcde")
  assert_eq(truncate_with_ellipsis("a😀bc", 3), "a😀…")
  assert_eq(truncate_with_ellipsis("abc", 1), "…")
  assert_eq(truncate_with_ellipsis("abc", 0), "")
  assert_eq(repo_basename("/srv/payments/"), "payments")
  assert_eq(repo_basename("/srv/payments///"), "payments")
  assert_eq(repo_basename("payments"), "payments")
  assert_eq(repo_basename("/"), "/")
  assert_eq(repo_basename(""), "")
}

///|
test "default active listing hides backlog and done after scope filters" {
  let tasks = [
    list_task(1, Backlog, High, 10L),
    list_task(2, Done, High, 10L),
    list_task(3, Todo, High, 100L),
    list_task(4, Todo, Low, 100L),
    list_task(5, InReview, Medium, 100L),
    list_task(6, Backlog, High, 10L, project_id=2L),
  ]
  let page = list_page(tasks, [], [], [], list_query(project_id=Some(1L), repo_id=Some(1L)))
  assert_eq(page.total, 3)
  assert_eq(page.truncated, 0)
  assert_eq(list_ids(page), ["GILIR-5", "GILIR-3", "GILIR-4"])
  assert_eq(page.hidden.get("backlog"), Some(1))
  assert_eq(page.hidden.get("done"), Some(1))
  assert_eq(page.group_totals.get("in-review"), Some(1))
  assert_eq(page.group_totals.get("todo"), Some(2))
  // Priority narrows before the hidden counts, so only the matching backlog and
  // done rows are hidden.
  let urgent = list_page(tasks, [], [], [], list_query(project_id=Some(1L), priority=Some(Urgent)))
  assert_eq(list_ids(urgent), [])
  match urgent.hidden.get("backlog") {
    Some(_) => fail("no urgent backlog exists")
    None => ()
  }
}

///|
test "explicit statuses and include_all widen scope without hidden counts" {
  let tasks = [
    list_task(1, Backlog, Medium, 1L),
    list_task(2, Done, Medium, 1L),
    list_task(3, Todo, Medium, 1L),
    list_task(4, Todo, Medium, 1L),
    list_task(5, InReview, Medium, 1L),
  ]
  let statuses = [
    TaskStatus::Todo, InReview,
  ]
  let scoped = list_page(tasks, [], [], [], list_query(statuses=statuses))
  assert_eq(scoped.total, 3)
  assert_eq(scoped.hidden.length(), 0)
  let all = list_page(tasks, [], [], [], list_query(include_all=true))
  assert_eq(all.total, 5)
  assert_eq(all.hidden.length(), 0)
  assert_eq(all.tasks.length(), 5)
}

///|
test "search is tokenised AND across fields and spans all statuses" {
  let long_detail = "x".repeat(240) + " needle"
  let tasks = [
    list_task(
      1,
      Backlog,
      Medium,
      1L,
      title="Fix Ledger",
      body="migration plan",
      detail="waiting on Approval",
    ),
    list_task(2, Done, Medium, 1L, title="Other", body="Ledger", detail=""),
    list_task(3, Todo, Medium, 1L, title="Fix", detail=long_detail),
  ]
  // Tokens match different fields and include the done task.
  let cross = list_page(tasks, [], [], [], list_query(search=Some("FIX approval")))
  assert_eq(list_ids(cross), ["GILIR-1"])
  assert_eq(cross.total, 1)
  assert_eq(cross.hidden.length(), 0)
  // Done is searchable too, case-insensitively.
  let done = list_page(tasks, [], [], [], list_query(search=Some("oThEr ledger")))
  assert_eq(list_ids(done), ["GILIR-2"])
  // Search reads the raw detail, not the 200-character summary.
  let raw = list_page(tasks, [], [], [], list_query(search=Some("needle")))
  assert_eq(list_ids(raw), ["GILIR-3"])
}

///|
test "listing orders by urgency group then priority or completion time" {
  let tasks = [
    list_task(2, InReview, Low, 5L),
    list_task(3, InProgress, Urgent, 1L),
    list_task(4, Blocked, Low, 1L),
    list_task(6, Todo, Medium, 10L),
    list_task(7, Todo, Medium, 20L),
    list_task(8, Todo, Urgent, 1L),
    list_task(9, Todo, Medium, 20L),
    list_task(10, Backlog, Low, 1L),
    list_task(11, Done, Urgent, 100L),
    list_task(12, Done, Low, 200L),
    list_task(14, Done, Low, 200L),
  ]
  let page = list_page(tasks, [], [], [], list_query(include_all=true))
  assert_eq(page.tasks.map(fn(task) { task.id.value }), [
    2L, 3L, 4L, 8L, 9L, 7L, 6L, 10L, 14L, 12L, 11L,
  ])
}

///|
test "ready lists claimable tasks by priority then age" {
  let id = fn(value : Int64) { TaskId::new(value).unwrap() }
  let tasks = [
    list_task(1, Todo, Low, 90L),
    list_task(2, Todo, Medium, 10L),
    list_task(3, Todo, Medium, 99L),
    list_task(4, Todo, Urgent, 1L),
    list_task(5, Todo, Urgent, 1L),
    list_task(6, Todo, High, 1L, repo_id=2L),
    list_task(7, InReview, Urgent, 1L),
    list_task(8, Done, Urgent, 1L),
    list_task(9, Backlog, Urgent, 1L),
  ]
  let dependencies = [
    // Work in review still blocks; finished work does not.
    { task_id: id(4L), depends_on: id(7L), },
    { task_id: id(5L), depends_on: id(8L), },
  ]
  let ready = list_page(tasks, [], [], dependencies, list_query(ready=true))
  assert_eq(ready.tasks.map(fn(task) { task.id.value }), [5L, 6L, 2L, 3L, 1L])
  assert_eq(ready.hidden.length(), 0)
  // It composes with the scope filters and the cap.
  let scoped = list_page(
    tasks,
    [],
    [],
    dependencies,
    list_query(ready=true, repo_id=Some(1L), limit=2),
  )
  assert_eq(scoped.tasks.map(fn(task) { task.id.value }), [5L, 2L])
  assert_eq(scoped.total, 4)
}

///|
test "search case folds Unicode text" {
  let tasks = [
    list_task(1, Todo, Medium, 1L, title="Réparer le registre"),
    list_task(2, Done, Medium, 1L, title="Straße"),
  ]
  assert_eq(
    list_ids(list_page(tasks, [], [], [], list_query(search=Some("RÉPARER")))),
    ["GILIR-1"],
  )
  assert_eq(
    list_ids(list_page(tasks, [], [], [], list_query(search=Some("STRASSE")))),
    ["GILIR-2"],
  )
}

///|
test "limit slices the least urgent tail and records totals" {
  let tasks = [
    list_task(1, InReview, Low, 1L),
    list_task(2, Todo, High, 1L),
    list_task(3, Todo, Medium, 1L),
    list_task(4, Todo, Low, 1L),
  ]
  let capped = list_page(tasks, [], [], [], list_query(limit=2))
  assert_eq(capped.total, 4)
  assert_eq(capped.truncated, 2)
  assert_eq(capped.tasks.length(), 2)
  assert_eq(capped.tasks.length().to_int64() + capped.truncated.to_int64(), capped.total.to_int64())
  assert_eq(list_ids(capped), ["GILIR-1", "GILIR-2"])
  assert_eq(capped.group_totals.get("in-review"), Some(1))
  assert_eq(capped.group_totals.get("todo"), Some(3))
  // include_all does not lift an explicit cap.
  let all_capped = list_page(tasks, [], [], [], list_query(include_all=true, limit=1))
  assert_eq(all_capped.total, 4)
  assert_eq(all_capped.truncated, 3)
  // limit 0 disables the cap.
  let unlimited = list_page(tasks, [], [], [], list_query(limit=0))
  assert_eq(unlimited.truncated, 0)
  assert_eq(unlimited.tasks.length(), 4)
}

///|
test "summaries resolve names, details and unresolved direct blockers" {
  let detail = "line one\n\n line two\t" + " y".repeat(220)
  let tasks = [
    list_task(10, Todo, High, 50L, detail=detail, project_id=1L, repo_id=2L, status_since=40L),
    list_task(11, Backlog, Low, 1L),
    list_task(9, Todo, Low, 1L),
    list_task(12, Blocked, Low, 1L),
    list_task(13, InReview, Low, 1L),
    list_task(14, Done, Low, 1L),
  ]
  let projects = [{ id: 1L, name: "payments" }]
  let repos = [{ id: 2L, path: "/srv/payments/", project_ids: [1L] }]
  let dependencies = [
    { task_id: TaskId::new(10L).unwrap(), depends_on: TaskId::new(14L).unwrap() },
    { task_id: TaskId::new(10L).unwrap(), depends_on: TaskId::new(11L).unwrap() },
    { task_id: TaskId::new(10L).unwrap(), depends_on: TaskId::new(9L).unwrap() },
    { task_id: TaskId::new(10L).unwrap(), depends_on: TaskId::new(12L).unwrap() },
    { task_id: TaskId::new(10L).unwrap(), depends_on: TaskId::new(13L).unwrap() },
    // Duplicate rows collapse into one dependency.
    { task_id: TaskId::new(10L).unwrap(), depends_on: TaskId::new(14L).unwrap() },
  ]
  let page = list_page(tasks, projects, repos, dependencies, list_query(include_all=true))
  let target = page.tasks.filter(fn(task) { task.id.value == 10L })[0]
  assert_eq(target.id.to_string(), "GILIR-10")
  assert_eq(target.project, "payments")
  assert_eq(target.repo, "payments")
  assert_eq(target.status_since, 40L)
  assert_eq(target.updated_at, 50L)
  // Every blocker short of done is unresolved, in numeric id order rather than
  // lexical string order.
  assert_eq(target.blocked_by.map(fn(id) { id.to_string() }), [
    "GILIR-9", "GILIR-11", "GILIR-12", "GILIR-13",
  ])
  // All direct dependencies are kept, including the completed blocker, in the
  // same ascending numeric order with duplicates removed.
  assert_eq(target.depends_on.map(fn(id) { id.to_string() }), [
    "GILIR-9", "GILIR-11", "GILIR-12", "GILIR-13", "GILIR-14",
  ])
  // Detail is trimmed/collapsed and capped at 200 characters including `…`.
  assert_false(target.status_detail.contains("\n"))
  assert_true(target.status_detail.has_prefix("line one line two"))
  assert_eq(target.status_detail.iter().count(), 200)
  assert_true(target.status_detail.has_suffix("…"))
}
