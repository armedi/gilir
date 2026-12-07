///|
/// The human form of a `self-update` result, following main's
/// `writeSelfUpdate`.
///
/// The result carries the decision: an update, a refusal, an available
/// release, or nothing to do. The hint explains a refusal, and a service that
/// is still running the old binary gets a reminder to restart it.

///|
pub fn render_self_update(value : @json.Json) -> String {
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => return human_text(value)
  }
  let current = string_field(fields, "current")
  let target = string_field(fields, "target")
  let updated = bool_field(fields, "updated")
  let can_self_update = bool_field(fields, "can_self_update")
  let update_available = bool_field(fields, "update_available")
  let hint = string_field(fields, "hint")
  let path = string_field(fields, "path")
  let service_running = bool_field(fields, "service_running")
  let out = StringBuilder()
  if updated {
    out.write_string(
      text_block("Updated gilir " + current + " -> " + target + " (" + path + ")"),
    )
    if service_running {
      out.write_string(
        text_block(
          "The gilir service is still running the old binary; run \"gilir service restart\" to use the new one.",
        ),
      )
    }
  } else if !can_self_update {
    if update_available && target.length() > 0 {
      out.write_string(
        text_block("gilir " + target + " is available; this install cannot update itself."),
      )
    } else if target.length() > 0 && target == current {
      out.write_string(text_block("gilir " + current + " is the latest release."))
    } else {
      out.write_string(text_block("gilir " + current + " cannot update itself."))
    }
    if hint.length() > 0 {
      out.write_string(text_block(hint))
    }
  } else if update_available {
    out.write_string(
      text_block(
        "gilir " +
        current +
        " -> " +
        target +
        " is available; run \"gilir self-update\" to install it.",
      ),
    )
  } else {
    out.write_string(text_block("gilir " + current + " is up to date."))
  }
  out.to_string()
}

///|
fn bool_field(fields : Map[String, @json.Json], key : String) -> Bool {
  match fields.get(key) {
    Some(@json.Json::True) => true
    _ => false
  }
}
