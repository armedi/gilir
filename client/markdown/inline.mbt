///|
/// Inline Markdown: text, emphasis, code spans, links, images, raw HTML and the
/// GFM extensions marked enables (`breaks: true`, strikethrough, bare
/// autolinks). The output matches marked's renderer plus main's anchor
/// hardening hook.

///|
fn render_inline(ctx : Context, inline : Inline) -> Unit {
  match inline {
    Text(node) => write_inline_text(ctx, node.v)
    Break(_) => ctx.markup("<br>")
    CodeSpan(node) => {
      ctx.markup("<code>")
      ctx.markup(escape_text_to_string(node.v.code()))
      ctx.markup("</code>")
      match ctx.tap {
        Some(tap) => tap.write_string(node.v.code())
        None => ()
      }
    }
    Emphasis(node) => {
      ctx.markup("<em>")
      render_inline(ctx, node.v.inline)
      ctx.markup("</em>")
    }
    StrongEmphasis(node) => {
      ctx.markup("<strong>")
      render_inline(ctx, node.v.inline)
      ctx.markup("</strong>")
    }
    ExtStrikethrough(node) => {
      ctx.markup("<del>")
      render_inline(ctx, node.v.0)
      ctx.markup("</del>")
    }
    Link(node) => render_link(ctx, node.v)
    // Images are removed by the sanitizer in main; only their surrounding
    // markup survives.
    Image(_) => ()
    Autolink(node) => {
      let url = node.v.link.v
      let href = if node.v.is_email { "mailto:" + url } else { url }
      render_anchor(ctx, Some(href), None, url)
    }
    Inlines(node) =>
      for child in node.v.iter() {
        render_inline(ctx, child)
      }
    RawHtml(node) => {
      let raw = StringBuilder()
      let mut first = true
      for part in node.v.0.iter() {
        if !first {
          raw.write_char('\n')
        }
        first = false
        raw.write_string(part.node.v)
      }
      ctx.raw_html(raw.to_string())
    }
    ExtMathSpan(node) => {
      // GFM has no math; marked renders the delimiters as text around the
      // source. cmark keeps the delimiters out of `tex`, so re-emit them.
      let delimiter = if node.v.display { "$$" } else { "$" }
      ctx.markup(escape_text_to_string(delimiter))
      let mut first = true
      for line in node.v.tex_layout.iter() {
        if !first {
          ctx.markup("<br>")
        }
        first = false
        ctx.markup(escape_text_to_string(line.node.v))
      }
      ctx.markup(escape_text_to_string(delimiter))
    }
  }
}

///|
fn write_inline_text(ctx : Context, text : String) -> Unit {
  let text = if ctx.skip_lead_nbsp {
    ctx.skip_lead_nbsp = false
    if text.has_prefix("\u{00A0}") {
      text[1:].to_owned()
    } else {
      text
    }
  } else {
    text
  }
  if text.length() == 0 {
    return
  }
  match ctx.tap {
    Some(tap) => tap.write_string(text)
    None => ()
  }
  if ctx.in_link > 0 {
    ctx.write(escape_text_to_string(text))
    return
  }
  let links = scan_autolinks(text)
  let mut cursor = 0
  for link in links {
    if link.start > cursor {
      ctx.write(escape_text_to_string(text[cursor:link.start].to_owned()))
    }
    let shown = text[link.start:link.end].to_owned()
    let href = match clean_url(link.href) {
      Some(value) => Some(value)
      None => None
    }
    ctx.markup(anchor_markup(href, None))
    ctx.write(escape_text_to_string(shown))
    ctx.markup("</a>")
    cursor = link.end
  }
  if cursor < text.length() {
    ctx.write(escape_text_to_string(text[cursor:].to_owned()))
  }
}

///|
fn render_link(ctx : Context, link : @cmark.InlineLink) -> Unit {
  let destination = link_destination(ctx, link)
  match destination {
    Some((dest, title)) => {
      ctx.in_link = ctx.in_link + 1
      let text_markup = capture_inline(ctx, link.text)
      ctx.in_link = ctx.in_link - 1
      let href = match clean_url(dest) {
        Some(clean) =>
          if uri_allowed(clean) {
            Some(clean)
          } else {
            None
          }
        None => None
      }
      ctx.markup(anchor_markup(href, title))
      ctx.markup(text_markup)
      ctx.markup("</a>")
    }
    None => {
      // A footnote reference in GFM is literal `[label]` text.
      if resolves_to_footnote(ctx, link) {
        ctx.markup("[")
        render_inline(ctx, link.text)
        ctx.markup("]")
      } else {
        render_inline(ctx, link.text)
      }
    }
  }
}

///|
fn resolves_to_footnote(ctx : Context, link : @cmark.InlineLink) -> Bool {
  match link.reference_definition(ctx.doc.defs) {
    Some(@cmark.LabelDef::FootnoteDef(_)) => true
    _ => false
  }
}

///|
fn link_destination(
  ctx : Context,
  link : @cmark.InlineLink,
) -> (String, String?)? {
  let definition = match link.reference {
    @cmark.ReferenceKind::Inline(node) => Some(node.v)
    _ =>
      match link.reference_definition(ctx.doc.defs) {
        Some(@cmark.LabelDef::LinkDef(node)) => Some(node.v)
        _ => None
      }
  }
  match definition {
    None => None
    Some(def) =>
      match def.dest {
        None => None
        Some(dest) => {
          let title = match def.title {
            Some(tights) => {
              let body = StringBuilder()
              let mut first = true
              for tight in tights {
                if !first {
                  body.write_char('\n')
                }
                first = false
                body.write_string(tight.node.v)
              }
              Some(body.to_string())
            }
            None => None
          }
          Some((dest.v, title))
        }
      }
  }
}

///|
fn render_anchor(ctx : Context, href : String?, title : String?, text : String) -> Unit {
  let clean = match href {
    Some(url) =>
      match clean_url(url) {
        Some(value) => if uri_allowed(value) { Some(value) } else { None }
        None => None
      }
    None => None
  }
  ctx.markup(anchor_markup(clean, title))
  ctx.write(escape_text_to_string(text))
  match ctx.tap {
    Some(tap) => tap.write_string(text)
    None => ()
  }
  ctx.markup("</a>")
}

///|
/// marked's `<a>` plus main's `afterSanitizeAttributes` hardening.
fn anchor_markup(href : String?, title : String?) -> String {
  let attrs : Array[(String, String)] = []
  match href {
    Some(url) => attrs.push(("href", url))
    None => ()
  }
  match title {
    Some(text) => {
      let trimmed = truncate_js(text)
      // DOMPurify drops any attribute value that can break out of markup.
      if trimmed.length() > 0 && !breakout_value(trimmed) {
        attrs.push(("title", trimmed))
      }
    }
    None => ()
  }
  anchor_policy(attrs)
  let out = StringBuilder()
  out.write_string("<a")
  for pair in attrs {
    out.write_char(' ')
    out.write_string(pair.0)
    out.write_string("=\"")
    escape_attr(out, pair.1)
    out.write_char('"')
  }
  out.write_char('>')
  out.to_string()
}

///|
/// Render an inline subtree into a string without writing it, for text that
/// must be placed inside markup produced later.
fn capture_inline(ctx : Context, inline : Inline) -> String {
  let saved = ctx.out
  let buffer = StringBuilder()
  ctx.out = buffer
  render_inline(ctx, inline)
  let text = ctx.out.to_string()
  ctx.out = saved
  text
}
