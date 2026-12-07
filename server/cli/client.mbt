///|
/// The command client. One HTTP exchange per command, with the same failure
/// behavior as main: no environment proxy, a bounded dial and total time, no
/// retries, and a distinct message for each kind of broken response.

///|
/// How far a failed exchange got. Recalling that decides whether a timeout may
/// have applied a mutation, so the warning is only added when the request may
/// already have reached the service.
#derive(Eq)
priv enum CommandPhase {
  Dialing
  AwaitingResponse
}

///|
const DIAL_TIMEOUT_MS : Int32 = 5000

///|
/// Long enough for server work such as SQLite's busy timeout and Git during
/// `repo add`.
const COMMAND_TIMEOUT_MS : Int32 = 60000

///|
/// Raised inside a timeout scope. Cancellation is distinct: it unwinds through
/// the runtime and must never be caught here.
priv suberror CommandTimeout {
  DialTimedOut
  ConnectFailed
  TotalTimedOut
}

///|
/// The status text for a response code, matching the set main prints for an
/// error envelope without a message.
fn status_text(code : Int32) -> String {
  match code {
    100 => "Continue"
    101 => "Switching Protocols"
    102 => "Processing"
    103 => "Early Hints"
    200 => "OK"
    201 => "Created"
    202 => "Accepted"
    203 => "Non-Authoritative Information"
    204 => "No Content"
    205 => "Reset Content"
    206 => "Partial Content"
    300 => "Multiple Choices"
    301 => "Moved Permanently"
    302 => "Found"
    303 => "See Other"
    304 => "Not Modified"
    307 => "Temporary Redirect"
    308 => "Permanent Redirect"
    400 => "Bad Request"
    401 => "Unauthorized"
    402 => "Payment Required"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    406 => "Not Acceptable"
    407 => "Proxy Authentication Required"
    408 => "Request Timeout"
    409 => "Conflict"
    410 => "Gone"
    411 => "Length Required"
    412 => "Precondition Failed"
    413 => "Request Entity Too Large"
    414 => "Request URI Too Long"
    415 => "Unsupported Media Type"
    416 => "Requested Range Not Satisfiable"
    417 => "Expectation Failed"
    418 => "I'm a teapot"
    421 => "Misdirected Request"
    422 => "Unprocessable Entity"
    423 => "Locked"
    424 => "Failed Dependency"
    425 => "Too Early"
    426 => "Upgrade Required"
    428 => "Precondition Required"
    429 => "Too Many Requests"
    431 => "Request Header Fields Too Large"
    451 => "Unavailable For Legal Reasons"
    500 => "Internal Server Error"
    501 => "Not Implemented"
    502 => "Bad Gateway"
    503 => "Service Unavailable"
    504 => "Gateway Timeout"
    505 => "HTTP Version Not Supported"
    506 => "Variant Also Negotiates"
    507 => "Insufficient Storage"
    508 => "Loop Detected"
    510 => "Not Extended"
    511 => "Network Authentication Required"
    _ => ""
  }
}

///|
/// Split the first complete JSON object off `text`, returning it and any
/// trailing text. The core parser rejects trailing data, while main reads one
/// value and then checks for more, so the split is done before parsing.
fn split_first_json_object(text : String) -> (String, String)? {
  // Scan UTF-16 code units rather than chars: every structural character is
  // ASCII, and `get_char` returns `None` on the low half of a surrogate pair,
  // so a response containing an emoji must not be read as a char sequence.
  let mut start = 0
  while start < text.length() && is_json_space(text[start]) {
    start = start + 1
  }
  if start >= text.length() {
    return None
  }
  if text[start] != '{'.to_int().to_uint16() {
    // Go decodes a literal `null` into an empty envelope without error, so it
    // is data-less rather than malformed; anything else is not an object.
    if text[start:].has_prefix("null") {
      return Some(("{}", text[start + 4:].to_owned()))
    }
    return None
  }
  let mut depth = 0
  let mut in_string = false
  let mut escaped = false
  let mut i = start
  while i < text.length() {
    let unit = text[i]
    if in_string {
      if escaped {
        escaped = false
      } else if unit == '\\'.to_int().to_uint16() {
        escaped = true
      } else if unit == '"'.to_int().to_uint16() {
        in_string = false
      }
    } else if unit == '"'.to_int().to_uint16() {
      in_string = true
    } else if unit == '{'.to_int().to_uint16() ||
      unit == '['.to_int().to_uint16() {
      depth = depth + 1
    } else if unit == '}'.to_int().to_uint16() ||
      unit == ']'.to_int().to_uint16() {
      depth = depth - 1
      if depth == 0 {
        return Some((text[start:i + 1].to_owned(), text[i + 1:].to_owned()))
      }
    }
    i = i + 1
  }
  None
}

