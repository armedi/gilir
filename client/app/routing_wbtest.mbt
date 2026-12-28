///|
/// Routing behaviour from main's `App.jsx`/`router.js`: the URL is the source of
/// truth, a stale or wrong-task reply is dropped, a missing task keeps its URL,
/// and a tombstoned id never comes back.
test "a deep link opens the task it names" {
  let (model, cmd) = update(initial(), UrlChanged("/tasks/gilir-3"), no_emit())
  assert_eq(model.route, TaskPage("GILIR-3"))
  assert_eq(model.selected(), @domain.TaskId::new(3L))
  assert_eq(model.missing, None)
  assert_true(model.detail_seq > 0)
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
test "repeating the current route changes nothing" {
  let (model, _) = update(initial(), UrlChanged("/tasks/gilir-3"), no_emit())
  let seq = model.detail_seq
  // The canonical form and a trailing slash both resolve to the same route.
  let (model, cmd) = update(model, UrlChanged("/tasks/GILIR-3/"), no_emit())
  assert_eq(@debug.to_string(cmd), "[]")
  assert_eq(model.detail_seq, seq)
}

///|
test "a URL change and a navigation request differ" {
  let emit = no_emit()
  // Navigate only *requests* a push; the model changes when UrlChanged arrives.
  let (model, cmd) = update(initial(), Navigate("/projects"), emit)
  assert_eq(model.route, Queue)
  assert_false(@debug.to_string(cmd) == "[]")
  // Navigating to the route already shown does nothing.
  let (_, cmd) = update(initial(), Navigate("/"), emit)
  assert_eq(@debug.to_string(cmd), "[]")
}

///|
test "an idle tick leaves an in-flight detail request to finish" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-1"), no_emit())
  let seq = model.detail_seq
  assert_true(model.detail_pending)
  // A failed list keeps the retry tick running. The tick must not abort the
  // detail read: a server slower than the tick would otherwise never answer.
  // A live domain event (ServerEvent) is different and forces a fresh read.
  let (model, _) = update(model, TasksFailed(model.filters, "offline"), no_emit())
  let (model, _) = update(model, LiveIdle, no_emit())
  assert_eq(model.detail_seq, seq)
  // The reply that was in flight still applies.
  let detail = body_detail(body_task(1, "new", 20L))
  let (model, _) = update(model, DetailLoaded(seq, detail), no_emit())
  assert_true(model.detail is Some(_))
  assert_false(model.detail_pending)
}

///|
test "a user refresh supersedes an in-flight detail request" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-1"), no_emit())
  let seq = model.detail_seq
  let (model, _) = update(model, Refresh, no_emit())
  assert_eq(model.detail_seq, seq + 1)
  // The earlier request's reply is dropped; the newer one applies.
  let stale = body_detail(body_task(1, "old", 10L))
  let (model, _) = update(model, DetailLoaded(seq, stale), no_emit())
  assert_true(model.detail is None)
  let fresh = body_detail(body_task(1, "new", 20L))
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, fresh),
    no_emit(),
  )
  assert_true(model.detail is Some(_))
}

///|
test "a not-found or invalid reply shows Task not found and keeps the URL" {
  for code in ["not_found", "invalid"] {
    let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-9"), no_emit())
    let (model, _) = update(
      model,
      DetailFailed(model.detail_seq, { code, message: "gone", status: 404, }),
      no_emit(),
    )
    assert_eq(model.missing, Some("GILIR-9"))
    assert_true(model.detail is None)
    // The URL still names the missing task.
    assert_eq(model.route, TaskPage("GILIR-9"))
  }
}

///|
test "another failure is a pane banner, not a missing task" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-9"), no_emit())
  let (model, _) = update(
    model,
    DetailFailed(model.detail_seq, {
      code: "internal_error",
      message: "boom",
      status: 500,
    }),
    no_emit(),
  )
  assert_eq(model.missing, None)
  // main shows this in the pane with a Retry, not as a header notice.
  assert_eq(model.detail_error, Some("boom"))
}

///|
test "a stale failure cannot mark a newer task missing" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-9"), no_emit())
  let old_seq = model.detail_seq
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-10"), no_emit())
  let (model, _) = update(
    model,
    DetailFailed(old_seq, { code: "not_found", message: "gone", status: 404, }),
    no_emit(),
  )
  assert_eq(model.missing, None)
  assert_eq(model.route, TaskPage("GILIR-10"))
}

///|
test "navigating away from a missing task clears the missing state" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-9"), no_emit())
  let (model, _) = update(
    model,
    DetailFailed(model.detail_seq, {
      code: "not_found",
      message: "gone",
      status: 404,
    }),
    no_emit(),
  )
  assert_eq(model.missing, Some("GILIR-9"))
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-10"), no_emit())
  assert_eq(model.missing, None)
}

