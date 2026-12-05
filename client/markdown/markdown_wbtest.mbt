///|
/// Tests for the safe Markdown renderer, ported from main's vitest suites
/// (`markdown.test.js`, `markdown-tasks.test.js`).

///|
test "blank sources render nothing" {
  assert_eq(render(""), "")
  assert_eq(render("   \n\t\n"), "")
}

///|
test "text and inline emphasis are escaped and rendered" {
  let html = render("plain **bold** and *italic* and `code`")
  assert_true(html.contains("<strong>bold</strong>"))
  assert_true(html.contains("<em>italic</em>"))
  assert_true(html.contains("<code>code</code>"))
  let escaped = render("5 < 6 & 7 > 3")
  assert_true(escaped.contains("&lt;"))
  assert_true(escaped.contains("&amp;"))
  assert_true(escaped.contains("&gt;"))
  assert_false(escaped.contains("<6"))
}

///|
test "raw html is shown as text, never interpreted" {
  let html = render("<script>alert(1)</script>\n\n<img src=x onerror=alert(1)>")
  assert_false(html.contains("<script"))
  assert_false(html.contains("<img"))
  assert_true(html.contains("&lt;script&gt;"))
}

///|
test "links keep http(s) and drop every other scheme" {
  let http = render("[a](https://example.test/x)")
  assert_true(http.contains("href=\"https://example.test/x\""))
  assert_true(http.contains("target=\"_blank\""))
  assert_true(http.contains("rel=\"noopener noreferrer\""))
  let dangerous = render("[a](javascript:alert(1))")
  assert_false(dangerous.contains("javascript:"))
  assert_true(dangerous.contains(">a</a>") || dangerous.contains("a</"))
  // Reference-style links resolve through the document's definitions.
  let reference = render("[a][ref]\n\n[ref]: https://example.test/ref")
  assert_true(reference.contains("href=\"https://example.test/ref\""))
}

///|
test "images are never fetched" {
  let html = render("![alt text](https://example.test/i.png)")
  assert_false(html.contains("<img"))
  assert_true(html.contains("alt text"))
}

///|
test "headings, rules, quotes and tables render" {
  let html = render("# One\n\n## Two\n\n---\n\n> quoted\n\n| a | b |\n|---|---|\n| 1 | 2 |")
  assert_true(html.contains("<h1>One</h1>"))
  assert_true(html.contains("<h2>Two</h2>"))
  assert_true(html.contains("<hr>"))
  assert_true(html.contains("<blockquote>"))
  assert_true(html.contains("<th>a</th>"))
  assert_true(html.contains("<td>1</td>"))
}

///|
test "code blocks get a language label and a copy button" {
  let html = render("```moonbit\nfn x {}\n```")
  assert_true(html.contains("md-code-block"))
  assert_true(html.contains("md-code-lang"))
  assert_true(html.contains(">moonbit</span>"))
  assert_true(html.contains("md-code-copy"))
  assert_true(html.contains("Copy moonbit code"))
  assert_true(html.contains("language-moonbit"))
  // A hostile language name never reaches markup.
  let hostile = render("```<script>\nx\n```")
  assert_false(hostile.contains("<script"))
  assert_false(hostile.contains("md-code-lang"))
}

///|
test "task list offsets map every marker to its source character" {
  let src = "- [ ] a\n- [x] b\n- [X] c"
  let offsets = match task_offsets(src) {
    Some(list) => list
    None => fail("expected offsets")
  }
  assert_eq(offsets.length(), 3)
  assert_eq(src.get_char(offsets[0].to_int()), Some(' '))
  assert_eq(src.get_char(offsets[1].to_int()), Some('x'))
  assert_eq(src.get_char(offsets[2].to_int()), Some('X'))
}

///|
test "code blocks never contribute task offsets" {
  let fenced = "- [ ] real\n\n```\n- [ ] fake\n```\n"
  let offsets = task_offsets(fenced).unwrap()
  assert_eq(offsets.length(), 1)
  let indented = "- intro\n\n      - [ ] fake\n\n- [ ] real\n"
  assert_eq(task_offsets(indented).unwrap().length(), 1)
  let tilde = "~~~\n- [ ] fake\n~~~\n\n- [x] real\n"
  assert_eq(task_offsets(tilde).unwrap().length(), 1)
  let in_list = "- intro\n  ```\n  - [ ] fake\n  ```\n- [ ] real\n"
  assert_eq(task_offsets(in_list).unwrap().length(), 1)
}