///|
fn is_json_space(unit : UInt16) -> Bool {
  let ch = unit.to_int()
  ch == ' '.to_int() || ch == '\t'.to_int() || ch == '\n'.to_int() ||
  ch == '\r'.to_int()
}

///|
/// The UTF-8 byte count of a string, for a Content-Length header.
fn utf8_length(text : String) -> Int32 {
  @utf8.encode(text).length()
}

///|
fn trailing_is_blank(text : String) -> Bool {
  for i = 0; i < text.length(); i = i + 1 {
    if !is_json_space(text[i]) {
      return false
    }
  }
  true
}

///|
/// Read one response envelope and return its result, or raise the failure main
/// reports for that shape.
fn decode_command_response(
  origin : String,
  code : Int32,
  text : String,
) -> @json.Json raise @protocol.AppError {
  let (object_text, trailing) = match split_first_json_object(text) {
    Some(parts) => parts
    None =>
      raise @protocol.Internal(
        "Gilir service at \{origin} returned HTTP \{code} without a valid command response",
      )
  }
  let value = @json.parse(object_text, preserve_number_repr=true) catch {
    _ =>
      raise @protocol.Internal(
        "Gilir service at \{origin} returned HTTP \{code} without a valid command response",
      )
  }
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ =>
      raise @protocol.Internal(
        "Gilir service at \{origin} returned HTTP \{code} without a valid command response",
      )
  }
  // Trailing data is checked after the first value decodes, as main does: a
  // malformed object reports an invalid body, not trailing data.
  if !trailing_is_blank(trailing) {
    raise @protocol.Internal(
      "Gilir service at \{origin} returned HTTP \{code} with trailing data after the command response",
    )
  }
  let ok = match fields.get("ok") {
    Some(@json.Json::True) => true
    _ => false
  }
  // A JSON null decodes to a nil pointer in main, so `error: null` is not an
  // error; any other non-object error is a malformed response.
  let error = match fields.get("error") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::Object(error_fields)) => Some(error_fields)
    Some(_) =>
      raise @protocol.Internal(
        "Gilir service at \{origin} returned HTTP \{code} without a valid command response",
      )
  }
  let error_message = match error {
    Some(error_fields) =>
      match error_fields.get("message") {
        Some(@json.Json::String(message)) => Some(message)
        _ => None
      }
    None => None
  }
  if code == 200 && error == None {
    match fields.get("result") {
      None =>
        raise @protocol.Internal(
          "Gilir service at \{origin} returned HTTP 200 without command data",
        )
      Some(result) =>
        if ok {
          result
        } else {
          raise @protocol.Internal(
            "Gilir service at \{origin} returned HTTP 200 without command data",
          )
        }
    }
  } else if error_message is Some(message) && message.length() > 0 {
    let error_code = match error {
      Some(error_fields) =>
        match error_fields.get("code") {
          Some(@json.Json::String(value)) => value
          _ => "internal_error"
        }
      None => "internal_error"
    }
    match error_code {
      "not_found" => raise @protocol.NotFound(message)
      "invalid" => raise @protocol.Invalid(message)
      "conflict" => raise @protocol.Conflict(message)
      _ => raise @protocol.Internal(message)
    }
  } else {
    let text = status_text(code)
    let reason = if text.length() > 0 { text } else { "command failed" }
    raise @protocol.Internal(
      "Gilir service at \{origin} returned HTTP \{code}: \{reason}",
    )
  }
}

///|
async fn send_command(
  endpoint : CommandEndpoint,
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  send_command_with(
    endpoint,
    actor,
    command,
    args,
    DIAL_TIMEOUT_MS,
    COMMAND_TIMEOUT_MS,
  )
}

