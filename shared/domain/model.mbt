///|
/// Domain identifiers and value objects shared by the server, CLI and web
/// client. Everything here is pure: no I/O, no platform dependencies.
#derive(Eq, @debug.Debug)
pub(all) struct TaskId {
  /// The positive decimal sequence number. Task IDs are 64-bit so an
  /// `AUTOINCREMENT` sequence can never exhaust the representable range.
  value : Int64
}

///|
pub fn TaskId::new(value : Int64) -> TaskId? {
  if value > 0L {
    Some({ value, })
  } else {
    None
  }
}

///|
pub fn TaskId::to_string(self : TaskId) -> String {
  "GILIR-" + self.value.to_string()
}

///|
/// Parse a task ID in any case, trimming surrounding whitespace and rejecting
/// zero, negative and non-numeric suffixes. The digits are bounded to 19, the
/// longest positive `Int64`, so an over-long value cannot overflow into a
/// different sequence number.
pub fn TaskId::parse(text : String) -> TaskId? {
  match parse_task_seq(text) {
    Some(value) => TaskId::new(value)
    None => None
  }
}

///|
pub fn TaskId::compare(self : TaskId, other : TaskId) -> Int32 {
  self.value.compare(other.value)
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum Priority {
  Low
  Medium
  High
  Urgent
}

///|
pub fn Priority::to_string(self : Priority) -> String {
  match self {
    Low => "low"
    Medium => "medium"
    High => "high"
    Urgent => "urgent"
  }
}

///|
pub fn Priority::rank(self : Priority) -> Int32 {
  match self {
    Urgent => 0
    High => 1
    Medium => 2
    Low => 3
  }
}

///|
pub fn Priority::parse(text : String) -> Priority? {
  match text {
    "low" => Some(Low)
    "medium" => Some(Medium)
    "high" => Some(High)
    "urgent" => Some(Urgent)
    _ => None
  }
}

///|
pub fn default_priority() -> Priority {
  Medium
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct Project {
  id : Int64
  name : String
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct Repo {
  id : Int64
  path : String
  project_ids : Array[Int64]
}

///|
pub(all) struct Task {
  id : TaskId
  project_id : Int64
  repo_id : Int64
  title : String
  body : String
  status : TaskStatus
  status_detail : String
  status_since : Int64
  priority : Priority
  worktree : String?
  created_at : Int64
  updated_at : Int64
}

///|
/// A run some harness reported for a task. Gilir records what the caller wrote
/// and never contacts it.
pub(all) struct Session {
  id : String
  url : String?
  worktree : String?
  created_at : Int64
}

///|
pub(all) struct Activity {
  id : Int64
  kind : String
  actor : String
  task_id : TaskId?
  project_id : Int64?
  timestamp : Int64
  data : @json.Json
}

///|
pub(all) struct Comment {
  id : Int64
  task_id : TaskId
  actor : String
  message : String
  created_at : Int64
  edited_at : Int64?
}

///|
pub(all) struct TaskDetail {
  task : Task
  /// The checkout the task's repository was registered with.
  repo_path : String
  blockers : Array[TaskId]
  sessions : Array[Session]
  activity : Array[Activity]
  comments : Array[Comment]
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct Dependency {
  task_id : TaskId
  depends_on : TaskId
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct HookCursor {
  last_id : Int64
}

///|
pub fn HookCursor::advance(self : HookCursor, delivered : Int64) -> HookCursor {
  if delivered > self.last_id {
    { last_id: delivered, }
  } else {
    self
  }
}

///|
pub fn HookCursor::can_deliver(self : HookCursor, event_id : Int64) -> Bool {
  event_id > self.last_id
}

///|
pub fn HookCursor::next_after(
  self : HookCursor,
  events : Array[Int64],
) -> Int64 {
  let mut cursor = self.last_id
  for event in events {
    if event > cursor {
      cursor = event
    }
  }
  cursor
}

///|
/// Browser request origin policy. Requests without an Origin header (CLI,
/// curl) are allowed; browser origins must be loopback hosts.
/// Origin policy for browser requests.
///
/// A missing Origin means a non-browser client (CLI, curl) and is allowed.
/// A present Origin must parse exactly into scheme, loopback host, and
/// optional numeric port: prefix matching would accept
/// `http://localhost.evil.example` or `http://127.0.0.1.attacker.test`.
pub fn origin_allowed(origin : String?) -> Bool {
  match origin {
    None => true
    Some(value) => {
      let text = ascii_lower(value.trim().to_owned())
      if text == "null" || text.length() == 0 {
        return false
      }
      let rest : String = if text.has_prefix("http://") {
        text[7:].to_owned()
      } else if text.has_prefix("https://") {
        text[8:].to_owned()
      } else {
        return false
      }
      // Browsers send a bare authority; anything else is not a browser origin.
      if rest.contains_char('/') ||
        rest.contains_char('?') ||
        rest.contains_char('#') {
        return false
      }
      authority_is_loopback(rest)
    }
  }
}

///|
fn authority_is_loopback(rest : String) -> Bool {
  if rest.has_prefix("[") {
    // IPv6 literal: only `[::1]` with an optional numeric port, and the port
    // must be introduced by a `:`.
    match rest.split_once("]") {
      None => false
      Some((bracketed, tail)) =>
        if bracketed[1:].to_owned() != "::1" {
          false
        } else if tail.length() == 0 {
          true
        } else if !tail.has_prefix(":") {
          false
        } else {
          port_is_numeric(tail[1:].to_owned())
        }
    }
  } else {
    match rest.split_once(":") {
      None => rest == "localhost" || rest == "127.0.0.1"
      Some((name, port)) => {
        let host = name.to_owned()
        (host == "localhost" || host == "127.0.0.1") && port_is_numeric(port)
      }
    }
  }
}

///|
fn port_is_numeric(port : StringView) -> Bool {
  if port.length() == 0 || port.length() > 5 {
    return false
  }
  let mut value = 0
  for ch in port {
    if ch < '0' || ch > '9' {
      return false
    }
    value = value * 10 + (ch.to_int() - '0'.to_int())
  }
  value >= 1 && value <= 65535
}

///|
/// Unix epoch milliseconds to a UTC RFC 3339 timestamp with milliseconds.
/// Pure civil-date arithmetic keeps the shared package platform-free.
pub fn format_time(ms : Int64) -> String {
  let seconds = if ms >= 0 { ms / 1000L } else { (ms - 999L) / 1000L }
  let millis = ms - seconds * 1000L
  let days = seconds / 86400L
  let day_seconds = seconds - days * 86400L
  let (year, month, day) = civil_from_days(days.to_int())
  let hour = (day_seconds / 3600L).to_int()
  let minute = (day_seconds % 3600L / 60L).to_int()
  let second = (day_seconds % 60L).to_int()
  let frac = if millis == 0L {
    "Z"
  } else {
    let padded = millis.to_string()
    let zeros = if padded.length() >= 3 { 0 } else { 3 - padded.length() }
    let mut frac = "."
    for i = 0; i < zeros; i = i + 1 {
      frac = frac + "0"
    }
    frac + padded + "Z"
  }
  pad(year, 4) +
  "-" +
  pad(month, 2) +
  "-" +
  pad(day, 2) +
  "T" +
  pad(hour, 2) +
  ":" +
  pad(minute, 2) +
  ":" +
  pad(second, 2) +
  frac
}

///|
fn pad(value : Int32, width : Int32) -> String {
  let text = value.to_string()
  let mut result = ""
  for i = text.length(); i < width; i = i + 1 {
    result = result + "0"
  }
  result + text
}

///|
/// Howard Hinnant's civil_from_days, valid for the years Gilir cares about.
fn civil_from_days(days_since_epoch : Int32) -> (Int32, Int32, Int32) {
  let z = days_since_epoch + 719468
  let era = if z >= 0 { z / 146097 } else { (z - 146096) / 146097 }
  let doe = z - era * 146097
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y = yoe + era * 400
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp = (5 * doy + 2) / 153
  let d = doy - (153 * mp + 2) / 5 + 1
  let m = if mp < 10 { mp + 3 } else { mp - 9 }
  let year = if m <= 2 { y + 1 } else { y }
  (year, m, d)
}

///|
/// Validate an audit actor: non-empty after trimming, bounded in length.
fn ascii_lower(text : String) -> String {
  let buffer = StringBuilder()
  // Iterate characters, not UTF-16 code units: a surrogate pair's second unit
  // has no character of its own, so indexing by `length()` would panic on any
  // non-BMP input such as an emoji in a task ID.
  for ch in text {
    if ch >= 'A' && ch <= 'Z' {
      buffer.write_char((ch.to_int() + 32).unsafe_to_char())
    } else {
      buffer.write_char(ch)
    }
  }
  buffer.to_string()
}

///|
/// Trim an actor and reject a blank one. Any non-blank actor is kept as-is:
/// main stores exactly what the caller sent (apart from surrounding space), so
/// a long `agent:<session>` name is never truncated or replaced.
pub fn normalize_actor(actor : String) -> String? {
  let trimmed = trim_unicode_space(actor)
  if trimmed.length() == 0 {
    None
  } else {
    Some(trimmed)
  }
}

///|
/// Parse the sequence number of a `<prefix><positive integer>` task id the way
/// main's `taskid.Parse` does: the prefix matches case-insensitively, the
/// digits are positive decimal without sign, spaces, or leading zeros, and the
/// value fits a signed 64-bit integer.
pub fn parse_task_seq(text : String) -> Int64? {
  let trimmed = trim_unicode_space(text)
  let lowered = ascii_lower(trimmed)
  guard lowered.has_prefix("gilir-") else { return None }
  let digits = lowered[6:]
  guard digits.length() > 0 && digits.length() <= 19 else { return None }
  for ch in digits {
    guard ch >= '0' && ch <= '9' else { return None }
  }
  if digits.length() > 1 && digits[0] == '0' {
    return None
  }
  let value = @string.parse_int64(digits) catch { _ => return None }
  if value <= 0L {
    None
  } else {
    Some(value)
  }
}
