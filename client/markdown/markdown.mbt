///|
/// Safe Markdown rendering for the dashboard.
///
/// Main renders Markdown with `marked` (GFM, `breaks: true`) and then sanitizes
/// the result with DOMPurify, so raw HTML is interpreted when it is allowed and
/// removed when it is not. This module reproduces that pipeline: cmark parses
/// the document, the block and inline writers emit the same markup marked does,
/// and raw HTML goes through `sanitize.mbt`, a re-serialising sanitizer built on
/// the same DOMPurify allowlist.
///
/// GFM task lists keep their source offsets, so a checkbox click flips the
/// character in the user's own draft instead of re-parsing the rendered DOM.
using @cmark {
  type Doc,
  type Block,
  type Inline,
  type ListItem,
}

///|
/// Render Markdown to HTML. With `interactive`, GFM task-list checkboxes are
/// enabled and carry the index of their source marker so a click can toggle the
/// draft; otherwise they are disabled. A source whose markers cannot all be
/// mapped fails closed: every checkbox in the render is read-only.
pub fn render(source : String, interactive~ : Bool = false) -> String {
  if source.trim().length() == 0 {
    return ""
  }
  let doc = @cmark.Doc::from_string(source, strict=false, locs=true)
  render_doc(doc, source, interactive)
}

///|
/// Render a parsed document. Exposed for tests that need to compare the
/// offsets the renderer collected against a differently parsed document.
pub fn render_doc(doc : Doc, source : String, interactive : Bool) -> String {
  let offsets = task_offsets_of(doc.block, source)
  let blank = StringBuilder()
  let ctx : Context = {
    doc,
    source,
    out: StringBuilder(),
    hidden: blank,
    mode: Normal,
    tap: None,
    checkboxes: [],
    li_count: 0,
    in_link: 0,
    skip_lead_nbsp: false,
    checkbox_slot: None,
  }
  render_block(ctx, doc.block, tight=false)
  // An unclosed `<textarea>` keeps the rest of the document as inert text.
  ctx.flush_kept()
  let count = ctx.checkboxes.length()
  // Fail closed unless every rendered checkbox has the offset it was rendered
  // from: equal lengths alone would let a renderer/collector disagreement shift
  // an index and toggle the wrong source character.
  let aligned = match offsets {
    Some(list) =>
      list.length() == count &&
      {
        let mut same = true
        let mut index = 0
        while index < list.length() {
          match ctx.checkboxes[index] {
            Some(box) =>
              if box.offset != list[index] {
                same = false
                break
              }
            None => {
              same = false
              break
            }
          }
          index = index + 1
        }
        same
      }
    None => false
  }
  let enabled = interactive && aligned
  finalize(ctx.out.to_string(), ctx.checkboxes, enabled)
}

///|
fn finalize(markup : String, checkboxes : Array[Checkbox?], interactive : Bool) -> String {
  let out = StringBuilder()
  let mut index = 0
  while index < markup.length() {
    if markup.get_char(index) == Some('\u{0}') {
      let start = index + 1
      let mut end = start
      while end < markup.length() {
        match markup.get_char(end) {
          Some(c) if c >= '0' && c <= '9' => end = end + 1
          _ => break
        }
      }
      if end > start && markup.get_char(end) == Some('\u{0}') {
        let raw = markup[start:end].to_owned()
        let slot = string_to_int(raw)
        if slot >= 0 && slot < checkboxes.length() {
          match checkboxes[slot] {
            Some(box) => write_checkbox(out, slot, box, interactive)
            None => ()
          }
        }
        index = end + 1
        continue
      }
    }
    match markup.get_char(index) {
      Some(c) => out.write_char(c)
      None => ()
    }
    index = index + 1
  }
  out.to_string()
}

///|
fn write_checkbox(out : StringBuilder, index : Int, box : Checkbox, interactive : Bool) -> Unit {
  out.write_string("<input type=\"checkbox\" data-task-index=\"")
  out.write_string(index.to_string())
  out.write_string("\"")
  if box.checked {
    out.write_string(" checked=\"\"")
  }
  if interactive {
    out.write_string(" class=\"task-checkbox\"")
  } else {
    out.write_string(" disabled=\"\"")
  }
  if box.label.length() > 0 {
    out.write_string(" aria-label=\"")
    escape_attr(out, box.label)
    out.write_string("\"")
  }
  out.write_string("> ")
}