///|
test "a tombstoned task short-circuits to the not-found state" {
  let query = (initial()).filters
  let task = named_queue_task(4, "doomed", "todo")
  let (model, _) = update(initial(), TasksLoaded(query, [task]), no_emit())
  assert_eq(model.tasks.length(), 1)
  let model = model.forget_task("GILIR-4")
  assert_eq(model.tasks.length(), 0)
  // A deep link to the tombstone never queries and says it is gone: the command
  // holds no request, only the focus moving into the drawer.
  let (model, cmd) = update(model, UrlChanged("/tasks/GILIR-4"), no_emit())
  assert_eq(model.missing, Some("GILIR-4"))
  assert_false(model.detail_pending)
  assert_eq(@debug.to_string(cmd), "[[], ...]")
  // A payload captured before the delete cannot replay the row.
  let (model, _) = update(model, TasksLoaded(query, [task]), no_emit())
  assert_eq(model.tasks.length(), 0)
}

///|
test "a reply that lands after the task is deleted cannot undo the tombstone" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-4"), no_emit())
  let seq = model.detail_seq
  // The task is deleted while its reply is still in flight.
  let model = model.forget_task("GILIR-4")
  assert_eq(model.missing, Some("GILIR-4"))
  // The pre-deletion snapshot must not clear it.
  let snapshot = body_detail(body_task(4, "old", 10L))
  let (model, _) = update(model, DetailLoaded(seq, snapshot), no_emit())
  assert_eq(model.missing, Some("GILIR-4"))
  assert_true(model.detail is None)
}

///|
test "a task opened while Projects is shown opens the task view" {
  // Navigate the way a row click does: a Navigate request, then the URL change
  // the effect reports. This is the U14 path, not a direct URL injection.
  let (model, _) = update(initial(), UrlChanged("/projects"), no_emit())
  assert_eq(model.route, Projects)
  let (model, cmd) = update(model, Navigate("/tasks/GILIR-1"), no_emit())
  // The push is requested but the route only changes on the reported URL.
  assert_eq(model.route, Projects)
  assert_false(@debug.to_string(cmd) == "[]")
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  assert_eq(model.route, TaskPage("GILIR-1"))
}

///|
test "creating a task lands on the created task, or the queue without an id" {
  let emit = no_emit()
  // main mounts the composer only once a repository exists; the form is
  // otherwise the loading state and an edit is refused (GILIR-29).
  let repo : @domain.Repo = {
    id: 1L,
    path: "/srv/repo",
    project_ids: [],
  }
  let (model, _) = update(initial(), ReposLoaded([repo]), emit)
  let (model, _) = update(model, UrlChanged("/tasks/new"), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  assert_eq(model.composer.form.title, "Ship it")
  let (model, _) = update(model, Created(Some("GILIR-5")), emit)
  assert_eq(model.composer.form.title, "")
  // A reply without a usable id falls back to the queue.
  let (model, _) = update(initial(), ReposLoaded([repo]), emit)
  let (model, _) = update(model, UrlChanged("/tasks/new"), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  let (model, _) = update(model, Created(None), emit)
  assert_eq(model.composer.form.title, "")
  // The destination helper is what the message uses.
  assert_eq(created_path(Some("GILIR-5")), Some("/tasks/GILIR-5"))
  assert_eq(created_path(Some("gilir-5")), Some("/tasks/GILIR-5"))
  assert_eq(created_path(Some("nonsense")), Some("/"))
  assert_eq(created_path(None), Some("/"))
}

///|
test "a create that resolves after leaving does not replace the newer page" {
  let emit = no_emit()
  let repo : @domain.Repo = {
    id: 1L,
    path: "/srv/repo",
    project_ids: [],
  }
  let (model, _) = update(initial(), ReposLoaded([repo]), emit)
  let (model, _) = update(model, UrlChanged("/tasks/new"), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  // The user cancels while the write is in flight.
  let (model, _) = update(model, UrlChanged("/projects"), emit)
  let (model, _) = update(model, Created(Some("GILIR-5")), emit)
  // The newer page wins: the create did not take the user to GILIR-5.
  assert_eq(model.route, Projects)
  assert_eq(model.composer.form.title, "")
  // The only command was the list reload, so reporting the still-current URL
  // changes nothing.
  let (_, cmd) = update(model, UrlChanged("/projects"), emit)
  assert_eq(@debug.to_string(cmd), "[]")
}

///|
test "an empty failure message reads Something went wrong." {
  let (model, _) = update(initial(), Failed(""), no_emit())
  assert_eq(model.error, "Something went wrong.")
}
