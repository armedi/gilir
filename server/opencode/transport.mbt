/// The HTTP transport for one loopback OpenCode server.
///
/// Every request goes to the canonical origin derived from the validated URL,
/// carries no body headers when it has no body, refuses redirects, reads at
/// most 8 MiB, and is bounded by a 30 s budget that covers name resolution,
/// the connection, TLS, the response headers and the body.

///|
pub const REQUEST_TIMEOUT_MS : Int = 30_000

///|
pub const CREATE_WORKTREE_TIMEOUT_MS : Int = 300_000

///|
const MAX_RESPONSE_BYTES : Int = 8_388_608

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
fn Client::headers(
  self : Client,
  has_body : Bool,
) -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("accept")] = "application/json"
  if has_body {
    headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  }
  if self.password.length() > 0 {
    headers[@http.CaseInsensitiveString("authorization")] = "Basic " +
      base64_encode("opencode:" + self.password)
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
    async fn() { self.round_trip(verb, verb_name, path, body) },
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
  verb : @http.RequestMethod,
  verb_name : String,
  path : String,
  body : @json.Json?,
) -> @json.Json raise Error {
  self.guard_dial(verb_name, path)
  let connection = @http.Client::Client(self.url()) catch {
    e => raise unreachable_from(verb_name, path, e)
  }
  defer connection.close()
  let has_body = body != None
  let headers = self.headers(has_body)
  let payload : Bytes = match body {
    Some(value) => @utf8.encode(value.stringify())
    None => b""
  }
  // The HTTP client would otherwise frame a body with chunked transfer, but
  // OpenCode (and main) expect a byte count. `Content-Length` is a byte count,
  // so it must come from the UTF-8 encoding, not `String::length()`.
  if has_body {
    headers[@http.CaseInsensitiveString("content-length")] = payload.length().to_string()
  }
  connection.request(verb, path, extra_headers=headers) catch {
    e => raise unreachable_from(verb_name, path, e)
  }
  if has_body {
    connection.write(payload) catch {
      e => raise unreachable_from(verb_name, path, e)
    }
  }
  let response = connection.end_request() catch {
    e => raise unreachable_from(verb_name, path, e)
  }
  // Read the body before the status check, as main does, so a 4xx/5xx body can
  // name its `_tag` and message.
  let collected : Array[Byte] = []
  for ;; {
    let chunk = connection.read_some(max_len=64 * 1024) catch {
      e => raise unreachable_from(verb_name, path, e)
    }
    match chunk {
      None => break
      Some(bytes) => {
        for i = 0; i < bytes.length(); i = i + 1 {
          collected.push(bytes[i])
        }
        if collected.length() > MAX_RESPONSE_BYTES {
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
      }
    }
  }
  let data : Bytes = FixedArray::from_array(collected).unsafe_reinterpret_as_bytes()
  if response.code < 200 || response.code >= 300 {
    let text = @utf8.decode_lossy(data)
    let (tag, detail) = decode_status_body(text)
    raise Status(
      verb=verb_name,
      path~,
      code=response.code.to_int(),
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
/// Reject a `localhost` name whose resolved address is not loopback, so a
/// remapped hosts entry cannot reach another host. An IP literal was already
/// validated by `parse_origin`.
async fn Client::guard_dial(
  self : Client,
  verb : String,
  path : String,
) -> Unit raise Error {
  if self.origin.name != "localhost" {
    return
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
          "localhost",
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
        if !is_loopback_addr(found) {
          raise Unreachable(
            verb~,
            path~,
            detail="opencode: refusing non-loopback address " +
            found.to_string(),
          )
        }
      }
    }
  }
  if resolved == 0 {
    raise Unreachable(verb~, path~, detail="lookup localhost: " + failure)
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
fn unreachable_from(verb : String, path : String, err : Error) -> Error {
  Unreachable(verb~, path~, detail=error_message(err))
}

///|
/// Decode `_tag` and `message` from a non-2xx body for the status error.
fn decode_status_body(text : String) -> (String, String) {
  let value = @json.parse(text) catch { _ => return ("", "") }
  let (tag, message) = match value {
    @json.Json::Object(_) => {
      let tag = optional_string(value, "_tag") catch { _ => None }
      let message = optional_string(value, "message") catch { _ => None }
      (tag.unwrap_or(""), message.unwrap_or(""))
    }
    _ => ("", "")
  }
  (truncate_bytes(tag, 100), truncate_bytes(message, 300))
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
