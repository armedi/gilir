///|
/// GFM task-list detection and source-offset collection.
///
/// main reads marked's token tree to map the rendered checkboxes back to the
/// exact `[ ]`/`[x]` character in the user's draft. cmark reports a task marker
/// for a wider set of inputs, so the classification here follows marked's
/// `listIsTask` rule (`^\[[ xX]\][ \t]+\S`) instead of trusting the parser.

///|
priv enum ItemKind {
  /// An ordinary list item.
  Plain
  /// A GFM task item with the given state character.
  Task(state~ : Char, offset~ : Int)
  /// cmark reported a marker that GFM does not define. The bracket pair is
  /// literal text, so its source characters must be kept in the output.
  Literal(prefix_end~ : Int)
}

///|
fn first_block(block : Block) -> Block? {
  match block {
    Blocks(node) => {
      for child in node.v.iter() {
        match child {
          BlankLine(_) | LinkRefDefinition(_) | ExtFootnoteDefinition(_) => ()
          _ => return Some(child)
        }
      }
      None
    }
    BlankLine(_) | LinkRefDefinition(_) | ExtFootnoteDefinition(_) => None
    _ => Some(block)
  }
}

///|
/// Whether the marker line also carries the item's content. marked's task rule
/// needs a non-empty label after `[ ] `, so `- [ ]` and `- [ ] ` are plain text.
fn marker_has_label(item : ListItem) -> Bool {
  match first_block(item.block) {
    Some(block) => {
      let marker_line = match item.ext_task_marker {
        Some(node) => node.meta.loc.first_line.0
        None => return false
      }
      block.meta().loc.first_line.0 == marker_line
    }
    None => false
  }
}

///|
/// Whether the item's content is itself a GFM table. marked only classifies a
/// task when the item starts with text or a paragraph, so a table header that
/// swallowed the marker clears the task flag and the bracket stays literal.
fn item_starts_with_table(item : ListItem, source : String) -> Bool {
  match first_block(item.block) {
    Some(Paragraph(paragraph)) =>
      match paragraph_lines(paragraph.v, source) {
        Some(lines) => find_table(lines) is Some(_)
        None => false
      }
    _ => false
  }
}

///|
fn item_kind(item : ListItem, source : String) -> ItemKind {
  match item.ext_task_marker {
    None => Plain
    Some(marker) => {
      let state = marker.v
      let offset = marker.meta.loc.first_ccode.to_int() + 1
      if offset <= 0 || offset + 1 >= source.length() {
        return Literal(prefix_end=marker.meta.loc.first_ccode.to_int() + 3)
      }
      if source.get_char(offset - 1) != Some('[') ||
        source.get_char(offset + 1) != Some(']') {
        return Literal(prefix_end=marker.meta.loc.first_ccode.to_int() + 3)
      }
      let gfm = state == ' ' || state == 'x' || state == 'X'
      if gfm && marker_has_label(item) && !item_starts_with_table(item, source) {
        Task(state~, offset~)
      } else {
        // The bracket pair stays text; the item's own content starts after it.
        Literal(prefix_end=marker.meta.loc.first_ccode.to_int() + 3)
      }
    }
  }
}

///|
/// The source offset of every GFM task marker's state character. `None` when any
/// marker cannot be aligned exactly, so callers must never offer interactive
/// checkboxes: toggling a guessed index would edit the wrong item.
pub fn task_offsets(source : String) -> Array[Int32]? {
  let doc = @cmark.Doc::from_string(source, strict=false, locs=true)
  task_offsets_of(doc.block, source)
}

///|
fn task_offsets_of(block : Block, source : String) -> Array[Int32]? {
  let offsets : Array[Int32] = []
  if !collect_offsets(block, source, offsets) {
    return None
  }
  Some(offsets)
}

///|
fn collect_offsets(block : Block, source : String, out : Array[Int32]) -> Bool {
  match block {
    List(node) => {
      for item in node.v.items.iter() {
        if item_kind(item.v, source) is Task(state~, offset~) {
          // Alignment is verified against the source itself, not just the
          // parser: a marker that does not sit on the expected bracket and
          // state character means every later index could shift.
          if offset <= 0 || offset + 1 >= source.length() {
            return false
          }
          if source.get_char(offset - 1) != Some('[') ||
            source.get_char(offset) != Some(state) ||
            source.get_char(offset + 1) != Some(']') {
            return false
          }
          if out.length() > 0 && offset <= out[out.length() - 1].to_int() {
            return false
          }
          out.push(offset)
        }
        if !collect_offsets(item.v.block, source, out) {
          return false
        }
      }
      true
    }
    BlockQuote(node) => collect_offsets(node.v.block, source, out)
    // GFM has no footnotes; a definition is rendered as literal text, so its
    // list markers are never checkboxes.
    ExtFootnoteDefinition(_) => true
    Blocks(node) => {
      for child in node.v.iter() {
        if !collect_offsets(child, source, out) {
          return false
        }
      }
      true
    }
    _ => true
  }
}

///|
/// Flip the Nth task marker in `source`, returning the input unchanged when the
/// index is out of range, the alignment failed, or the target is not a marker.
pub fn toggle_task(source : String, index : Int32) -> String {
  let offsets = match task_offsets(source) {
    Some(list) => list
    None => return source
  }
  if index < 0 || index >= offsets.length() {
    return source
  }
  let offset = offsets[index].to_int()
  let current = source.get_char(offset)
  let next = match current {
    Some(' ') => Some('x')
    Some('x') | Some('X') => Some(' ')
    _ => None
  }
  match next {
    None => source
    Some(mark) =>
      source[:offset].to_owned() +
      mark.to_string() +
      source[offset + 1:].to_owned()
  }
}
