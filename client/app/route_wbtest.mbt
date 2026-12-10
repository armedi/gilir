///|
/// Route parsing scenarios from main's `router.js`/`shell.js` and its
/// `staticPagePath` tests: fixed segments match case-insensitively, a task id
/// must be canonical, and anything else is the not-found page.
test "fixed routes match case-insensitively and ignore trailing slashes" {
  assert_eq(parse_route("/"), Queue)
  assert_eq(parse_route(""), Queue)
  assert_eq(parse_route("/tasks/new"), NewTask)
  assert_eq(parse_route("/TASKS/New"), NewTask)
  assert_eq(parse_route("/tasks/new/"), NewTask)
  assert_eq(parse_route("/projects"), Projects)
  assert_eq(parse_route("/Projects/"), Projects)
  assert_eq(parse_route("/projects/repos/new"), AddRepo)
  assert_eq(parse_route("/PROJECTS/REPOS/NEW/"), AddRepo)
}

///|
test "a task route canonicalises its id" {
  assert_eq(parse_route("/tasks/GILIR-12"), TaskPage("GILIR-12"))
  assert_eq(parse_route("/tasks/gilir-12"), TaskPage("GILIR-12"))
  assert_eq(parse_route("/TASKS/Gilir-12/"), TaskPage("GILIR-12"))
  assert_eq(
    parse_route("/tasks/GILIR-9223372036854775807"),
    TaskPage("GILIR-9223372036854775807"),
  )
}

///|
test "a non-canonical task segment is not a task route" {
  // Above the int64 range, non-positive, leading zero, malformed, deeper path.
  for
    path in [
      "/tasks/GILIR-9223372036854775808", "/tasks/GILIR-10000000000000000000", "/tasks/GILIR-0",
      "/tasks/GILIR-012", "/tasks/GILIR-", "/tasks/GILIR-1a", "/tasks/GILIR-+1",
      "/tasks/12", "/tasks/%20GILIR-1", "/tasks/GILIR-1/extra", "/tasks/", "/tasks",
    ] {
    assert_eq(parse_route(path), NotFound)
  }
}

///|
test "a percent-encoded task segment decodes like main's router" {
  // Solid's router decodes the dynamic segment before `isTaskId`, so an escaped
  // hyphen still names the task.
  assert_eq(parse_route("/tasks/GILIR%2D1"), TaskPage("GILIR-1"))
  assert_eq(parse_route("/tasks/gilir%2d12"), TaskPage("GILIR-12"))
  // A malformed escape is not a page.
  assert_eq(parse_route("/tasks/GILIR%zz"), NotFound)
  assert_eq(parse_route("/tasks/GILIR-1%"), NotFound)
  // Decoding never turns a non-id into an id.
  assert_eq(parse_route("/tasks/%20GILIR-1"), NotFound)
}

///|
test "a doubled slash is never a page" {
  assert_eq(parse_route("//"), NotFound)
  assert_eq(parse_route("//tasks/new"), NotFound)
  assert_eq(parse_route("/tasks//GILIR-1"), NotFound)
  assert_eq(parse_route("/projects//"), NotFound)
}

///|
test "unknown addresses are the not-found page" {
  assert_eq(parse_route("/nope"), NotFound)
  assert_eq(parse_route("/queue"), NotFound)
  assert_eq(parse_route("/index.html"), NotFound)
  assert_eq(parse_route("/tasks/new///"), NotFound)
}

///|
test "a query or fragment is cut before parsing" {
  assert_eq(parse_route("/projects?x=1#y"), Projects)
  assert_eq(parse_route("/tasks/GILIR-3#top"), TaskPage("GILIR-3"))
}

///|
test "canonical_task_id mirrors main's isTaskId" {
  assert_eq(canonical_task_id("gilir-7"), Some("GILIR-7"))
  assert_eq(canonical_task_id("GILIR-7"), Some("GILIR-7"))
  // No trimming: main's route filter rejects surrounding space.
  assert_eq(canonical_task_id(" GILIR-7"), None)
  assert_eq(canonical_task_id("GILIR-7 "), None)
  // Non-ASCII digits are not accepted.
  assert_eq(canonical_task_id("GILIR-٣"), None)
  assert_eq(canonical_task_id("GILIR-0"), None)
  assert_eq(canonical_task_id(""), None)
  assert_true(is_task_id("GILIR-1"))
  assert_false(is_task_id("GILIR-01"))
}

///|
test "routes round-trip through their path" {
  for
    route in [
      Route::Queue,
      Route::NewTask,
      Route::TaskPage("GILIR-3"),
      Route::Projects,
      Route::AddRepo,
    ] {
    assert_eq(parse_route(route.path()), route)
  }
  assert_eq(task_path("GILIR-3"), "/tasks/GILIR-3")
}

///|
test "navigating to the current route is a no-op" {
  assert_eq(nav_target(Projects, "/projects/"), None)
  assert_eq(nav_target(TaskPage("GILIR-1"), "/tasks/gilir-1"), None)
  assert_eq(nav_target(Projects, "/"), Some("/"))
  assert_eq(nav_target(Queue, "/tasks/new"), Some("/tasks/new"))
}
