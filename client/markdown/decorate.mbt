///|
/// Main's `decorate` wraps every `<pre>` in Markdown output — including one that
/// came from raw HTML — in a `.md-code-block` with a language label and a Copy
/// button. Generated code blocks already print that wrapper, so this pass only
/// sees the sanitized raw-HTML output, where a `<pre>` is the author's own.
///
/// The input is the sanitizer's output: escaped text plus allowlisted tags, so it
/// is well formed and scanning for `<pre`/`</pre>` cannot be confused by an
/// unescaped `<`.

///|
fn decorate_raw_pre(text : String) -> String {
  if !ascii_lower(text).contains("<pre") {
    return text
  }
  let out = StringBuilder()
  let mut index = 0
  while index < text.length() {
    match find_pre(text, index) {
      None => {
        out.write_string(text[index:].to_owned())
        break
      }
      Some(start) => {
        match find_pre_close(text, start) {
          None => {
            out.write_string(text[index:].to_owned())
            break
          }
          Some(close) => {
            out.write_string(text[index:start].to_owned())
            let body = text[start:close + 6].to_owned()
            let language = pre_language(body)
            let wrapper = StringBuilder()
            wrapper.write_string("<div class=\"md-code-block\"><div class=\"md-code-head\">")
            if language.length() > 0 {
              wrapper.write_string("<span class=\"md-code-lang\">")
              escape_text(wrapper, language)
              wrapper.write_string("</span>")
            }
            let label = if language.length() > 0 {
              "Copy " + language + " code"
            } else {
              "Copy code"
            }
            wrapper.write_string("<button type=\"button\" class=\"md-code-copy\" aria-label=\"")
            escape_attr(wrapper, label)
            wrapper.write_string("\">Copy</button></div>")
            wrapper.write_string(rewrite_pre(body, language))
            wrapper.write_string("</div>")
            out.write_string(wrapper.to_string())
            index = close + "</pre>".length()
          }
        }
      }
    }
  }
  out.to_string()
}

///|
fn find_pre(text : String, from : Int) -> Int? {
  let lower = ascii_lower(text)
  let mut index = from
  while index + 4 <= text.length() {
    if lower[index:index + 4].to_owned() == "<pre" {
      match lower.get_char(index + 4) {
        Some(c) =>
          if c == '>' || c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '/' {
            return Some(index)
          }
        None => ()
      }
    }
    index = index + 1
  }
  None
}

///|
fn find_pre_close(text : String, from : Int) -> Int? {
  let lower = ascii_lower(text)
  let mut index = from + 4
  while index + 6 <= text.length() {
    if lower[index:index + 6].to_owned() == "</pre>" {
      return Some(index)
    }
    index = index + 1
  }
  None
}

///|
/// `CODE_LANGUAGE`: `language-<name>` in the first `<code>`'s class attribute.
fn pre_language(body : String) -> String {
  let lower = ascii_lower(body)
  let mut index = 0
  while index + 5 <= body.length() {
    if lower[index:index + 5].to_owned() == "<code" {
      let tag_end = match find_gt(body, index) {
        Some(end) => end
        None => return ""
      }
      let tag = body[index:tag_end].to_owned()
      match class_attribute(tag) {
        Some(class) =>
          match language_of_class(class) {
            Some(language) => return language
            None => return ""
          }
        None => return ""
      }
    }
    index = index + 1
  }
  ""
}

///|
fn find_gt(text : String, from : Int) -> Int? {
  let mut index = from
  while index < text.length() {
    if text.get_char(index) == Some('>') {
      return Some(index + 1)
    }
    index = index + 1
  }
  None
}

///|
fn class_attribute(tag : String) -> String? {
  let mut index = 0
  while index + 7 <= tag.length() {
    if ascii_lower(tag[index:index + 7].to_owned()) == "class=\"" {
      let start = index + 7
      let mut end = start
      while end < tag.length() && tag.get_char(end) != Some('"') {
        end = end + 1
      }
      if end <= tag.length() {
        return Some(tag[start:end].to_owned())
      }
    }
    index = index + 1
  }
  None
}

