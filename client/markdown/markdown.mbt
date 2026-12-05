///|
/// Safe Markdown rendering for the dashboard.
///
/// The renderer walks the CommonMark AST and emits HTML itself, so it never
/// trusts raw markup: every text run is escaped, raw HTML is shown as text, and
/// images are dropped. That keeps the page's strict CSP intact (no inline
/// scripts, no external assets) and means the result cannot reintroduce markup
/// a sanitizer would have to remove.
///
/// GFM task lists are supported. The parser reports the exact source offset of
/// every task marker, so a checkbox click can flip the character in the user's
/// own draft without a fragile re-parse of the rendered DOM.
using @cmark {
  type Doc,
  type Block,
  type Inline,
  type ListItem,
  type ReferenceKind,
  type TableRow,
}

///|
/// Render Markdown to HTML. With `interactive`, GFM task-list checkboxes are
/// enabled and carry the index of their source marker so a click can toggle the
/// draft; otherwise they are disabled. A source whose markers cannot all be
/// mapped fails closed and renders every checkbox read-only.
pub fn render(source : String, interactive~ : Bool = false) -> String {
  if source.trim().length() == 0 {
    return ""
  }
  let doc = @cmark.Doc::from_string(source, strict=false, locs=true)
  let offsets = task_offsets(source)
  let ctx : Context = {
    doc,
    source,
    interactive: interactive && offsets != None,
    offset_count: match offsets {
      Some(list) => list.length()
      None => 0
    },
    checkbox_count: 0,
    out: StringBuilder::new(),
  }
  render_block(ctx, doc.block, tight=false)
  ctx.out.to_string()
}

///|
/// The source offset of every GFM task marker's state character (` `, `x` or
/// `X`). `None` when any marker cannot be aligned exactly, so callers must not
/// offer interactive checkboxes: toggling a guessed index would edit the wrong
/// item.
pub fn task_offsets(source : String) -> Array[Int32]? {
  let doc = @cmark.Doc::from_string(source, strict=false, locs=true)
  let offsets : Array[Int32] = []
  if !collect_offsets(doc.block, source, offsets) {
    return None
  }
  Some(offsets)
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
      source.substring(end=offset) +
      mark.to_string() +
      source.substring(start=offset + 1)
  }
}

///|
/// The GFM task state character of an item, or `None` when the item is not a
/// task item. cmark reports any single-character bracket (`- [a] text`) as a
/// task marker, but GFM only defines ` `, `x` and `X`; anything else is literal
/// text and must not become a checkbox. The full bracketed span is checked so a
/// marker that merely looks like a task item can never shift the offsets.
fn task_state(item : ListItem, source : String) -> Char? {
  match item.ext_task_marker {
    None => None
    Some(node) => {
      let offset = node.meta.loc.first_ccode.to_int() + 1
      if offset <= 0 || offset + 1 >= source.length() {
        return None
      }
      if source.get_char(offset - 1) != Some('[') ||
        source.get_char(offset + 1) != Some(']') {
        return None
      }
      match source.get_char(offset) {
        Some(' ') => Some(' ')
        Some('x') => Some('x')
        Some('X') => Some('X')
        _ => None
      }
    }
  }
}

