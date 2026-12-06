///|
/// A re-serialising HTML sanitizer.
///
/// Main renders Markdown with `marked` and then runs the result through
/// DOMPurify (`USE_PROFILES: {html:true}`, a `FORBID_TAGS` list, a
/// `FORBID_ATTR` list, `ALLOW_DATA_ATTR: false`) before handing the DOM back as
/// `innerHTML`. Its observable contract is therefore: every tag and attribute
/// that DOMPurify would remove is gone, everything else is re-serialised the
/// way a browser serialises it.
///
/// This module reproduces that contract by parsing the raw HTML itself and
/// writing back only the tag and attribute names on the same allowlist, with
/// every value escaped. Nothing here copies input bytes into the output, so a
/// parsing mistake cannot reintroduce markup.

///|
/// The HTML tags DOMPurify's html profile allows after `FORBID_TAGS`, minus
/// `input` (main's hook removes every input marked did not generate) and minus
/// the document wrappers a fragment never keeps.
let allowed_tags : Array[String] = [
  "a", "abbr", "acronym", "address", "area", "article", "aside", "b", "bdi",
  "bdo", "big", "blink", "blockquote", "br", "canvas", "caption", "center",
  "cite", "code", "col", "colgroup", "content", "data", "datalist", "dd",
  "decorator", "del", "details", "dfn", "dialog", "dir", "div", "dl", "dt",
  "element", "em", "fieldset", "figcaption", "figure", "font", "footer", "h1",
  "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr", "i", "ins", "kbd",
  "label", "legend", "li", "main", "map", "mark", "marquee", "menu", "menuitem",
  "meter", "nav", "nobr", "ol", "optgroup", "output", "p", "pre", "progress",
  "q", "rp", "rt", "ruby", "s", "samp", "search", "section", "shadow", "slot",
  "small", "spacer", "span", "strike", "strong", "sub", "summary", "sup",
  "table", "tbody", "td", "template", "tfoot", "th", "thead", "time", "tr",
  "track", "tt", "u", "ul", "var", "wbr",
]

///|
/// Attributes DOMPurify's html profile allows, minus `FORBID_ATTR` and minus
/// `data-*` (which `ALLOW_DATA_ATTR: false` drops).
let allowed_attrs : Array[String] = [
  "accept", "action", "align", "alt", "autocapitalize", "autocomplete",
  "autopictureinpicture", "autoplay", "bgcolor", "border", "capture",
  "cellpadding", "cellspacing", "checked", "cite", "class", "clear", "color",
  "cols", "colspan", "command", "commandfor", "controls", "controlslist",
  "coords", "crossorigin", "datetime", "decoding", "default", "dir", "disabled",
  "disablepictureinpicture", "disableremoteplayback", "download", "draggable",
  "enctype", "enterkeyhint", "exportparts", "face", "for", "headers", "height",
  "hidden", "high", "href", "hreflang", "id", "inert", "inputmode", "integrity",
  "ismap", "kind", "label", "lang", "list", "loading", "loop", "low", "max",
  "maxlength", "media", "method", "min", "minlength", "multiple", "muted",
  "name", "nonce", "noshade", "novalidate", "nowrap", "open", "optimum", "part",
  "pattern", "placeholder", "playsinline", "popover", "popovertarget",
  "popovertargetaction", "preload", "pubdate", "radiogroup", "readonly", "rel",
  "required", "rev", "reversed", "role", "rows", "rowspan", "scope", "selected",
  "shape", "size", "sizes", "slot", "span", "spellcheck", "srclang", "start",
  "src", "step", "summary", "tabindex", "title", "translate", "type", "usemap",
  "valign", "value", "width", "wrap", "xmlns",
]

///|
/// Attributes whose value is not a URI, so DOMPurify never tests the scheme.
let uri_safe_attrs : Array[String] = [
  "alt", "class", "for", "id", "label", "name", "pattern", "placeholder",
  "role", "summary", "title", "value", "xmlns",
]

///|
/// Tags the browser serialises without an end tag.
let void_tags : Array[String] = ["area", "br", "col", "hr", "track", "wbr"]

///|
/// Start tags that end an `<svg>`/`<math>` integration point, per the HTML
/// parser's "foreign content" breakout list.
let breakout_tags : Array[String] = [
  "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl",
  "dt", "em", "embed", "h1", "h2", "h3", "h4", "h5", "h6", "head", "hr", "i",
  "img", "li", "listing", "menu", "meta", "nobr", "ol", "p", "pre", "ruby",
  "s", "small", "span", "strong", "strike", "sub", "sup", "table", "tt", "u",
  "ul", "var",
]

