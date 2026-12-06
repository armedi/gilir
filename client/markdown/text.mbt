///|
/// Text helpers shared by the Markdown writers: the escaping rules of the
/// browser's HTML serializer (what main's `innerHTML` produces), JavaScript
/// whitespace, and the URL normalisation marked applies before an href is
/// written.

///|
/// JavaScript's `\s`: the characters `String.prototype.trim` and `\s` match.
fn is_js_space(c : Char) -> Bool {
  match c {
    ' ' | '\t' | '\n' | '\r' | '\u{000C}' | '\u{000B}' | '\u{00A0}' | '\u{1680}' |
    '\u{202F}' | '\u{205F}' | '\u{3000}' | '\u{FEFF}' => true
    _ => c >= '\u{2000}' && c <= '\u{200A}'
  }
}

///|
/// HTML text content, serialised the way the browser does after `innerHTML`:
/// `&`, `<` and `>` are escaped, `'` and `"` are not, and a non-breaking space
/// is written as an entity so it survives a round trip.
fn escape_text(out : StringBuilder, text : String) -> Unit {
  for c in text {
    match c {
      '&' => out.write_string("&amp;")
      '<' => out.write_string("&lt;")
      '>' => out.write_string("&gt;")
      '\u{00A0}' => out.write_string("&nbsp;")
      _ => out.write_char(c)
    }
  }
}

///|
/// An attribute value: like text content plus `"`.
fn escape_attr(out : StringBuilder, text : String) -> Unit {
  for c in text {
    match c {
      '&' => out.write_string("&amp;")
      '<' => out.write_string("&lt;")
      '>' => out.write_string("&gt;")
      '"' => out.write_string("&quot;")
      '\u{00A0}' => out.write_string("&nbsp;")
      _ => out.write_char(c)
    }
  }
}

///|
fn escape_text_to_string(text : String) -> String {
  let out = StringBuilder()
  escape_text(out, text)
  out.to_string()
}

///|
fn escape_attr_to_string(text : String) -> String {
  let out = StringBuilder()
  escape_attr(out, text)
  out.to_string()
}

///|
fn hex_digit(value : Int) -> Char {
  let code = if value < 10 { 48 + value } else { 55 + value }
  code.unsafe_to_char()
}

///|
fn percent_encode(out : StringBuilder, c : Char) -> Unit {
  let code = c.to_int()
  let byte = fn(value : Int) {
    out.write_char('%')
    out.write_char(hex_digit((value >> 4) & 0xF))
    out.write_char(hex_digit(value & 0xF))
  }
  if code < 0x80 {
    byte(code)
  } else if code < 0x800 {
    byte(0xC0 | (code >> 6))
    byte(0x80 | (code & 0x3F))
  } else if code < 0x10000 {
    byte(0xE0 | (code >> 12))
    byte(0x80 | ((code >> 6) & 0x3F))
    byte(0x80 | (code & 0x3F))
  } else {
    byte(0xF0 | (code >> 18))
    byte(0x80 | ((code >> 12) & 0x3F))
    byte(0x80 | ((code >> 6) & 0x3F))
    byte(0x80 | (code & 0x3F))
  }
}

///|
///|
/// encodeURI's unescaped set minus the characters marked escapes first
/// (`"`, `<`, `>`, `'`). encodeURI keeps `'` but marked's `escape(true)` runs
/// before it, so a link destination's quote becomes `%27`... except that marked
/// escapes `'` to `&#x27;` and then percent-encodes the result. The net effect
/// observed from main is `'` kept and `"`, `` ` `` percent-encoded.
fn uri_char_kept(c : Char) -> Bool {
  if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {
    return true
  }
  match c {
    ';' | ',' | '/' | '?' | ':' | '@' | '&' | '=' | '+' | '$' | '-' | '_' | '.' |
    '!' | '~' | '*' | '\'' | '(' | ')' | '#' | '%' => true
    _ => false
  }
}

