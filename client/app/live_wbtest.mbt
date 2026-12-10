///|
/// The live-update stream: main's change loop expressed in the port's SSE
/// transport. These drive the pure `update` and the rendered HTML, so they
/// assert observable behaviour: what the header shows, when a frame refreshes,
/// how a restart resets the cursors and the bridge cursor, how the stream and
/// detail banners appear and retry, and how a failed read recovers.

///|
fn live_render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
/// A `service` frame payload, the shape the server sends.
fn service_frame(
  paused : Bool,
  max : Int32,
  occupied : Int32?,
  watcher_error : String,
  started_at : Int64,
) -> String {
  @json.Json::object({
    "instance": @json.Json::string("gilir-test"),
    "started_at": @json.Json::number(started_at.to_double()),
    "revision": @json.Json::number(1.0),
    "occupied": match occupied {
      Some(n) => @json.Json::number(n.to_double())
      None => @json.Json::null()
    },
    "watcher_error": @json.Json::string(watcher_error),
    "paused": @json.Json::boolean(paused),
    "max_concurrency": @json.Json::number(max.to_double()),
  }).stringify()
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
/// A service frame reaches the header without any poll: pause, occupancy,
/// concurrency and watcher health all update from the stream.
test "a service frame updates the header" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    true, 4, Some(2), "", 1000L,
  )))
  let service = model.service.unwrap()
  assert_true(service.paused)
  assert_eq(service.max_concurrency, Some(4))
  assert_eq(service.occupied, Some(2))
  assert_eq(service.watcher_error, "")
  assert_eq(model.started_at, 1000L)
  let html = live_render(model)
  assert_true(html.contains("Paused"))
  assert_true(html.contains("2/4"))
}

///|
/// An unknown occupancy stays `-`/`0`, not a bogus zero: a `null` seen is not a
/// count of zero.
test "an unknown occupancy is not zero" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, None, "cannot read OpenCode sessions", 1000L,
  )))
  let service = model.service.unwrap()
  assert_eq(service.occupied, None)
  assert_eq(model.slots_used(), 0)
  assert_eq(service.watcher_error, "cannot read OpenCode sessions")
}

///|
/// A watcher error shows main's `OpenCode warning.` banner with a Retry, ahead
/// of the header's running/paused state.
test "a watcher error shows the warning banner" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, None, "cannot read OpenCode sessions", 1000L,
  )))
  let html = live_render(model)
  assert_true(html.contains("watcher-banner"))
  assert_true(html.contains("<strong>OpenCode warning.</strong>"))
  assert_true(html.contains("cannot read OpenCode sessions"))
  assert_true(html.contains("Retry"))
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
  assert_eq(opened.service_error, None)
}

///|
/// Mount reads nothing itself: the stream's first frame or first failure
/// issues the page's one initial load, and later failures do not repeat it.
test "the first load waits for the stream's first frame or failure" {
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
test "a queue-status failure is the last banner level" {
  let model = live_apply(initial(), ServiceFailed("status down"))
  assert_eq(model.warning(), Some(("Queue status unavailable.", "status down")))
  let html = live_render(model)
  assert_true(html.contains("<strong>Queue status unavailable.</strong>"))
  // A watcher error outranks it.
  let watcher = live_apply(model, ServiceEvent(service_frame(
    false, 1, Some(0), "cannot read OpenCode sessions", 1000L,
  )))
  assert_eq(
    watcher.warning(),
    Some(("OpenCode warning.", "cannot read OpenCode sessions")),
  )
  // A successful status read clears it.
  let cleared = live_apply(model, ServiceLoaded(
    decode_service(@json.Json::object({
      "paused": @json.Json::boolean(false),
      "max_concurrency": @json.Json::number(1.0),
    })),
  ))
  assert_eq(cleared.warning(), None)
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
  // A status failure alone triggers a retry.
  let model = live_apply(initial(), ServiceFailed("down"))
  let (_, cmd) = update(model, LiveIdle, no_emit())
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
/// GILIR-32's strip never flips optimistically, so a rejected pause keeps the
/// served state, clears only the busy guard and reports the error.
test "a rejected pause clears the busy state and reports the error" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 2, Some(0), "", 1000L,
  )))
  let (busy, _) = update(model, PauseToggled, no_emit())
  // main does not flip optimistically: the strip keeps its state until the
  // write answers.
  assert_false(busy.service.unwrap().paused)
  assert_true(busy.pause_busy)
  let (reverted, _) = update(busy, ServiceUpdateFailed(
    PauseTo(true), "rejected",
  ), no_emit())
  assert_false(reverted.pause_busy)
  assert_false(reverted.service.unwrap().paused)
  assert_eq(reverted.notice, "rejected")
}

