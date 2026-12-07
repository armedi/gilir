///|
/// The HTTP transport: the typed RPC API, the SSE feed, a small health probe,
/// and the static dashboard. Request validation, error classification, static
/// resolution, security headers and the Host/Origin rule follow main's
/// `internal/localhttp`; the endpoint and envelope are the port's own.

///|
/// A response the handler decided on, written by `write_response`. Handlers
/// return one instead of writing directly so the routing tests need no socket.
priv struct Response {
  status : Int32
  headers : Map[String, String]
  body : Bytes
}

///|
fn header(
  headers : Map[@http.CaseInsensitiveString, String],
  name : String,
) -> String? {
  headers.get(@http.CaseInsensitiveString(name))
}

///|
fn response_headers(
  extra : Map[String, String],
) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  for entry in extra {
    headers[@http.CaseInsensitiveString(entry.0)] = entry.1
  }
  headers
}

///|
fn reason(status : Int32) -> String {
  match status {
    200 => "OK"
    206 => "Partial Content"
    304 => "Not Modified"
    400 => "Bad Request"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    412 => "Precondition Failed"
    413 => "Payload Too Large"
    415 => "Unsupported Media Type"
    416 => "Range Not Satisfiable"
    500 => "Internal Server Error"
    _ => "Error"
  }
}

///|
/// Whether a response to `method` carries a body. The async HTTP server already
/// suppresses the body for HEAD, 204 and 304, but the handler must not write
/// one either: writing after a bodiless `send_response` raises.
fn writes_body(request_method : @http.RequestMethod, status : Int32) -> Bool {
  match request_method {
    @http.RequestMethod::Head => false
    _ =>
      match status {
        204 | 304 => false
        _ => true
      }
  }
}

///|
async fn write_response(
  conn : @http.ServerConnection,
  request_method : @http.RequestMethod,
  response : Response,
) -> Unit {
  try {
    conn.send_response(
      response.status,
      reason(response.status),
      extra_headers=response_headers(response.headers),
    )
    if writes_body(request_method, response.status) {
      conn.write(response.body)
    }
    conn.end_response()
  } catch {
    _ => ()
  }
}

///|
fn empty_bytes() -> Bytes {
  Bytes::make(0, b'\x00')
}

///|
/// The headers every static response carries, including errors, matching main's
/// `setStaticHeaders`.
pub fn static_headers() -> Map[String, String] {
  let headers : Map[String, String] = Map([])
  headers["content-security-policy"] = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'"
  headers["x-frame-options"] = "DENY"
  headers["referrer-policy"] = "no-referrer"
  headers["x-content-type-options"] = "nosniff"
  headers["cross-origin-resource-policy"] = "same-origin"
  headers
}

///|
fn api_headers() -> Map[String, String] {
  let headers : Map[String, String] = Map([])
  headers["cache-control"] = "no-store"
  headers["x-content-type-options"] = "nosniff"
  headers
}

///|
/// An RPC error response in the port's envelope. A 5xx never exposes the
/// internal message; the same rule main applies by replacing any >= 500 body.
pub fn error_json(error : @protocol.AppError) -> @json.Json {
  let status = error.http_status()
  let message = if status >= 500 {
    "internal server error"
  } else {
    let text = error.message()
    if text == "" {
      reason(status)
    } else {
      text
    }
  }
  @json.Json::object({
    "ok": @json.Json::boolean(false),
    "error": @json.Json::object({
      "code": @json.Json::string(error.code()),
      "message": @json.Json::string(message),
    }),
  })
}

///|
fn text_response(
  status : Int32,
  message : String,
  headers~ : Map[String, String],
) -> Response {
  let headers = headers.copy()
  headers["content-type"] = "text/plain; charset=utf-8"
  {
    status,
    headers,
    body: @utf8.encode(message + "\n"),
  }
}

