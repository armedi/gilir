///|
/// `Content-Type` parsing for the RPC endpoint. The endpoint requires exactly
/// one `application/json` media type, matching main's `mime.ParseMediaType`
/// gate; the async HTTP server joins duplicate header values with a comma, so a
/// repeated Content-Type arrives as one comma-bearing value and is rejected.

///|
/// Parse a media type the way Go's `mime.ParseMediaType` does for the shapes a
/// client sends: `type/subtype` with optional `; name=value` parameters, where
/// values are tokens or quoted strings. Returns the lowercased
/// `type/subtype`, or `None` when the value is malformed.
pub fn parse_media_type(value : String) -> String? {
  let text = value.trim()
  guard text.length() > 0 else { return None }
  let mut end = text.length()
  // A trailing semicolon is allowed and means "no parameters".
  let mut semicolon = -1
  for i = 0; i < text.length(); i = i + 1 {
    if text.get_char(i).unwrap() == ';' {
      semicolon = i
      break
    }
  }
  if semicolon >= 0 {
    end = semicolon
  }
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
    let parameters = text[semicolon + 1:].to_owned().trim()
    if parameters.length() > 0 {
      guard parse_parameters(parameters) else { return None }
    }
  }
  Some(main_type.to_lower() + "/" + sub_type.to_lower())
}

///|
fn is_token(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  for i = 0; i < text.length(); i = i + 1 {
    guard is_token_char(text.get_char(i).unwrap()) else { return false }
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
/// Parse a `; name=value; name2=value2` parameter list. Duplicate parameter
/// names are rejected, which is what makes a duplicated `charset` invalid.
fn parse_parameters(text : StringView) -> Bool {
  let names : Array[String] = []
  let parts = text.split(";")
  for part in parts {
    let parameter = part.trim()
    if parameter.length() == 0 {
      continue
    }
    let equals = match parameter.find("=") {
      Some(index) => index
      None => return false
    }
    let name = parameter[:equals].trim().to_owned()
    if !is_token(name) {
      return false
    }
    for existing in names {
      if existing == name.to_lower() {
        return false
      }
    }
    names.push(name.to_lower())
    let raw = parameter[equals + 1:].to_owned().trim()
    if raw.length() == 0 {
      return false
    }
    if raw.get_char(0).unwrap() == '"' {
      if !is_quoted_string(raw.to_owned()) {
        return false
      }
    } else if !is_token(raw.to_owned()) {
      return false
    }
  }
  true
}

///|
fn is_quoted_string(text : String) -> Bool {
  guard text.length() >= 2 && text.get_char(0).unwrap() == '"' &&
    text.get_char(text.length() - 1).unwrap() == '"' else {
    return false
  }
  let mut i = 1
  while i < text.length() - 1 {
    let ch = text.get_char(i).unwrap()
    if ch == '\\' {
      i = i + 2
      continue
    }
    if ch == '"' || ch == '\r' || ch == '\n' {
      return false
    }
    i = i + 1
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
