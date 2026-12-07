///|
/// Typed HTTP RPC plus Server-Sent Events and embedded static assets.

///|
fn header(
  headers : Map[@http.CaseInsensitiveString, String],
  name : String,
) -> String? {
  headers.get(@http.CaseInsensitiveString(name))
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
fn allowed_authorities(
  host : String,
  port : Int32,
  extra : Array[String],
) -> Array[String] {
  let names = ["localhost", "127.0.0.1", "[::1]"]
  let host = normalize_authority(host)
  if host != "0.0.0.0" && host != "[::]" {
    names.push(host)
  }
  let authorities = extra.map(normalize_authority)
  for name in names {
    authorities.push("\{name}:\{port}")
    if port == 80 {
      authorities.push(name)
    }
  }
  authorities
}

///|
fn valid_origin(req : @http.Request, peer : @socket.Addr) -> Bool {
  match (header(req.headers, "origin"), header(req.headers, "host")) {
    (None, _) => true
    (Some(origin), Some(host)) if host.length() > 0 => {
      // Tailscale Serve terminates TLS and forwards HTTP from loopback.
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
    _ => false
  }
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
fn security_headers(html : Bool) -> Map[String, String] {
  let headers : Map[String, String] = Map([])
  headers["x-content-type-options"] = "nosniff"
  headers["x-frame-options"] = "DENY"
  headers["referrer-policy"] = "no-referrer"
  if html {
    headers["content-security-policy"] = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'"
  }
  headers
}

///|
fn strip_query(path : String) -> String {
  match path.find("?") {
    Some(end) => path[:end].to_owned()
    None => path
  }
}

///|
fn cors_headers(origin : String?) -> Map[String, String] {
  let headers : Map[String, String] = Map([])
  match origin {
    Some(value) => {
      headers["access-control-allow-origin"] = value
      headers["vary"] = "Origin"
    }
    None => ()
  }
  headers
}

///|
async fn send_json(
  conn : @http.ServerConnection,
  status : Int32,
  reason : String,
  origin : String?,
  value : @json.Json,
) -> Unit {
  let headers = security_headers(false)
  for entry in cors_headers(origin) {
    headers[entry.0] = entry.1
  }
  headers["content-type"] = "application/json; charset=utf-8"
  headers["cache-control"] = "no-store"
  try {
    conn.send_response(status, reason, extra_headers=response_headers(headers))
    conn.write_string(value.stringify())
    conn.end_response()
  } catch {
    _ => ()
  }
}

///|
async fn send_text(
  conn : @http.ServerConnection,
  status : Int32,
  reason : String,
  content_type : String,
  body : String,
  html : Bool,
) -> Unit {
  let headers = security_headers(html)
  headers["content-type"] = content_type
  headers["cache-control"] = if html {
    "no-cache"
  } else {
    "public, max-age=300"
  }
  try {
    conn.send_response(status, reason, extra_headers=response_headers(headers))
    conn.write_string(body)
    conn.end_response()
  } catch {
    _ => ()
  }
}

///|
/// Largest accepted RPC body. Commands are small JSON objects; a body larger
/// than this is a bug or an abuse attempt, not a legitimate request.
const MAX_RPC_BODY : Int32 = 1 << 20

///|
fn bad_request(message : String) -> @json.Json {
  @json.Json::object({
    "ok": @json.Json::boolean(false),
    "error": @json.Json::object({
      "code": @json.Json::string("invalid"),
      "message": @json.Json::string(message),
    }),
  })
}

///|
async fn handle_rpc(
  app : App,
  req : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit {
  let origin = header(req.headers, "origin")
  if !valid_origin(req, conn.client_addr()) {
    send_json(
      conn,
      403,
      "Forbidden",
      None,
      @json.Json::object({
        "ok": @json.Json::boolean(false),
        "error": @json.Json::object({
          "code": @json.Json::string("forbidden"),
          "message": @json.Json::string("origin is not allowed"),
        }),
      }),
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
  if !read_ok || overflow {
    send_json(
      conn,
      413,
      "Payload Too Large",
      origin,
      bad_request("request body is too large"),
    )
    return
  }
  let text = @utf8.decode(Bytes::from_array(buffer)[:]) catch { _ => "" }
  let value = @json.parse(text, preserve_number_repr=true) catch {
    _ => {
      send_json(
        conn,
        400,
        "Bad Request",
        origin,
        @json.Json::object({
          "ok": @json.Json::boolean(false),
          "error": @json.Json::object({
            "code": @json.Json::string("invalid"),
            "message": @json.Json::string("invalid request body"),
          }),
        }),
      )
      return
    }
  }
  let request = @protocol.RpcRequest::from_json(value) catch {
    (error : @protocol.AppError) => {
      send_json(
        conn,
        400,
        "Bad Request",
        origin,
        @json.Json::object({
          "ok": @json.Json::boolean(false),
          "error": error.to_json(),
        }),
      )
      return
    }
  }
  let command = @protocol.Command::from_wire(request.command, request.args) catch {
    (error : @protocol.AppError) => {
      send_json(
        conn,
        error.http_status(),
        "Error",
        origin,
        @json.Json::object({
          "ok": @json.Json::boolean(false),
          "error": error.to_json(),
        }),
      )
      return
    }
  }
  let actor = @domain.normalize_actor(request.actor).unwrap_or("user")
  let result = app.execute(actor, command) catch {
    (error : @protocol.AppError) => {
      send_json(
        conn,
        error.http_status(),
        "Error",
        origin,
        @json.Json::object({
          "ok": @json.Json::boolean(false),
          "error": error.to_json(),
        }),
      )
      return
    }
  }
  let response : @protocol.RpcResponse = {
    id: request.id,
    result: Some(result),
    error: None,
  }
  send_json(conn, 200, "OK", origin, response.to_json())
}

///|
async fn handle_events(
  store : @store.Store,
  req : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
  let origin = header(req.headers, "origin")
  if !valid_origin(req, conn.client_addr()) {
    send_text(
      conn, 403, "Forbidden", "text/plain", "origin is not allowed\n", false,
    )
    return
  }
  // A reconnecting client resumes exactly after Last-Event-ID. A fresh client
  // starts at the live edge instead of replaying the whole event history.
  let mut cursor = match header(req.headers, "last-event-id") {
    Some(value) =>
      @string.parse_int64(value.trim()) catch {
        // A malformed cursor is rejected rather than silently replaying.
        _ => {
          send_text(
            conn, 400, "Bad Request", "text/plain", "invalid Last-Event-ID\n", false,
          )
          return
        }
      }
    None => store.latest_event_id() catch { _ => 0L }
  }
  let headers : Map[String, String] = Map([])
  headers["content-type"] = "text/event-stream; charset=utf-8"
  headers["cache-control"] = "no-cache"
  headers["connection"] = "keep-alive"
  headers["x-accel-buffering"] = "no"
  for entry in cors_headers(origin) {
    headers[entry.0] = entry.1
  }
  let headers = response_headers(headers)
  try {
    conn.send_response(200, "OK", extra_headers=headers)
    conn.write_string("retry: 1000\n\n")
    conn.flush()
  } catch {
    _ => return
  }
  while true {
    let events = store.event_envelopes(cursor, 200) catch { _ => [] }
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
          try {
            conn.write_string(frame)
            conn.flush()
          } catch {
            _ => return
          }
        }
        None => ()
      }
    }
    let alive = try {
      conn.write_string(": keepalive\n\n")
      conn.flush()
      true
    } catch {
      _ => false
    }
    if !alive {
      return
    }
    @async.sleep(500)
  }
}

///|
fn content_type_for(path : String) -> String {
  if path.has_suffix(".css") {
    "text/css; charset=utf-8"
  } else if path.has_suffix(".js") || path.has_suffix(".mjs") {
    "text/javascript; charset=utf-8"
  } else if path.has_suffix(".html") {
    "text/html; charset=utf-8"
  } else if path.has_suffix(".svg") {
    "image/svg+xml"
  } else if path.has_suffix(".png") {
    "image/png"
  } else if path.has_suffix(".ico") {
    "image/x-icon"
  } else {
    "application/octet-stream"
  }
}

///|
async fn handle_static(conn : @http.ServerConnection, path : String) -> Unit {
  let asset = match path {
    "/" => Some(@embedded.index_html())
    "/index.html" => Some(@embedded.index_html())
    "/assets/styles.css" => Some(@embedded.styles_css())
    "/assets/app.js" => Some(@embedded.app_js())
    _ => None
  }
  match asset {
    Some(body) => {
      let content_type = if path == "/" || path == "/index.html" {
        "text/html; charset=utf-8"
      } else {
        content_type_for(path)
      }
      send_text(conn, 200, "OK", content_type, body, true)
    }
    None =>
      if path.contains(".") {
        send_text(conn, 404, "Not Found", "text/plain", "not found\n", false)
      } else {
        send_text(
          conn,
          200,
          "OK",
          "text/html; charset=utf-8",
          @embedded.index_html(),
          true,
        )
      }
  }
}

///|
async fn handle(
  app : App,
  store : @store.Store,
  authorities : Array[String],
  req : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit {
  // Check Host independently of Origin, including requests from the CLI and SSE.
  guard header(req.headers, "host") is Some(host) &&
    authorities.contains(normalize_authority(host)) else {
    send_text(
      conn, 403, "Forbidden", "text/plain", "host is not allowed\n", false,
    )
    return
  }
  let path = strip_query(req.path)
  match (req.meth, path) {
    (@http.RequestMethod::Post, "/api/v1/rpc") =>
      handle_rpc(app, req, body, conn)
    (@http.RequestMethod::Get, "/api/v1/events") =>
      handle_events(store, req, conn)
    (@http.RequestMethod::Get, "/api/v1/health") =>
      send_json(
        conn,
        200,
        "OK",
        if valid_origin(req, conn.client_addr()) {
          header(req.headers, "origin")
        } else {
          None
        },
        @json.Json::object({
          "ok": @json.Json::boolean(true),
          "instance": @json.Json::string(app.instance),
        }),
      )
    (@http.RequestMethod::Options, _) => {
      if !valid_origin(req, conn.client_addr()) {
        send_text(
          conn, 403, "Forbidden", "text/plain", "origin is not allowed\n", false,
        )
        return
      }
      let headers : Map[String, String] = Map([])
      headers["access-control-allow-methods"] = "GET, POST, OPTIONS"
      headers["access-control-allow-headers"] = "content-type, last-event-id"
      headers["access-control-max-age"] = "600"
      for entry in cors_headers(header(req.headers, "origin")) {
        headers[entry.0] = entry.1
      }
      try {
        conn.send_response(
          204,
          "No Content",
          extra_headers=response_headers(headers),
        )
        conn.end_response()
      } catch {
        _ => ()
      }
    }
    (@http.RequestMethod::Get, _) => handle_static(conn, path)
    _ =>
      send_text(
        conn, 405, "Method Not Allowed", "text/plain", "method not allowed\n", false,
      )
  }
}

///|
/// A bound but not yet running HTTP server. Binding is separated from serving
/// so startup can fail before it announces readiness.
pub struct BoundServer {
  server : @http.Server
  authorities : Array[String]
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
  allowed_hosts~ : Array[String] = [],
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
        _ => raise @protocol.Internal("cannot bind \{host}:\{port}")
      }
  }
  // The allow-list names the port actually bound, so `--port 0` accepts its
  // own clients; an IPv6 literal is spelled as a `Host` header brackets it.
  let authority = if host.contains_char(':') && !host.has_prefix("[") {
    "[\{host}]"
  } else {
    host
  }
  {
    server,
    authorities: allowed_authorities(
      authority,
      server.addr.port(),
      allowed_hosts,
    ),
    active: { val: 0 },
  }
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
    let streaming = strip_query(req.path).has_prefix("/api/v1/events")
    if streaming {
      handle(app, store, self.authorities, req, body, conn)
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
      handle(app, store, self.authorities, req, body, conn)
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
) -> Unit raise @protocol.AppError {
  let bound = bind(app, store, host, port)
  bound.serve(app, store)
}