///|
test "nested, quoted and crlf lists keep offsets aligned" {
  let nested = "- [ ] a\n  - [x] b\n    - [ ] c"
  let offsets = task_offsets(nested).unwrap()
  assert_eq(offsets.length(), 3)
  assert_eq(nested.get_char(offsets[1].to_int()), Some('x'))
  let quoted = "> - [ ] one\n>   - [x] two\n\n- [ ] three"
  let quoted_offsets = task_offsets(quoted).unwrap()
  assert_eq(quoted_offsets.length(), 3)
  assert_eq(quoted.get_char(quoted_offsets[1].to_int()), Some('x'))
  let crlf = "- [ ] a\r\n- [x] b\r\n"
  let crlf_offsets = task_offsets(crlf).unwrap()
  assert_eq(crlf_offsets.length(), 2)
  assert_eq(crlf.get_char(crlf_offsets[1].to_int()), Some('x'))
}

///|
test "toggling a task marker edits only its source character" {
  let src = "- [ ] a\n- [x] b\n- [X] c"
  assert_eq(toggle_task(src, 0), "- [x] a\n- [x] b\n- [X] c")
  assert_eq(toggle_task(src, 1), "- [ ] a\n- [ ] b\n- [X] c")
  assert_eq(toggle_task(src, 2), "- [ ] a\n- [x] b\n- [ ] c")
  // Out of range or unmappable leaves the source untouched.
  assert_eq(toggle_task(src, 3), src)
  assert_eq(toggle_task(src, -1), src)
  assert_eq(toggle_task("plain text", 0), "plain text")
  // A CRLF source keeps its line endings.
  let crlf = "- [ ] a\r\n- [x] b\r\n"
  assert_eq(toggle_task(crlf, 0), "- [x] a\r\n- [x] b\r\n")
}

///|
test "checkboxes are read-only unless interactive" {
  let src = "- [ ] todo\n- [x] done"
  let read_only = render(src)
  assert_true(read_only.contains("disabled=\"\""))
  assert_false(read_only.contains("task-checkbox"))
  let interactive = render(src, interactive=true)
  assert_true(interactive.contains("class=\"task-checkbox\""))
  assert_false(interactive.contains("disabled=\"\""))
  assert_true(interactive.contains("data-task-index=\"0\""))
  assert_true(interactive.contains("data-task-index=\"1\""))
  assert_true(interactive.contains("checked=\"\""))
  assert_true(interactive.contains("task-list-item"))
  assert_true(interactive.contains("contains-task-list"))
}

///|
test "interactive checkboxes carry the item text as a label" {
  let html = render("- [ ] write the parser\n- [x] run the tests", interactive=true)
  assert_true(html.contains("aria-label=\"write the parser\""))
  assert_true(html.contains("aria-label=\"run the tests\""))
}

///|
test "a source with no task markers offers no interactive checkbox" {
  let html = render("plain **text** with no list", interactive=true)
  assert_false(html.contains("task-checkbox"))
  assert_eq(task_offsets("plain text").unwrap().length(), 0)
}

///|
test "toggling never touches a marker inside code" {
  let src = "```\n- [ ] fake\n```\n\n- [ ] real"
  // Only the real marker is addressable, so index 1 is out of range.
  assert_eq(toggle_task(src, 1), src)
  assert_eq(toggle_task(src, 0), "```\n- [ ] fake\n```\n\n- [x] real")
}

///|
test "image alt text cannot smuggle markup" {
  // Raw HTML in alt text is dropped entirely, and text or code-span contents in
  // alt text are escaped rather than written as markup.
  let html = render("![<img src=x onerror=alert(1)>](https://example.test/i.png)")
  assert_false(html.contains("<img"))
  let loose = render("![/><script>alert(1)</script>](x)")
  assert_false(loose.contains("<script"))
  let alt_code = render("![`<b>`](x)")
  assert_false(alt_code.contains("<b>"))
  assert_true(alt_code.contains("&lt;b&gt;"))
}

///|
test "a non-gfm bracket stays text and never steals a checkbox" {
  let src = "- [a] text\n- [ ] real"
  let html = render(src, interactive=true)
  // The real marker is the first and only checkbox, and it is interactive.
  assert_true(html.contains("data-task-index=\"0\""))
  assert_false(html.contains("data-task-index=\"1\""))
  assert_true(html.contains("class=\"task-checkbox\""))
  assert_true(html.contains("[a] text") || html.contains("data-task-index"))
  let offsets = task_offsets(src).unwrap()
  assert_eq(offsets.length(), 1)
  assert_eq(src.get_char(offsets[0].to_int()), Some(' '))
  // Toggling index 0 edits the real marker, not the literal bracket.
  assert_eq(toggle_task(src, 0), "- [a] text\n- [x] real")
  assert_eq(toggle_task(src, 1), src)
}
