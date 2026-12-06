///|
/// The human task page for `gilir show`, following main's `show.go`.
///
/// The renderer reads the `task.show` payload leniently: a payload without a
/// usable task falls back to the generic dump, as main does for an unexpected
/// shape. Everything else is laid out in main's sections: header, title, body,
/// status detail, blockers, worktree, current attempt, sessions, and the
/// filtered activity feed.

///|
/// Render a `task.show` result as main's task page.
pub fn render_task_detail(value : @json.Json) -> String {
  let detail = match value {
    @json.Json::Object(fields) => fields
    _ => return human_text(value)
  }
  let task = match detail.get("task") {
    Some(@json.Json::Object(fields)) => fields
    _ => return human_text(value)
  }
  let id = string_field(task, "id")
  if id.length() == 0 {
    return human_text(value)
  }
  let body = StringBuilder()
  let header = [
    id,
    status_label(string_field(task, "status")),
    issue_label(string_field(task, "priority")) + " priority",
  ]
  body.write_string(text_block(header.join(" · ")))
  body.write_string(text_block(string_field(task, "title")))
  let task_body = string_field(task, "body")
  if task_body.length() > 0 {
    body.write_string("\n")
    body.write_string(text_block(task_body))
  }
  let status_detail = string_field(task, "status_detail")
  if status_detail.length() > 0 {
    body.write_string("\n" + status_detail_heading(string_field(task, "status")) + "\n")
    body.write_string(text_block(indent_text(status_detail)))
  }
  let blockers = string_array(detail.get("blockers"))
  if blockers.length() > 0 {
    body.write_string("\nBlockers\n  " + blockers.join(", ") + "\n")
  }
  let sessions = object_array(detail.get("sessions"))
  let worktree = string_field(task, "worktree")
  if worktree.length() > 0 && !sessions_have_worktree(sessions, worktree) {
    body.write_string("\nWorktree\n  " + worktree + "\n")
  }
  match detail.get("attempt") {
    Some(@json.Json::Object(attempt)) => {
      body.write_string(
        "\nCurrent attempt\n  " +
        issue_time(number_field(attempt, "created_at")) +
        string_field(attempt, "id") +
        "\n",
      )
    }
    _ => ()
  }
  if sessions.length() > 0 {
    body.write_string("\nSessions\n")
    for session in sessions {
      body.write_string(
        "  " +
        issue_time(number_field(session, "created_at")) +
        session_state(string_field(session, "state")) +
        " · " +
        string_field(session, "id") +
        "\n",
      )
      let session_worktree = string_field(session, "worktree")
      if session_worktree.length() > 0 {
        body.write_string("    Worktree: " + session_worktree + "\n")
      }
      let url = string_field(session, "url")
      if url.length() > 0 {
        body.write_string("    " + url + "\n")
      }
    }
  }
  write_issue_activity(body, object_array(detail.get("activity")))
  body.to_string()
}

///|
/// True when a session already shows this worktree, so the separate section
/// would only repeat it.
fn sessions_have_worktree(
  sessions : Array[Map[String, @json.Json]],
  worktree : String,
) -> Bool {
  for session in sessions {
    if string_field(session, "worktree") == worktree {
      return true
    }
  }
  false
}

///|
/// The parent state names.
fn parent_label(status : String) -> String? {
  match status {
    "backlog" => Some("Backlog")
    "todo" | "todo.queued" | "todo.changes_requested" | "todo.unblocked" =>
      Some("Todo")
    "in-progress"
    | "in-progress.starting"
    | "in-progress.running"
    | "in-progress.settling" => Some("In progress")
    "waiting" | "waiting.input" | "waiting.idle" => Some("Waiting")
    "blocked"
    | "blocked.manual"
    | "blocked.timeout"
    | "blocked.timeout_input"
    | "blocked.timeout_idle" => Some("Blocked")
    "failed" => Some("Failed")
    "in-review" => Some("In review")
    "done" => Some("Done")
    _ => None
  }
}

///|
/// The informative substate inside a parent, when it tells the reader
/// something. The default leaves (`todo.queued`, `blocked.manual`) are implied
/// by the parent.
fn substate_label(status : String) -> String? {
  match status {
    "todo.changes_requested" => Some("changes requested")
    "todo.unblocked" => Some("unblocked")
    "in-progress.starting" => Some("starting")
    "in-progress.running" => Some("running")
    "in-progress.settling" => Some("settling")
    "waiting.input" => Some("needs input")
    "waiting.idle" => Some("idle")
    "blocked.timeout_input" => Some("timed out · input")
    "blocked.timeout_idle" => Some("timed out · idle")
    _ => None
  }
}

///|
/// A leaf state as its parent plus an informative substate, such as
/// "Blocked (timed out · input)" or "Todo (changes requested)".
pub fn status_label(status : String) -> String {
  let parent = match parent_label(status) {
    Some(label) => label
    None => return issue_label(status)
  }
  match substate_label(status) {
    Some(sub) => parent + " (" + sub + ")"
    None => parent
  }
}