///|
fn checkbox_placeholder(index : Int) -> String {
  "\u{0}" + index.to_string() + "\u{0}"
}

///|
fn render_block(ctx : Context, block : Block, tight~ : Bool) -> Unit {
  match block {
    BlankLine(_) | LinkRefDefinition(_) => ()
    Blocks(node) => render_run(ctx, node.v.to_array(), tight~)
    // A paragraph or table on its own still goes through the run renderer so a
    // GFM table without leading pipes is recognised.
    Paragraph(_) | ExtTable(_) => render_run(ctx, [block], tight~)
    Heading(node) => {
      let level = if node.v.level < 1 {
        1
      } else if node.v.level > 6 {
        6
      } else {
        node.v.level
      }
      let visible = ctx.wrapper_open("<h" + level.to_string() + ">")
      render_inline(ctx, node.v.inline)
      ctx.wrapper_close("</h" + level.to_string() + ">\n", visible)
    }
    CodeBlock(node) => render_code(ctx, node.v)
    BlockQuote(node) => {
      ctx.markup("<blockquote>\n")
      render_block(ctx, node.v.block, tight=false)
      ctx.markup("</blockquote>\n")
    }
    List(node) => render_list(ctx, node.v)
    ThematicBreak(_) => ctx.markup("<hr>\n")
    HtmlBlock(node) => {
      let raw = StringBuilder()
      let mut first = true
      for line in node.v.0.iter() {
        if !first {
          raw.write_char('\n')
        }
        first = false
        raw.write_string(line.v)
      }
      let text = raw.to_string()
      // `decorate` wraps every `<pre>` that has no code-block wrapper yet, even
      // one that came from raw HTML.
      if is_bare_pre_block(text) {
        ctx.markup("<div class=\"md-code-block\"><div class=\"md-code-head\"><button type=\"button\" class=\"md-code-copy\" aria-label=\"Copy code\">Copy</button></div>")
        ctx.raw_html(text)
        ctx.markup("</div>")
      } else {
        ctx.raw_html(text)
      }
      ctx.html_block_end()
    }
    ExtMathBlock(node) => render_code_like(ctx, node.v)
    ExtFootnoteDefinition(node) => {
      // GFM has no footnotes, so marked renders `[^1]: …` as an ordinary
      // paragraph. Keep the literal label prefix and render the content as
      // inline text; a list cmark found inside the definition stays text, so it
      // never becomes a checkbox.
      let from = footnote_start(node.v, ctx.source)
      let content = node.v.block.meta().loc.first_ccode.to_int()
      let visible = ctx.wrapper_open("<p>")
      if from >= 0 && content >= from && content <= ctx.source.length() {
        // The label line's `[^1]: ` prefix, plus any leading newline the
        // definition's block started after.
        let prefix = ctx.source[from:content].to_owned()
        let mut start = 0
        while start < prefix.length() {
          match prefix.get_char(start) {
            Some('\n') => start = start + 1
            _ => break
          }
        }
        ctx.escape_text_write(prefix[start:].to_owned())
      }
      match first_block(node.v.block) {
        Some(Paragraph(paragraph)) => {
          let end = paragraph.meta.loc.last_ccode.to_int() + 1
          if content >= 0 && end >= content && end <= ctx.source.length() {
            render_sub_inline(ctx, ctx.source[content:end].to_owned())
          }
        }
        _ => {
          // Non-paragraph content (a list, a code block) is literal text.
          let end = node.v.block.meta().loc.last_ccode.to_int() + 1
          if content >= 0 && end >= content && end <= ctx.source.length() {
            render_sub_inline(ctx, ctx.source[content:end].to_owned())
          }
        }
      }
      ctx.wrapper_close("</p>\n", visible)
    }
  }
}

///|
fn render_paragraph(ctx : Context, paragraph : @cmark.BlockParagraph, tight~ : Bool) -> Unit {
  if tight {
    render_inline(ctx, paragraph.inline)
  } else {
    let visible = ctx.wrapper_open("<p>")
    match ctx.checkbox_slot {
      Some(slot) => {
        ctx.checkbox_slot = None
        ctx.write(checkbox_placeholder(slot))
      }
      None => ()
    }
    render_inline(ctx, paragraph.inline)
    ctx.wrapper_close("</p>\n", visible)
  }
}