///|
fn collect_offsets(
  block : Block,
  source : String,
  out : Array[Int32],
) -> Bool {
  match block {
    List(node) => {
      for item in node.v.items.iter() {
        match item.v.ext_task_marker {
          Some(node) =>
            match task_state(item.v, source) {
              Some(_) => out.push(node.meta.loc.first_ccode + 1)
              None => ()
            }
          None => ()
        }
        if !collect_offsets(item.v.block, source, out) {
          return false
        }
      }
      true
    }
    BlockQuote(node) => collect_offsets(node.v.block, source, out)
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
struct Context {
  doc : Doc
  source : String
  interactive : Bool
  offset_count : Int32
  mut checkbox_count : Int32
  out : StringBuilder
}

///|
fn escape(out : StringBuilder, text : String) -> Unit {
  for char in text {
    match char {
      '&' => out.write_string("&amp;")
      '<' => out.write_string("&lt;")
      '>' => out.write_string("&gt;")
      '"' => out.write_string("&quot;")
      '\'' => out.write_string("&#39;")
      _ => out.write_char(char)
    }
  }
}

///|
fn escape_attr(out : StringBuilder, text : String) -> Unit {
  escape(out, text)
}

///|
fn is_http_url(url : String) -> Bool {
  let lower = url.trim().to_string()
  lower.has_prefix("http://") || lower.has_prefix("https://")
}

///|
fn render_block(ctx : Context, block : Block, tight~ : Bool) -> Unit {
  match block {
    BlankLine(_) | LinkRefDefinition(_) | ExtFootnoteDefinition(_) => ()
    Blocks(node) =>
      for child in node.v.iter() {
        render_block(ctx, child, tight~)
      }
    Paragraph(node) => {
      if tight {
        render_inline(ctx, node.v.inline)
      } else {
        ctx.out.write_string("<p>")
        render_inline(ctx, node.v.inline)
        ctx.out.write_string("</p>\n")
      }
    }
    Heading(node) => {
      let level = node.v.level
      let tag = if level < 1 {
        1
      } else if level > 6 {
        6
      } else {
        level
      }
      ctx.out.write_string("<h" + tag.to_string() + ">")
      render_inline(ctx, node.v.inline)
      ctx.out.write_string("</h" + tag.to_string() + ">\n")
    }
    CodeBlock(node) => render_code(ctx, node.v)
    BlockQuote(node) => {
      ctx.out.write_string("<blockquote>\n")
      render_block(ctx, node.v.block, tight=false)
      ctx.out.write_string("</blockquote>\n")
    }
    List(node) => render_list(ctx, node.v)
    ThematicBreak(_) => ctx.out.write_string("<hr>\n")
    HtmlBlock(node) => {
      // Raw HTML is shown as text, never interpreted.
      ctx.out.write_string("<p>")
      let mut first = true
      for line in node.v.0.iter() {
        if !first {
          ctx.out.write_char('\n')
        }
        first = false
        escape(ctx.out, line.v)
      }
      ctx.out.write_string("</p>\n")
    }
    ExtMathBlock(_) => ()
    ExtTable(node) => render_table(ctx, node.v.rows)
  }
}

///|
fn render_code(ctx : Context, block : @cmark.CodeBlock) -> Unit {
  let info = match block.info_string {
    Some(node) => node.v.trim().to_string()
    None => ""
  }
  let language = match @cmark.CodeBlock::language_of_info_string(info) {
    Some(pair) => pair.0
    None => ""
  }
  let code = StringBuilder::new()
  let mut first = true
  for line in block.code.iter() {
    if !first {
      code.write_char('\n')
    }
    first = false
    code.write_string(line.v)
  }
  ctx.out.write_string("<div class=\"md-code-block\">\n")
  ctx.out.write_string("<div class=\"md-code-head\">")
  if valid_language(language) {
    ctx.out.write_string("<span class=\"md-code-lang\">")
    escape(ctx.out, language)
    ctx.out.write_string("</span>")
  }
  let label = if valid_language(language) {
    "Copy " + language + " code"
  } else {
    "Copy code"
  }
  ctx.out.write_string("<button type=\"button\" class=\"md-code-copy\" aria-label=\"")
  escape_attr(ctx.out, label)
  ctx.out.write_string("\">Copy</button>")
  ctx.out.write_string("</div>\n")
  if valid_language(language) {
    ctx.out.write_string("<pre class=\"language-")
    escape_attr(ctx.out, language)
    ctx.out.write_string("\"><code class=\"language-")
    escape_attr(ctx.out, language)
    ctx.out.write_string("\">")
  } else {
    ctx.out.write_string("<pre><code>")
  }
  escape(ctx.out, code.to_string())
  ctx.out.write_string("</code></pre>\n")
  ctx.out.write_string("</div>\n")
}

///|
/// A code-fence language is a short token; anything else would be rendered as
/// markup and is dropped.
fn valid_language(language : String) -> Bool {
  if language.length() == 0 || language.length() > 32 {
    return false
  }
  for char in language {
    let ok = (char >= 'a' && char <= 'z') ||
      (char >= 'A' && char <= 'Z') ||
      (char >= '0' && char <= '9') ||
      char == '_' ||
      char == '+' ||
      char == '#' ||
      char == '.' ||
      char == '-'
    if !ok {
      return false
    }
  }
  true
}

///|
fn render_list(ctx : Context, list : @cmark.BlockList) -> Unit {
  let ordered = match list.ty {
    @cmark_base.ListType::Ordered(_, _) => true
    _ => false
  }
  let tag = if ordered { "ol" } else { "ul" }
  // Only GFM task markers (`[ ]`, `[x]`, `[X]`) become checkboxes. cmark also
  // reports `- [a] text` as a single-character marker, but that is literal text
  // in GFM and must stay text, not steal a checkbox index.
  let states : Array[Char?] = []
  for item in list.items.iter() {
    states.push(task_state(item.v, ctx.source))
  }
  let contains_task = states.any(fn(state) { state is Some(_) })
  ctx.out.write_string("<" + tag)
  if contains_task {
    ctx.out.write_string(" class=\"contains-task-list\"")
  }
  ctx.out.write_string(">\n")
  let mut index = 0
  for item in list.items.iter() {
    let state = states[index]
    let is_task = state is Some(_)
    ctx.out.write_string("<li")
    if is_task {
      ctx.out.write_string(" class=\"task-list-item\"")
    }
    ctx.out.write_string(">")
    if is_task {
      render_checkbox(ctx, item.v, state.unwrap())
    }
    render_block(ctx, item.v.block, tight=list.tight)
    ctx.out.write_string("</li>\n")
    index = index + 1
  }
  ctx.out.write_string("</" + tag + ">\n")
}

///|
fn render_checkbox(ctx : Context, item : ListItem, state : Char) -> Unit {
  let index = ctx.checkbox_count
  ctx.checkbox_count = ctx.checkbox_count + 1
  // A marker we cannot map must never be clickable: a guessed index would edit
  // the wrong source item.
  let enabled = ctx.interactive && index < ctx.offset_count
  let checked = match state {
    'x' | 'X' => true
    _ => false
  }
  let label = checkbox_label(item)
  ctx.out.write_string("<input type=\"checkbox\" data-task-index=\"")
  ctx.out.write_string(index.to_string())
  ctx.out.write_string("\"")
  if checked {
    ctx.out.write_string(" checked=\"\"")
  }
  if !enabled {
    ctx.out.write_string(" disabled=\"\"")
  } else {
    ctx.out.write_string(" class=\"task-checkbox\"")
  }
  if label.length() > 0 {
    ctx.out.write_string(" aria-label=\"")
    escape_attr(ctx.out, label)
    ctx.out.write_string("\"")
  }
  ctx.out.write_string("> ")
}

///|
/// A short human-readable label for a task checkbox: the item's own text, with
/// nested lists removed, trimmed to 120 characters.
fn checkbox_label(item : ListItem) -> String {
  let text = StringBuilder::new()
  render_plain(item.block, text)
  let trimmed = text.to_string().trim().to_string()
  if trimmed.length() <= 120 {
    trimmed
  } else {
    let end = trimmed.offset_of_nth_char(117).unwrap_or(trimmed.length())
    trimmed.substring(end=end) + "…"
  }
}

///|
fn render_plain(block : Block, out : StringBuilder) -> Unit {
  match block {
    Paragraph(node) => plain_inline(node.v.inline, out)
    Heading(node) => plain_inline(node.v.inline, out)
    Blocks(node) =>
      for child in node.v.iter() {
        render_plain(child, out)
      }
    BlockQuote(node) => render_plain(node.v.block, out)
    // A nested list belongs to its own checkbox, not this label.
    List(_) | CodeBlock(_) | ExtTable(_) | ExtMathBlock(_) | HtmlBlock(_) =>
      ()
    _ => ()
  }
}

///|
fn plain_inline(inline : Inline, out : StringBuilder) -> Unit {
  match inline {
    Text(text) => out.write_string(text.v)
    CodeSpan(code) => out.write_string(code.v.code())
    Emphasis(node) => plain_inline(node.v.inline, out)
    StrongEmphasis(node) => plain_inline(node.v.inline, out)
    ExtStrikethrough(node) => plain_inline(node.v.0, out)
    Link(node) => plain_inline(node.v.text, out)
    Inlines(node) =>
      for child in node.v.iter() {
        plain_inline(child, out)
      }
    Break(_) => out.write_char(' ')
    Autolink(node) => out.write_string(node.v.link.v)
    _ => ()
  }
}

///|
fn render_inline(ctx : Context, inline : Inline) -> Unit {
  match inline {
    Text(text) => escape(ctx.out, text.v)
    Break(break_) =>
      match break_.v.ty {
        @cmark.InlineBreakType::Hard => ctx.out.write_string("<br>\n")
        _ => ctx.out.write_string("<br>\n")
      }
    CodeSpan(code) => {
      ctx.out.write_string("<code>")
      escape(ctx.out, code.v.code())
      ctx.out.write_string("</code>")
    }
    Emphasis(node) => {
      ctx.out.write_string("<em>")
      render_inline(ctx, node.v.inline)
      ctx.out.write_string("</em>")
    }
    StrongEmphasis(node) => {
      ctx.out.write_string("<strong>")
      render_inline(ctx, node.v.inline)
      ctx.out.write_string("</strong>")
    }
    ExtStrikethrough(node) => {
      ctx.out.write_string("<del>")
      render_inline(ctx, node.v.0)
      ctx.out.write_string("</del>")
    }
    Link(node) => render_link(ctx, node.v.text, node.v.reference)
    Image(node) => {
      // Images are never fetched: render their alt text instead. Collect it in
      // a plain buffer first so it is escaped like any other text and cannot
      // smuggle markup into the output.
      let alt = StringBuilder::new()
      plain_inline(node.v.text, alt)
      escape(ctx.out, alt.to_string())
    }
    Autolink(node) => {
      let url = node.v.link.v
      let href = if node.v.is_email { "mailto:" + url } else { url }
      if is_http_url(href) {
        ctx.out.write_string("<a href=\"")
        escape_attr(ctx.out, href)
        ctx.out.write_string("\" target=\"_blank\" rel=\"noopener noreferrer\">")
        escape(ctx.out, url)
        ctx.out.write_string("</a>")
      } else {
        escape(ctx.out, url)
      }
    }
    Inlines(node) =>
      for child in node.v.iter() {
        render_inline(ctx, child)
      }
    RawHtml(node) => {
      // Never interpret raw HTML: show the source as text.
      let mut first = true
      for part in node.v.0.iter() {
        if !first {
          ctx.out.write_char('\n')
        }
        first = false
        escape(ctx.out, part.to_string())
      }
    }
    ExtMathSpan(node) => {
      ctx.out.write_string("<code>")
      escape(ctx.out, node.v.tex())
      ctx.out.write_string("</code>")
    }
  }
}

///|
fn render_link(
  ctx : Context,
  text : Inline,
  reference : ReferenceKind,
) -> Unit {
  // Resolving the reference through the document's definitions is what makes
  // reference-style links work, and it never trusts the raw source.
  let destination = match reference {
    @cmark.ReferenceKind::Inline(node) =>
      match node.v.dest {
        Some(dest) => Some(dest.v)
        None => None
      }
    _ =>
      match @cmark.InlineLink::new(text, reference).reference_definition(
        ctx.doc.defs,
      ) {
        Some(@cmark.LabelDef::LinkDef(def)) =>
          match def.v.dest {
            Some(dest) => Some(dest.v)
            None => None
          }
        _ => None
      }
  }
  match destination {
    Some(url) =>
      if is_http_url(url) {
        ctx.out.write_string("<a href=\"")
        escape_attr(ctx.out, url)
        ctx.out.write_string("\" target=\"_blank\" rel=\"noopener noreferrer\">")
        render_inline(ctx, text)
        ctx.out.write_string("</a>")
      } else {
        render_inline(ctx, text)
      }
    None => render_inline(ctx, text)
  }
}

///|
fn render_table(
  ctx : Context,
  rows : @cmark.Seq[(@cmark.Node[@cmark.TableRow], String)],
) -> Unit {
  ctx.out.write_string("<div class=\"md-table\"><table>\n")
  let mut in_body = false
  for row in rows.iter() {
    match row.0.v {
      @cmark.TableRow::Header(cells) => {
        ctx.out.write_string("<thead>\n<tr>")
        for cell in cells.iter() {
          ctx.out.write_string("<th>")
          render_inline(ctx, cell.0)
          ctx.out.write_string("</th>")
        }
        ctx.out.write_string("</tr>\n</thead>\n")
      }
      @cmark.TableRow::Data(cells) => {
        if !in_body {
          ctx.out.write_string("<tbody>\n")
          in_body = true
        }
        ctx.out.write_string("<tr>")
        for cell in cells.iter() {
          ctx.out.write_string("<td>")
          render_inline(ctx, cell.0)
          ctx.out.write_string("</td>")
        }
        ctx.out.write_string("</tr>\n")
      }
      @cmark.TableRow::Sep(_) => ()
    }
  }
  if in_body {
    ctx.out.write_string("</tbody>\n")
  }
  ctx.out.write_string("</table></div>\n")
}
