///|
/// The render state shared by the block and inline writers.
///
/// `out` is the visible output; `hidden` is the buffer for an RCDATA element
/// (`<textarea>`) whose contents must survive sanitization but stay inert. The
/// `mode` gate decides which of the two a write reaches, so generated markup
/// and sanitized raw HTML go through the same one-way gate: once a `script`,
/// `style` or `svg` opens, nothing generated or raw can escape it.
priv enum Mode {
  Normal
  /// An open raw-text element: its mode and its lowercase name.
  RawText(RawTextMode, String)
  /// A dropped subtree: the lowercase name, the open-nesting depth and whether
  /// it is a foreign (`svg`/`math`) root that a breakout tag closes.
  Dropped(String, Int, Bool)
}

///|
priv enum RawTextMode {
  /// Content is discarded (`script`, `style`, `iframe`, ...).
  Drop
  /// Content is kept as inert, escaped text (`textarea`).
  Keep
}

///|
priv struct Checkbox {
  checked : Bool
  label : String
  /// The source offset the checkbox was rendered from, checked against the
  /// collected offsets before any checkbox is made interactive.
  offset : Int
}

///|
priv struct Context {
  doc : Doc
  source : String
  mut out : StringBuilder
  hidden : StringBuilder
  mut mode : Mode
  /// Text of the innermost task item being rendered, for its checkbox label.
  /// `None` inside a nested list, so a child list never joins the parent label.
  mut tap : StringBuilder?
  /// Reserved in document order before an item's body is rendered, so a nested
  /// task list cannot take its parent's index.
  checkboxes : Array[Checkbox?]
  mut li_count : Int
  /// Non-zero inside link text, where marked does not autolink bare URLs.
  mut in_link : Int
  /// Set while rendering text whose first run carries the block-breaking NBSP
  /// marker, which must not reach the output.
  mut skip_lead_nbsp : Bool
  /// A loose task item writes its checkbox inside the first `<p>`.
  mut checkbox_slot : Int?
}

///|
fn Context::write(self : Context, text : String) -> Unit {
  match self.mode {
    Normal => self.out.write_string(text)
    RawText(Keep, _) => self.hidden.write_string(text)
    _ => ()
  }
}

///|
/// Generated markup. A newline also becomes a space on the label tap, because
/// main computes a checkbox label from the rendered text. Inside a kept
/// `<textarea>` the markup is inert RCDATA, so its `<`/`>` must be escaped
/// instead of being written as live HTML.
fn Context::markup(self : Context, text : String) -> Unit {
  match self.mode {
    RawText(Keep, _) => {
      let escaped = StringBuilder()
      for c in text {
        match c {
          '<' => escaped.write_string("&lt;")
          '>' => escaped.write_string("&gt;")
          _ => escaped.write_char(c)
        }
      }
      self.hidden.write_string(escaped.to_string())
    }
    _ => self.write(text)
  }
  if text.contains("\n") {
    match self.tap {
      Some(tap) => tap.write_char(' ')
      None => ()
    }
  }
}

///|
/// A source text run that must be escaped but not autolinked or re-parsed.
fn Context::escape_text_write(self : Context, text : String) -> Unit {
  if text.length() == 0 {
    return
  }
  self.write(escape_text_to_string(text))
  match self.tap {
    Some(tap) => tap.write_string(text)
    None => ()
  }
}

///|
/// Flush a kept `<textarea>` buffer. Declared here so the block writer can close
/// an unclosed RCDATA element at the end of the document, while the sanitizer
/// owns the buffer's contents.
fn Context::flush_kept(self : Context) -> Unit {
  if self.mode is RawText(Keep, _) {
    self.mode = Normal
    flush_kept_buffer(self)
  }
}

///|
fn Context::raw_html(self : Context, text : String) -> Unit {
  // Raw HTML arrives in pieces (inline runs, HTML-block lines). A piece that
  // arrives inside a raw-text or dropped mode still has to be parsed: it may
  // contain the closing tag that ends the mode.
  sanitize(self, text)
}

///|
/// Write a wrapper's open tag through the gate, reporting whether it landed.
/// A wrapper opened before a dropping element must still close: DOMPurify
/// removes the element, not the `<p>` the browser had already opened.
fn Context::wrapper_open(self : Context, tag : String) -> Bool {
  let visible = match self.mode {
    Normal => true
    _ => false
  }
  self.write(tag)
  if tag.contains("\n") {
    match self.tap {
      Some(tap) => tap.write_char(' ')
      None => ()
    }
  }
  visible
}

///|
/// Close a wrapper. A wrapper that was visible before a dropping element is
/// always closed; one opened inside the drop is not, because the browser never
/// created it.
fn Context::wrapper_close(self : Context, tag : String, visible : Bool) -> Unit {
  match self.mode {
    Normal => self.markup(tag)
    _ =>
      if visible {
        self.out.write_string(tag)
        match self.tap {
          Some(tap) => tap.write_char(' ')
          None => ()
        }
      }
  }
}

///|
/// End of a raw HTML block. An unclosed `<svg>`/`<math>` closes at the block
/// boundary, but an unclosed `script`/`video`/... stays open, as it does in the
/// browser's DOM after a fragment parse.
fn Context::html_block_end(self : Context) -> Unit {
  match self.mode {
    Dropped(_, _, true) => self.mode = Normal
    _ => ()
  }
}