///|
fn render_code(ctx : Context, block : @cmark.CodeBlock) -> Unit {
  let info = match block.info_string {
    Some(node) => node.v.trim().to_owned()
    None => ""
  }
  let language = match @cmark.CodeBlock::language_of_info_string(info) {
    Some(pair) => pair.0
    None => ""
  }
  let body = StringBuilder()
  let mut first = true
  for line in block.code.iter() {
    if !first {
      body.write_char('\n')
    }
    first = false
    body.write_string(line.v)
  }
  let text = if block.code.length() == 0 {
    ""
  } else {
    body.to_string() + "\n"
  }
  write_code_block(ctx, code_language(language), text)
}

///|
fn render_code_like(ctx : Context, block : @cmark.CodeBlock) -> Unit {
  let info = match block.info_string {
    Some(node) => node.v.trim().to_owned()
    None => ""
  }
  let body = StringBuilder()
  let mut first = true
  for line in block.code.iter() {
    if !first {
      body.write_char('\n')
    }
    first = false
    body.write_string(line.v)
  }
  let text = if block.code.length() == 0 {
    ""
  } else {
    body.to_string() + "\n"
  }
  write_code_block(ctx, info, text)
}

///|
fn code_language(language : String) -> String {
  match @cmark.CodeBlock::language_of_info_string(language + " ") {
    Some(pair) => pair.0
    None => ""
  }
}

///|
/// A code fence's language is a short token; anything else would be rendered as
/// markup and is dropped from the label.
fn valid_language(language : String) -> Bool {
  if language.length() == 0 || language.length() > 32 {
    return false
  }
  for c in language {
    let ok = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '_' ||
      c == '+' ||
      c == '#' ||
      c == '.' ||
      c == '-'
    if !ok {
      return false
    }
  }
  true
}

///|
fn write_code_block(ctx : Context, language : String, text : String) -> Unit {
  let keeps = valid_language(language)
  ctx.markup("<div class=\"md-code-block\"><div class=\"md-code-head\">")
  if keeps {
    ctx.markup("<span class=\"md-code-lang\">")
    ctx.markup(escape_text_to_string(language))
    ctx.markup("</span>")
  }
  let label = if keeps {
    "Copy " + language + " code"
  } else {
    "Copy code"
  }
  ctx.markup("<button type=\"button\" class=\"md-code-copy\" aria-label=\"")
  ctx.markup(escape_attr_to_string(label))
  ctx.markup("\">Copy</button></div>")
  if keeps {
    ctx.markup("<pre class=\"language-" + escape_attr_to_string(language) + "\">")
    ctx.markup("<code class=\"language-" + escape_attr_to_string(language) + "\">")
  } else {
    ctx.markup("<pre><code>")
  }
  // Code text goes to the label tap too: main computes a label from the
  // rendered text, not the head.
  let escaped = StringBuilder()
  escape_text(escaped, text)
  ctx.write(escaped.to_string())
  match ctx.tap {
    Some(tap) => tap.write_string(text)
    None => ()
  }
  ctx.markup("</code></pre></div>\n")
}

///|
fn render_list(ctx : Context, list : @cmark.BlockList) -> Unit {
  let ordered = match list.ty {
    @cmark_base.ListType::Ordered(_, _) => true
    _ => false
  }
  let tag = if ordered { "ol" } else { "ul" }
  let kinds : Array[ItemKind] = []
  let mut contains_task = false
  for item in list.items.iter() {
    let kind = item_kind(item.v, ctx.source)
    if kind is Task(_) {
      contains_task = true
    }
    kinds.push(kind)
  }
  ctx.markup("<" + tag)
  if ordered {
    match list.ty {
      @cmark_base.ListType::Ordered(start, _) =>
        if start != 1 {
          ctx.markup(" start=\"" + start.to_string() + "\"")
        }
      _ => ()
    }
  }
  if contains_task {
    ctx.markup(" class=\"contains-task-list\"")
  }
  ctx.markup(">\n")
  let mut index = 0
  for item in list.items.iter() {
    render_item(ctx, item.v, kinds[index], list.tight)
    index = index + 1
  }
  ctx.markup("</" + tag + ">\n")
}

