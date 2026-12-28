///|
/// The live-update stream: main's change loop expressed in the port's SSE
/// transport. These drive the pure `update` and the rendered HTML, so they
/// assert observable behaviour: when an event refreshes, how a reconnect resets
/// the cursor, how the stream and detail banners appear and retry, and how a
/// failed read recovers.

///|
fn live_render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
/// A domain event frame payload, the shape the server sends.
fn event_frame(id : Int64, kind : String, data : @json.Json) -> String {
  @json.Json::object({
    "id": @json.Json::number(id.to_double()),
    "timestamp": @json.Json::number(1000.0),
    "actor": @json.Json::string("cli"),
    "type": @json.Json::string(kind),
    "data": data,
  }).stringify()
}

///|
fn live_apply(model : Model, msg : Msg) -> Model {
  update(model, msg, no_emit()).0
}

///|
/// A reconnect starts at the live edge, so it reloads to close the gap.
test "a reconnect reloads to close the missed-change gap" {
  // A reconnect starts at the live edge, so anything that changed while the
  // stream was down must be reloaded instead of waiting for the next event.
  let (_, cmd) = update(initial(), LiveOpened, no_emit())
  assert_false(@debug.to_string(cmd) == "[]")
  let opened = live_apply(initial(), LiveOpened)
  assert_eq(opened.live_error, None)
}

///|
/// Mount reads nothing itself: the stream's open or first failure
/// issues the page's one initial load, and later failures do not repeat it.
test "the first load waits for the stream's open or failure" {
  assert_false(initial().booted)
  let (opened, _) = update(initial(), LiveOpened, no_emit())
  assert_true(opened.booted)
  let (failed, cmd) = update(initial(), LiveFailed("down"), no_emit())
  assert_true(failed.booted)
  assert_false(@debug.to_string(cmd) == "[]")
  let (_, again) = update(failed, LiveFailed("down"), no_emit())
  assert_eq(@debug.to_string(again), "[]")
}

///|
test "a detail failure shows the pane banner and retries in place" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-1"), no_emit())
  let seq = model.detail_seq
  let (model, _) = update(model, DetailFailed(seq, {
    code: "internal_error",
    message: "boom",
    status: 500,
  }), no_emit())
  assert_eq(model.detail_error, Some("boom"))
  // No snapshot loaded yet: main's "Could not load this task." wording.
  let html = live_render(model)
  assert_true(html.contains("Could not load this task. boom"))
  assert_true(html.contains("Retry"))
  // With a snapshot present it is a paused refresh instead.
  let detail = body_detail(body_task(1, "body", 10L))
  let (model, _) = update(model, DetailLoaded(model.detail_seq, detail), no_emit())
  assert_eq(model.detail_error, None)
  let (model, _) = update(model, DetailFailed(model.detail_seq, {
    code: "internal_error",
    message: "again",
    status: 500,
  }), no_emit())
  let html = live_render(model)
  assert_true(html.contains("Live updates paused. again"))
}

