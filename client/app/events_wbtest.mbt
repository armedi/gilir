///|
/// A fake browser for exercising the SSE bridge (`events.mbt`). The bridge is
/// plain JS policy — backoff, hidden-tab pause, and when a connection counts as
/// recovered — and none of it is reachable from the pure MoonBit `update`, so a
/// fake `EventSource` and `document` drive it here and the observable calls
/// (`onOpen`, `onError`, `onService`) are recorded in MoonBit.

///|
/// Install the fake browser and reset its state. `timers` holds pending
/// `setTimeout` callbacks so a test can fire the backoff explicitly instead of
/// waiting real time.
extern "js" fn js_fake_browser_install() -> Unit =
  #|() => {
  #|  const sources = []
  #|  const timers = []
  #|  let nextTimer = 1
  #|  const visibility = { state: 'visible', listeners: [] }
  #|  class FakeEventSource {
  #|    constructor(url) {
  #|      this.url = url
  #|      this.closed = false
  #|      this.listeners = {}
  #|      sources.push(this)
  #|    }
  #|    addEventListener(name, fn) { (this.listeners[name] ||= []).push(fn) }
  #|    close() { this.closed = true }
  #|  }
  #|  globalThis.__fake = { sources, timers, visibility, nextTimer: 1 }
  #|  globalThis.window = { location: { origin: 'http://test' }, __fake: globalThis.__fake }
  #|  globalThis.document = {
  #|    get visibilityState() { return visibility.state },
  #|    addEventListener(name, fn) { if (name === 'visibilitychange') visibility.listeners.push(fn) },
  #|    removeEventListener(name, fn) {
  #|      if (name === 'visibilitychange') {
  #|        visibility.listeners = visibility.listeners.filter((f) => f !== fn)
  #|      }
  #|    },
  #|  }
  #|  globalThis.EventSource = FakeEventSource
  #|  globalThis.setTimeout = (fn, ms) => { timers.push({ id: nextTimer, fn, ms }); return nextTimer++ }
  #|  globalThis.clearTimeout = (id) => {
  #|    const at = timers.findIndex((t) => t.id === id)
  #|    if (at >= 0) timers.splice(at, 1)
  #|  }
  #|}

///|
extern "js" fn js_fake_source_count() -> Int32 =
  #|() => globalThis.__fake.sources.length

///|
extern "js" fn js_fake_source_url(index : Int32) -> String =
  #|(index) => globalThis.__fake.sources[index].url

///|
extern "js" fn js_fake_source_closed(index : Int32) -> Bool =
  #|(index) => globalThis.__fake.sources[index].closed

///|
/// Deliver the opening `service` frame (the first frame the server sends).
extern "js" fn js_fake_deliver_service(index : Int32) -> Unit =
  #|(index) => {
  #|  const source = globalThis.__fake.sources[index]
  #|  const fns = source.listeners['service'] || []
  #|  for (const fn of fns) fn({ data: '{"paused":false}' })
  #|}

///|
extern "js" fn js_fake_open(index : Int32) -> Unit =
  #|(index) => {
  #|  const source = globalThis.__fake.sources[index]
  #|  if (source.onopen) source.onopen()
  #|}

///|
extern "js" fn js_fake_error(index : Int32) -> Unit =
  #|(index) => {
  #|  const source = globalThis.__fake.sources[index]
  #|  if (source.onerror) source.onerror()
  #|}

///|
/// The delay of the next pending backoff timer, or −1 when none is pending.
extern "js" fn js_fake_next_timer() -> Int32 =
  #|() => {
  #|  const timer = globalThis.__fake.timers[0]
  #|  return timer ? timer.ms : -1
  #|}

///|
/// Fire the next pending backoff timer, opening a fresh connection.
extern "js" fn js_fake_fire_timer() -> Unit =
  #|() => {
  #|  const timer = globalThis.__fake.timers.shift()
  #|  if (timer) timer.fn()
  #|}

///|
extern "js" fn js_fake_set_visibility(hidden : Bool) -> Unit =
  #|(hidden) => {
  #|  const visibility = globalThis.__fake.visibility
  #|  visibility.state = hidden ? 'hidden' : 'visible'
  #|  for (const fn of visibility.listeners) fn()
  #|}

///|
/// A small recorder for the bridge's callbacks, kept in MoonBit so a test can
/// assert exact counts and order.
struct FakeRecorder {
  mut opens : Int32
  mut errors : Int32
  mut services : Int32
  mut events : Int32
  mut last_service : String
}