///|
/// A validation failure the transport itself detects (bad content type, bad
/// method, oversized or unreadable body) uses a transport-only code so a client
/// can tell it from a command error, while every command-side validation stays
/// on the port's four command codes.
fn transport_error(status : Int32, code : String, message : String) -> Response {
  let headers = api_headers()
  headers["content-type"] = "application/json"
  {
    status,
    headers,
    body: @utf8.encode(
      @json.Json::object({
        "ok": @json.Json::boolean(false),
        "error": @json.Json::object({
          "code": @json.Json::string(code),
          "message": @json.Json::string(message),
        }),
      }).stringify(),
    ),
  }
}

///|
/// Spell an HTTP authority the way a browser sends it in `Host`: lowercase,
/// with a bracketed IPv6 literal in WHATWG compressed form. An IPv4-mapped
/// address is written as two hex groups, so `[::ffff:127.0.0.1]` becomes
/// `[::ffff:7f00:1]`. A trailing `:port` is kept unchanged.
pub fn normalize_authority(authority : String) -> String {
  let lower = authority.to_lower()
  guard lower.has_prefix("[") && lower.find("]") is Some(close) else {
    return lower
  }
  let rest = lower[close + 1:].to_owned()
  let host = lower[:close + 1].to_owned()
  let parsed = @socket.Addr::parse("\{host}:0") catch { _ => return lower }
  // `Addr::to_string` compresses the address and appends the `:0` port.
  let text = parsed.to_string()
  guard text.rev_find("]") is Some(end) else { return lower }
  let literal = text[1:end].to_owned()
  "[\{hex_mapped_ipv4(literal)}]\{rest}"
}

///|
/// Rewrite a dotted IPv4 tail, as in `::ffff:127.0.0.1`, into two hex groups.
fn hex_mapped_ipv4(literal : String) -> String {
  guard literal.contains(".") && literal.rev_find(":") is Some(colon) else {
    return literal
  }
  let prefix = literal[:colon + 1].to_owned()
  let dotted = literal[colon + 1:].to_owned()
  let octets : Array[Int32] = []
  for part in dotted.split(".") {
    let octet = @string.parse_int(part) catch { _ => return literal }
    guard octet >= 0 && octet <= 255 else { return literal }
    octets.push(octet)
  }
  guard octets is [a, b, c, d] else { return literal }
  "\{prefix}\{(a * 256 + b).to_string(radix=16)}:\{(c * 256 + d).to_string(radix=16)}"
}

///|
/// main accepts any `Host` and defends against cross-site requests only by
/// requiring `Origin` to equal the request's own scheme and authority. HTTPS is
/// inferred from a loopback reverse proxy (Tailscale Serve), and a duplicate
/// `Origin` is rejected because the async server joins repeats with a comma.
fn valid_origin(req : @http.Request, peer : @socket.Addr) -> Bool {
  match header(req.headers, "origin") {
    None => true
    Some(origin) => {
      // Go's HTTP parser strips optional whitespace around a header value; the
      // async parser only strips the space after the colon, so trim here.
      let origin = origin.trim(chars=" \t")
      let host = match header(req.headers, "host") {
        Some(value) =>
          match value.trim(chars=" \t").to_owned() {
            value if value.length() > 0 => value
            _ => return false
          }
        None => return false
      }
      let https = header(req.headers, "x-forwarded-proto") == Some("https") &&
        (if peer.is_ipv6() {
          let addr = peer.to_string()
          addr.has_prefix("[::1]:") || addr.has_prefix("[::ffff:127.")
        } else {
          peer.ip() >> 24 == 127U
        })
      let scheme = if https { "https://" } else { "http://" }
      origin == scheme + host
    }
  }
}

///|
/// Strip the query string from a request target.
fn strip_query(path : String) -> String {
  match path.find("?") {
    Some(end) => path[:end].to_owned()
    None => path
  }
}

///|
/// Largest accepted RPC body. Commands are small JSON objects; a body larger
/// than this is a bug or an abuse attempt, not a legitimate request.
const MAX_RPC_BODY : Int32 = 1 << 20

///|
/// `@json.Json` for a transport-level error, in main's wording, so a client can
/// distinguish a malformed request from a rejected command.
fn bad_request(message : String) -> Response {
  transport_error(400, "invalid", message)
}