///|
/// `encodeURI(value).replace(/%25/g, "%")`, the normalisation marked applies to
/// a link destination before writing the href. `None` for a lone surrogate, the
/// one input `encodeURI` rejects.
fn clean_url(value : String) -> String? {
  let out = StringBuilder()
  for c in value {
    if uri_char_kept(c) {
      out.write_char(c)
    } else {
      percent_encode(out, c)
    }
  }
  let encoded = out.to_string()
  let fixed = StringBuilder()
  let mut i = 0
  while i < encoded.length() {
    if i + 2 < encoded.length() &&
      encoded.get_char(i) == Some('%') &&
      encoded.get_char(i + 1) == Some('2') &&
      encoded.get_char(i + 2) == Some('5') {
      // `encodeURI` leaves `%25` for a literal percent; marked keeps `%`.
      fixed.write_char('%')
      i = i + 3
    } else {
      match encoded.get_char(i) {
        Some(c) => fixed.write_char(c)
        None => ()
      }
      i = i + 1
    }
  }
  Some(fixed.to_string())
}

///|
/// Drop the characters DOMPurify strips before it tests a URI.
fn compact_uri(value : String) -> String {
  let out = StringBuilder()
  for c in value {
    if !is_js_space(c) &&
      !(c >= '\u{0000}' && c <= '\u{0020}') &&
      c != '\u{00A0}' {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
/// DOMPurify's `IS_ALLOWED_URI`: a scheme-bearing value must use a safe scheme;
/// anything that cannot be read as `scheme:` is allowed.
fn uri_allowed(value : String) -> Bool {
  if value.length() == 0 {
    return true
  }
  let compact = compact_uri(value)
  if compact.length() == 0 {
    return true
  }
  let first = compact.get_char(0).unwrap_or('a')
  if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z')) {
    return true
  }
  let mut i = 1
  while i < compact.length() {
    let c = compact.get_char(i).unwrap_or(' ')
    let scheme_char = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '+' ||
      c == '.' ||
      c == '-'
    if !scheme_char {
      break
    }
    i = i + 1
  }
  if i >= compact.length() {
    return true
  }
  if compact.get_char(i) != Some(':') {
    return true
  }
  let scheme = compact[:i].to_owned()
  let lower = StringBuilder()
  for c in scheme {
    if c >= 'A' && c <= 'Z' {
      lower.write_char((c.to_int() + 32).unsafe_to_char())
    } else {
      lower.write_char(c)
    }
  }
  match lower.to_string() {
    "http" | "https" | "ftp" | "ftps" | "mailto" | "tel" | "callto" | "sms" | "cid" |
    "xmpp" | "matrix" => true
    _ => false
  }
}

///|
fn is_http_href(href : String) -> Bool {
  let lower = StringBuilder()
  for c in href {
    if c >= 'A' && c <= 'Z' {
      lower.write_char((c.to_int() + 32).unsafe_to_char())
    } else {
      lower.write_char(c)
    }
  }
  let text = lower.to_string()
  text.has_prefix("http://") || text.has_prefix("https://")
}

///|
fn ascii_lower(text : String) -> String {
  let out = StringBuilder()
  for c in text {
    if c >= 'A' && c <= 'Z' {
      out.write_char((c.to_int() + 32).unsafe_to_char())
    } else {
      out.write_char(c)
    }
  }
  out.to_string()
}

///|
fn string_to_int(text : String) -> Int {
  let mut value = 0
  let mut negative = false
  let mut index = 0
  if text.length() > 0 && text.get_char(0) == Some('-') {
    negative = true
    index = 1
  }
  while index < text.length() {
    match text.get_char(index) {
      Some(c) if c >= '0' && c <= '9' => value = value * 10 + (c.to_int() - 48)
      _ => break
    }
    index = index + 1
  }
  if negative {
    -value
  } else {
    value
  }
}