///|
/// `/(?:^|\s)language-([A-Za-z0-9_+#.-]{1,32})(?=\s|$)/`, then main's
/// `valid_language` check for markup safety.
fn language_of_class(class : String) -> String? {
  let mut index = 0
  while index < class.length() {
    let at_start = index == 0 || is_js_space(class.get_char(index - 1).unwrap_or(' '))
    if at_start && class[index:].to_owned().has_prefix("language-") {
      let start = index + 9
      let mut end = start
      while end < class.length() {
        let c = class.get_char(end).unwrap_or(' ')
        if is_language_char(c) {
          end = end + 1
        } else {
          break
        }
      }
      let at_end = end >= class.length() || is_js_space(class.get_char(end).unwrap_or(' '))
      if end > start && end - start <= 32 && at_end {
        let language = class[start:end].to_owned()
        if valid_language(language) {
          return Some(language)
        }
        return None
      }
    }
    index = index + 1
  }
  None
}

///|
fn is_language_char(c : Char) -> Bool {
  (c >= 'a' && c <= 'z') ||
  (c >= 'A' && c <= 'Z') ||
  (c >= '0' && c <= '9') ||
  c == '_' ||
  c == '+' ||
  c == '#' ||
  c == '.' ||
  c == '-'
}

///|
/// Re-serialise the `<pre>` element itself: add `language-L` to its own class,
/// and fix a code child that had no usable language class.
fn rewrite_pre(body : String, language : String) -> String {
  let open_end = match find_gt(body, 0) {
    Some(end) => end
    None => return body
  }
  let close = body.length() - 6
  if close < open_end {
    return body
  }
  let open = body[:open_end].to_owned()
  let rest = body[open_end:close].to_owned()
  let closing = body[close:].to_owned()
  let out = StringBuilder()
  out.write_string(add_language_class(open, language))
  out.write_string(rewrite_code(rest))
  out.write_string(closing)
  out.to_string()
}

///|
fn add_language_class(tag : String, language : String) -> String {
  if language.length() == 0 {
    return tag
  }
  match class_attribute(tag) {
    Some(class) => replace_class(tag, class, class + " language-" + language)
    None => insert_attribute(tag, "class=\"language-" + language + "\"")
  }
}

///|
/// A `<code>` child with a class that does not name a language loses the class;
/// one with no class gains the pre's language, as `decorate` does.
fn rewrite_code(rest : String) -> String {
  let lower = ascii_lower(rest)
  let mut index = 0
  while index + 5 <= rest.length() {
    if lower[index:index + 5].to_owned() == "<code" {
      let end = match find_gt(rest, index) {
        Some(end) => end
        None => return rest
      }
      let tag = rest[index:end].to_owned()
      let rewritten = match class_attribute(tag) {
        Some(class) =>
          match language_of_class(class) {
            Some(_) => tag
            // decorate removes a code class that names no language.
            None => remove_class(tag, class)
          }
        // A code child with no class keeps none; only the `<pre>` gains the
        // language class.
        None => tag
      }
      return rest[:index].to_owned() + rewritten + rest[end:].to_owned()
    }
    index = index + 1
  }
  rest
}

///|
fn replace_class(tag : String, old : String, new : String) -> String {
  let needle = "class=\"" + old + "\""
  match tag.find(needle) {
    Some(index) =>
      tag[:index].to_owned() +
      "class=\"" +
      new +
      "\"" +
      tag[index + needle.length():].to_owned()
    None => tag
  }
}

///|
fn remove_class(tag : String, old : String) -> String {
  let needle = " class=\"" + old + "\""
  match tag.find(needle) {
    Some(index) =>
      tag[:index].to_owned() + tag[index + needle.length():].to_owned()
    None =>
      match tag.find("class=\"" + old + "\"") {
        Some(index) =>
          tag[:index].to_owned() + tag[index + "class=\"".length() + old.length() + 1:].to_owned()
        None => tag
      }
  }
}

///|
fn insert_attribute(tag : String, attribute : String) -> String {
  // `tag` ends with `>`, possibly `/>`.
  let mut end = tag.length() - 1
  if end > 0 && tag.get_char(end - 1) == Some('/') {
    end = end - 1
  }
  tag[:end].to_owned() + " " + attribute + tag[end:].to_owned()
}
