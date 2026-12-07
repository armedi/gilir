///|
/// Domain identifiers and value objects shared by the server, CLI and web
/// client. Everything here is pure: no I/O, no platform dependencies.
#derive(Eq, @debug.Debug)
pub(all) struct TaskId {
  value : Int32
}

///|
pub fn TaskId::new(value : Int32) -> TaskId? {
  if value > 0 {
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
/// zero, negative and non-numeric suffixes.
pub fn TaskId::parse(text : String) -> TaskId? {
  guard parse_task_seq(text) is Some(value) && value <= 2147483647L else {
    return None
  }
  TaskId::new(value.to_int())
}

///|
pub fn TaskId::compare(self : TaskId, other : TaskId) -> Int32 {
  self.value - other.value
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
pub(all) struct Session {
  id : String
  url : String
  state : String
  attempt_id : String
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
  /// Why the comment was written: `comment`, `review_comment`, `unblock` or
  /// `wait_timeout`. The dispatch prompt reads it to recognise the review or
  /// unblock note attached to its run; the wire JSON does not carry it.
  purpose : String
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum AttemptState {
  Reserved
  Success
  Failure
  Abandoned
}

///|
pub fn AttemptState::to_string(self : AttemptState) -> String {
  match self {
    Reserved => "reserved"
    Success => "success"
    Failure => "failure"
    Abandoned => "abandoned"
  }
}

///|
#derive(Eq, @debug.Debug)
pub(all) enum AttemptOutcome {
  Success
  Failure
  Abandoned
}

///|
pub fn AttemptOutcome::to_string(self : AttemptOutcome) -> String {
  match self {
    Success => "success"
    Failure => "failure"
    Abandoned => "abandoned"
  }
}

///|
pub(all) struct DispatchAttempt {
  id : String
  task_id : TaskId
  repo_path : String
  worktree : String?
  server_url : String
  server_pid : Int64
  state : AttemptState
  outcome : String?
  detail : String
  session_id : String?
  created_at : Int64
  finished_at : Int64?
  prompt_claimed : Bool
  task_status : TaskStatus
  task_status_detail : String
  task_status_since : Int64
}

///|
/// The OpenCode session id an attempt always uses. It is derived from the
/// attempt id so a retry reuses the session it already created instead of
/// duplicating it, and so a session that started before its link was persisted
/// can still be found on the server.
pub fn attempt_session_id(attempt_id : String) -> String {
  "ses_gilir_" + attempt_id
}

///|
/// The deterministic id of an attempt's first prompt. Resending it is safe: the
/// server answers with the message it already accepted.
pub fn attempt_message_id(attempt_id : String) -> String {
  "msg_gilir_" + attempt_id
}

///|
pub(all) struct QueueSettings {
  paused : Bool
  max_concurrency : Int32
  updated_at : Int64
}

///|
pub(all) struct TaskDetail {
  task : Task
  blockers : Array[TaskId]
  sessions : Array[Session]
  attempt : DispatchAttempt?
  activity : Array[Activity]
  comments : Array[Comment]
}

///|
pub(all) struct TaskFilter {
  project_id : Int64?
  repo_id : Int64?
  status : StatusFilter?
  priority : Priority?
}

///|
/// OpenCode connection state observed by the watcher.
#derive(Eq, @debug.Debug)
pub(all) enum ObservationHealth {
  Available
  Unavailable(message~ : String)
}

///|
pub(all) struct OpenCodeObservation {
  health : ObservationHealth
  /// Per open attempt: the attempt ID and the tree activity observed.
  attempts : Array[AttemptObservation]
  /// The OpenCode server process observed this tick, when known. A reservation
  /// bound to a different pid must not be resumed against this server.
  server_pid : Int64?
}

///|
/// What the watcher learned about an attempt's link and its bootstrap prompt.
/// This is the port's encoding of main's `delivered`/`deliveredAt`/`resumed`/
/// missing-session signals; keeping it as one value makes the states mutually
/// exclusive instead of a set of loosely-related booleans.
#derive(Eq, @debug.Debug)
pub(all) enum SessionLink {
  /// No session is linked yet: bootstrap runs create, link, prompt, so the
  /// attempt is unprompted.
  Unlinked
  /// The linked session (or its inbox/message lookup) is OpenCode's tagged
  /// 404: the session no longer exists.
  Vanished
  /// The session exists but has neither queued nor delivered our bootstrap
  /// prompt: it never received the task.
  Undelivered
  /// `msg_gilir_<attempt>` is still in the session's inbox, so OpenCode has
  /// not delivered it yet. That is work the server will do.
  Queued
  /// The bootstrap prompt was delivered at `at` (OpenCode's creation time).
  Delivered(at~ : Int64)
  /// The attempt runs a session a person continued by hand rather than the
  /// deterministic bootstrap one; it has no bootstrap prompt to look for.
  Resumed
}

///|
/// The observation recorded for one open attempt this tick.
pub(all) struct AttemptObservation {
  attempt_id : String
  /// The attempt's link and bootstrap-prompt state.
  link : SessionLink
  /// A session of the attempt's tree runs (main's `len(work.active) > 0`).
  active : Bool
  /// Work that is not waiting on a person: a running shell in the worktree, an
  /// undelivered inbox item on the same server, or an active session that is
  /// not (and does not wait on a descendant that is) asking for input.
  busy : Bool
  /// The attempt's own session tree — the linked session, or the deterministic
  /// `ses_gilir_*` session when the link was not persisted before the session
  /// started — has running sessions. Only slot accounting reads this: an
  /// `in-progress.starting` attempt whose prompt is not confirmed still holds
  /// its slot while its tree runs.
  own_tree_active : Bool
  /// Main's detail text when a form or permission in the tree waits on a
  /// person, e.g. `Waiting on question: Which database?`.
  waiting_for : String?
  /// The task has waited for a person longer than WaitTimeout.
  wait_elapsed : Bool
  /// The task has settled for longer than SettleTimeout.
  settle_elapsed : Bool
  /// When OpenCode last saw the session go idle, if reported.
  idle_at : Int64?
  /// The session's terminal outcome (`succeeded`, `failed`, `interrupted`).
  outcome : String?
  /// The attempt's first prompt was sent but not confirmed, so it keeps its
  /// slot and is resent with the same message id on a later tick.
  prompt_uncertain : Bool
}

///|
/// The quiet observation of an attempt that has no session yet.
pub fn AttemptObservation::new(attempt_id : String) -> AttemptObservation {
  {
    attempt_id,
    link: Unlinked,
    active: false,
    busy: false,
    own_tree_active: false,
    waiting_for: None,
    wait_elapsed: false,
    settle_elapsed: false,
    idle_at: None,
    outcome: None,
    prompt_uncertain: false,
  }
}

///|
/// The attempt's session tree is doing work: a running session or a shell in
/// its worktree.
pub fn AttemptObservation::tree_active(self : AttemptObservation) -> Bool {
  self.active || self.busy
}

///|
/// A prompt was accepted for this attempt (queued, delivered, or resumed).
pub fn AttemptObservation::prompt_seen(self : AttemptObservation) -> Bool {
  match self.link {
    Queued | Delivered(_) | Resumed => true
    Unlinked | Vanished | Undelivered => false
  }
}

///|
/// The attempt still awaits its bootstrap prompt (never delivered or never
/// linked). Only such an attempt may be re-bootstrapped.
pub fn AttemptObservation::awaits_prompt(self : AttemptObservation) -> Bool {
  match self.link {
    Unlinked | Undelivered => true
    Vanished | Queued | Delivered(_) | Resumed => false
  }
}

///|
/// Whether OpenCode delivered the bootstrap prompt, and when. A resumed session
/// was prompted by the attempt that created it, so it counts as delivered at
/// `0`: any outcome it shows is newer than that.
pub fn AttemptObservation::delivered_at(self : AttemptObservation) -> Int64? {
  match self.link {
    Delivered(at~) => Some(at)
    Resumed => Some(0L)
    Unlinked | Vanished | Undelivered | Queued => None
  }
}

///|
/// Whether the observed run happened after our prompt was delivered. A run
/// whose `idle_at` predates delivery is a stale outcome from an earlier turn in
/// the same session and must not close a fresh attempt. A resumed session was
/// already prompted by the attempt that created it, so it always counts.
pub fn AttemptObservation::ran_after_prompt(
  self : AttemptObservation,
) -> Bool {
  match self.link {
    Resumed => true
    Delivered(at~) =>
      match self.idle_at {
        Some(idle) => idle >= at
        None => false
      }
    Unlinked | Vanished | Undelivered | Queued => true
  }
}


///|
pub(all) struct StoreSnapshot {
  tasks : Array[Task]
  attempts : Array[DispatchAttempt]
  dependencies : Array[Dependency]
  queue : QueueSettings
  in_review_blockers : Array[(TaskId, TaskId)]
}

///|
#derive(Eq, @debug.Debug)
pub(all) struct Dependency {
  task_id : TaskId
  depends_on : TaskId
}

///|
pub(all) enum DispatchDecision {
  Dispatch(attempt_id~ : String)
  WaitFor(attempt_id~ : String, trigger~ : Trigger)
  FailAttempt(attempt_id~ : String, detail~ : String)
  /// Close an attempt whose task left scheduler ownership and whose session
  /// tree has stopped. It fires no trigger: the task already moved. `expected`
  /// is the single status observed this tick, so a task that moved again
  /// between the observation and the write keeps its attempt open.
  CloseDeparted(
    attempt_id~ : String,
    outcome~ : AttemptOutcome,
    detail~ : String,
    expected~ : TaskStatus,
  )
  /// Settle an attempt whose prompt was never sent against a previous server
  /// process: abandon it if its task moved away, otherwise fail it so the user
  /// can retry from todo.
  SettleUnprompted(attempt_id~ : String, detail~ : String)
  Idle
}

///|
pub(all) enum WatcherFailure {
  QueueDrained
  ObservationUnavailable(reason~ : String)
}

///|
pub(all) struct WatcherPlan {
  fail : WatcherFailure?
  decisions : Array[DispatchDecision]
  reserve_task : TaskId?
  occupied : Int32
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
#derive(Eq, @debug.Debug)
pub(all) struct SemVer {
  major : Int32
  minor : Int32
  patch : Int32
  prerelease : String
}

///|
pub fn SemVer::to_string(self : SemVer) -> String {
  let base = "\{self.major}.\{self.minor}.\{self.patch}"
  if self.prerelease.length() > 0 {
    base + "-" + self.prerelease
  } else {
    base
  }
}

///|
pub fn SemVer::parse(text : String) -> SemVer? {
  let trimmed = text.trim().to_owned()
  let without_v = if trimmed.has_prefix("v") {
    trimmed[1:].to_owned()
  } else {
    trimmed
  }
  let mut core = without_v
  let mut prerelease = ""
  match find_char(without_v, '-') {
    Some(index) => {
      core = without_v[:index].to_owned()
      prerelease = without_v[index + 1:].to_owned()
    }
    None => ()
  }
  let parts = core.split(".").to_array()
  guard parts.length() == 3 else { return None }
  let major = @string.parse_int(parts[0]) catch { _ => return None }
  let minor = @string.parse_int(parts[1]) catch { _ => return None }
  let patch = @string.parse_int(parts[2]) catch { _ => return None }
  guard major >= 0 && minor >= 0 && patch >= 0 else { return None }
  Some({ major, minor, patch, prerelease, })
}

///|
/// Compare semantic versions. A prerelease sorts before the same release.
pub fn SemVer::compare(self : SemVer, other : SemVer) -> Int32 {
  if self.major != other.major {
    return self.major - other.major
  }
  if self.minor != other.minor {
    return self.minor - other.minor
  }
  if self.patch != other.patch {
    return self.patch - other.patch
  }
  match (self.prerelease.length(), other.prerelease.length()) {
    (0, 0) => 0
    (0, _) => 1
    (_, 0) => -1
    _ => {
      let left = self.prerelease.split(".").to_array()
      let right = other.prerelease.split(".").to_array()
      let mut i = 0
      while i < left.length() && i < right.length() {
        let l = left[i]
        let r = right[i]
        if l != r {
          let ln = @string.parse_int(l) catch { _ => -1 }
          let rn = @string.parse_int(r) catch { _ => -1 }
          if ln >= 0 && rn >= 0 {
            return ln - rn
          }
          return if l < r { -1 } else { 1 }
        }
        i = i + 1
      }
      left.length() - right.length()
    }
  }
}

///|
pub fn SemVer::is_newer(self : SemVer, than : SemVer) -> Bool {
  self.compare(than) > 0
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
  for i = 0; i < port.length(); i = i + 1 {
    match port.get_char(i) {
      Some(ch) =>
        if ch < '0' || ch > '9' {
          return false
        } else {
          value = value * 10 + (ch.to_int() - '0'.to_int())
        }
      None => return false
    }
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
  for i = 0; i < text.length(); i = i + 1 {
    match text.get_char(i) {
      Some(ch) =>
        if ch >= 'A' && ch <= 'Z' {
          buffer.write_char((ch.to_int() + 32).unsafe_to_char())
        } else {
          buffer.write_char(ch)
        }
      // A surrogate half is not an ASCII letter; copy it unchanged.
      None => buffer.write_char('\u{FFFD}')
    }
  }
  buffer.to_string()
}

///|
fn find_char(text : String, needle : Char) -> Int32? {
  for i = 0; i < text.length(); i = i + 1 {
    if text.get_char(i) is Some(ch) && ch == needle {
      return Some(i)
    }
  }
  None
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
/// value fits a signed 64-bit integer. Unlike `TaskId::parse` this does not
/// bound the value to the port's `Int32` id space, so page-path validation can
/// accept the same ids main does.
pub fn parse_task_seq(text : String) -> Int64? {
  let trimmed = trim_unicode_space(text)
  let prefix_len = 6 // "gilir-"
  guard trimmed.length() > prefix_len else { return None }
  guard ascii_lower(trimmed[:prefix_len].to_owned()) == "gilir-" else {
    return None
  }
  let digits = trimmed[prefix_len:]
  guard digits.length() <= 19 else { return None }
  guard digits.get_char(0) is Some(ch) && ch != '0' else { return None }
  for i = 0; i < digits.length(); i = i + 1 {
    let ch = digits.get_char(i)
    guard ch is Some(ch) && ch >= '0' && ch <= '9' else { return None }
  }
  let value = @string.parse_int64(digits) catch { _ => return None }
  if value <= 0L {
    None
  } else {
    Some(value)
  }
}