///|
fn render_item(ctx : Context, item : ListItem, kind : ItemKind, tight : Bool) -> Unit {
  let li_index = ctx.li_count
  ctx.li_count = ctx.li_count + 1
  match kind {
    Task(state~, offset~) => {
      let slot = ctx.checkboxes.length()
      ctx.checkboxes.push(None)
      let saved_tap = ctx.tap
      let tap = StringBuilder()
      ctx.tap = Some(tap)
      ctx.markup("<li class=\"task-list-item\">")
      let first_is_paragraph = match first_block(item.block) {
        Some(Paragraph(_)) => true
        _ => false
      }
      if !tight && first_is_paragraph && !first_block_is_table(ctx, item) {
        ctx.checkbox_slot = Some(slot)
      } else {
        ctx.write(checkbox_placeholder(slot))
      }
      render_block(ctx, item.block, tight~)
      match ctx.checkbox_slot {
        Some(pending) => {
          ctx.checkbox_slot = None
          ctx.write(checkbox_placeholder(pending))
        }
        None => ()
      }
      ctx.tap = saved_tap
      let checked = state == 'x' || state == 'X'
      let label = checkbox_label(tap.to_string(), li_index)
      ctx.checkboxes[slot] = Some({ checked, label, offset })
      ctx.markup("</li>\n")
    }
    Literal(prefix_end~) => {
      ctx.markup("<li>")
      let saved_tap = ctx.tap
      ctx.tap = None
      render_literal_item(ctx, item, prefix_end, tight)
      ctx.tap = saved_tap
      ctx.markup("</li>\n")
    }
    Plain => {
      ctx.markup("<li>")
      render_block(ctx, item.block, tight~)
      ctx.markup("</li>\n")
    }
  }
}

///|
/// A list item cmark reported a marker for but GFM does not define: the source
/// from the `[` through the spaces after it is literal text, then the item's
/// own content follows.
fn render_literal_item(ctx : Context, item : ListItem, prefix_end : Int, tight : Bool) -> Unit {
  let bracket = match item.ext_task_marker {
    Some(node) => {
      let start = node.meta.loc.first_ccode.to_int()
      let end = node.meta.loc.first_ccode.to_int() + 3
      if start >= 0 && end <= ctx.source.length() {
        ctx.source[start:end].to_owned()
      } else {
        "[ ]"
      }
    }
    None => ""
  }
  let blocks = match item.block {
    Blocks(node) => node.v.to_array()
    other => [other]
  }
  if blocks.length() == 0 {
    ctx.write(escape_text_to_string(bracket))
    return
  }
  let mut index = 0
  while index < blocks.length() {
    let first = index == 0
    match blocks[index] {
      Paragraph(node) => {
        // A table owns its lines: the marker text becomes part of the header,
        // exactly as marked lexes the item's content with the bracket still in
        // place.
        if first && literal_table_lines(ctx, node, bracket, prefix_end) is Some(lines) {
          render_lines_run(ctx, lines, tight~)
          index = index + 1
          continue
        }
        let visible = if tight {
          None
        } else {
          Some(ctx.wrapper_open("<p>"))
        }
        if first {
          // The bracket, then the source between it and the item's content.
          ctx.write(escape_text_to_string(bracket))
          let start = node.meta.loc.first_ccode.to_int()
          if start >= prefix_end && start <= ctx.source.length() {
            let gap = ctx.source[prefix_end:start].to_owned()
            if gap.contains("\n") {
              ctx.markup("<br>")
            } else {
              ctx.write(escape_text_to_string(gap))
            }
          } else if start < prefix_end {
            // The marker node already consumed the spaces after the bracket.
            let after = match item.ext_task_marker {
              Some(marker) => marker.meta.loc.last_ccode.to_int() + 1
              None => prefix_end
            }
            if after >= prefix_end && after <= start {
              ctx.write(escape_text_to_string(ctx.source[prefix_end:after].to_owned()))
            }
          }
        }
        render_inline(ctx, node.v.inline)
        match visible {
          Some(open) => ctx.wrapper_close("</p>\n", open)
          None => ()
        }
      }
      other => {
        if first {
          // The bracket is the item's leading text. In a loose item the parser
          // makes it its own paragraph; otherwise it precedes the first block.
          if tight {
            ctx.write(escape_text_to_string(bracket))
          } else {
            let visible = ctx.wrapper_open("<p>")
            ctx.write(escape_text_to_string(bracket))
            ctx.wrapper_close("</p>\n", visible)
          }
        }
        render_block(ctx, other, tight=false)
      }
    }
    index = index + 1
  }
}

