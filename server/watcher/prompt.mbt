///|
/// The first prompt Gilir sends a dispatched session.
///
/// It mirrors main's `internal/watcher/prompt.go`: the task arrives as escaped
/// XML tags (so a task body can never break out of them), the review or unblock
/// note that triggered this run is attached when one exists, the agent is told
/// where its previous attempt's handoff is, and the footer names the exact
/// `gilir` commands, including the `agent:<session>` actor.

///|
/// Escape text so it cannot close a tag, while keeping Markdown intact: `&` and
/// `<` become entities and a CDATA terminator is defused. `>` is left alone,
/// exactly as main does. The replacements run in Go's order (`&`, `<`, `]]>`)
/// so the result is byte-identical, and they operate on the whole string rather
/// than one code unit at a time, so characters outside the Basic Multilingual
/// Plane (an emoji in a title, body or note) are preserved.
fn xml_escape(text : String) -> String {
  text
  .replace_all(old="&", new="&amp;")
  .replace_all(old="<", new="&lt;")
  .replace_all(old="]]>", new="]]&gt;")
}

///|
/// Remove one trailing newline, as main's `strings.TrimSuffix(body, "\n")`
/// does, so the body does not add a blank line before `</body>`.
fn trim_trailing_newline(text : String) -> String {
  if text.has_suffix("\n") {
    text[:text.length() - 1].to_owned()
  } else {
    text
  }
}

///|
/// A note attached to a dispatch prompt: the review that sent the task back or
/// the message attached to its unblock.
pub(all) struct PromptNote {
  tag : String
  message : String
  comment_id : Int64
}

///|
/// The note for the run-up to this claim, if any.
///
/// A review request or an unblock writes its comment together with the status
/// change, both inside one transaction. Only a comment adjacent to that status
/// change counts, and only while the status change is itself the one directly
/// before this attempt's claim. Comments are matched against the live comment
/// list so an edit or removal is honoured.
///
/// Main writes the comment immediately *before* the status change; the port
/// currently writes the unblock note immediately *after* it. Both orders are
/// accepted for an unblock, and the note's purpose is read from the live
/// comment (the port keeps it in the `purpose` column; main keeps it in the
/// event data), so the rule survives either writer.
pub fn dispatch_note(
  activity : Array[@domain.Activity],
  comments : Array[@domain.Comment],
  attempt_id : String,
) -> PromptNote? {
  let claim = first_claim(activity, attempt_id)
  let start = match claim {
    Some(index) => index
    None => return None
  }
  let mut i = start - 1
  while i > 0 {
    let event = activity[i]
    if event.kind == "task.claimed" {
      return None
    }
    let unblocked = event.kind == "task.status_changed" &&
      json_string(event.data, "new") == Some("todo.unblocked")
    let changes = event.kind == "task.status_changed" &&
      json_string(event.data, "new") == Some("todo.changes_requested")
    if unblocked || changes {
      let tag = if unblocked { "unblock_note" } else { "changes_requested" }
      // The comment main writes sits just before the status change. For an
      // unblock the port writes it just after, so consider both neighbours.
      let candidates : Array[@domain.Activity] = [activity[i - 1]]
      if unblocked && i + 1 < activity.length() {
        candidates.push(activity[i + 1])
      }
      for comment in candidates {
        if comment.kind != "task.commented" ||
          comment.actor != event.actor ||
          comment.timestamp != event.timestamp ||
          !activity_adjacent(comment.id, event.id) {
          continue
        }
        let comment_id = match comment.data {
          @json.Json::Object(fields) =>
            match fields.get("comment") {
              Some(payload) => json_int(payload, "id")
              None => None
            }
          _ => None
        }
        match comment_id {
          Some(comment_id) =>
            match live_note(comments, comment_id, unblocked) {
              Some(message) =>
                return Some({
                  tag: tag,
                  message: message,
                  comment_id: comment_id,
                })
              None => ()
            }
          None => ()
        }
      }
      return None
    }
    i = i - 1
  }
  None
}

///|
/// Whether two activity ids are directly adjacent in either order.
fn activity_adjacent(left : Int64, right : Int64) -> Bool {
  left + 1 == right || right + 1 == left
}

///|
/// The live message for a comment, if it still exists and (for an unblock note)
/// is the unblock comment. A removed comment has no live text, so no note.
fn live_note(
  comments : Array[@domain.Comment],
  comment_id : Int64,
  require_unblock : Bool,
) -> String? {
  for comment in comments {
    if comment.id == comment_id && comment.message.length() > 0 {
      if require_unblock && comment.purpose != "unblock" {
        return None
      }
      return Some(comment.message)
    }
  }
  None
}

