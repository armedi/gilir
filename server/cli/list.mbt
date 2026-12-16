///|
/// The compact human view of `task.list`, matching the JSON envelope field by
/// field. Relative ages are computed here from the injected clock; the domain
/// only carries epoch milliseconds.
priv struct ListRow {
  id : String
  priority : String
  repo_tag : String
  status : String
  title : String
  detail : String
  waits : Array[String]
  age : String
}

///|
fn list_string_field(fields : Map[String, @json.Json], key : String) -> String {
  match fields.get(key) {
    Some(@json.Json::String(value)) => value
    _ => ""
  }
}

///|
fn list_number_field(fields : Map[String, @json.Json], key : String) -> Int64 {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => value.to_int64()
    _ => 0L
  }
}

///|
fn list_string_array(value : @json.Json?) -> Array[String] {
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
fn list_parent_status(status : String) -> String {
  match status.find(".") {
    Some(index) => status[:index].to_owned()
    None => status
  }
}

///|
/// Compact relative age: 0m for <=0 or under a minute, then minutes, hours,
/// days, and weeks from seven days onward.
fn list_age(now : Int64, timestamp : Int64) -> String {
  if timestamp <= 0L || now <= timestamp {
    return "0m"
  }
  let delta = now - timestamp
  if delta < 60_000L {
    return "0m"
  }
  let minutes = delta / 60_000L
  if minutes < 60L {
    return minutes.to_string() + "m"
  }
  let hours = delta / 3_600_000L
  if hours < 24L {
    return hours.to_string() + "h"
  }
  let days = delta / 86_400_000L
  if days < 7L {
    return days.to_string() + "d"
  }
  let weeks = days / 7L
  weeks.to_string() + "w"
}

///|
fn list_char_width(ch : Char) -> Int {
  let code = ch.to_int()
  if code == 0 || code < 0x20 || (code >= 0x7F && code < 0xA0) {
    return 0
  }
  if (code >= 0x0300 && code <= 0x036F) ||
    (code >= 0x1AB0 && code <= 0x1AFF) ||
    (code >= 0x1DC0 && code <= 0x1DFF) ||
    (code >= 0x20D0 && code <= 0x20FF) ||
    (code >= 0xFE00 && code <= 0xFE0F) ||
    (code >= 0xFE20 && code <= 0xFE2F) ||
    code == 0x200B ||
    code == 0x200C ||
    code == 0x200D {
    return 0
  }
  if code >= 0x1100 &&
    (code <= 0x115F ||
    code == 0x2329 ||
    code == 0x232A ||
    (code >= 0x2E80 && code <= 0xA4CF && code != 0x303F) ||
    (code >= 0xAC00 && code <= 0xD7A3) ||
    (code >= 0xF900 && code <= 0xFAFF) ||
    (code >= 0xFE10 && code <= 0xFE19) ||
    (code >= 0xFE30 && code <= 0xFE6F) ||
    (code >= 0xFF00 && code <= 0xFF60) ||
    (code >= 0xFFE0 && code <= 0xFFE6) ||
    (code >= 0x1F300 && code <= 0x1FAFF) ||
    (code >= 0x20000 && code <= 0x3FFFD)) {
    return 2
  }
  1
}

///|
/// Terminal display width: wide/fullwidth characters take two columns and
/// combining marks take none, so table columns align in real terminals.
fn list_display_width(text : String) -> Int {
  let mut width = 0
  for ch in text {
    width = width + list_char_width(ch)
  }
  width
}

///|
fn list_pad_right(text : String, width : Int) -> String {
  let current = list_display_width(text)
  if current >= width {
    text
  } else {
    text + " ".repeat(width - current)
  }
}

///|
/// Render a `task.list` result as grouped compact lines. A payload without a
/// usable `tasks` array falls back to the generic dump.
pub fn render_task_list(
  value : @json.Json,
  flags : Map[String, String],
  now : () -> Int64,
) -> String {
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => return human_text(value)
  }
  let entries = match fields.get("tasks") {
    Some(@json.Json::Array(items)) => items
    _ => return human_text(value)
  }
  let omit_repo = flags.contains("repo")
  let now_ms = now()
  let rows : Array[ListRow] = []
  for entry in entries {
    let item = match entry {
      @json.Json::Object(fields) => fields
      _ => continue
    }
    let id = list_string_field(item, "id")
    if id.length() == 0 {
      continue
    }
    let priority = list_string_field(item, "priority")
    let project = list_string_field(item, "project")
    let repo = list_string_field(item, "repo")
    let repo_tag = if project == repo {
      "[" + repo + "]"
    } else {
      "[" + project + "/" + repo + "]"
    }
    let status = list_string_field(item, "status")
    let title = @domain.collapse_whitespace(list_string_field(item, "title"))
    let raw_detail = list_string_field(item, "status_detail")
    let detail = if raw_detail.length() == 0 {
      ""
    } else {
      let collapsed = @domain.collapse_whitespace(raw_detail)
      @domain.truncate_with_ellipsis(collapsed, 80)
    }
    let waits = list_string_array(item.get("blocked_by"))
    let status_since = list_number_field(item, "status_since")
    let updated_at = list_number_field(item, "updated_at")
    let reference = if status_since > 0L { status_since } else { updated_at }
    rows.push({
      id,
      priority,
      repo_tag,
      status,
      title,
      detail,
      waits,
      age: list_age(now_ms, reference),
    })
  }
  let hidden : Map[String, Int64] = Map([])
  match fields.get("hidden") {
    Some(@json.Json::Object(hidden_fields)) =>
      for key in ["backlog", "done"] {
        let count = list_number_field(hidden_fields, key)
        if count > 0L {
          hidden[key] = count
        }
      }
    _ => ()
  }
  let hidden_parts : Array[String] = []
  for key in ["backlog", "done"] {
    match hidden.get(key) {
      Some(count) => hidden_parts.push(count.to_string() + " " + key)
      None => ()
    }
  }
  let hidden_desc = hidden_parts.join(", ")
  let total = list_number_field(fields, "total")
  let parsed_truncated = list_number_field(fields, "truncated")
  let truncated = if parsed_truncated > 0L {
    parsed_truncated
  } else if total > rows.length().to_int64() {
    total - rows.length().to_int64()
  } else {
    0L
  }
  let group_totals : Map[String, Int64] = Map([])
  match fields.get("group_totals") {
    Some(@json.Json::Object(totals)) =>
      for key in [
        "waiting", "in-review", "in-progress", "blocked", "failed", "todo",
        "backlog", "done",
      ] {
        let count = list_number_field(totals, key)
        if count > 0L {
          group_totals[key] = count
        }
      }
    _ => ()
  }
  let lines : Array[String] = []
  if rows.length() == 0 {
    if hidden_parts.length() > 0 {
      lines.push("No active tasks.")
      lines.push(
        "Hidden: " +
        hidden_desc +
        " (use --status <state> or --all)",
      )
    } else {
      lines.push("No tasks.")
    }
    lines.join("\n") + "\n"
  } else {
    let mut id_width = 0
    let mut priority_width = 0
    let mut repo_width = 0
    let mut status_width = 0
    for row in rows {
      if list_display_width(row.id) > id_width {
        id_width = list_display_width(row.id)
      }
      if list_display_width(row.priority) > priority_width {
        priority_width = list_display_width(row.priority)
      }
      if !omit_repo && list_display_width(row.repo_tag) > repo_width {
        repo_width = list_display_width(row.repo_tag)
      }
      if list_display_width(row.status) > status_width {
        status_width = list_display_width(row.status)
      }
    }
    let groups = [
      ("waiting", "Waiting"),
      ("in-review", "In review"),
      ("in-progress", "In progress"),
      ("blocked", "Blocked"),
      ("failed", "Failed"),
      ("todo", "Todo"),
      ("backlog", "Backlog"),
      ("done", "Done"),
    ]
    for entry in groups {
      let (key, label) = entry
      let members = rows.filter(fn(row) {
        list_parent_status(row.status) == key
      })
      if members.length() == 0 {
        continue
      }
      let heading = match group_totals.get(key) {
        Some(total_count) if total_count > members.length().to_int64() =>
          label +
          " (" +
          members.length().to_string() +
          " of " +
          total_count.to_string() +
          ")"
        _ => label + " (" + members.length().to_string() + ")"
      }
      lines.push(heading)
      for row in members {
        let line = StringBuilder()
        line.write_string("  ")
        line.write_string(list_pad_right(row.id, id_width))
        line.write_string("  ")
        line.write_string(list_pad_right(row.priority, priority_width))
        if !omit_repo {
          line.write_string("  ")
          line.write_string(list_pad_right(row.repo_tag, repo_width))
        }
        line.write_string("  ")
        line.write_string(list_pad_right(row.status, status_width))
        line.write_string("  ")
        line.write_string(row.title)
        if row.detail.length() > 0 {
          line.write_string(" — \"" + row.detail + "\"")
        }
        if row.waits.length() > 0 {
          line.write_string(" (waits: " + row.waits.join(", ") + ")")
        }
        line.write_string("  ")
        line.write_string(row.age)
        lines.push(line.to_string())
      }
    }
    if truncated > 0L {
      let shown = rows.length().to_int64()
      if hidden_desc.length() > 0 {
        lines.push(
          "Showing " +
          shown.to_string() +
          " of " +
          total.to_string() +
          " active · Hidden: " +
          hidden_desc +
          " (use --limit 0, --status <state>, or --all)",
        )
      } else {
        lines.push(
          "Showing " +
          shown.to_string() +
          " of " +
          total.to_string() +
          " (use --limit 0)",
        )
      }
    } else if hidden_desc.length() > 0 {
      lines.push("Hidden: " + hidden_desc + " (use --status <state> or --all)")
    }
    lines.join("\n") + "\n"
  }
}
