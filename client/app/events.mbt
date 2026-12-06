///|
/// SSE plumbing for live updates.
///
/// The browser's `EventSource` reconnects on its own, but with a fixed delay and
/// no way to resume a specific cursor, and it cannot be told to stop while the
/// tab is hidden. main's dashboard owns that policy itself (1 s doubling to
/// 15 s, pause while hidden, an explicit Retry), so this bridge recreates the
/// connection instead of relying on the built-in retry:
///
/// - a new `EventSource` per attempt, resuming with the last event id it saw so
///   the server replays only what was missed;
/// - failures report the error and schedule the next attempt at 1 s, 2 s, 4 s,
///   ... capped at 15 s, and a successful open resets the delay;
/// - `visibilitychange` closes the stream while the tab is hidden and opens a
///   fresh one when it is visible again;
/// - Retry opens immediately instead of waiting out the current delay.
extern "js" fn js_start_events(
  on_event : (String) -> Unit,
  on_service : (String) -> Unit,
  on_open : () -> Unit,
  on_error : (String) -> Unit,
) -> Unit =
  #|(onEvent, onService, onOpen, onError) => {
  #|  if (typeof window === 'undefined') return
  #|  const key = '__gilirLive'
  #|  if (window[key] && window[key].destroy) window[key].destroy()
  #|  const state = { source: null, timer: 0, delay: 1000, lastId: 0, active: false, ready: false }
  #|  const clearTimer = () => {
  #|    if (state.timer) { clearTimeout(state.timer); state.timer = 0 }
  #|  }
  #|  const closeSource = () => {
  #|    if (state.source) {
  #|      const source = state.source
  #|      state.source = null
  #|      try { source.close() } catch (_) {}
  #|    }
  #|  }
  #|  const schedule = () => {
  #|    clearTimer()
  #|    state.timer = setTimeout(() => { state.timer = 0; connect() }, state.delay)
  #|    state.delay = Math.min(state.delay * 2, 15000)
  #|  }
  #|  const connect = () => {
  #|    if (!state.active) return
  #|    closeSource()
  #|    clearTimer()
  #|    // Every new source must prove itself with a frame. In particular a
  #|    // hidden-tab pause closes a healthy source, and the resume has to fire
  #|    // `onOpen` again so the app reloads what it missed while hidden.
  #|    state.ready = false
  #|    const suffix = state.lastId > 0 ? '?last_event_id=' + state.lastId : ''
  #|    let source
  #|    try { source = new EventSource('/api/v1/events' + suffix) } catch (_) {
  #|      onError('Cannot reach the Gilir API.')
  #|      schedule()
  #|      return
  #|    }
  #|    state.source = source
  #|    // The delay resets on the first frame, not on open: a connection that
  #|    // opens and drops before sending anything must keep backing off instead
  #|    // of retrying (and reloading) once a second forever.
  #|    const ready = () => {
  #|      if (!state.ready) {
  #|        state.ready = true
  #|        state.delay = 1000
  #|        onOpen()
  #|      }
  #|    }
  #|    source.onopen = () => {
  #|      // A placeholder connection is not proof the stream works; wait for a
  #|      // frame before telling the app it recovered.
  #|    }
  #|    source.onerror = () => {
  #|      if (state.source !== source) return
  #|      closeSource()
  #|      onError('Cannot reach the Gilir API.')
  #|      schedule()
  #|    }
  #|    source.addEventListener('service', (message) => {
  #|      ready()
  #|      onService(message.data)
  #|    })
  #|    source.onmessage = (message) => {
  #|      ready()
  #|      const id = Number(message.lastEventId)
  #|      if (Number.isFinite(id) && id > state.lastId) state.lastId = id
  #|      onEvent(message.data)
  #|    }
  #|  }
  #|  const resume = () => {
  #|    if (state.active) return
  #|    state.active = true
  #|    connect()
  #|  }
  #|  const pause = () => {
  #|    if (!state.active) return
  #|    state.active = false
  #|    clearTimer()
  #|    closeSource()
  #|  }
  #|  const updateVisibility = () => {
  #|    if (document.visibilityState === 'hidden') pause()
  #|    else resume()
  #|  }
  #|  state.destroy = () => {
  #|    pause()
  #|    document.removeEventListener('visibilitychange', updateVisibility)
  #|    if (window[key] === state) delete window[key]
  #|  }
  #|  state.retry = () => {
  #|    if (!state.active) { resume(); return }
  #|    state.delay = 1000
  #|    connect()
  #|  }
  #|  window[key] = state
  #|  document.addEventListener('visibilitychange', updateVisibility)
  #|  updateVisibility()
  #|}

///|
/// Tear the stream down (the app is unmounting). The next start begins fresh at
/// the live edge rather than resuming a cursor from a previous app instance.
extern "js" fn js_stop_events() -> Unit =
  #|() => {
  #|  if (typeof window === 'undefined') return
  #|  const state = window.__gilirLive
  #|  if (state && state.destroy) state.destroy()
  #|}

///|
/// Retry now, without waiting out the current backoff delay.
extern "js" fn js_retry_events() -> Unit =
  #|() => {
  #|  if (typeof window === 'undefined') return
  #|  const state = window.__gilirLive
  #|  if (state && state.retry) state.retry()
  #|}

///|
/// Forget the resume cursor. A restart on a different database has lower event
/// ids, so the old cursor must not suppress them; the app calls this when
/// `started_at` changes and reconnects at the live edge.
extern "js" fn js_reset_events_cursor() -> Unit =
  #|() => {
  #|  if (typeof window === 'undefined') return
  #|  const state = window.__gilirLive
  #|  if (state) state.lastId = 0
  #|}

///|
/// Payload type for the SSE subscription; it carries no data because the
/// listener closures already capture the emitter.
pub suberror NoEventPayload

///|
pub fn subscribe_events(
  on_event : (String) -> Unit,
  on_service : (String) -> Unit,
  on_open : () -> Unit,
  on_error : (String) -> Unit,
) -> Unit {
  js_start_events(on_event, on_service, on_open, on_error)
}

///|
pub fn unsubscribe_events() -> Unit {
  js_stop_events()
}

///|
pub fn retry_events() -> Unit {
  js_retry_events()
}

///|
/// Forget the resume cursor, used when the app detects a service restart.
pub fn reset_events_cursor() -> Unit {
  js_reset_events_cursor()
}