///|
/// Send one command with explicit time limits. The dial limit bounds reaching
/// the host; the total limit bounds the whole exchange so a hung server cannot
/// stall the CLI.
async fn send_command_with(
  endpoint : CommandEndpoint,
  actor : String,
  command : String,
  args : @json.Json,
  dial_ms : Int32,
  total_ms : Int32,
) -> @json.Json raise @protocol.AppError {
  let request = @json.Json::object({
    "id": @json.Json::string(@store.Store::now().to_string()),
    "command": @json.Json::string(command),
    "actor": @json.Json::string(actor),
    "args": args,
  })
  let body = request.stringify()
  // Only the connect gets the dial limit; the exchange gets what is left of the
  // total limit, so the dial is counted against the same 60 s budget rather
  // than adding to it. A connect that times out means nothing was sent, while a
  // later timeout may have reached the service.
  let started_at = @async.now()
  let connect = try {
    Ok(
      @async.with_timeout(
        dial_ms,
        async fn() {
          @http.Client(endpoint.origin + "/") catch {
            _ => raise CommandTimeout::ConnectFailed
          }
        },
        error=CommandTimeout::DialTimedOut,
      ),
    )
  } catch {
    error => Err(error)
  }
  let client = match connect {
    Ok(client) => client
    Err(error) =>
      match error {
        CommandTimeout::DialTimedOut =>
          raise command_unreachable(endpoint.origin, CommandPhase::Dialing, true)
        _ =>
          raise command_unreachable(endpoint.origin, CommandPhase::Dialing, false)
      }
  }
  defer client.close()
  // Headers and body are read in separate steps so a timeout after the
  // response started is reported as a broken response, not as an unreachable
  // service: by then the request certainly reached it.
  let mut response_code = 0
  let elapsed = (@async.now() - started_at).to_int()
  let remaining_ms = if elapsed >= total_ms { 1 } else { total_ms - elapsed }
  let exchange = try {
    Ok(
      @async.with_timeout(
        remaining_ms,
        async fn() {
          let headers : Map[@http.CaseInsensitiveString, String] = Map([])
          headers[@http.CaseInsensitiveString("content-type")] = "application/json"
          // The HTTP client only writes a body when Content-Length is
          // supplied; it must be the UTF-8 byte count, not the UTF-16 string
          // length, or a non-ASCII argument truncates the JSON.
          headers[@http.CaseInsensitiveString("content-length")] =
            utf8_length(body).to_string()
          client.request(
            @http.RequestMethod::Post,
            COMMAND_PATH,
            extra_headers=headers,
          )
          client.write(body)
          let response = client.end_request()
          response_code = response.code
          client.read_all().text() catch { _ => "" }
        },
        error=CommandTimeout::TotalTimedOut,
      ),
    )
  } catch {
    error => Err(error)
  }
  match exchange {
    Ok(text) => decode_command_response(endpoint.origin, response_code, text)
    Err(error) =>
      if response_code > 0 {
        raise @protocol.Internal(
          "Gilir service at " +
          endpoint.origin +
          " returned HTTP " +
          response_code.to_string() +
          " without a valid command response",
        )
      } else {
        // Only a deadline is a timeout. A reset, an EOF before the headers or
        // a malformed status line is a plain connection failure, which must not
        // claim a mutation may have been applied.
        let timed_out = error is CommandTimeout::TotalTimedOut
        raise command_unreachable(
          endpoint.origin,
          CommandPhase::AwaitingResponse,
          timed_out,
        )
      }
  }
}

///|
/// The message for a transport failure, naming the cause a person can act on.
/// A timeout after the request may already have reached the service adds the
/// mutation warning.
fn command_unreachable(
  origin : String,
  phase : CommandPhase,
  timed_out : Bool,
) -> @protocol.AppError {
  let cause = if timed_out { "timed out" } else { "connection failed" }
  let mut message = "cannot reach Gilir service at " +
    origin +
    ": " +
    cause +
    "; start it with \"gilir service start\" or check GILIR_URL and your SSH tunnel"
  if timed_out && phase == CommandPhase::AwaitingResponse {
    message = message +
      "; a mutation may have been applied, so check the service before retrying"
  }
  @protocol.Internal(message)
}

///|
async fn rpc(
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  send_command(env_command_endpoint(), actor, command, args)
}