///|
/// A short human-readable label for a task checkbox: the item's own rendered
/// text, with nested lists removed, whitespace collapsed and trimmed to 120
/// UTF-16 units.
fn checkbox_label(text : String, li_index : Int) -> String {
  let collapsed = StringBuilder()
  let mut pending_space = false
  for c in text {
    if is_js_space(c) {
      pending_space = true
      continue
    }
    if pending_space && collapsed.to_string().length() > 0 {
      collapsed.write_char(' ')
    }
    pending_space = false
    collapsed.write_char(c)
  }
  let trimmed = collapsed.to_string()
  if trimmed.length() == 0 {
    return "Task " + (li_index + 1).to_string()
  }
  if trimmed.length() <= 120 {
    return trimmed
  }
  let mut end = 117
  // Never split a surrogate pair.
  match trimmed.get_char(end - 1) {
    Some(c) if is_high_surrogate(c) => end = end - 1
    _ => ()
  }
  trimmed[:end].to_owned() + "…"
}

///|
fn is_high_surrogate(c : Char) -> Bool {
  let code = c.to_int()
  code >= 0xD800 && code <= 0xDBFF
}

///|
/// Whether a raw HTML block is a single `<pre>…</pre>` that the code-block
/// decorator would wrap.
fn is_bare_pre_block(text : String) -> Bool {
  let lower = ascii_lower(truncate_js(text))
  lower.has_prefix("<pre") &&
  lower.has_suffix("</pre>") &&
  !lower.contains("<pre><code") &&
  !lower.contains("<pre class=\"language-")
}

///|
/// The first source character of a footnote definition, at the start of its
/// line, so the literal `[^1]: ` prefix survives into the paragraph text.
fn footnote_start(footnote : @cmark.Footnote, source : String) -> Int {
  let block = footnote.block.meta().loc.first_ccode.to_int()
  let label = footnote.label.meta.loc.first_ccode.to_int()
  let mut from = if label >= 2 { label - 2 } else { block }
  if from > block {
    from = block
  }
  while from > 0 && source.get_char(from - 1) != Some('\n') {
    from = from - 1
  }
  from
}

///|
/// Whether a task item's first paragraph is really a GFM table. A table owns the
/// line, so the checkbox cannot sit inside a `<p>` that never gets written.
fn first_block_is_table(ctx : Context, item : ListItem) -> Bool {
  match first_block(item.block) {
    Some(Paragraph(paragraph)) =>
      match paragraph_lines(paragraph.v, ctx.source) {
        Some(lines) => find_table(lines) is Some(_)
        None => false
      }
    _ => false
  }
}

///|
/// The source lines of a literal item whose content is a GFM table, with the
/// literal bracket restored on the first line, or `None` when it is not a table.
fn literal_table_lines(
  ctx : Context,
  paragraph : @cmark.Node[@cmark.BlockParagraph],
  bracket : String,
  prefix_end : Int,
) -> Array[String]? {
  match paragraph_lines(paragraph.v, ctx.source) {
    Some(lines) =>
      match find_table(lines) {
        None => None
        Some(_) => {
          let start = paragraph.meta.loc.first_ccode.to_int()
          let gap = if start >= prefix_end && start <= ctx.source.length() {
            ctx.source[prefix_end:start].to_owned()
          } else {
            " "
          }
          let first_line = bracket + gap + (if lines.length() > 0 { lines[0] } else { "" })
          let out : Array[String] = [first_line]
          let mut index = 1
          while index < lines.length() {
            out.push(lines[index])
            index = index + 1
          }
          Some(out)
        }
      }
    None => None
  }
}
