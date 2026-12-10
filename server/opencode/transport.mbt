/// The HTTP transport for one loopback OpenCode server.
///
/// Every request goes to the canonical origin derived from the validated URL,
/// carries no body headers when it has no body, refuses redirects, reads at
/// most 8 MiB, and is bounded by a 30 s budget that covers name resolution,
/// the connection, TLS, the response headers and the body.
///
/// The socket is dialed here rather than by a stock HTTP client so the loopback
/// guard applies to the address actually connected: a `localhost` entry that
/// resolves elsewhere is refused instead of followed.

///|
pub const REQUEST_TIMEOUT_MS : Int = 30_000

///|
pub const CREATE_WORKTREE_TIMEOUT_MS : Int = 300_000

///|
const MAX_RESPONSE_BYTES : Int32 = 8_388_608

///|
pub struct Client {
  origin : Origin
  password : String
  timeout_ms : Int
}

///|
/// A client for a loopback OpenCode server at `raw_url`. The URL must be http
/// or https, name `localhost` or a loopback IP, and carry no credentials, path,
/// query or fragment. A non-empty password is sent as HTTP Basic auth with user
/// `opencode`.
pub fn Client::new(raw_url : String, password : String) -> Client raise Error {
  let origin = parse_origin(raw_url)
  { origin, password, timeout_ms: REQUEST_TIMEOUT_MS, }
}

///|
/// The canonical origin this client talks to. It never contains credentials.
pub fn Client::url(self : Client) -> String {
  self.origin.to_string()
}

///|
/// The web UI link for a session: `<origin>/server/<base64url(origin)>/session/<id>`.
pub fn Client::link(self : Client, session_id : String) -> String {
  let origin = self.url()
  origin +
  "/server/" +
  base64_encode(origin, url_safe=true, pad=false) +
  "/session/" +
  escape_segment(session_id)
}

///|
fn Client::request_headers(self : Client, has_body : Bool) -> Array[(String, String)] {
  let headers : Array[(String, String)] = []
  if has_body {
    headers.push(("Content-Type", "application/json"))
  }
  if self.password.length() > 0 {
    headers.push((
      "Authorization",
      "Basic " + base64_encode("opencode:" + self.password),
    ))
  }
  headers
}

///|
/// A private marker so the request core can tell "the deadline fired" apart
/// from a server answer.
priv suberror RequestTimedOut

///|
/// Send one request and decode its JSON body. `body` serializes to the request
/// body when present; without one the request carries no `content-type` and no
/// `content-length`.
async fn Client::call(
  self : Client,
  verb : @http.RequestMethod,
  path : String,
  body : @json.Json?,
  timeout_ms? : Int,
) -> @json.Json raise Error {
  let limit = match timeout_ms {
    Some(value) => value
    None => self.timeout_ms
  }
  let verb_name = method_name(verb)
  @async.with_timeout(
    limit,
    async fn() { self.round_trip(verb_name, path, body) },
    error=RequestTimedOut,
  ) catch {
    RequestTimedOut =>
      raise Unreachable(verb=verb_name, path~, detail="request timed out")
    failure => raise failure
  }
}

///|
/// The body of one bounded round trip.
async fn Client::round_trip(
  self : Client,
  verb_name : String,
  path : String,
  body : @json.Json?,
) -> @json.Json raise Error {
  let link = self.connect(verb_name, path)
  defer link.close()
  let wire = Wire::new(link, MAX_RESPONSE_BYTES)
  let has_body = body != None
  let payload : Bytes = match body {
    Some(value) => @utf8.encode(value.stringify())
    None => b""
  }
  let headers = self.request_headers(has_body)
  if has_body {
    // The byte count, not a code-unit count, so a non-ASCII title is not cut.
    headers.push(("Content-Length", payload.length().to_string()))
  }
  let response = wire.exchange(
    verb_name,
    path,
    self.origin.host,
    headers,
    payload,
  ) catch {
    // Main's `client.Do` fails, and so is unreachable, until the response
    // head is in; only a body failure is a "reading response" error.
    NoResponse(detail) => raise Unreachable(verb=verb_name, path~, detail~)
    BodyRead(detail) =>
      raise Failure(
        "opencode: " + verb_name + " " + path + ": reading response: " + detail,
      )
    TooLarge =>
      raise Failure(
        "opencode: " +
        verb_name +
        " " +
        path +
        ": response exceeds " +
        MAX_RESPONSE_BYTES.to_string() +
        " bytes",
      )
  }
  let data = response.body
  if response.status < 200 || response.status >= 300 {
    let text = @utf8.decode_lossy(data)
    let (tag, detail) = decode_status_body(text)
    raise Status(
      verb=verb_name,
      path~,
      code=response.status.to_int(),
      tag~,
      detail~,
    )
  }
  let text = @utf8.decode(data) catch {
    _ =>
      raise Failure(
        "opencode: " + verb_name + " " + path + ": malformed response",
      )
  }
  @json.parse(text) catch {
    _ =>
      raise Failure(
        "opencode: " + verb_name + " " + path + ": malformed response",
      )
  }
}

