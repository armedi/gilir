///|
/// `Content-Type` parsing for the RPC endpoint. The endpoint requires exactly
/// one `application/json` media type, matching main's `mime.ParseMediaType`
/// gate; the async HTTP server joins duplicate header values with a comma, so a
/// repeated Content-Type arrives as one comma-bearing value and is rejected.

///|
/// Parse a media type the way Go's `mime.ParseMediaType` does for the shapes a
/// client sends: `type/subtype` with optional `; name=value` parameters, where
/// values are tokens or quoted strings and a quoted value may contain `;`.
/// Returns the lowercased `type/subtype`, or `None` when the value is
/// malformed. The parameter list is validated but not returned; the caller only
/// needs the media type.
pub fn parse_media_type(value : String) -> String? {
  let text = value.trim()
  guard text.length() > 0 else { return None }
  // Split the media type from the parameter list at the first `;` outside a
  // quoted string.
  let mut semicolon = -1
  let mut quoted = false
  let mut i = 0
  while i < text.length() {
    let ch = text.get_char(i)
    match ch {
      Some('"') => quoted = !quoted
      Some(';') =>
        if !quoted {
          semicolon = i
          break
        }
      _ => ()
    }
    i = i + 1
  }
  let end = if semicolon >= 0 { semicolon } else { text.length() }
  let media = text[:end].trim().to_owned()
  let slash = match media.find("/") {
    Some(index) => index
    None => return None
  }
  let main_type = media[:slash].to_owned()
  let sub_type = media[slash + 1:].to_owned()
  if !is_token(main_type) || !is_token(sub_type) {
    return None
  }
  if semicolon >= 0 {
    let parameters = text[semicolon + 1:].to_owned()
    guard parse_parameters(parameters) else { return None }
  }
  Some(main_type.to_lower() + "/" + sub_type.to_lower())
}

///|
fn is_token(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  for i = 0; i < text.length(); i = i + 1 {
    match text.get_char(i) {
      Some(ch) => if !is_token_char(ch) { return false }
      None => return false
    }
  }
  true
}

///|
fn is_token_char(ch : Char) -> Bool {
  if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') {
    return true
  }
  match ch {
    '!' | '#' | '$' | '%' | '&' | '\'' | '*' | '+' | '-' | '.' | '^' | '_' |
    '`' | '|' | '~' => true
    _ => false
  }
}

///|
/// Parse a `; name=value; name2=value2` parameter list, splitting on `;` that
/// is not inside a quoted value. Go rejects a stray empty segment between two
/// separators (`;;`) but accepts a single trailing `;`, allows a repeated
/// parameter when the values agree, and rejects a conflicting repeat.
fn parse_parameters(text : StringView) -> Bool {
  let names : Array[String] = []
  let values : Array[String] = []
  // peel_begin strips one leading `;` (or whitespace) per iteration.
  let mut rest = text
  let mut first = true
  while true {
    let (parameter, remainder) = split_parameter(rest)
    let trimmed = parameter.trim()
    if trimmed.length() == 0 {
      // A trailing empty segment is fine; an empty segment between two
      // separators is not, unless this is the very first pass and all that is
      // left is trailing whitespace.
      if remainder.length() > 0 {
        // There is more after an empty segment, so a `;;` appeared.
        return false
      }
      break
    }
    let equals = match trimmed.find("=") {
      Some(index) => index
      None => return false
    }
    let name = trimmed[:equals].trim().to_owned()
    if !is_token(name) {
      return false
    }
    let raw = trimmed[equals + 1:].to_owned().trim()
    if raw.length() == 0 {
      return false
    }
    let raw_string = raw.to_owned()
    let value = if raw.get_char(0) is Some('"') {
      if !is_quoted_string(raw_string) {
        return false
      }
      raw_string
    } else {
      if !is_token(raw_string) {
        return false
      }
      raw_string
    }
    let key = name.to_lower()
    let mut found = false
    for index = 0; index < names.length(); index = index + 1 {
      if names[index] == key {
        if values[index] != value {
          return false
        }
        found = true
      }
    }
    if !found {
      names.push(key)
      values.push(value)
    }
    first = false
    if remainder.length() == 0 {
      break
    }
    // Consume the separator and continue.
    rest = remainder[1:]
  }
  let _ = first
  true
}

///|
/// Split at the first `;` outside a quoted string, returning the segment before
/// it and the text from the `;` onward (or the whole text and empty when no
/// separator remains).
fn split_parameter(text : StringView) -> (StringView, StringView) {
  let mut quoted = false
  let mut i = 0
  while i < text.length() {
    match text.get_char(i) {
      Some('"') => quoted = !quoted
      Some(';') =>
        if !quoted {
          return (text[:i], text[i:])
        }
      _ => ()
    }
    i = i + 1
  }
  (text, "")
}

///|
fn is_quoted_string(text : String) -> Bool {
  guard text.length() >= 2 && text.get_char(0) is Some('"') &&
    text.get_char(text.length() - 1) is Some('"') else {
    return false
  }
  let mut i = 1
  while i < text.length() - 1 {
    match text.get_char(i) {
      Some('\\') => i = i + 2
      Some('"') | Some('\r') | Some('\n') => return false
      Some(_) => i = i + 1
      None => return false
    }
  }
  true
}

///|
/// Whether a `Content-Type` header value is exactly one `application/json`
/// media type.
pub fn is_json_content_type(value : String?) -> Bool {
  match value {
    Some(text) =>
      match parse_media_type(text) {
        Some(media) => media == "application/json"
        None => false
      }
    None => false
  }
}
