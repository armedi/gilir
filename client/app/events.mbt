///|
/// SSE plumbing. `EventSource` reconnects on its own and reports
/// `Last-Event-ID`, so the browser replays missed events from the server's
/// event log after a drop.
extern "js" fn js_subscribe_events(on_event : (String) -> Unit) -> Unit =
  #|(onEvent) => {
  #|  try {
  #|    if (window.__gilirEvents) { window.__gilirEvents.close() }
  #|    const source = new EventSource("/api/v1/events")
  #|    source.onmessage = (message) => { onEvent(message.data) }
  #|    source.onerror = () => { /* EventSource reconnects automatically */ }
  #|    window.__gilirEvents = source
  #|  } catch (_) {}
  #|}

///|
/// Payload type for the SSE subscription; it carries no data because the
/// listener closure already captures the emitter.
pub suberror NoEventPayload

///|
pub fn subscribe_events(on_event : (String) -> Unit) -> Unit {
  js_subscribe_events(on_event)
}