///|
test "an idle tick retries a failed read only" {
  // Nothing failed: the idle signal does nothing.
  let (_, cmd) = update(initial(), LiveIdle, no_emit())
  assert_eq(@debug.to_string(cmd), "[]")
  // One failed list alone triggers a retry.
  let model = live_apply(initial(), TasksFailed(initial().filters, "down"))
  let (_, cmd) = update(model, LiveIdle, no_emit())
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
/// A live event refreshes the lists and the open detail immediately, without
/// the old fixed 5 s tick.
test "a live event refreshes the queue and the open task" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-1"), no_emit())
  assert_true(model.detail_pending)
  let event = event_frame(7L, "task.updated", @json.Json::object({}))
  let (model, cmd) = update(model, ServerEvent(event), no_emit())
  assert_eq(model.last_event, 7L)
  // The refresh is a real command (loads plus detail), not a no-op.
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
/// An event the stream already delivered does not refresh again: main drops a
/// cursor that did not advance.
test "a repeated event id does not refresh" {
  let model = live_apply(initial(), ServerEvent(event_frame(
    3L, "task.updated", @json.Json::object({}),
  )))
  let (_, cmd) = update(model, ServerEvent(event_frame(
    3L, "task.updated", @json.Json::object({}),
  )), no_emit())
  assert_eq(@debug.to_string(cmd), "[]")
}

///|
/// Only a broken *read* starts the retry timer. An action notice ("select a
/// task first") is not a read failure and must never keep the 5 s timer alive.
test "an action notice does not start the retry timer" {
  let model = live_apply(initial(), Failed("select a task first"))
  assert_eq(model.detail_error, None)
  assert_false(model.read_failed())
  let (_, cmd) = update(model, LiveIdle, no_emit())
  assert_eq(@debug.to_string(cmd), "[]")
  // GILIR-32's notice surface owns action errors; the header banner does not
  // repeat one.
  assert_false(live_render(model).contains("select a task first"))
}

///|
/// A failed list read starts the retry, and a successful reload clears it, so
/// the timer stops once the read recovers.
test "a list failure retries and clears on success" {
  let filters = initial().filters
  let model = live_apply(initial(), TasksFailed(filters, "offline"))
  assert_eq(model.tasks_error, Some("offline"))
  let (_, cmd) = update(model, LiveIdle, no_emit())
  assert_false(@debug.to_string(cmd) == "[]")
  assert_true(live_render(model).contains("offline"))
  // Another list succeeding must not hide the stale one.
  let other = live_apply(model, ProjectsLoaded([]))
  assert_eq(other.tasks_error, Some("offline"))
  // The list that failed succeeding clears it; the next idle does nothing.
  let recovered = live_apply(model, TasksLoaded(filters, []))
  assert_eq(recovered.tasks_error, None)
  let (_, cmd) = update(recovered, LiveIdle, no_emit())
  assert_eq(@debug.to_string(cmd), "[]")
  // Each list clears only its own failure.
  let projects = live_apply(initial(), ProjectsFailed({
    code: "network_error",
    message: "offline",
    status: 0,
  }))
  assert_eq(live_apply(projects, ProjectsLoaded([])).projects_error, None)
  let repos = live_apply(initial(), ReposFailed({
    code: "network_error",
    message: "offline",
    status: 0,
  }))
  assert_eq(live_apply(repos, ReposLoaded([])).repos_error, None)
}

///|
/// A pane failure does not survive navigation. Leaving the task clears it, so
/// it cannot show under another task or keep the timer alive on the queue.
test "a detail failure does not survive navigation" {
  let (model, _) = update(initial(), UrlChanged("/tasks/GILIR-1"), no_emit())
  let (model, _) = update(model, DetailFailed(model.detail_seq, {
    code: "internal_error",
    message: "boom",
    status: 500,
  }), no_emit())
  assert_eq(model.detail_error, Some("boom"))
  // Moving to another task clears it before that task's own read resolves.
  let (other, _) = update(model, UrlChanged("/tasks/GILIR-2"), no_emit())
  assert_eq(other.detail_error, None)
  assert_false(live_render(other).contains("boom"))
  // Leaving for the queue clears it and stops the retry timer.
  let (queue, _) = update(model, UrlChanged("/"), no_emit())
  assert_eq(queue.detail_error, None)
  let (_, cmd) = update(queue, LiveIdle, no_emit())
  assert_eq(@debug.to_string(cmd), "[]")
}

///|
/// `read_failed` is the single condition for the retry timer, so a test can
/// assert it directly rather than through the rendered subscription list.
test "only a broken read counts as read_failed" {
  assert_false(initial().read_failed())
  assert_true(({ ..initial(), tasks_error: Some("x") }).read_failed())
  assert_true(({ ..initial(), projects_error: Some("x") }).read_failed())
  assert_true(({ ..initial(), repos_error: Some("x") }).read_failed())
  assert_true(({ ..initial(), detail_error: Some("x") }).read_failed())
  // An action notice is not a read failure.
  assert_false(({ ..initial(), error: "select a task first" }).read_failed())
}

///|
/// The server may come back on another database, whose events count from a lower
/// id. A reconnect reloads everything anyway, so the baseline restarts with it.
test "a reconnect accepts lower event ids" {
  let model = live_apply(initial(), ServerEvent(event_frame(
    50L, "task.updated", @json.Json::object({}),
  )))
  assert_eq(model.last_event, 50L)
  let model = live_apply(model, LiveOpened)
  let (model, cmd) = update(model, ServerEvent(event_frame(
    2L, "task.updated", @json.Json::object({}),
  )), no_emit())
  assert_eq(model.last_event, 2L)
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
test "a stream failure shows a banner until the stream reopens" {
  let model = live_apply(initial(), LiveFailed("Cannot reach the Gilir API."))
  let html = live_render(model)
  assert_true(html.contains("<strong>Live updates unavailable.</strong>"))
  assert_true(html.contains("Cannot reach the Gilir API."))
  assert_true(html.contains("Retry"))
  assert_false(live_render(live_apply(model, LiveOpened)).contains("live-banner"))
}
