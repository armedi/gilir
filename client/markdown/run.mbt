///|
/// Rendering runs of adjacent paragraph and table blocks.
///
/// cmark recognises a pipe table only when every row starts with `|`, and it
/// ends the table at the first row without one. Main's GFM tables accept rows
/// without a leading pipe, so the run's raw source lines are recovered from the
/// block locations and table detection is redone on them. A table that cmark did
/// recognise is re-rendered from the same lines, which also recovers the column
/// alignment cmark reports separately.

///|
/// The raw source lines of a paragraph, or `None` when they cannot be recovered
/// exactly (a code span or raw HTML that spans a line break).
fn paragraph_lines(paragraph : @cmark.BlockParagraph, source : String) -> Array[String]? {
  let breaks : Array[(Int32, Int32)] = []
  collect_breaks(paragraph.inline, breaks)
  let meta = paragraph_meta(paragraph)
  let line_count = meta.loc.last_line.0 - meta.loc.first_line.0 + 1
  if breaks.length() + 1 != line_count {
    return None
  }
  let lines : Array[String] = []
  let mut start = meta.loc.first_ccode
  for pair in breaks {
    let (first, last) = pair
    if first < start {
      return None
    }
    lines.push(source[start.to_int():first.to_int()].to_owned())
    start = last + 1
  }
  if start > meta.loc.last_ccode + 1 {
    return None
  }
  lines.push(source[start.to_int():(meta.loc.last_ccode + 1).to_int()].to_owned())
  Some(lines)
}

///|
fn paragraph_meta(paragraph : @cmark.BlockParagraph) -> @cmark_base.Meta {
  // The inline tree carries the paragraph's location.
  inline_meta(paragraph.inline)
}

///|
fn inline_meta(inline : Inline) -> @cmark_base.Meta {
  inline.meta()
}

///|
fn collect_breaks(inline : Inline, out : Array[(Int32, Int32)]) -> Unit {
  match inline {
    Break(node) => out.push((node.meta.loc.first_ccode, node.meta.loc.last_ccode))
    Inlines(node) =>
      for child in node.v.iter() {
        collect_breaks(child, out)
      }
    Emphasis(node) => collect_breaks(node.v.inline, out)
    StrongEmphasis(node) => collect_breaks(node.v.inline, out)
    ExtStrikethrough(node) => collect_breaks(node.v.0, out)
    Link(node) => collect_breaks(node.v.text, out)
    Image(node) => collect_breaks(node.v.text, out)
    _ => ()
  }
}

///|
fn table_lines(table : @cmark.Table, source : String) -> Array[String] {
  let lines : Array[String] = []
  for row in table.rows.iter() {
    let loc = row.0.meta.loc
    if loc.first_ccode >= 0 && loc.last_ccode + 1 <= source.length() {
      lines.push(source[loc.first_ccode.to_int():(loc.last_ccode + 1).to_int()].to_owned())
    }
  }
  lines
}

///|
fn render_run(ctx : Context, blocks : Array[@cmark.Block], tight~ : Bool) -> Unit {
  let mut index = 0
  while index < blocks.length() {
    match blocks[index] {
      Paragraph(_) | ExtTable(_) => {
        // Gather the maximal run of adjacent paragraph/table blocks.
        let run : Array[@cmark.Block] = []
        while index < blocks.length() {
          match blocks[index] {
            Paragraph(_) | ExtTable(_) => {
              run.push(blocks[index])
              index = index + 1
            }
            _ => break
          }
        }
        render_run_blocks(ctx, run, tight~)
      }
      _ => {
        render_block(ctx, blocks[index], tight~)
        index = index + 1
      }
    }
  }
}

///|
fn run_lines(run : Array[@cmark.Block], source : String) -> Array[String]? {
  let lines : Array[String] = []
  for block in run {
    match block {
      Paragraph(node) =>
        match paragraph_lines(node.v, source) {
          Some(part) => {
            for line in part {
              lines.push(line)
            }
          }
          None => return None
        }
      ExtTable(node) => {
        for line in table_lines(node.v, source) {
          lines.push(line)
        }
      }
      _ => return None
    }
  }
  Some(lines)
}

///|
fn render_run_blocks(ctx : Context, run : Array[@cmark.Block], tight~ : Bool) -> Unit {
  if run.length() == 0 {
    return
  }
  let lines = match run_lines(run, ctx.source) {
    Some(lines) => lines
    None => {
      // The source cannot be recovered line by line; fall back to the AST.
      for block in run {
        render_block_ast(ctx, block, tight~)
      }
      return
    }
  }
  match find_table(lines) {
    None =>
      if run.length() == 1 {
        match run[0] {
          Paragraph(_) => render_block_ast(ctx, run[0], tight~)
          _ => render_table_from_lines(ctx, lines, { start: 0, aligns: [], header: [], rows: [] })
        }
      } else {
        render_lines_paragraph(ctx, lines, tight~)
      }
    Some(spec) => {
      if spec.start > 0 {
        render_lines_paragraph(ctx, slice_lines(lines, 0, spec.start), tight~)
      }
      render_table_from_lines(ctx, slice_lines(lines, spec.start, lines.length()), spec)
    }
  }
}

