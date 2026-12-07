///|
/// SSE plumbing. `EventSource` reconnects on its own and reports
/// `Last-Event-ID`, so the browser replays missed events from the server's
/// event log after a drop. `on_status(true)` fires on `open`, `on_status(false)`
/// on `error`; a terminal `CLOSED` socket (the browser gave up) is retried here
/// with main's 1 s→15 s backoff, and `retry_live` reconnects immediately.
extern "js" fn js_subscribe_events(
  on_event : (String) -> Unit,
  on_status : (Bool) -> Unit,
) -> Unit =
  #|(onEvent, onStatus) => {
  #|  const live = (window.__gilirLive ||= {})
  #|  const connect = () => {
  #|    try {
  #|      if (live.source) live.source.close()
  #|      const source = new EventSource('/api/v1/events')
  #|      live.source = source
  #|      source.onopen = () => { live.delay = 1000; onStatus(true) }
  #|      source.onmessage = (message) => { onEvent(message.data) }
  #|      source.onerror = () => {
  #|        onStatus(false)
  #|        if (source.readyState === 2) {
  #|          clearTimeout(live.retry)
  #|          live.retry = setTimeout(connect, live.delay || 1000)
  #|          live.delay = Math.min((live.delay || 1000) * 2, 15000)
  #|        }
  #|      }
  #|    } catch (_) { onStatus(false) }
  #|  }
  #|  live.connect = connect
  #|  connect()
  #|}

///|
/// Reconnect the stream now, as main's `retryLiveUpdates`.
extern "js" fn js_retry_live() -> Unit =
  #|() => {
  #|  const live = window.__gilirLive
  #|  if (!live || !live.connect) return
  #|  clearTimeout(live.retry)
  #|  live.delay = 1000
  #|  live.connect()
  #|}

///|
/// Payload type for the SSE subscription; it carries no data because the
/// listener closure already captures the emitter.
pub suberror NoEventPayload

///|
pub fn subscribe_events(
  on_event : (String) -> Unit,
  on_status : (Bool) -> Unit,
) -> Unit {
  js_subscribe_events(on_event, on_status)
}

///|
pub fn retry_live() -> Unit {
  js_retry_live()
}