///|
/// Resolve the origin to loopback addresses and connect to the first one. Only
/// a checked loopback address is ever dialed, so a remapped `localhost` cannot
/// reach another host.
async fn Client::connect(self : Client, verb : String, path : String) -> Link raise Error {
  let candidates = self.loopback_addresses(verb, path)
  let mut last_error = ""
  let mut attempted = 0
  for address in candidates {
    attempted = attempted + 1
    let stream : @socket.Tcp? = try {
      Some(@socket.Tcp::connect(address))
    } catch {
      e => {
        last_error = error_message(e)
        None
      }
    }
    match stream {
      None => ()
      Some(stream) => {
        if self.origin.scheme == "https" {
          // A failed handshake is a failed `client.Do` in main, so it is
          // unreachable like a refused connection.
          let secure = @tls.Tls::client_from_pair(
            stream as &@io.Reader,
            stream as &@io.Writer,
            host=self.origin.server_name(),
            sni=self.origin.literal_address() is None,
          ) catch {
            e => {
              stream.close()
              raise Unreachable(verb~, path~, detail=error_message(e))
            }
          }
          return Secure(secure, stream)
        }
        return Plain(stream)
      }
    }
  }
  let detail = if attempted == 0 {
    "no loopback address for " + self.origin.name
  } else if last_error.length() > 0 {
    last_error
  } else {
    "connection failed"
  }
  raise Unreachable(verb~, path~, detail~)
}

///|
/// Admit only loopback candidates. Every address the host resolved to is
/// checked before any is dialed, so a `localhost` that resolves to one loopback
/// and one public address is refused outright instead of racing a connection to
/// the public one.
pub fn admit_loopback_candidates(
  candidates : Array[@socket.Addr],
  verb : String,
  path : String,
) -> Array[@socket.Addr] raise Error {
  let admitted : Array[@socket.Addr] = []
  for address in candidates {
    if !is_loopback_addr(address) {
      raise Unreachable(
        verb~,
        path~,
        detail="opencode: refusing non-loopback address " + address.to_string(),
      )
    }
    admitted.push(address)
  }
  admitted
}

///|
/// Every address the origin resolves to, after refusing any that is not
/// loopback. An IP literal resolves to itself.
async fn Client::loopback_addresses(
  self : Client,
  verb : String,
  path : String,
) -> Array[@socket.Addr] raise Error {
  let candidates : Array[@socket.Addr] = []
  match self.origin.literal_address() {
    Some(address) => {
      candidates.push(address)
      return admit_loopback_candidates(candidates, verb, path)
    }
    None => ()
  }
  let mut resolved = 0
  let mut failure = ""
  for preference in [
    @socket.IpProtocolPreference::OnlyV4,
    @socket.IpProtocolPreference::OnlyV6,
  ] {
    let address : @socket.Addr? = try {
      Some(
        @socket.Addr::resolve(
          self.origin.name,
          port=self.origin.port,
          protocol=preference,
        ),
      )
    } catch {
      e => {
        failure = error_message(e)
        None
      }
    }
    match address {
      None => ()
      Some(found) => {
        resolved = resolved + 1
        candidates.push(found)
      }
    }
  }
  if resolved == 0 {
    raise Unreachable(
      verb~,
      path~,
      detail="lookup " + self.origin.name + ": " + failure,
    )
  }
  // The guard runs over the whole resolved set, not just the first address.
  admit_loopback_candidates(candidates, verb, path)
}

///|
/// The address an IP-literal origin names, with its port (explicit or the
/// scheme default), or `None` for `localhost`.
fn Origin::literal_address(self : Origin) -> @socket.Addr? {
  // `name` is bracketed for IPv6, which is the form `Addr::parse` expects.
  @socket.Addr::parse(self.name + ":" + self.port.to_string()) catch {
    _ => None
  } noraise {
    address => Some(address)
  }
}

///|
/// The TLS server name: the canonical host without port or IPv6 brackets, as
/// Go's `tls.Config.ServerName` is derived.
fn Origin::server_name(self : Origin) -> String {
  if self.name.has_prefix("[") && self.name.has_suffix("]") {
    self.name[1:self.name.length() - 1].to_owned()
  } else {
    self.name
  }
}

///|
/// Whether a resolved address is loopback.
pub fn is_loopback_addr(address : @socket.Addr) -> Bool {
  let text = address.to_string()
  let host = if text.has_prefix("[") {
    match text.find("]") {
      Some(close) => text[:close + 1].to_owned()
      None => text
    }
  } else {
    match text.find(":") {
      Some(colon) => text[:colon].to_owned()
      None => text
    }
  }
  if host == "[::1]" {
    return true
  }
  if host.has_prefix("127.") {
    return true
  }
  // An IPv4-mapped IPv6 address whose embedded v4 is loopback.
  host.has_prefix("[::ffff:127.")
}

///|
/// Decode `_tag` and `message` from a non-2xx body for the status error.
fn decode_status_body(text : String) -> (String, String) {
  let value = @json.parse(text) catch { _ => return ("", "") }
  match value {
    @json.Json::Object(_) => {
      // main unmarshals both fields into one struct, so a wrong type on either
      // field drops *both*; otherwise a malformed message could still be read
      // as a tagged 404 and turn a broken server into "session gone".
      let tag = optional_string(value, "_tag") catch { _ => return ("", "") }
      let message = optional_string(value, "message") catch {
        _ => return ("", "")
      }
      (
        truncate_bytes(tag.unwrap_or(""), 100),
        truncate_bytes(message.unwrap_or(""), 300),
      )
    }
    _ => ("", "")
  }
}

///|
pub fn method_name(verb : @http.RequestMethod) -> String {
  match verb {
    @http.RequestMethod::Get => "GET"
    @http.RequestMethod::Post => "POST"
    @http.RequestMethod::Put => "PUT"
    @http.RequestMethod::Patch => "PATCH"
    @http.RequestMethod::Delete => "DELETE"
    @http.RequestMethod::Head => "HEAD"
    @http.RequestMethod::Options => "OPTIONS"
    @http.RequestMethod::Connect => "CONNECT"
    @http.RequestMethod::Trace => "TRACE"
  }
}