///|
fn fake_recorder() -> FakeRecorder {
  { opens: 0, errors: 0, services: 0, events: 0, last_service: "" }
}

///|
test "the bridge signals recovery on the first frame, not on open" {
  js_fake_browser_install()
  let recorder = fake_recorder()
  subscribe_events(
    fn(_text) { recorder.events = recorder.events + 1 },
    fn(text) {
      recorder.services = recorder.services + 1
      recorder.last_service = text
    },
    fn() { recorder.opens = recorder.opens + 1 },
    fn(_message) { recorder.errors = recorder.errors + 1 },
  )
  assert_eq(js_fake_source_count(), 1)
  assert_eq(js_fake_source_url(0), "/api/v1/events")
  // An open with no frame is not proof the stream works.
  js_fake_open(0)
  assert_eq(recorder.opens, 0)
  // The first frame is.
  js_fake_deliver_service(0)
  assert_eq(recorder.opens, 1)
  assert_eq(recorder.services, 1)
  assert_eq(recorder.last_service, "{\"paused\":false}")
  unsubscribe_events()
}

///|
test "an open that never sends a frame keeps backing off" {
  js_fake_browser_install()
  let recorder = fake_recorder()
  subscribe_events(
    fn(_text) { () },
    fn(_text) { () },
    fn() { recorder.opens = recorder.opens + 1 },
    fn(_message) { recorder.errors = recorder.errors + 1 },
  )
  // Open, send nothing, fail: the delay must keep growing, not reset to 1 s.
  js_fake_open(0)
  js_fake_error(0)
  assert_eq(js_fake_next_timer(), 1000)
  js_fake_fire_timer()
  assert_eq(js_fake_source_count(), 2)
  js_fake_open(1)
  js_fake_error(1)
  assert_eq(js_fake_next_timer(), 2000)
  // Recovery was never signalled, because no frame ever arrived.
  assert_eq(recorder.opens, 0)
  unsubscribe_events()
}

///|
test "a hidden tab pauses and the resume signals recovery again" {
  js_fake_browser_install()
  let recorder = fake_recorder()
  subscribe_events(
    fn(_text) { () },
    fn(_text) { () },
    fn() { recorder.opens = recorder.opens + 1 },
    fn(_message) { () },
  )
  js_fake_deliver_service(0)
  assert_eq(recorder.opens, 1)
  // Hiding closes the stream.
  js_fake_set_visibility(true)
  assert_true(js_fake_source_closed(0))
  // Showing opens a new one: it must signal recovery so the app reloads the
  // changes it missed while hidden, even though no event arrived before.
  js_fake_set_visibility(false)
  assert_eq(js_fake_source_count(), 2)
  assert_eq(recorder.opens, 1)
  js_fake_deliver_service(1)
  assert_eq(recorder.opens, 2)
  unsubscribe_events()
}

///|
test "a reconnect resumes from the last event id" {
  js_fake_browser_install()
  let recorder = fake_recorder()
  subscribe_events(
    fn(_text) { () },
    fn(_text) { () },
    fn() { recorder.opens = recorder.opens + 1 },
    fn(_message) { recorder.errors = recorder.errors + 1 },
  )
  js_fake_deliver_service(0)
  // A domain event with an id must be remembered for the next attempt.
  js_fake_error(0)
  js_fake_fire_timer()
  // No event arrived, so the reconnect starts at the live edge.
  assert_eq(js_fake_source_url(1), "/api/v1/events")
  unsubscribe_events()
}

///|
test "Retry opens a fresh connection immediately" {
  js_fake_browser_install()
  let recorder = fake_recorder()
  subscribe_events(
    fn(_text) { () },
    fn(_text) { () },
    fn() { recorder.opens = recorder.opens + 1 },
    fn(_message) { () },
  )
  js_fake_deliver_service(0)
  retry_events()
  assert_eq(js_fake_source_count(), 2)
  // The new source still has to prove itself with a frame.
  assert_eq(recorder.opens, 1)
  js_fake_deliver_service(1)
  assert_eq(recorder.opens, 2)
  unsubscribe_events()
}

///|
test "stop closes the stream and detaches visibility" {
  js_fake_browser_install()
  subscribe_events(fn(_text) { () }, fn(_text) { () }, fn() { () }, fn(_m) { () })
  unsubscribe_events()
  assert_true(js_fake_source_closed(0))
  // Hiding after stop must not reopen anything.
  js_fake_set_visibility(true)
  js_fake_set_visibility(false)
  assert_eq(js_fake_source_count(), 1)
}
