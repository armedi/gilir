///|
/// The live-update stream: main's change loop expressed in the port's SSE
/// transport. These drive the pure `update` and the rendered HTML, so they
/// assert observable behaviour: what the header shows, when a frame refreshes,
/// how a restart resets the cursors, and how the paused banner appears and
/// retries.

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
  assert_true(model.paused)
  assert_eq(model.max_concurrency, 4)
  assert_eq(model.occupied, Some(2))
  assert_eq(model.watcher_error, "")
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
  assert_eq(model.occupied, None)
  assert_eq(model.slots_used(), 0)
  assert_eq(model.watcher_error, "cannot read OpenCode sessions")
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
  assert_eq(model.max_concurrency, 2)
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
  assert_true(model.paused)
  assert_eq(model.max_concurrency, 3)
  assert_eq(model.occupied, Some(1))
}

///|
/// main's warning precedence: a live failure, then a watcher error, then none.
test "the warning precedence is live, watcher, none" {
  assert_eq(initial().warning(), None)
  let watcher = { ..initial(), watcher_error: "boom" }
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
  let view = decode_live_service(polled).unwrap()
  assert_eq(view.started_at, 0L)
  let model = live_apply(model, ServiceLoaded(view))
  assert_eq(model.started_at, 1000L)
  assert_eq(model.max_concurrency, 2)
  assert_eq(model.occupied, Some(1))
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
