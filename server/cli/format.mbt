///|
/// Output formatting shared by every command: main's JSON encoder and its
/// human text renderer.
///
/// `--json` is Go's `MarshalIndent(value, "", "  ")`: two-space indentation,
/// HTML-significant characters escaped, and each document followed by one
/// newline. The human form is main's `formatValue`: nil prints `ok`, a string
/// prints as-is, and anything structural becomes a key-sorted, two-space
/// indented dump.

///|
/// Render a result the way main's `writeJSON` does: indented JSON plus a
/// trailing newline. `<`, `>`, `&` and the two JavaScript line separators are
/// escaped as Go's encoder does; they can only appear inside strings, so a
/// flat replacement on the encoded text is safe.
pub fn json_text(value : @json.Json) -> String {
  let encoded = value.stringify(indent=2)
  encoded
  .replace_all(old="&", new="\\u0026")
  .replace_all(old="<", new="\\u003c")
  .replace_all(old=">", new="\\u003e")
  .replace_all(old="\u{2028}", new="\\u2028")
  .replace_all(old="\u{2029}", new="\\u2029") +
  "\n"
}

///|
/// main's `writeText`: empty text is one blank line, and any other text ends
/// with exactly one newline.
pub fn text_block(text : String) -> String {
  if text.length() == 0 {
    return "\n"
  }
  if text.has_suffix("\n") {
    text
  } else {
    text + "\n"
  }
}

///|
/// The human form of a result: `ok` for nil, the text itself for a string,
/// and the key-sorted dump for everything else.
pub fn human_text(value : @json.Json) -> String {
  match value {
    @json.Json::Null => "ok\n"
    @json.Json::String(text) => text_block(text)
    _ => lines_text(format_value(value, 0))
  }
}

///|
/// Join formatted lines into one newline-terminated block.
fn lines_text(lines : Array[String]) -> String {
  let out = StringBuilder()
  for line in lines {
    out.write_string(line)
    out.write_char('\n')
  }
  out.to_string()
}

///|
/// One value as indented lines, following main's `formatValue`.
///
/// A scalar child of a map prints on the key's line (`key: value`); a map or
/// list child starts on the next line. A list item keeps `- ` on its first
/// line and aligns the rest under the item text. An empty map or list is `{}`
/// or `[]`, which is a block value: `key:` then `  {}`.
fn format_value(value : @json.Json, depth : Int32) -> Array[String] {
  let padding = "  ".repeat(depth)
  let lines : Array[String] = []
  match value {
    @json.Json::Null => lines.push(padding + "null")
    @json.Json::String(text) => {
      for line in text.split("\n") {
        lines.push(padding + line.to_owned())
      }
    }
    @json.Json::True => lines.push(padding + "true")
    @json.Json::False => lines.push(padding + "false")
    @json.Json::Number(number, repr~) => {
      let rendered = match repr {
        Some(text) => text
        None => @json.Json::number(number).stringify()
      }
      lines.push(padding + rendered)
    }
    @json.Json::Object(fields) => {
      if fields.length() == 0 {
        lines.push(padding + "{}")
      } else {
        let keys : Array[String] = []
        for key, _ in fields {
          keys.push(key)
        }
        keys.sort_by(fn(left, right) { compare_code_points(left, right) })
        let child_padding = padding + "  "
        for key in keys {
          let child_value = fields.get(key).unwrap()
          let child = format_value(child_value, depth + 1)
          if is_inline_value(child_value) && child.length() == 1 {
            let rendered = child[0]
            let inline = if rendered.has_prefix(child_padding) {
              rendered[child_padding.length():].to_owned()
            } else {
              rendered
            }
            lines.push(padding + key + ": " + inline)
          } else {
            lines.push(padding + key + ":")
            for line in child {
              lines.push(line)
            }
          }
        }
      }
    }
    @json.Json::Array(items) => {
      if items.length() == 0 {
        lines.push(padding + "[]")
      } else {
        let child_padding = padding + "  "
        for item in items {
          let child = format_value(item, depth + 1)
          let first = child[0]
          let rest = if first.has_prefix(child_padding) {
            first[child_padding.length():].to_owned()
          } else {
            first
          }
          lines.push(padding + "- " + rest)
          for i = 1; i < child.length(); i = i + 1 {
            lines.push(child[i])
          }
        }
      }
    }
  }
  lines
}

///|
/// A scalar stays on its key's line; a map or list moves to its own block.
fn is_inline_value(value : @json.Json) -> Bool {
  match value {
    @json.Json::Object(_) | @json.Json::Array(_) => false
    _ => true
  }
}

///|
/// Byte-wise code-point order, which is what Go sorts map keys by. MoonBit's
/// default string order is shortlex, so keys such as `B` and `ab` would land
/// in the wrong place.
fn compare_code_points(left : String, right : String) -> Int {
  let a = left.code_units()
  let b = right.code_units()
  let mut i = 0
  while i < a.length() && i < b.length() {
    if a[i] != b[i] {
      return a[i].to_int() - b[i].to_int()
    }
    i = i + 1
  }
  a.length() - b.length()
}

///|
/// Go's `%q` for a string: double quotes with the escapes main would print.
/// Usage errors quote the offending value, so this must not change the text.
pub fn go_quote(value : String) -> String {
  let out = StringBuilder()
  out.write_char('"')
  for i = 0; i < value.length(); i = i + 1 {
    let code = value.code_units()[i]
    match code {
      0x22 => out.write_string("\\\"")
      0x5C => out.write_string("\\\\")
      0x07 => out.write_string("\\a")
      0x08 => out.write_string("\\b")
      0x0C => out.write_string("\\f")
      0x0A => out.write_string("\\n")
      0x0D => out.write_string("\\r")
      0x09 => out.write_string("\\t")
      0x0B => out.write_string("\\v")
      _ =>
        if code < 0x20 || code == 0x7F {
          out.write_string("\\x")
          out.write_char("0123456789abcdef".get_char((code.to_int() >> 4) & 0xF).unwrap())
          out.write_char("0123456789abcdef".get_char(code.to_int() & 0xF).unwrap())
        } else {
          out.write_char(Int::unsafe_to_char(code.to_int()))
        }
    }
  }
  out.write_char('"')
  out.to_string()
}

///|
/// Go's `strings.TrimSpace`: the ASCII whitespace set plus the Unicode space
/// separators. MoonBit's `trim()` only strips `\t\n\r `, so a non-breaking
/// space would otherwise survive into an actor or a flag value.
pub fn go_trim_space(value : String) -> String {
  let mut start = 0
  let mut end = value.length()
  while start < end && is_go_space(value.code_units()[start]) {
    start = start + 1
  }
  while end > start && is_go_space(value.code_units()[end - 1]) {
    end = end - 1
  }
  value[start:end].to_owned()
}

///|
/// One code unit of Go's `unicode.IsSpace`.
fn is_go_space(code : UInt16) -> Bool {
  match code {
    0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 => true
    0x85 | 0xA0 | 0x1680 => true
    0x2000..=0x200A => true
    0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 => true
    _ => false
  }
}