///|
fn slice_lines(lines : Array[String], start : Int, end : Int) -> Array[String] {
  let out : Array[String] = []
  let mut index = start
  while index < end && index < lines.length() {
    out.push(lines[index])
    index = index + 1
  }
  out
}

///|
fn render_block_ast(ctx : Context, block : @cmark.Block, tight~ : Bool) -> Unit {
  match block {
    Paragraph(node) => render_paragraph(ctx, node.v, tight~)
    ExtTable(node) => {
      let lines = table_lines(node.v, ctx.source)
      render_table_from_lines(ctx, lines, { start: 0, aligns: [], header: [], rows: [] })
    }
    _ => render_block(ctx, block, tight~)
  }
}

///|
/// Render a plain paragraph from its source lines, parsed on their own so that
/// inline syntax knits across the line breaks exactly as in the document.
fn render_lines_paragraph(ctx : Context, lines : Array[String], tight~ : Bool) -> Unit {
  let text = join_lines(lines)
  if tight {
    render_sub_inline(ctx, text)
  } else {
    let visible = ctx.wrapper_open("<p>")
    match ctx.checkbox_slot {
      Some(slot) => {
        ctx.checkbox_slot = None
        ctx.write(checkbox_placeholder(slot))
      }
      None => ()
    }
    render_sub_inline(ctx, text)
    ctx.wrapper_close("</p>\n", visible)
  }
}

///|
fn join_lines(lines : Array[String]) -> String {
  let out = StringBuilder()
  let mut first = true
  for line in lines {
    if !first {
      out.write_char('\n')
    }
    first = false
    out.write_string(line)
  }
  out.to_string()
}

///|
/// Inline-render standalone text. A leading non-breaking space blocks every
/// block start while staying invisible; the writer drops it again.
fn render_sub_inline(ctx : Context, text : String) -> Unit {
  if text.length() == 0 {
    return
  }
  let doc = @cmark.Doc::from_string(
    "\u{00A0}" + text,
    defs=ctx.doc.defs,
    strict=false,
    locs=false,
  )
  match doc.block {
    Paragraph(node) => {
      ctx.skip_lead_nbsp = true
      render_inline(ctx, node.v.inline)
      ctx.skip_lead_nbsp = false
    }
    Blocks(node) => {
      for child in node.v.iter() {
        match child {
          Paragraph(paragraph) => {
            ctx.skip_lead_nbsp = true
            render_inline(ctx, paragraph.v.inline)
            ctx.skip_lead_nbsp = false
          }
          _ => ()
        }
      }
    }
    _ => ()
  }
}

///|
fn render_table_from_lines(ctx : Context, lines : Array[String], spec : TableSpec) -> Unit {
  let header_lines = spec.header
  let align_cells = spec.aligns
  let mut rows = spec.rows
  if header_lines.length() == 0 {
    // cmark recognised the table but the run starts at the header line, so
    // re-derive it from the lines themselves.
    match find_table(lines) {
      Some(found) => {
        rows = found.rows
        render_table(ctx, found.header, found.aligns, found.rows)
        return
      }
      None => {
        // A table without a header or delimiter never occurs in cmark's output.
        render_lines_paragraph(ctx, lines, tight=false)
        return
      }
    }
  }
  render_table(ctx, header_lines, align_cells, rows)
}

///|
fn render_table(
  ctx : Context,
  header : Array[String],
  aligns : Array[String?],
  rows : Array[Array[String]],
) -> Unit {
  let align_of_column = fn(index : Int) -> String? {
    if index < aligns.length() {
      aligns[index]
    } else {
      None
    }
  }
  ctx.markup("<table>\n<thead>\n")
  ctx.markup("<tr>\n")
  let mut column = 0
  for cell in header {
    ctx.markup("<th")
    match align_of_column(column) {
      Some(align) => ctx.markup(" align=\"" + align + "\"")
      None => ()
    }
    ctx.markup(">")
    render_sub_inline(ctx, cell)
    ctx.markup("</th>\n")
    column = column + 1
  }
  ctx.markup("</tr>\n</thead>\n")
  if rows.length() > 0 {
    ctx.markup("<tbody>")
    for row in rows {
      ctx.markup("<tr>\n")
      let mut cell_index = 0
      for cell in row {
        ctx.markup("<td")
        match align_of_column(cell_index) {
          Some(align) => ctx.markup(" align=\"" + align + "\"")
          None => ()
        }
        ctx.markup(">")
        render_sub_inline(ctx, cell)
        ctx.markup("</td>\n")
        cell_index = cell_index + 1
      }
      ctx.markup("</tr>\n")
    }
    ctx.markup("</tbody>")
  }
  ctx.markup("</table>\n")
}

///|
/// Render arbitrary source lines as a paragraph or a GFM table.
fn render_lines_run(ctx : Context, lines : Array[String], tight~ : Bool) -> Unit {
  match find_table(lines) {
    None => render_lines_paragraph(ctx, lines, tight~)
    Some(spec) => {
      if spec.start > 0 {
        render_lines_paragraph(ctx, slice_lines(lines, 0, spec.start), tight~)
      }
      render_table(ctx, spec.header, spec.aligns, spec.rows)
    }
  }
}