///|
/// The activity index of this attempt's `task.claimed` event.
fn first_claim(
  activity : Array[@domain.Activity],
  attempt_id : String,
) -> Int? {
  for i = 0; i < activity.length(); i = i + 1 {
    let event = activity[i]
    if event.kind == "task.claimed" &&
      json_string(event.data, "attempt_id") == Some(attempt_id) {
      return Some(i)
    }
  }
  None
}

///|
/// Whether a session of an earlier attempt left work in the worktree. A session
/// abandoned before its prompt did not, so it is not a handoff.
fn abandoned_after_work(
  activity : Array[@domain.Activity],
  attempt_id : String,
) -> Bool {
  for event in activity {
    if event.kind == "session.outcome" &&
      json_string(event.data, "attempt_id") == Some(attempt_id) &&
      json_string(event.data, "detail") == Some("unblocked for a fresh attempt") {
      return true
    }
  }
  false
}

///|
/// Whether a person wrote an ordinary comment the agent should read before
/// editing: not the scheduler, an agent or a hook, and not the note already
/// attached to this prompt.
fn has_human_comment(
  comments : Array[@domain.Comment],
  note : PromptNote?,
) -> Bool {
  for comment in comments {
    let actor = comment.actor
    if actor == "system" ||
      actor.has_prefix("agent:") ||
      actor.has_prefix("hook:") {
      continue
    }
    match note {
      Some(note) =>
        if note.comment_id == comment.id {
          continue
        }
      None => ()
    }
    return true
  }
  false
}

///|
/// Whether an earlier attempt's session left work to continue from.
fn has_prior_work(
  sessions : Array[@domain.Session],
  activity : Array[@domain.Activity],
  attempt_id : String,
) -> Bool {
  for session in sessions {
    if session.attempt_id == attempt_id {
      continue
    }
    if session.state != "abandoned" ||
      abandoned_after_work(activity, session.attempt_id) {
      return true
    }
  }
  false
}

///|
/// The prompt text for an attempt, given the task as the store sees it.
pub fn dispatch_prompt(
  detail : @domain.TaskDetail,
  attempt_id : String,
) -> String {
  let task = detail.task
  let task_id = task.id.to_string()
  let out = StringBuilder()
  out.write_string("Work on ")
  out.write_string(task_id)
  out.write_string(". Run `gilir skill` before starting.\n\n<task id=\"")
  out.write_string(task_id)
  out.write_string("\">\n<title>")
  out.write_string(xml_escape(task.title))
  out.write_string("</title>\n<body>\n")
  out.write_string(xml_escape(trim_trailing_newline(task.body)))
  out.write_string("\n</body>\n</task>")
  let note = dispatch_note(detail.activity, detail.comments, attempt_id)
  match note {
    Some(note) => {
      out.write_string("\n\n<")
      out.write_string(note.tag)
      out.write_string(">\n")
      out.write_string(xml_escape(note.message))
      out.write_string("\n</")
      out.write_string(note.tag)
      out.write_string(">")
    }
    None => ()
  }
  if has_prior_work(detail.sessions, detail.activity, attempt_id) {
    out.write_string(
      "\n\nContinue from the existing work in this worktree. Before editing, read `sessions` and `activity` in `gilir show " +
      task_id +
      "` for the previous attempt’s handoff.",
    )
  } else if has_human_comment(detail.comments, note) {
    out.write_string(
      "\n\nRead the task comments in `gilir show " +
      task_id +
      "` before editing.",
    )
  }
  let actor = "agent:" + @domain.attempt_session_id(attempt_id)
  out.write_string(
    "\n\nWhen the work is ready for review, you must run `gilir update " +
    task_id +
    " --status in-review --actor \"" +
    actor +
    "\"`; Gilir does not move the task for you. If you cannot continue without a person, run `gilir block " +
    task_id +
    " --message \"<why>\" --actor \"" +
    actor +
    "\"` instead.",
  )
  out.to_string()
}

///|
/// Read a string field from an event payload.
fn json_string(value : @json.Json, name : String) -> String? {
  match value {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::String(text)) => Some(text)
        _ => None
      }
    _ => None
  }
}

///|
/// Read an integer field from an event payload.
fn json_int(value : @json.Json, name : String) -> Int64? {
  match value {
    @json.Json::Object(fields) =>
      match fields.get(name) {
        Some(@json.Json::Number(number, ..)) => Some(number.to_int64())
        _ => None
      }
    _ => None
  }
}
