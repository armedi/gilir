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
/// main computes a checkbox label from the rendered text.
fn Context::markup(self : Context, text : String) -> Unit {
  self.write(text)
  if text.contains("\n") {
    match self.tap {
      Some(tap) => tap.write_char(' ')
      None => ()
    }
  }
}

///|
fn Context::raw_html(self : Context, text : String) -> Unit {
  match self.mode {
    Normal => sanitize(self, text)
    _ => ()
  }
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