///|
/// Tags whose contents the browser consumes as raw text (RCDATA for
/// `textarea`), so no markup inside them is ever parsed.
fn raw_text_tag(name : String) -> Bool {
  match name {
    "script" | "style" | "xmp" | "iframe" | "noembed" | "noframes" | "title" |
    "plaintext" | "textarea" => true
    _ => false
  }
}

///|
/// `FORBID_CONTENTS` minus the raw-text tags and the foreign roots: removing
/// these elements takes their whole subtree with them.
fn drop_contents_tag(name : String) -> Bool {
  match name {
    "annotation-xml" | "audio" | "colgroup" | "desc" | "foreignobject" | "head" |
    "mi" | "mn" | "mo" | "ms" | "mtext" | "noscript" | "selectedcontent" |
    "video" => true
    _ => false
  }
}

///|
fn element_in(name : String, names : Array[String]) -> Bool {
  let mut found = false
  for candidate in names {
    if candidate == name {
      found = true
      break
    }
  }
  found
}

///|
fn ascii_alpha(c : Char) -> Bool {
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

///|
fn tag_name_char(c : Char) -> Bool {
  !(c == '\t' || c == '\n' || c == '\u{000C}' || c == '\r' || c == ' ' ||
    c == '/' || c == '>')
}

///|
priv struct Sanitizer {
  raw : String
  mut pos : Int
}

///|
fn ascii_lower_char(c : Char) -> Char {
  if c >= 'A' && c <= 'Z' {
    (c.to_int() + 32).unsafe_to_char()
  } else {
    c
  }
}

///|
/// A text run ends at the next `<`, or at the end of the fragment.
fn Sanitizer::next_lt(self : Sanitizer) -> Int {
  let mut index = self.pos
  while index < self.raw.length() {
    if self.raw.get_char(index) == Some('<') {
      break
    }
    index = index + 1
  }
  index
}

///|
fn Sanitizer::take_text(self : Sanitizer) -> String {
  let end = self.next_lt()
  let text = self.raw[self.pos:end].to_owned()
  self.pos = end
  text
}

///|
/// Find `</name` followed by an allowed delimiter. Case-insensitive, exactly
/// the browser's raw-text close rule.
fn Sanitizer::find_close(self : Sanitizer, name : String) -> Int32? {
  let mut index = self.pos
  while index < self.raw.length() {
    if self.raw.get_char(index) == Some('<') &&
      self.raw.get_char(index + 1) == Some('/') {
      let mut matched = true
      let mut offset = 0
      for c in name {
        match self.raw.get_char(index + 2 + offset) {
          Some(actual) =>
            if ascii_lower_char(actual) != c {
              matched = false
              break
            }
          None => {
            matched = false
            break
          }
        }
        offset = offset + 1
      }
      if matched {
        match self.raw.get_char(index + 2 + name.length()) {
          Some(c) =>
            if c == '\t' ||
              c == '\n' ||
              c == '\u{000C}' ||
              c == '\r' ||
              c == ' ' ||
              c == '/' ||
              c == '>' {
              return Some(index)
            }
          None => return Some(index)
        }
      }
    }
    index = index + 1
  }
  None
}

///|
/// Skip to just past the next `>`, for a bogus comment or a declaration.
fn Sanitizer::skip_to_gt(self : Sanitizer) -> Unit {
  while self.pos < self.raw.length() {
    let c = self.raw.get_char(self.pos).unwrap_or('>')
    self.pos = self.pos + 1
    if c == '>' {
      return
    }
  }
}

///|
priv struct RawAttr {
  name : String
  value : String
}

///|
fn Sanitizer::skip_spaces(self : Sanitizer) -> Unit {
  while self.pos < self.raw.length() {
    let c = self.raw.get_char(self.pos).unwrap_or('x')
    if c == '\t' || c == '\n' || c == '\u{000C}' || c == '\r' || c == ' ' {
      self.pos = self.pos + 1
    } else {
      break
    }
  }
}

///|
/// Parse a start tag's attributes. `self.pos` is just past the tag name.
fn Sanitizer::attributes(self : Sanitizer) -> (Array[RawAttr], Bool) {
  let attrs : Array[RawAttr] = []
  let mut self_closing = false
  while self.pos < self.raw.length() {
    self.skip_spaces()
    match self.raw.get_char(self.pos) {
      None => break
      Some('>') => {
        self.pos = self.pos + 1
        break
      }
      Some('/') =>
        if self.raw.get_char(self.pos + 1) == Some('>') {
          self.pos = self.pos + 2
          self_closing = true
          break
        } else {
          self.pos = self.pos + 1
        }
      Some(_) => {
        let name_start = self.pos
        while self.pos < self.raw.length() {
          let c = self.raw.get_char(self.pos).unwrap_or('>')
          if c == '\t' ||
            c == '\n' ||
            c == '\u{000C}' ||
            c == '\r' ||
            c == ' ' ||
            c == '/' ||
            c == '>' ||
            c == '=' {
            break
          }
          self.pos = self.pos + 1
        }
        if self.pos == name_start {
          self.pos = self.pos + 1
          continue
        }
        let name = ascii_lower(self.raw[name_start:self.pos].to_owned())
        self.skip_spaces()
        let mut value = ""
        if self.raw.get_char(self.pos) == Some('=') {
          self.pos = self.pos + 1
          self.skip_spaces()
          match self.raw.get_char(self.pos) {
            Some(quote) if quote == '"' || quote == '\'' => {
              self.pos = self.pos + 1
              let value_start = self.pos
              while self.pos < self.raw.length() &&
                self.raw.get_char(self.pos) != Some(quote) {
                self.pos = self.pos + 1
              }
              value = self.raw[value_start:self.pos].to_owned()
              if self.pos < self.raw.length() {
                // Skip the closing quote.
                self.pos = self.pos + 1
              }
            }
            Some(_) => {
              let value_start = self.pos
              while self.pos < self.raw.length() {
                let c = self.raw.get_char(self.pos).unwrap_or('>')
                if c == '\t' ||
                  c == '\n' ||
                  c == '\u{000C}' ||
                  c == '\r' ||
                  c == ' ' ||
                  c == '>' {
                  break
                }
                self.pos = self.pos + 1
              }
              value = self.raw[value_start:self.pos].to_owned()
            }
            None => ()
          }
        }
        let mut duplicate = false
        for existing in attrs {
          if existing.name == name {
            duplicate = true
            break
          }
        }
        if !duplicate {
          attrs.push({ name, value })
        }
      }
    }
  }
  (attrs, self_closing)
}

///|
fn truncate_js(value : String) -> String {
  let mut start = 0
  let mut end = value.length()
  while start < end {
    match value.get_char(start) {
      Some(c) if is_js_space(c) => start = start + 1
      _ => break
    }
  }
  while end > start {
    match value.get_char(end - 1) {
      Some(c) if is_js_space(c) => end = end - 1
      _ => break
    }
  }
  value[start:end].to_owned()
}

///|
fn breakout_value(value : String) -> Bool {
  let lower = ascii_lower(value)
  if lower.contains("-->") || lower.contains("--!>") || lower.contains("]>") {
    return true
  }
  for name in [
    "style", "script", "title", "xmp", "textarea", "noscript", "iframe",
    "noembed", "noframes",
  ] {
    if lower.contains("</" + name) {
      return true
    }
  }
  false
}

///|
/// Filter and serialise one open tag's attributes, then apply the anchor
/// hardening hook main installs.
fn sanitize_attrs(tag : String, attrs : Array[RawAttr]) -> Array[(String, String)] {
  let kept : Array[(String, String)] = []
  for attr in attrs {
    let name = attr.name
    let allowed = element_in(name, allowed_attrs) ||
      (name.has_prefix("aria-") && aria_name(name))
    if !allowed {
      continue
    }
    // DOMPurify's clobber check needs a live DOM; dropping them always is the
    // documented, safe choice for a pure renderer.
    if name == "id" || name == "name" {
      continue
    }
    if name == "for" && tag != "label" && tag != "output" {
      continue
    }
    let decoded = decode_entities(attr.value)
    let value = if name == "value" { decoded } else { truncate_js(decoded) }
    if breakout_value(value) {
      continue
    }
    if !element_in(name, uri_safe_attrs) && value.length() > 0 {
      if !uri_allowed(value) {
        continue
      }
    }
    kept.push((name, value))
  }
  if tag == "a" {
    anchor_policy(kept)
  }
  kept
}

///|
fn aria_name(name : String) -> Bool {
  if name.length() <= 5 {
    return false
  }
  for c in name[5:].to_owned() {
    let ok = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '_' ||
      c == '-'
    if !ok {
      return false
    }
  }
  true
}

///|
/// DOMPurify's `afterSanitizeAttributes` anchor branch: keep `href`, give an
/// http(s) link `target="_blank"`, drop `target` otherwise, and always set
/// `rel`.
fn anchor_policy(attrs : Array[(String, String)]) -> Unit {
  let mut href : (String, String)? = None
  for pair in attrs {
    if pair.0 == "href" {
      href = Some(pair)
      break
    }
  }
  let target_index : Int? = attrs.search_by(fn(pair) { pair.0 == "target" })
  match (href, target_index) {
    (Some(pair), Some(index)) =>
      if is_http_href(pair.1) {
        attrs[index] = ("target", "_blank")
      } else {
        let _ = attrs.remove(index)
      }
    (Some(pair), None) =>
      if is_http_href(pair.1) {
        attrs.push(("target", "_blank"))
      }
    (None, Some(index)) => {
      let _ = attrs.remove(index)
    }
    (None, None) => ()
  }
  match attrs.search_by(fn(pair) { pair.0 == "rel" }) {
    Some(index) => attrs[index] = ("rel", "noopener noreferrer")
    None => attrs.push(("rel", "noopener noreferrer"))
  }
}

///|
fn decode_entities(value : String) -> String {
  let buf = StringBuilder()
  @char.utf_16_clean_unref(buf, value, first=0, last=value.length() - 1)
}

///|
fn write_open_tag(ctx : Context, name : String, attrs : Array[(String, String)]) -> Unit {
  let out = StringBuilder()
  out.write_char('<')
  out.write_string(name)
  for pair in attrs {
    out.write_char(' ')
    out.write_string(pair.0)
    out.write_string("=\"")
    escape_attr(out, pair.1)
    out.write_char('"')
  }
  out.write_char('>')
  ctx.markup(out.to_string())
}

///|
fn write_close_tag(ctx : Context, name : String) -> Unit {
  if element_in(name, void_tags) {
    return
  }
  ctx.markup("</" + name + ">")
}

///|
/// Write one sanitized text run: the browser decodes the source's character
/// references and re-encodes only `&`, `<`, `>`.
fn sanitize_text(ctx : Context, text : String) -> Unit {
  if text.length() == 0 {
    return
  }
  let decoded = decode_entities(text)
  if decoded.length() == 0 {
    return
  }
  let out = StringBuilder()
  escape_text(out, decoded)
  ctx.write(out.to_string())
  match ctx.tap {
    Some(tap) => tap.write_string(decoded)
    None => ()
  }
}

///|
/// Open a tag whose content is dropped or kept inert.
fn enter_raw(ctx : Context, name : String, keep : Bool, self_closing : Bool) -> Unit {
  // A `/` before `>` is ignored on HTML raw-text elements, so `<script/>` still
  // opens the element.
  let _ = self_closing
  if keep {
    ctx.mode = RawText(Keep, name)
  } else {
    ctx.mode = RawText(Drop, name)
  }
}

///|
/// The open tag of a dropped or foreign element: no output, but the element's
/// contents must not escape either. In a browser fragment parse the element
/// stays open past the end of its Markdown block, so only its own end tag (or a
/// foreign-content breakout) closes it.
fn enter_dropped(ctx : Context, name : String, foreign : Bool, self_closing : Bool) -> Unit {
  if self_closing && foreign {
    // `<svg/>` opens nothing.
    return
  }
  ctx.mode = Dropped(name, 0, foreign)
}

///|
fn sanitize(ctx : Context, raw : String) -> Unit {
  let state : Sanitizer = { raw, pos: 0 }
  let implicit_bodies : Array[String] = []
  while state.pos < raw.length() {
    match ctx.mode {
      RawText(mode, name) =>
        match state.find_close(name) {
          Some(index) => {
            let body = raw[state.pos:index].to_owned()
            state.pos = index
            match mode {
              Keep => sanitize_text(ctx, body)
              Drop => ()
            }
            // Consume the closing tag itself.
            state.skip_to_gt()
            ctx.mode = Normal
            flush_kept_buffer(ctx)
          }
          None => {
            let body = raw[state.pos:].to_owned()
            state.pos = raw.length()
            match mode {
              Keep => sanitize_text(ctx, body)
              Drop => ()
            }
          }
        }
      Dropped(name, depth, foreign) => {
        if raw.get_char(state.pos) != Some('<') {
          state.pos = state.next_lt()
          continue
        }
        match raw.get_char(state.pos + 1) {
          Some('/') => {
            let name_start = state.pos + 2
            let mut index = name_start
            while index < raw.length() && tag_name_char(raw.get_char(index).unwrap_or('>')) {
              index = index + 1
            }
            let closing = ascii_lower(raw[name_start:index].to_owned())
            state.skip_to_gt()
            if closing == name {
              if depth == 0 {
                ctx.mode = Normal
              } else {
                ctx.mode = Dropped(name, depth - 1, foreign)
              }
            }
          }
          Some(c) if ascii_alpha(c) => {
            if foreign && element_in(tag_name_at(raw, state.pos), breakout_tags) {
              ctx.mode = Normal
              continue
            }
            let (tag, self_closing, _) = read_tag(raw, state.pos)
            if tag == name && !self_closing {
              ctx.mode = Dropped(name, depth + 1, foreign)
            }
            // Advance past the tag without writing anything.
            let end = tag_end(raw, state.pos)
            state.pos = end
          }
          _ => {
            state.pos = state.pos + 1
          }
        }
      }
      Normal =>
        if raw.get_char(state.pos) != Some('<') {
          let text = state.take_text()
          sanitize_text(ctx, text)
        } else {
          match raw.get_char(state.pos + 1) {
            Some('!') =>
              if raw.get_char(state.pos + 2) == Some('-') &&
                raw.get_char(state.pos + 3) == Some('-') {
                // Comment. `<!-->`, `<!--->`, `-->` and `--!>` all end one.
                state.pos = state.pos + 4
                if raw.get_char(state.pos) == Some('>') {
                  state.pos = state.pos + 1
                } else if raw.get_char(state.pos) == Some('-') &&
                  raw.get_char(state.pos + 1) == Some('>') {
                  state.pos = state.pos + 2
                } else {
                  let mut index = state.pos
                  let mut done = false
                  while index < raw.length() {
                    if raw.get_char(index) == Some('-') &&
                      raw.get_char(index + 1) == Some('-') {
                      if raw.get_char(index + 2) == Some('>') {
                        state.pos = index + 3
                        done = true
                        break
                      }
                      if raw.get_char(index + 2) == Some('!') &&
                        raw.get_char(index + 3) == Some('>') {
                        state.pos = index + 4
                        done = true
                        break
                      }
                    }
                    index = index + 1
                  }
                  if !done {
                    state.pos = raw.length()
                  }
                }
              } else {
                state.skip_to_gt()
              }
            Some('?') => state.skip_to_gt()
            Some('/') =>
              if raw.get_char(state.pos + 2) is Some(c) && ascii_alpha(c) {
                let name_start = state.pos + 2
                let mut index = name_start
                while index < raw.length() &&
                  tag_name_char(raw.get_char(index).unwrap_or('>')) {
                  index = index + 1
                }
                let name = ascii_lower(raw[name_start:index].to_owned())
                state.skip_to_gt()
                // An end tag with no matching open tag is harmless, but it must
                // not close a sanitizer-opened raw-text mode.
                if name == "br" {
                  // A browser turns a stray `</br>` into a `<br>`.
                  ctx.markup("<br>")
                } else if element_in(name, allowed_tags) {
                  if name == "thead" || name == "tbody" || name == "tfoot" {
                    match implicit_bodies.search_by(fn(open) { open == name }) {
                      Some(index) => {
                        let _ = implicit_bodies.remove(index)
                      }
                      None => ()
                    }
                  }
                  if name == "table" {
                    match implicit_bodies.search_by(fn(open) { open == "table" }) {
                      Some(index) => {
                        let _ = implicit_bodies.remove(index)
                        match implicit_bodies.search_by(fn(open) { open == "tbody" }) {
                          Some(body) => {
                            let _ = implicit_bodies.remove(body)
                            ctx.markup("</tbody>")
                          }
                          None => ()
                        }
                      }
                      None => ()
                    }
                  }
                  write_close_tag(ctx, name)
                }
              } else {
                ctx.markup("&lt;")
                state.pos = state.pos + 1
              }
            Some(c) if ascii_alpha(c) => {
              let name_start = state.pos + 1
              let mut index = name_start
              while index < raw.length() && tag_name_char(raw.get_char(index).unwrap_or('>')) {
                index = index + 1
              }
              let name = ascii_lower(raw[name_start:index].to_owned())
              state.pos = index
              let (attrs, self_closing) = state.attributes()
              if raw_text_tag(name) {
                let keep = name == "textarea"
                enter_raw(ctx, name, keep, self_closing)
              } else if name == "svg" || name == "math" {
                enter_dropped(ctx, name, true, self_closing)
              } else if drop_contents_tag(name) {
                enter_dropped(ctx, name, false, self_closing)
              } else if element_in(name, allowed_tags) {
                if (name == "tr" || name == "td" || name == "th") &&
                  implicit_bodies.contains("table") &&
                  !implicit_bodies.contains("tbody") &&
                  !implicit_bodies.contains("thead") &&
                  !implicit_bodies.contains("tfoot") {
                  ctx.markup("<tbody>")
                  implicit_bodies.push("tbody")
                }
                write_open_tag(ctx, name, sanitize_attrs(name, attrs))
                // A `/` on a non-void HTML element is ignored; the element
                // stays open. Only void tags have no content.
                if name == "table" {
                  // Rows written directly inside a `<table>` get an implicit
                  // `<tbody>`; track the open table so `<tr>` can tell.
                  implicit_bodies.push(name)
                } else if (name == "thead" || name == "tbody" || name == "tfoot") &&
                  implicit_bodies.contains("table") {
                  implicit_bodies.push(name)
                } else if name == "pre" && raw.get_char(state.pos) == Some('\n') {
                  // The HTML parser drops one newline right after `<pre>`.
                  state.pos = state.pos + 1
                }
              } else {
                // Unwrapped: the tag disappears, its contents stay.
              }
            }
            _ => {
              ctx.markup("&lt;")
              state.pos = state.pos + 1
            }
          }
        }
    }
  }
}

///|
/// Release the buffer kept for a `<textarea>`: it holds already-escaped text and
/// markup, so it is written verbatim once the element ends.
fn flush_kept_buffer(ctx : Context) -> Unit {
  if ctx.hidden.is_empty() {
    return
  }
  let flushed = strip_placeholders(ctx.hidden.to_string())
  ctx.hidden.reset()
  ctx.out.write_string(flushed)
}

///|
fn tag_name_at(raw : String, pos : Int) -> String {
  let mut index = pos + 1
  while index < raw.length() && tag_name_char(raw.get_char(index).unwrap_or('>')) {
    index = index + 1
  }
  ascii_lower(raw[pos + 1:index].to_owned())
}

///|
/// Locate the `>` that ends the tag starting at `pos`, respecting quoted
/// attribute values.
fn tag_end(raw : String, pos : Int) -> Int {
  let mut index = pos + 1
  let mut quote : Char? = None
  while index < raw.length() {
    let c = raw.get_char(index).unwrap_or('>')
    match quote {
      Some(q) =>
        if c == q {
          quote = None
        }
      None =>
        if c == '"' || c == '\'' {
          quote = Some(c)
        } else if c == '>' {
          return index + 1
        }
    }
    index = index + 1
  }
  raw.length()
}

///|
fn read_tag(raw : String, pos : Int) -> (String, Bool, Array[RawAttr]) {
  let mut index = pos + 1
  while index < raw.length() && tag_name_char(raw.get_char(index).unwrap_or('>')) {
    index = index + 1
  }
  let name = ascii_lower(raw[pos + 1:index].to_owned())
  let state : Sanitizer = { raw, pos: index }
  let (attrs, self_closing) = state.attributes()
  (name, self_closing, attrs)
}

///|
/// Remove the `\u{0}k\u{0}` checkbox placeholders from a kept raw-text buffer.
fn strip_placeholders(text : String) -> String {
  let out = StringBuilder()
  let mut index = 0
  while index < text.length() {
    if text.get_char(index) == Some('\u{0}') {
      // Skip the sentinel and the decimal digits that follow it.
      index = index + 1
      while index < text.length() {
        match text.get_char(index) {
          Some(c) if c >= '0' && c <= '9' => index = index + 1
          _ => break
        }
      }
      if text.get_char(index) == Some('\u{0}') {
        index = index + 1
      }
      continue
    }
    match text.get_char(index) {
      Some(c) => out.write_char(c)
      None => ()
    }
    index = index + 1
  }
  out.to_string()
}


