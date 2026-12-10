///|
/// GFM "bare" autolinks: `https://…`, `ftp://…`, `www.…` and `user@host`
/// become links inside ordinary text, exactly as marked's `gfm` URL rule does.
///
/// marked tokenises text up to the start of a candidate, matches the URL with a
/// regex, then trims trailing punctuation with its `_backpedal` pattern. This
/// scanner reproduces both steps on a single text run.

///|
priv struct AutoLink {
  /// Offset of the link text within the run.
  start : Int
  /// Offset one past the link text.
  end : Int
  href : String
}

///|
fn is_punct_trim(c : Char) -> Bool {
  match c {
    '?' | '!' | '.' | ',' | ':' | ';' | '*' | '_' | '\'' | '"' | '~' | ')' => true
    _ => false
  }
}

///|
fn is_url_start(text : String, index : Int) -> Bool {
  if index >= text.length() {
    return false
  }
  let rest = text[index:].to_owned()
  let lower = ascii_lower(rest)
  if lower.has_prefix("http://") || lower.has_prefix("https://") || lower.has_prefix("ftp://") {
    return true
  }
  if lower.has_prefix("www.") {
    // marked only starts a `www.` link at the beginning of a run or after
    // whitespace, `*`, `_`, `~` or `(`.
    if index == 0 {
      return true
    }
    let previous = text.get_char(index - 1).unwrap_or(' ')
    return is_js_space(previous) ||
      previous == '*' ||
      previous == '_' ||
      previous == '~' ||
      previous == '('
  }
  if lower.has_prefix("mailto:") || lower.has_prefix("xmpp:") {
    if index == 0 {
      return true
    }
    let previous = text.get_char(index - 1).unwrap_or(' ')
    return !is_alnum(previous)
  }
  false
}

