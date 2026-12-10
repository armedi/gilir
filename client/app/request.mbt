///|
/// The dashboard's request layer: one RPC round trip, main's error
/// classification, and the timeout/supersede policy.
///
/// `main` wraps `fetch` in `api.js`: a 15 s timeout, an abort signal the caller
/// can use to supersede an in-flight load, and a `CommandError` that keeps the
/// server's `code`/`status` so the shell can tell "not found" from a transport
/// failure. The port keeps the same observable behaviour but drives it from a
/// single `extern "js"` fetch: JS owns the timer and the abort controller, and
/// the pure `classify_reply` turns the reply into either the result payload or
/// an `RpcError` carrying code, message and HTTP status.
using @json {type Json}

///|
/// Actor recorded for every dashboard command. Comment edit/remove ownership
/// keys on it, so the dashboard must speak as the same actor as the CLI.
pub const DASHBOARD_ACTOR : String = "user"

///|
/// main's `REQUEST_TIMEOUT_MS`.
pub const REQUEST_TIMEOUT_MS : Int32 = 15000

///|
/// A failed request, keeping the server's error code and HTTP status the way
/// main's `CommandError` does. `status` is 0 when no response arrived.
#derive(Eq, @debug.Debug)
pub(all) struct RpcError {
  code : String
  message : String
  status : Int32
}

///|
/// Build the RPC envelope. The `id` is a request id, not the actor.
pub fn rpc_request(command : String, args : Json) -> Json {
  @json.Json::object({
    "id": @json.Json::string("web"),
    "command": @json.Json::string(command),
    "actor": @json.Json::string(DASHBOARD_ACTOR),
    "args": args,
  })
}

///|
/// The user-facing text for a message: main's `errorText` falls back to
/// "Something went wrong." when the message is missing or blank.
pub fn error_text(message : String) -> String {
  if message.trim().length() > 0 {
    message
  } else {
    "Something went wrong."
  }
}

///|
/// Turn one transport reply into the result payload or a classified error.
/// `kind` is `"response"`, `"timeout"` or `"network"`, matching what the JS
/// fetch bridge reports.
pub fn classify_reply(
  kind : String,
  status : Int32,
  text : String,
) -> Result[Json, RpcError] {
  if kind == "timeout" {
    return Err({
      code: "timeout",
      message: "The Gilir API did not respond in time.",
      status: 0,
    })
  }
  if kind != "response" {
    return Err({
      code: "network_error",
      message: "Cannot reach the Gilir API.",
      status: 0,
    })
  }
  let http_ok = status >= 200 && status < 300
  let http_code = "http_" + status.to_string()
  let fallback = "Request failed (" + status.to_string() + ")."
  let unreadable : RpcError = if http_ok {
    {
      code: "invalid_response",
      message: "The Gilir API returned an unreadable response.",
      status,
    }
  } else {
    { code: http_code, message: fallback, status }
  }
  let value = @json.parse(text) catch { _ => return Err(unreadable) }
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => return Err(unreadable)
  }
  let error_field = fields.get("error")
  let failed = match error_field {
    Some(@json.Json::Null) | None => false
    _ => true
  }
  let ok = match fields.get("ok") {
    Some(@json.Json::True) => true
    _ => false
  }
  if http_ok && ok && !failed {
    return Ok(
      fields.get("result").unwrap_or(@json.Json::object({ "ok": @json.Json::boolean(true) })),
    )
  }
  let code = match error_field {
    Some(@json.Json::Object(error)) =>
      match error.get("code") {
        Some(@json.Json::String(code)) =>
          if code.length() > 0 {
            code
          } else {
            http_code
          }
        _ => http_code
      }
    _ => http_code
  }
  let message = match error_field {
    Some(@json.Json::Object(error)) =>
      match error.get("message") {
        Some(@json.Json::String(value)) =>
          if value.trim().length() > 0 {
            value
          } else {
            fallback
          }
        _ => fallback
      }
    // A bare-string `error` is a shape main accepts.
    Some(@json.Json::String(value)) =>
      if value.trim().length() > 0 {
        value
      } else {
        fallback
      }
    _ => fallback
  }
  Err({ code, message, status })
}

///|
/// Run one RPC and hand its classified result to `on_result`. `slot` names the
/// request kind that may be superseded: starting a request on the same slot
/// aborts the one still in flight, and the aborted request reports nothing.
fn rpc_cmd(
  command : String,
  args : Json,
  on_result : (Result[Json, RpcError]) -> @cmd.Cmd,
  slot~ : String = "",
) -> @cmd.Cmd {
  let body = rpc_request(command, args).stringify()
  @cmd.custom_cmd(fn(scheduler) {
    js_rpc(
      origin() + "/api/v1/rpc",
      body,
      REQUEST_TIMEOUT_MS,
      slot,
      fn(kind, status, text) {
        scheduler.add(on_result(classify_reply(kind, status, text)))
      },
    )
  })
}