///|
/// A stream failure shows `Live updates unavailable.` ahead of any watcher
/// error, with a Retry that reconnects the stream.
test "a stream failure outranks the watcher warning" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, None, "cannot read OpenCode sessions", 1000L,
  )))
  let model = live_apply(model, LiveFailed("Cannot reach the Gilir API."))
  let html = live_render(model)
  assert_true(html.contains("<strong>Live updates unavailable.</strong>"))
  assert_false(html.contains("OpenCode warning."))
  // Opening the connection clears the failure and the banner.
  let model = live_apply(model, LiveOpened)
  assert_eq(model.live_error, None)
  assert_true(live_render(model).contains("OpenCode warning."))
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
/// A different `started_at` means the server restarted: main treats it as a
/// reset and reloads everything. The stale event cursor resets to zero.
test "a restart resets the cursor and reloads" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, Some(0), "", 1000L,
  )))
  let model = live_apply(model, ServerEvent(event_frame(
    9L, "task.updated", @json.Json::object({}),
  )))
  assert_eq(model.last_event, 9L)
  let (model, cmd) = update(model, ServiceEvent(service_frame(
    false, 1, Some(0), "", 2000L,
  )), no_emit())
  assert_eq(model.last_event, 0L)
  assert_eq(model.started_at, 2000L)
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
/// The same `started_at` is a normal reconnect, not a restart: the cursor
/// survives and the frame alone changes nothing.
test "a reconnect with the same start time keeps the cursor" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, Some(0), "", 1000L,
  )))
  let model = live_apply(model, ServerEvent(event_frame(
    5L, "task.updated", @json.Json::object({}),
  )))
  let (model, cmd) = update(model, ServiceEvent(service_frame(
    false, 2, Some(1), "", 1000L,
  )), no_emit())
  assert_eq(model.last_event, 5L)
  assert_eq(model.service.unwrap().max_concurrency, Some(2))
  // A settings change alone does not refetch; the header already has it.
  assert_eq(@debug.to_string(cmd), "[]")
}

///|
/// A malformed service frame is ignored rather than clobbering the header with
/// zeros.
test "a malformed service frame is ignored" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    true, 3, Some(1), "", 1000L,
  )))
  let model = live_apply(model, ServiceEvent("not json"))
  assert_true(model.service.unwrap().paused)
  assert_eq(model.service.unwrap().max_concurrency, Some(3))
  assert_eq(model.service.unwrap().occupied, Some(1))
}

///|
/// main's warning precedence: a live failure, then a watcher error, then none.
test "the warning precedence is live, watcher, none" {
  assert_eq(initial().warning(), None)
  let watcher = {
    ..initial(),
    service: Some({
      paused: false,
      max_concurrency: Some(1),
      occupied: Some(0),
      watcher_error: "boom",
      started_at: None,
    }),
  }
  assert_eq(watcher.warning(), Some(("OpenCode warning.", "boom")))
  let live = { ..watcher, live_error: Some("down") }
  assert_eq(live.warning(), Some(("Live updates unavailable.", "down")))
}

///|
/// A `service.status` poll carries no `started_at`. It must not erase the start
/// baseline a `service` frame established, or the next restart would be missed.
test "a status poll keeps the restart baseline" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, Some(0), "", 1000L,
  )))
  assert_eq(model.started_at, 1000L)
  // The poll's result has no started_at field.
  let polled = @json.Json::object({
    "running": @json.Json::boolean(true),
    "paused": @json.Json::boolean(false),
    "max_concurrency": @json.Json::number(2.0),
    "occupied": @json.Json::number(1.0),
    "watcher_error": @json.Json::string(""),
  })
  let view = decode_service(polled).unwrap()
  assert_eq(view.started_at, None)
  let model = live_apply(model, ServiceLoaded(Some(view)))
  assert_eq(model.started_at, 1000L)
  assert_eq(model.service.unwrap().max_concurrency, Some(2))
  assert_eq(model.service.unwrap().occupied, Some(1))
  // A later restart is still detected against the preserved baseline.
  let (model, cmd) = update(model, ServiceEvent(service_frame(
    false, 2, Some(1), "", 2000L,
  )), no_emit())
  assert_eq(model.started_at, 2000L)
  assert_false(@debug.to_string(cmd) == "[]")
}

///|
/// A restart resets the event cursor even when the new event ids would be
/// higher than the old ones, so stale rows cannot replay over a fresh server.
test "a restart resets the cursor even with higher ids" {
  let model = live_apply(initial(), ServiceEvent(service_frame(
    false, 1, Some(0), "", 1000L,
  )))
  let model = live_apply(model, ServerEvent(event_frame(
    50L, "task.updated", @json.Json::object({}),
  )))
  assert_eq(model.last_event, 50L)
  let model = live_apply(model, ServiceEvent(service_frame(
    false, 1, Some(0), "", 3000L,
  )))
  assert_eq(model.last_event, 0L)
  // A post-restart event id of 2 is now accepted, though it is below the old 50.
  let (model, cmd) = update(model, ServerEvent(event_frame(
    2L, "task.updated", @json.Json::object({}),
  )), no_emit())
  assert_eq(model.last_event, 2L)
  assert_false(@debug.to_string(cmd) == "[]")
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
  assert_true(({ ..initial(), service_error: Some("x") }).read_failed())
  assert_true(({ ..initial(), detail_error: Some("x") }).read_failed())
  // An action notice is not a read failure.
  assert_false(({ ..initial(), error: "select a task first" }).read_failed())
}

///|
/// A `service` frame proves the queue status is readable, so it clears a stale
/// "Queue status unavailable." right away instead of waiting for a poll.
test "a service frame clears the status error" {
  let model = live_apply(initial(), ServiceFailed("status down"))
  assert_eq(model.warning(), Some(("Queue status unavailable.", "status down")))
  let model = live_apply(model, ServiceEvent(service_frame(
    false, 1, Some(0), "", 1000L,
  )))
  assert_eq(model.service_error, None)
  assert_eq(model.warning(), None)
}