///|
fn is_alnum(c : Char) -> Bool {
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

///|
fn is_word_or_dash(c : Char) -> Bool {
  is_alnum(c) || c == '_' || c == '-'
}

///|
/// `mailto:a@b.co` / `xmpp:a@b.co/r`: the scheme keeps its own address.
fn scheme_address_at(text : String, index : Int) -> AutoLink? {
  let lower = ascii_lower(text[index:].to_owned())
  let prefix = if lower.has_prefix("mailto:") { 7 } else { 5 }
  let is_xmpp = prefix == 5
  let mut position = index + prefix
  let local_start = position
  while position < text.length() {
    let c = text.get_char(position).unwrap_or(' ')
    if is_alnum(c) || c == '.' || c == '_' || c == '+' || c == '-' {
      position = position + 1
    } else {
      break
    }
  }
  if position == local_start || text.get_char(position) != Some('@') {
    return None
  }
  position = position + 1
  let labels : Array[(Int, Int)] = []
  while position < text.length() {
    let label_start = position
    while position < text.length() {
      let c = text.get_char(position).unwrap_or(' ')
      if is_alnum(c) || c == '_' || c == '-' {
        position = position + 1
      } else {
        break
      }
    }
    if position > label_start {
      labels.push((label_start, position))
    }
    if text.get_char(position) == Some('.') {
      position = position + 1
      continue
    }
    break
  }
  if labels.length() < 2 {
    return None
  }
  let last = labels[labels.length() - 1]
  if !is_alnum(text.get_char(last.1 - 1).unwrap_or(' ')) {
    return None
  }
  position = last.1
  if is_xmpp && text.get_char(position) == Some('/') {
    let path_start = position
    let mut next = position + 1
    while next < text.length() {
      let c = text.get_char(next).unwrap_or(' ')
      if is_alnum(c) || c == '@' || c == '.' {
        next = next + 1
      } else {
        break
      }
    }
    if next > path_start + 1 {
      position = next
    }
  }
  if position < text.length() && is_word_or_dash(text.get_char(position).unwrap_or(' ')) {
    return None
  }
  Some({ start: index, end: position, href: text[index:position].to_owned() })
}

///|
/// Match an email address at `index` when the preceding character allows it.
fn email_at(text : String, index : Int) -> AutoLink? {
  if index > 0 {
    let previous = text.get_char(index - 1).unwrap_or(' ')
    let blocked = is_alnum(previous) ||
      previous == '.' ||
      previous == '!' ||
      previous == '#' ||
      previous == '$' ||
      previous == '%' ||
      previous == '&' ||
      previous == '\'' ||
      previous == '*' ||
      previous == '+' ||
      previous == '/' ||
      previous == '=' ||
      previous == '?' ||
      previous == '_' ||
      previous == '`' ||
      previous == '{' ||
      previous == '|' ||
      previous == '}' ||
      previous == '~' ||
      previous == '-'
    if blocked {
      return None
    }
  }
  let mut end = index
  while end < text.length() {
    let c = text.get_char(end).unwrap_or(' ')
    if is_alnum(c) || c == '.' || c == '_' || c == '+' || c == '-' {
      end = end + 1
    } else {
      break
    }
  }
  if end == index || text.get_char(end) != Some('@') {
    return None
  }
  let mut position = end + 1
  if !is_domain_label_start(text.get_char(position).unwrap_or(' ')) {
    return None
  }
  let labels : Array[(Int, Int)] = []
  while position < text.length() {
    let label_start = position
    while position < text.length() {
      let c = text.get_char(position).unwrap_or(' ')
      if is_alnum(c) || c == '_' || c == '-' {
        position = position + 1
      } else {
        break
      }
    }
    if position > label_start {
      labels.push((label_start, position))
    }
    if text.get_char(position) == Some('.') {
      position = position + 1
      continue
    }
    break
  }
  if labels.length() < 2 {
    return None
  }
  // The match ends at the last label's final alphanumeric, so a trailing dot or
  // dash after the domain stays outside the link.
  let last = labels[labels.length() - 1]
  let end_pos = last.1
  if !is_alnum(text.get_char(end_pos - 1).unwrap_or(' ')) {
    return None
  }
  if end_pos < text.length() && is_word_or_dash(text.get_char(end_pos).unwrap_or(' ')) {
    return None
  }
  let address = text[index:end_pos].to_owned()
  Some({ start: index, end: end_pos, href: "mailto:" + address })
}

///|
fn is_domain_label_start(c : Char) -> Bool {
  is_alnum(c) || c == '_' || c == '-'
}

///|
/// Match `scheme://…` or `www.…` at `index`, then apply marked's backpedal.
fn url_at(text : String, index : Int) -> AutoLink? {
  let lower = ascii_lower(text[index:].to_owned())
  if lower.has_prefix("mailto:") || lower.has_prefix("xmpp:") {
    return scheme_address_at(text, index)
  }
  let scheme = if lower.has_prefix("https://") {
    "https://"
  } else if lower.has_prefix("http://") {
    "http://"
  } else if lower.has_prefix("ftp://") {
    "ftp://"
  } else if lower.has_prefix("www.") {
    "www."
  } else {
    return None
  }
  let mut position = index + scheme.length()
  // `(?:[a-zA-Z0-9\-]+\.?)+`: at least one ASCII host label.
  let host_start = position
  let mut labels = 0
  while position < text.length() {
    let label_start = position
    while position < text.length() {
      let c = text.get_char(position).unwrap_or(' ')
      if is_alnum(c) || c == '-' {
        position = position + 1
      } else {
        break
      }
    }
    if position > label_start {
      labels = labels + 1
      if text.get_char(position) == Some('.') {
        position = position + 1
        continue
      }
    }
    break
  }
  if labels == 0 || position == host_start {
    return None
  }
  while position < text.length() {
    let c = text.get_char(position).unwrap_or(' ')
    if is_js_space(c) || c == '<' {
      break
    }
    position = position + 1
  }
  if position == index + scheme.length() {
    return None
  }
  let raw = text[index:position].to_owned()
  let trimmed = backpedal(raw)
  if trimmed.length() == 0 {
    return None
  }
  let end = index + trimmed.length()
  let href = if scheme == "www." {
    "http://" + trimmed
  } else {
    trimmed
  }
  Some({ start: index, end, href })
}

///|
/// The longest prefix of `text` matched by marked's `_backpedal` pattern:
/// ordinary runs, balanced-parenthesis groups, and punctuation runs that do not
/// reach the end. An `&word;` entity stops the match so the entity survives.
fn backpedal(text : String) -> String {
  let mut position = 0
  while position < text.length() {
    let c = text.get_char(position).unwrap_or(' ')
    if !is_punct_trim(c) && c != '(' && c != '&' {
      // An ordinary run.
      let mut next = position
      while next < text.length() {
        let ch = text.get_char(next).unwrap_or(' ')
        if is_punct_trim(ch) || ch == '(' || ch == '&' {
          break
        }
        next = next + 1
      }
      position = next
    } else if c == '(' {
      // `\([^)]*\)`: a group with no closing parenthesis inside.
      let mut next = position + 1
      let mut closed = false
      while next < text.length() {
        let ch = text.get_char(next).unwrap_or(' ')
        if ch == ')' {
          next = next + 1
          closed = true
          break
        }
        next = next + 1
      }
      if !closed {
        break
      }
      position = next
    } else if c == '&' {
      // `&(?![a-zA-Z0-9]+;$)`.
      let mut next = position + 1
      while next < text.length() && is_alnum(text.get_char(next).unwrap_or(' ')) {
        next = next + 1
      }
      if next > position + 1 && text.get_char(next) == Some(';') {
        break
      }
      position = position + 1
    } else {
      // `[?!.,:;*_'"~)]+(?!$)`: a punctuation run that does not reach the end.
      let mut next = position
      while next < text.length() && is_punct_trim(text.get_char(next).unwrap_or(' ')) {
        next = next + 1
      }
      if next >= text.length() {
        break
      }
      position = next
    }
  }
  text[:position].to_owned()
}

///|
/// Every bare autolink in a text run, in order.
fn scan_autolinks(text : String) -> Array[AutoLink] {
  let found : Array[AutoLink] = []
  let mut index = 0
  while index < text.length() {
    let c = text.get_char(index).unwrap_or(' ')
    // A candidate starts at an ASCII letter (scheme, `www.`, `mailto:`) or an
    // email local-part character.
    if is_alnum(c) || c == '.' || c == '_' || c == '+' || c == '-' {
      if is_url_start(text, index) {
        match url_at(text, index) {
          Some(link) => {
            found.push(link)
            index = link.end
            continue
          }
          None => ()
        }
      }
      match email_at(text, index) {
        Some(link) => {
          found.push(link)
          index = link.end
          continue
        }
        None => ()
      }
    }
    index = index + 1
  }
  found
}
