/// Errors the OpenCode client, discovery and connector raise.
///
/// This module owns one error type so callers can tell a 401 from an
/// unreachable server or a tagged 404 without inspecting strings. The RPC wire
/// contract is `@protocol.AppError`; the watcher and CLI translate at their
/// boundary (`error_message`), so no transport detail leaks into a command
/// result.

///|
pub(all) suberror OpenCodeError {
  /// A non-2xx response. `tag`/`detail` are the server's `_tag`/`message` when
  /// the body named them.
  Status(verb~ : String, path~ : String, code~ : Int, tag~ : String, detail~ : String)
  /// No HTTP response arrived: refused connection, unresolvable name, the
  /// dial guard, an I/O failure or the request timeout.
  Unreachable(verb~ : String, path~ : String, detail~ : String)
  /// The managed `opencode` service is not running.
  ServiceStopped
  /// `POST /api/session` returned an existing session from another directory.
  DirectoryMismatch(got~ : String, want~ : String)
  /// A fully rendered `opencode: ...` message.
  Failure(String)
}

///|
/// The `opencode: ...` text for a status response.
fn render_status(
  verb : String,
  path : String,
  code : Int,
  tag : String,
  detail : String,
) -> String {
  let mut text = "opencode: " + verb + " " + path + ": HTTP " + code.to_string()
  if tag.length() > 0 {
    text = text + " " + tag
  }
  if detail.length() > 0 {
    text = text + ": " + detail
  }
  text
}

///|
/// The `opencode: ...` text for an error, matching main's formatting.
pub fn OpenCodeError::message(self : OpenCodeError) -> String {
  match self {
    Status(verb~, path~, code~, tag~, detail~) =>
      render_status(verb, path, code, tag, detail)
    Unreachable(verb~, path~, detail~) =>
      "opencode: " + verb + " " + path + ": " + detail
    ServiceStopped => "opencode: the managed service is not running"
    DirectoryMismatch(got~, want~) =>
      "opencode: POST /api/session: session is in " +
      quote(got) +
      ", want " +
      quote(want)
    Failure(message) => message
  }
}

///|
/// Whether `err` is a 401, main's "the password this client was built with is
/// no longer accepted" signal. A 403 is a plain server error.
pub fn is_unauthorized(err : Error) -> Bool {
  match err {
    Status(code=401, ..) => true
    _ => false
  }
}

///|
/// Whether `err` is any 404 response.
pub fn is_not_found(err : Error) -> Bool {
  match err {
    Status(code=404, ..) => true
    _ => false
  }
}

///|
/// Whether `err` means no HTTP response arrived. The keep-alive client can
/// recover from these by itself.
pub fn is_unreachable(err : Error) -> Bool {
  match err {
    Unreachable(_) => true
    _ => false
  }
}

///|
/// Whether `err` is OpenCode's tagged 404 for a missing session.
pub fn is_session_not_found(err : Error) -> Bool {
  is_tagged_404(err, "SessionNotFoundError")
}

///|
/// Whether `err` is OpenCode's tagged 404 for a missing or not-yet-delivered
/// message.
pub fn is_message_not_found(err : Error) -> Bool {
  is_tagged_404(err, "MessageNotFoundError")
}

///|
/// Whether `err` is OpenCode's tagged 404 for a directory it does not know.
pub fn is_location_not_found(err : Error) -> Bool {
  is_tagged_404(err, "LocationNotFoundError")
}

///|
fn is_tagged_404(err : Error, tag : String) -> Bool {
  match err {
    Status(code=404, tag=found, ..) => found == tag
    _ => false
  }
}

///|
/// The directory a `POST /api/session` response reported when it did not match
/// the requested one, or `None` for any other error. OpenCode returns an
/// existing session with a caller-chosen ID unchanged, so a reused ID from
/// another directory fails this way rather than by status.
pub fn session_directory_mismatch(err : Error) -> String? {
  match err {
    DirectoryMismatch(got~, ..) => Some(got)
    _ => None
  }
}

///|
/// The human text for any error raised on the OpenCode path: an
/// `OpenCodeError` renders its own message, an `AppError` (from a store call
/// that shares the async scope) its message, anything else a generic text.
pub fn error_message(err : Error) -> String {
  match err {
    Status(verb~, path~, code~, tag~, detail~) =>
      render_status(verb, path, code, tag, detail)
    Unreachable(verb~, path~, detail~) =>
      "opencode: " + verb + " " + path + ": " + detail
    ServiceStopped => "opencode: the managed service is not running"
    DirectoryMismatch(got~, want~) =>
      "opencode: POST /api/session: session is in " +
      quote(got) +
      ", want " +
      quote(want)
    Failure(message) => message
    @protocol.NotFound(message)
    | @protocol.Invalid(message)
    | @protocol.Conflict(message)
    | @protocol.Internal(message) => message
    // A transport or platform error keeps its own text, which is more useful
    // than a generic phrase when it reaches an attempt's detail.
    other => other.to_string()
  }
}

///|
/// Render `err` for service status and startup logs. Known failures get an
/// actionable message instead of a raw protocol error.
pub fn describe(err : Error) -> String {
  match err {
    ServiceStopped => "OpenCode is not running: start it with \"opencode service start\""
    Unreachable(_) => "OpenCode is not reachable: the service may not be running"
    Status(code=401, ..) =>
      "cannot authenticate to OpenCode: check OPENCODE_PASSWORD or the managed service password"
    _ => error_message(err)
  }
}