///|
/// The heading above `status_detail`, chosen by the parent state.
pub fn status_detail_heading(status : String) -> String {
  if status.has_prefix("waiting") {
    "Waiting for"
  } else if status.has_prefix("blocked") {
    "Blocked because"
  } else if status == "failed" {
    "Failure"
  } else {
    "Status detail"
  }
}

///|
/// Indent every non-empty line by two spaces; blank lines stay blank.
pub fn indent_text(text : String) -> String {
  let trimmed = trim_right_newlines(text)
  let lines : Array[String] = []
  for line in trimmed.split("\n") {
    let owned = line.to_owned()
    if owned.length() == 0 {
      lines.push(owned)
    } else {
      lines.push("  " + owned)
    }
  }
  lines.join("\n")
}

///|
fn trim_right_newlines(text : String) -> String {
  let mut end = text.length()
  while end > 0 && text.code_units()[end - 1] == '\n' {
    end = end - 1
  }
  text[:end].to_owned()
}

///|
/// Humanise a machine label: `in-progress` becomes `In progress`, and `_`/`.`
/// separate words. The first character is upper-cased when it is ASCII; every
/// label this renders comes from the ASCII status vocabulary, so main's
/// Unicode-aware `unicode.ToUpper` never differs here.
pub fn issue_label(value : String) -> String {
  let out = StringBuilder()
  // Characters, not code units: server-provided labels can carry any Unicode,
  // and a surrogate's second unit has no character of its own.
  for ch in value {
    if ch == '-' || ch == '_' || ch == '.' {
      out.write_char(' ')
    } else {
      out.write_char(ch)
    }
  }
  let replaced = out.to_string()
  let mut first = true
  let capitalised = StringBuilder()
  for ch in replaced {
    if first {
      capitalised.write_char(ch.to_ascii_uppercase())
      first = false
    } else {
      capitalised.write_char(ch)
    }
  }
  capitalised.to_string()
}

///|
/// Main's `issueTime`: `02 Jan 2006 15:04 UTC · `, or empty for a zero time.
/// `format_time` gives `YYYY-MM-DDTHH:MM…Z`; the day, month name and year are
/// rearranged so the page reads like main's.
pub fn issue_time(ms : Int64) -> String {
  if ms == 0L {
    return ""
  }
  let formatted = @domain.format_time(ms)
  let (date, rest) = match formatted.split_once("T") {
    Some((date, rest)) => (date.to_owned(), rest.to_owned())
    None => return ""
  }
  let parts = date.split("-").to_array()
  if parts.length() != 3 {
    return ""
  }
  let year = parts[0].to_owned()
  let month = @string.parse_int(parts[1]) catch { _ => return "" }
  let day = @string.parse_int(parts[2]) catch { _ => return "" }
  let month_name = month_name(month)
  if month_name.length() == 0 || rest.length() < 5 {
    return ""
  }
  pad_two(day) + " " + month_name + " " + year + " " + rest[:5].to_owned() + " UTC · "
}

///|
/// The three-letter month names `02 Jan 2006` uses.
fn month_name(month : Int) -> String {
  match month {
    1 => "Jan"
    2 => "Feb"
    3 => "Mar"
    4 => "Apr"
    5 => "May"
    6 => "Jun"
    7 => "Jul"
    8 => "Aug"
    9 => "Sep"
    10 => "Oct"
    11 => "Nov"
    12 => "Dec"
    _ => ""
  }
}

///|
fn pad_two(value : Int) -> String {
  if value < 10 {
    "0" + value.to_string()
  } else {
    value.to_string()
  }
}

///|
/// A session state as a human label: `success` succeeds and `failure` fails;
/// everything else is humanised.
pub fn session_state(state : String) -> String {
  match state {
    "success" => "Succeeded"
    "failure" => "Failed"
    _ => issue_label(state)
  }
}

///|
/// The activity feed: a heading before the first event that is not skipped,
/// then one line per event, with a message body framed by blank lines.
fn write_issue_activity(
  out : StringBuilder,
  events : Array[Map[String, @json.Json]],
) -> Unit {
  let mut heading = "\nActivity"
  for event in events {
    let (label, body) = issue_activity(event)
    if label.length() == 0 {
      continue
    }
    if heading.length() > 0 {
      out.write_string(heading + "\n")
      heading = ""
    }
    out.write_string(
      "  " +
      issue_time(number_field(event, "timestamp")) +
      label +
      " · " +
      string_field(event, "actor") +
      "\n",
    )
    if body.length() > 0 {
      out.write_string("\n")
      out.write_string(text_block(body))
      out.write_string("\n")
    }
  }
}