///|
async fn handle_rpc(
  app : App,
  req : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit {
  if !valid_origin(req, conn.client_addr()) {
    write_response(
      conn,
      req.meth,
      transport_error(403, "forbidden", "invalid origin"),
    )
    return
  }
  if req.meth != @http.RequestMethod::Post {
    let response = transport_error(405, "method_not_allowed", "method not allowed")
    response.headers["allow"] = "POST"
    write_response(conn, req.meth, response)
    return
  }
  if !is_json_content_type(header(req.headers, "content-type")) {
    write_response(
      conn,
      req.meth,
      transport_error(
        415,
        "unsupported_media_type",
        "content type must be application/json",
      ),
    )
    return
  }
  // Bound the request body so a local process cannot exhaust memory before
  // the JSON decoder rejects it.
  let buffer : Array[Byte] = []
  let mut overflow = false
  let read_ok = try {
    while true {
      match body.read_some(max_len=MAX_RPC_BODY) {
        None => break
        Some(chunk) => {
          if buffer.length() + chunk.length() > MAX_RPC_BODY {
            overflow = true
            break
          }
          for i = 0; i < chunk.length(); i = i + 1 {
            buffer.push(chunk[i])
          }
        }
      }
    }
    true
  } catch {
    _ => false
  }
  if overflow {
    write_response(
      conn,
      req.meth,
      transport_error(413, "request_too_large", "request body too large"),
    )
    return
  }
  if !read_ok {
    write_response(
      conn,
      req.meth,
      bad_request("could not read request body"),
    )
    return
  }
  let text = @utf8.decode(Bytes::from_array(buffer)[:]) catch {
    _ => {
      write_response(
        conn,
        req.meth,
        bad_request("request body must be valid JSON"),
      )
      return
    }
  }
  let request = @protocol.RpcRequest::parse(text) catch {
    (error : @protocol.AppError) => {
      write_response(conn, req.meth, protocol_error_response(error))
      return
    }
  }
  let command = @protocol.Command::from_wire(request.command, request.args) catch {
    (error : @protocol.AppError) => {
      write_response(conn, req.meth, protocol_error_response(error))
      return
    }
  }
  let actor = request.actor
  let result = app.execute(actor, command) catch {
    (error : @protocol.AppError) => {
      write_response(conn, req.meth, protocol_error_response(error))
      return
    }
  }
  let response : @protocol.RpcResponse = {
    id: request.id,
    result: Some(result),
    error: None,
  }
  let headers = api_headers()
  headers["content-type"] = "application/json"
  write_response(conn, req.meth, {
    status: 200,
    headers,
    body: @utf8.encode(response.to_json().stringify()),
  })
}

///|
/// Encode a command-side `AppError` as the port's RPC error envelope, with the
/// 5xx message sanitised.
fn protocol_error_response(error : @protocol.AppError) -> Response {
  let headers = api_headers()
  headers["content-type"] = "application/json"
  { status: error.http_status(), headers, body: @utf8.encode(error_json(error).stringify()) }
}

///|
/// The longest a stream stays silent before a keepalive comment. Wakeups from a
/// new event or a service change cut this short, so the interval only bounds
/// idle latency for a dead connection.
const SSE_KEEPALIVE_MS : Int32 = 15000

///|
/// Wait for the next thing a stream cares about: a new event row, a service
/// state change, or the keepalive deadline. `@async.any` cancels the branches
/// that did not win, so nothing is left suspended.
async fn wait_for_activity(
  store : @store.Store,
  app : App,
  activity_revision : Int64,
  service_generation : Int64,
) -> Unit {
  @async.any([
    async fn() { ignore(store.wait_for_activity(activity_revision, SSE_KEEPALIVE_MS)) },
    async fn() { app.wait_service_change_after(service_generation) },
  ])
}

///|
/// Encode a `service.changed` frame. It carries no `id`: the stream's event
/// cursor is the domain event id, and a service frame must not move it.
/// `started_at` lets a reconnecting client tell a restarted service from a
/// normal reconnect, which is main's `webRevision.started_at` reset signal.
fn service_frame(view : ServiceView) -> String {
  let data = @json.Json::object({
    "instance": @json.Json::string(view.instance),
    "started_at": @json.Json::number(view.started_at.to_double()),
    "revision": @json.Json::number(view.revision.to_double()),
    "occupied": match view.occupied {
      Some(n) => @json.Json::number(n.to_double())
      None => @json.Json::null()
    },
    "watcher_error": @json.Json::string(view.watcher_error),
    "paused": @json.Json::boolean(view.paused),
    "max_concurrency": @json.Json::number(view.max_concurrency.to_double()),
  })
  // A named event, so a client can register `addEventListener('service')`
  // without confusing it with a domain event.
  "event: service\ndata: " + data.stringify() + "\n\n"
}

///|
/// Read one query parameter from a raw request target (`/path?a=1&b=2`).
/// Percent escapes are not decoded: the only parameter read here is a decimal
/// event id.
fn query_param(target : String, name : String) -> String? {
  let query = match target.find("?") {
    Some(at) => target[at + 1:].to_owned()
    None => return None
  }
  for pair in query.split("&") {
    match pair.find("=") {
      Some(at) =>
        if pair[:at] == name {
          return Some(pair[at + 1:].to_owned())
        }
      None => ()
    }
  }
  None
}

///|
async fn handle_events(
  app : App,
  store : @store.Store,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
  if !valid_origin(req, conn.client_addr()) {
    let headers = static_headers()
    write_response(
      conn,
      req.meth,
      text_response(403, "invalid origin", headers~),
    )
    return
  }
  if req.meth != @http.RequestMethod::Get {
    let headers = static_headers()
    headers["allow"] = "GET"
    write_response(
      conn,
      req.meth,
      text_response(405, "method not allowed", headers~),
    )
    return
  }
  // A reconnecting client resumes exactly after Last-Event-ID. A fresh client
  // starts at the live edge instead of replaying the whole event history. The
  // header is the browser's own resume channel; a client that owns its
  // reconnect policy (it must, to back off and pause while hidden) passes the
  // same cursor as `?last_event_id=`, and the header wins when both arrive.
  let resume_at = match header(req.headers, "last-event-id") {
    Some(value) => Some(value)
    None => query_param(req.path, "last_event_id")
  }
  // An unreadable cursor is the only thing standing between the client and the
  // event log, so fail closed rather than replaying history from zero.
  let latest = store.latest_activity_id() catch {
    _ => {
      let headers = static_headers()
      write_response(
        conn,
        req.meth,
        text_response(500, "internal server error", headers~),
      )
      return
    }
  }
  let mut cursor = match resume_at {
    Some(value) =>
      match (try {
        Some(@string.parse_int64(value.trim()))
      } catch {
        _ => None
      }) {
        Some(after) =>
          // A cursor above this database's newest event belongs to another
          // instance (a restart on a different database). Resuming there would
          // silence the stream, so start at the live edge; the client detects
          // the restart from `started_at` and reloads.
          if after > latest {
            latest
          } else {
            after
          }
        None => -1L
      }
    None => latest
  }
  if cursor < 0L {
    // A malformed cursor is rejected rather than silently replaying.
    let headers = static_headers()
    write_response(
      conn,
      req.meth,
      text_response(400, "invalid Last-Event-ID", headers~),
    )
    return
  }
  let headers : Map[String, String] = Map([])
  headers["content-type"] = "text/event-stream; charset=utf-8"
  headers["cache-control"] = "no-cache"
  headers["connection"] = "keep-alive"
  headers["x-accel-buffering"] = "no"
  let headers = response_headers(headers)
  let mut last_service : ServiceView? = None
  async fn send(frame : String) -> Bool {
    try {
      conn.write_string(frame)
      conn.flush()
      true
    } catch {
      _ => false
    }
  }
  try {
    conn.send_response(200, "OK", extra_headers=headers)
    conn.write_string("retry: 1000\n\n")
  } catch {
    _ => return
  }
  // The current service state goes out first, so a freshly loaded dashboard
  // has the header (pause, occupancy, watcher health) without a poll. It also
  // tells a reconnecting client whether the service restarted.
  let current = app.service_view() catch { _ => return }
  if !send(service_frame(current)) {
    return
  }
  last_service = Some(current)
  while true {
    let mut wrote = false
    // Read the generation before draining: an append that lands while this
    // batch is being written bumps it, so the loop immediately drains again
    // instead of waiting on a wakeup that already fired.
    let generation = store.activity_revision()
    let service_generation = app.service_generation()
    let events = store.event_envelopes(cursor, 200) catch { _ => return }
    for value in events {
      match @domain.WireEvent::from_json(value) {
        Some(event) => {
          cursor = event.id
          // Unnamed events so `EventSource.onmessage` receives every update;
          // the payload's `type` field names the domain event.
          let frame = "id: " +
            event.id.to_string() +
            "\ndata: " +
            value.stringify() +
            "\n\n"
          if !send(frame) {
            return
          }
          wrote = true
        }
        None => ()
      }
    }
    // Re-read the service state on every wake: a tick that observed the same
    // values emits nothing, and a pause or concurrency edit arrives here too.
    let next = app.service_view() catch { _ => return }
    match last_service {
      Some(previous) =>
        if previous != next {
          if !send(service_frame(next)) {
            return
          }
          last_service = Some(next)
          wrote = true
        }
      None => ()
    }
    // A keepalive rides the same interval as the idle wakeup, so an event
    // does not produce a redundant comment frame.
    if !wrote {
      let alive = send(": keepalive\n\n")
      if !alive {
        return
      }
    }
    // A full batch means more may be waiting: drain immediately instead of
    // idling until the keepalive, so a long resume catches up in seconds.
    let batch_full = events.length() >= 200
    if store.activity_revision() != generation ||
      app.service_generation() != service_generation ||
      batch_full {
      continue
    }
    // Suspends until an event is appended, the service changes, or the
    // keepalive deadline passes. No fixed 500 ms poll and no write needed to
    // notice a closed connection: a failed write ends the stream promptly, and
    // cancellation on shutdown releases it without waiting for a tick.
    wait_for_activity(store, app, generation, service_generation)
  }
}

///|
async fn handle_health(
  app : App,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
  if !valid_origin(req, conn.client_addr()) {
    write_response(
      conn,
      req.meth,
      transport_error(403, "forbidden", "invalid origin"),
    )
    return
  }
  if req.meth != @http.RequestMethod::Get {
    let response = transport_error(405, "method_not_allowed", "method not allowed")
    response.headers["allow"] = "GET"
    write_response(conn, req.meth, response)
    return
  }
  let headers = api_headers()
  headers["content-type"] = "application/json"
  write_response(conn, req.meth, {
    status: 200,
    headers,
    body: @utf8.encode(
      @json.Json::object({
        "ok": @json.Json::boolean(true),
        "instance": @json.Json::string(app.instance),
      }).stringify(),
    ),
  })
}

///|
fn content_type_for(path : String) -> String {
  if path.has_suffix(".css") {
    "text/css; charset=utf-8"
  } else if path.has_suffix(".js") || path.has_suffix(".mjs") {
    "text/javascript; charset=utf-8"
  } else if path.has_suffix(".html") {
    "text/html; charset=utf-8"
  } else if path.has_suffix(".json") {
    "application/json"
  } else if path.has_suffix(".svg") {
    "image/svg+xml"
  } else if path.has_suffix(".png") {
    "image/png"
  } else if path.has_suffix(".ico") {
    "image/x-icon"
  } else if path.has_suffix(".woff2") {
    "font/woff2"
  } else if path.has_suffix(".woff") {
    "font/woff"
  } else if path.has_suffix(".txt") {
    "text/plain; charset=utf-8"
  } else {
    "application/octet-stream"
  }
}

///|
/// Build the response for a static request: main's page-fallback shape, its
/// security headers on every status, HEAD and conditional requests, and a
/// single-range 206.
async fn static_response(
  web : Web?,
  request_method : @http.RequestMethod,
  path : String,
  headers : Map[@http.CaseInsensitiveString, String],
  peer : @socket.Addr,
  req : @http.Request,
) -> Response {
  let base = static_headers()
  if !valid_origin(req, peer) {
    return text_response(403, "forbidden", headers=base)
  }
  match request_method {
    @http.RequestMethod::Get | @http.RequestMethod::Head => ()
    _ => {
      let base = base.copy()
      base["allow"] = "GET, HEAD"
      return text_response(405, "method not allowed", headers=base)
    }
  }
  let resolved = match web {
    None => None
    Some(web) => web.resolve_static(path)
  }
  let (name, file) = match resolved {
    Some(pair) => pair
    None => return not_found_response(path)
  }
  let content_type = content_type_for(name)
  let response_headers = base.copy()
  response_headers["content-type"] = content_type
  response_headers["accept-ranges"] = "bytes"
  match file.mtime {
    Some(seconds) =>
      response_headers["last-modified"] = format_http_date(seconds)
    None => ()
  }
  match check_preconditions(request_method, headers, file.mtime) {
    Failed => {
      // A failed precondition is bodyless, like ServeContent's 412.
      let headers = base.copy()
      { status: 412, headers, body: empty_bytes() }
    }
    NotModified => {
      // A 304 carries no body and, like Go's writeNotModified, no Content-Type
      // or Content-Length; the selected representation's validators stay.
      let headers = base.copy()
      match file.mtime {
        Some(seconds) =>
          headers["last-modified"] = format_http_date(seconds)
        None => ()
      }
      { status: 304, headers, body: empty_bytes() }
    }
    Proceed(range~) =>
      match plan_range(range, file.size) {
        Full => {
          response_headers["content-length"] = file.size.to_string()
          // HEAD keeps the headers but never reads the body. A read failure on
          // GET is a generic 500, not a silently empty 200.
          let body = match request_method {
            @http.RequestMethod::Head => empty_bytes()
            _ =>
              file.read(0L, file.size) catch {
                _ => return internal_error_response()
              }
          }
          { status: 200, headers: response_headers, body: body, }
        }
        Partial(start~, length~) => {
          response_headers["content-range"] = "bytes " +
            start.to_string() +
            "-" +
            (start + length - 1L).to_string() +
            "/" +
            file.size.to_string()
          response_headers["content-length"] = length.to_string()
          let body = match request_method {
            @http.RequestMethod::Head => empty_bytes()
            _ =>
              file.read(start, length) catch {
                _ => return internal_error_response()
              }
          }
          { status: 206, headers: response_headers, body: body, }
        }
        Unsatisfiable => {
          // A plain-text 416 that advertises the size, dropping the asset's
          // Content-Type and any range framing.
          let headers = base.copy()
          headers["content-type"] = "text/plain; charset=utf-8"
          headers["content-range"] = "bytes */" + file.size.to_string()
          let body = @utf8.encode("requested range not satisfiable\n")
          headers["content-length"] = body.length().to_string()
          { status: 416, headers, body, }
        }
      }
  }
}

///|
/// A generic 500 that never exposes the cause, with main's static headers
/// because the failure happens while serving a static file.
fn internal_error_response() -> Response {
  text_response(500, "internal server error", headers=static_headers())
}

///|
/// main's 404 text: page paths and the root say the web interface is not
/// available, everything else is a plain not-found.
fn not_found_response(path : String) -> Response {
  let message = if path == "" || path == "/" || is_page_path(path) {
    "web interface not available"
  } else {
    "not found"
  }
  text_response(404, message, headers=static_headers())
}

///|
async fn handle(
  app : App,
  store : @store.Store,
  web : Web?,
  req : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit {
  let raw = strip_query(req.path)
  let path = match decode_path(raw) {
    Some(path) => path
    None => {
      write_response(
        conn,
        req.meth,
        text_response(400, "bad request", headers=static_headers()),
      )
      return
    }
  }
  if path == "/api/v1/rpc" {
    handle_rpc(app, req, body, conn)
    return
  }
  if path == "/api/v1/events" {
    handle_events(app, store, req, conn)
    return
  }
  if path == "/api/v1/health" {
    handle_health(app, req, conn)
    return
  }
  let response = static_response(
    web,
    req.meth,
    path,
    req.headers,
    conn.client_addr(),
    req,
  )
  write_response(conn, req.meth, response)
}

///|
/// Percent-decode a request target's path. Escapes decode to raw bytes that are
/// then interpreted as UTF-8, so an escaped non-ASCII file name resolves.
/// Returns `None` for a malformed escape (or an invalid UTF-8 result) so the
/// caller can answer 400.
fn decode_path(path : String) -> String? {
  if !path.contains("%") {
    return Some(path)
  }
  let bytes : Array[Byte] = []
  let mut i = 0
  while i < path.length() {
    let ch = match path.get_char(i) {
      Some(ch) => ch
      None => return None
    }
    if ch == '%' {
      if i + 2 >= path.length() {
        return None
      }
      let high = match path.get_char(i + 1) {
        Some(ch) => hex_value(ch)
        None => return None
      }
      let low = match path.get_char(i + 2) {
        Some(ch) => hex_value(ch)
        None => return None
      }
      match (high, low) {
        (Some(high), Some(low)) => {
          let byte = (high * 16 + low).to_byte()
          if byte == b'\x00' {
            return None
          }
          bytes.push(byte)
          i = i + 3
        }
        _ => return None
      }
    } else {
      // Copy the char's UTF-8 bytes unchanged.
      for byte in @utf8.encode(ch.to_string()) {
        bytes.push(byte)
      }
      i = i + 1
    }
  }
  let decoded = @utf8.decode(Bytes::from_array(bytes)[:]) catch { _ => return None }
  Some(decoded)
}

///|
fn hex_value(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(ch.to_int() - 'a'.to_int() + 10)
  } else if ch >= 'A' && ch <= 'F' {
    Some(ch.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
/// A bound but not yet running HTTP server. Binding is separated from serving
/// so startup can fail before it announces readiness.
pub struct BoundServer {
  server : @http.Server
  web : Web?
  /// Requests currently being handled, so shutdown can let the ones that
  /// already arrived finish instead of cutting their connections.
  active : Ref[Int32]
}

///|
/// The listener's actual address, with the kernel-chosen port for port 0.
pub fn BoundServer::addr(self : BoundServer) -> @socket.Addr {
  self.server.addr
}

///|
pub async fn listen_address(
  host : String,
  port : Int32,
) -> @socket.Addr raise @protocol.AppError {
  // An IPv6 literal must be bracketed so its colons are not read as the port
  // separator. A host name such as `localhost` is not an address literal, so
  // it is resolved instead of parsed.
  let literal = if host.contains_char(':') && !host.has_prefix("[") {
    "[\{host}]:\{port}"
  } else {
    "\{host}:\{port}"
  }
  let parsed = try {
    @socket.Addr::parse(literal)
  } catch {
    _ => {
      // Like Go's `net.Listen`, a name binds one of its addresses, IPv4
      // first: `localhost` listens on 127.0.0.1.
      let resolved = @socket.Addr::resolve(host, port~, protocol=FavorV4) catch {
        _ =>
          raise @protocol.Invalid(
            "invalid listen address \{host}:\{port}; the address must be an IP literal or resolve",
          )
      }
      resolved
    }
  }
  parsed
}

///|
///|
pub async fn bind(
  app : App,
  store : @store.Store,
  host : String,
  port : Int32,
  web~ : Web? = None,
) -> BoundServer raise @protocol.AppError {
  let _ = app
  let _ = store
  // Go's `net.Listen("tcp", "0.0.0.0:p")` binds a dual-stack `[::]` socket on
  // Linux, so an IPv4 wildcard accepts IPv6 clients and reports `[::]:p`.
  // Matching that keeps `--host 0.0.0.0` reachable over both families, which
  // is what a user who writes the IPv4 wildcard expects on a dual-stack host.
  let mut requested = host
  if host == "0.0.0.0" {
    let dual = ipv6_available() catch { _ => false }
    requested = if dual { "::" } else { host }
  }
  let server = try {
    Some(listen_and_open(requested, port))
  } catch {
    @protocol.Invalid(message) => raise @protocol.Invalid(message)
    @protocol.NotFound(message) => raise @protocol.NotFound(message)
    @protocol.Conflict(message) => raise @protocol.Conflict(message)
    @protocol.Internal(message) => raise @protocol.Internal(message)
    _ =>
      // A host without IPv6 still serves the IPv4 wildcard it was asked for.
      if requested != host {
        None
      } else {
        raise @protocol.Internal("cannot bind \{host}:\{port}")
      }
  }
  let server = match server {
    Some(server) => server
    None =>
      listen_and_open(host, port) catch {
        @protocol.Invalid(message) => raise @protocol.Invalid(message)
        @protocol.NotFound(message) => raise @protocol.NotFound(message)
        @protocol.Conflict(message) => raise @protocol.Conflict(message)
        @protocol.Internal(message) => raise @protocol.Internal(message)
        _ => raise @protocol.Internal("cannot bind \{host}:\{port}")
      }
  }
  { server, web, active: { val: 0 }, }
}

///|
/// Whether the host can bind an IPv6 wildcard socket. It is probed rather than
/// assumed, so a host or container without IPv6 keeps the IPv4 wildcard.
async fn ipv6_available() -> Bool {
  try {
    let addr = @socket.Addr::parse("[::]:0")
    let server = @socket.TcpServer(addr, dual_stack=true)
    server.close()
    true
  } catch {
    _ => false
  }
}

///|
/// Open one HTTP server on `host:port`, mapping a bind failure to the port's
/// error text.
async fn listen_and_open(host : String, port : Int32) -> @http.Server raise {
  let addr = listen_address(host, port)
  @http.Server::Server(addr, reuse_addr=true)
}

///|
pub async fn BoundServer::serve(
  self : BoundServer,
  app : App,
  store : @store.Store,
) -> Unit raise @protocol.AppError {
  self.server.run_forever(async fn(req, body, conn) {
    // A live-update stream is meant to end with the process: it never returns
    // on its own, so shielding it would keep shutdown waiting forever.
    let raw = strip_query(req.path)
    let streaming = match decode_path(raw) {
      Some(path) => path == "/api/v1/events"
      None => false
    }
    if streaming {
      handle(app, store, self.web, req, body, conn)
      return
    }
    // Count the request while it is handled, so shutdown knows whether a
    // client is still being served, and finish an ordinary request once it
    // starts: a stop that arrives while the client is still sending must not
    // cut off a response main would have delivered. RPC handlers are short,
    // so the shield ends well inside the drain deadline.
    self.active.val = self.active.val + 1
    defer {
      self.active.val = self.active.val - 1
    }
    @async.protect_from_cancel(async fn() {
      handle(app, store, self.web, req, body, conn)
    })
  }) catch {
    _ => raise @protocol.Internal("HTTP server stopped")
  }
}

///|
/// Stop accepting connections immediately, then give requests that already
/// arrived up to `grace_ms` to finish, as main's `http.Server.Shutdown` does
/// for active handlers. Only SSE (which never finishes on its own) is cut at
/// the deadline.
pub async fn BoundServer::shutdown(self : BoundServer, grace_ms : Int32) -> Unit {
  // Closing the listener stops new connections; in-flight handlers keep the
  // task group's child alive until they return.
  self.server.close()
  let deadline = @sys.monotonic_ms() + grace_ms.to_int64()
  while self.active.val > 0 && @sys.monotonic_ms() < deadline {
    @async.sleep(20)
  }
}

///|
pub async fn serve(
  app : App,
  store : @store.Store,
  host : String,
  port : Int32,
  web~ : Web? = None,
) -> Unit raise @protocol.AppError {
  let bound = bind(app, store, host, port, web~)
  bound.serve(app, store)
}
