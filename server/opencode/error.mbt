///|
/// Errors raised by OpenCode write requests.
///
/// Read paths keep raising `@protocol.AppError`, whose `NotFound` variant is
/// what the observation code already distinguishes. A write, though, must tell
/// a definitive refusal (a 4xx the server will never accept) apart from a
/// transient one (a 5xx, a timeout, a lost response) so the watcher can retry
/// the same message id instead of failing the task. `Status` carries the code
/// for exactly that decision; `Failure` is a local validation or transport
/// failure that is never definitive.
pub(all) suberror OpenCodeError {
  Status(
    verb~ : String,
    path~ : String,
    code~ : Int32,
    tag~ : String,
    detail~ : String,
  )
  /// A session id Gilir chose already exists in OpenCode in a different
  /// directory. OpenCode returns the existing session unchanged, so this is the
  /// only signal that the attempt cannot use it.
  DirectoryMismatch(got~ : String, want~ : String)
  Failure(message~ : String)
}

///|
/// The directory a `POST /api/session` response reported when it did not match
/// the requested one, or `None` for any other error.
pub fn OpenCodeError::directory_mismatch(self : OpenCodeError) -> String? {
  match self {
    DirectoryMismatch(got~, ..) => Some(got)
    _ => None
  }
}

///|
/// The human-readable text for an OpenCode error. It matches the wording of the
/// `@protocol.AppError` the same request used to raise, so callers that only
/// publish the message do not change behaviour.
pub fn OpenCodeError::message(self : OpenCodeError) -> String {
  match self {
    Status(verb~, path~, code~, tag~, detail~) => {
      let prefix = "OpenCode " +
        verb +
        " " +
        path +
        ": HTTP " +
        code.to_string()
      let tagged = if tag.length() > 0 { prefix + " " + tag } else { prefix }
      if detail.length() > 0 {
        tagged + ": " + detail
      } else {
        tagged
      }
    }
    Failure(message~) => message
    DirectoryMismatch(got~, want~) =>
      "OpenCode session is in \"" + got + "\", want \"" + want + "\""
  }
}