///|
/// One activity event as a label and an optional body. Events whose content
/// already has a section of its own are skipped.
fn issue_activity(event : Map[String, @json.Json]) -> (String, String) {
  let kind = string_field(event, "type")
  let data = match event.get("data") {
    Some(@json.Json::Object(fields)) => fields
    _ => Map([])
  }
  match kind {
    "task.claimed" | "task.worktree_recorded" | "session.linked" =>
      // The dispatch attempt and sessions have their own sections.
      ("", "")
    "task.created" => ("Created task", "")
    "task.updated" => ("Updated task", "")
    "task.status_changed" =>
      status_change(
        string_field(data, "old"),
        string_field(data, "new"),
        string_field(data, "reason"),
        string_field(data, "detail"),
      )
    "task.commented" =>
      ("Comment #" + comment_id(event, data), comment_message(data))
    "task.comment_edited" =>
      ("Edited comment #" + comment_id(event, data), comment_message(data))
    "task.comment_removed" => ("Removed comment #" + comment_id(event, data), "")
    "dependency.added" => ("Added blocker " + dependency_id(data), "")
    "dependency.removed" => ("Removed blocker " + dependency_id(data), "")
    "session.outcome" =>
      ("Session: " + session_state(string_field(data, "outcome")), string_field(data, "detail"))
    _ => (issue_label(kind), "")
  }
}

///|
/// The comment id an activity event refers to. The port wraps a comment in a
/// nested `comment` object; main stores it in `comment_id`. Prefer the nested
/// id so an edit or removal names the comment a caller can pass back, and fall
/// back to the event id for a plain comment.
fn comment_id(
  event : Map[String, @json.Json],
  data : Map[String, @json.Json],
) -> String {
  match data.get("comment") {
    Some(@json.Json::Object(comment)) => {
      let id = int_text(comment.get("id"))
      if id.length() > 0 {
        return id
      }
    }
    _ => ()
  }
  let explicit = int_text(data.get("comment_id"))
  if explicit.length() > 0 {
    return explicit
  }
  int_text(event.get("id"))
}

///|
/// A comment's message. The port nests it under `comment`; main keeps it in
/// `data.message`.
fn comment_message(data : Map[String, @json.Json]) -> String {
  match data.get("comment") {
    Some(@json.Json::Object(comment)) => {
      let message = string_field(comment, "message")
      if message.length() > 0 {
        return message
      }
    }
    _ => ()
  }
  string_field(data, "message")
}

///|
/// The blocker a dependency event names.
fn dependency_id(data : Map[String, @json.Json]) -> String {
  let both = string_field(data, "depends_on_id")
  if both.length() > 0 {
    return both
  }
  string_field(data, "depends_on")
}

///|
/// Render a task.status_changed event. The scheduler's own bookkeeping inside
/// in-progress (prompt accepted, the settle debounce) is left out: the task is
/// simply in progress throughout.
fn status_change(
  old : String,
  next : String,
  reason : String,
  detail : String,
) -> (String, String) {
  if is_in_progress(old) && is_in_progress(next) {
    return ("", "")
  }
  let status = status_label(next)
  match reason {
    "blocked" => ("Blocked", "")
    "unblocked" => ("Unblocked; moved to " + status, "")
    "auto_unblocked" | "session_resumed" =>
      ("OpenCode session resumed; moved to " + status, "")
    "wait_timeout" => ("Timed out waiting; moved to " + status, detail)
    "pending_input" | "settle_elapsed" => ("Moved to " + status, detail)
    "session_failed" => ("Session failed; moved to " + status, detail)
    "changes_requested" => ("Changes requested; moved to " + status, "")
    "review_approved" => ("Approved; moved to " + status, "")
    "reserve" => ("Dispatched; moved to " + status, "")
    _ => ("Moved to " + status, "")
  }
}

///|
fn is_in_progress(status : String) -> Bool {
  status == "in-progress" || status.has_prefix("in-progress.")
}

///|
/// Read a string field, treating anything else as absent.
fn string_field(fields : Map[String, @json.Json], key : String) -> String {
  match fields.get(key) {
    Some(@json.Json::String(value)) => value
    _ => ""
  }
}

///|
/// Read a numeric field as epoch milliseconds.
fn number_field(fields : Map[String, @json.Json], key : String) -> Int64 {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => value.to_int64()
    _ => 0L
  }
}

///|
/// Render a numeric value: an exact `repr` when the server sent one, otherwise
/// the number's own text. Used for ids stored as numbers.
fn int_text(value : @json.Json?) -> String {
  match value {
    Some(@json.Json::Number(number, repr~)) =>
      match repr {
        Some(text) => text
        None => @json.Json::number(number).stringify()
      }
    Some(@json.Json::String(text)) => text
    _ => ""
  }
}

///|
/// Read a JSON array of strings.
fn string_array(value : @json.Json?) -> Array[String] {
  let items : Array[String] = []
  match value {
    Some(@json.Json::Array(values)) =>
      for item in values {
        match item {
          @json.Json::String(text) => items.push(text)
          _ => ()
        }
      }
    _ => ()
  }
  items
}

///|
/// Read a JSON array of objects.
fn object_array(value : @json.Json?) -> Array[Map[String, @json.Json]] {
  let items : Array[Map[String, @json.Json]] = []
  match value {
    Some(@json.Json::Array(values)) =>
      for item in values {
        match item {
          @json.Json::Object(fields) => items.push(fields)
          _ => ()
        }
      }
    _ => ()
  }
  items
}
