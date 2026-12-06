///|
/// Tests for the Markdown renderer, ported from main's vitest suites
/// (`markdown.test.js`, `markdown-tasks.test.js`, `Markdown.test.jsx`).
/// Assertions check the observable markup main produces, not cmark's shapes.

///|
fn markers(source : String) -> Array[Char] {
  match task_offsets(source) {
    Some(list) =>
      list.map(fn(offset) {
        source.get_char(offset.to_int()).unwrap_or('?')
      })
    None => []
  }
}

///|
test "blank sources render nothing" {
  assert_eq(render(""), "")
  assert_eq(render("   \n\t\n"), "")
}

///|
test "removes dangerous tags" {
  let html = render(
    "<script>alert(1)</script>\n\n<p>ok</p>\n\n<iframe src=\"x\"></iframe>\n\n<style>p{}</style>\n\n<svg><circle /></svg>",
  )
  assert_false(html.contains("<script"))
  assert_false(html.contains("<iframe"))
  assert_false(html.contains("<style"))
  assert_false(html.contains("<svg"))
  assert_true(html.contains("<p>ok</p>"))
}

///|
test "drops images and their event handlers" {
  let html = render("<img src=\"x\" onerror=\"alert(1)\">")
  assert_false(html.contains("<img"))
  assert_false(ascii_lower(html).contains("onerror"))
  // An image-only block is removed entirely.
  assert_eq(html, "")
}

///|
test "strips style and data attributes" {
  let html = render("<p style=\"color:red\" data-x=\"1\">text</p>")
  assert_eq(html, "<p>text</p>")
}

///|
test "keeps but hardens http links and drops javascript hrefs" {
  let html = render(
    "[ok](https://example.com) [bad](javascript:alert(1))",
  )
  assert_eq(
    html,
    "<p><a href=\"https://example.com\" target=\"_blank\" rel=\"noopener noreferrer\">ok</a> <a rel=\"noopener noreferrer\">bad</a></p>\n",
  )
}

///|
test "strips every non-checkbox input" {
  let html = render(
    "<input type=\"text\" value=\"x\">\n\n<input>\n\n<input type=\"password\">\n\n<button>go</button>\n\n<form><input type=\"checkbox\"></form>\n\n<textarea></textarea>",
  )
  assert_false(html.contains("<input"))
  assert_false(html.contains("<button"))
  assert_false(html.contains("<form"))
  assert_false(html.contains("<textarea"))
}

///|
test "drops checkbox inputs typed directly into the markdown" {
  let html = render("<input type=\"checkbox\" checked>\n\n<input type=CHECKBOX>")
  assert_false(html.contains("<input"))
}

///|
test "drops checkbox inputs that guess the control-attribute shape" {
  let html = render(
    "<input type=\"checkbox\" name=\"gilir-task-000000000000000000000000\" value=\"0\" checked>",
  )
  assert_false(html.contains("<input"))
}

///|
test "counts only gfm checkboxes when raw checkbox inputs are mixed in" {
  let source = "- [ ] todo <input type=\"checkbox\" checked>\n- [x] done"
  let html = render(source, interactive=true)
  assert_eq(count_occurrences(html, "<input"), 2)
  assert_true(html.contains("data-task-index=\"0\""))
  assert_true(html.contains("data-task-index=\"1\""))
  assert_true(html.contains("class=\"task-checkbox\""))
  // The raw input is gone from both the markup and the label text.
  assert_false(html.contains("&lt;input"))
}

///|
test "never leaks attributes onto checked checkbox inputs" {
  let html = render("- [x] a")
  assert_eq(
    html,
    "<ul class=\"contains-task-list\">\n<li class=\"task-list-item\"><input type=\"checkbox\" data-task-index=\"0\" checked=\"\" disabled=\"\" aria-label=\"a\"> a</li>\n</ul>\n",
  )
}

///|
test "renders read-only checkboxes by default" {
  let html = render("- [ ] todo\n- [x] done")
  assert_eq(count_occurrences(html, "<input"), 2)
  assert_true(html.contains("disabled=\"\""))
  assert_false(html.contains("class=\"task-checkbox\""))
}

///|
test "enables checkboxes only when asked" {
  let html = render("- [ ] todo", interactive=true)
  assert_false(html.contains("disabled=\"\""))
  assert_true(html.contains("class=\"task-checkbox\""))
}

///|
test "styles task list items" {
  let html = render("- [ ] todo\n- [x] done")
  assert_true(html.contains("contains-task-list"))
  assert_eq(count_occurrences(html, "task-list-item"), 2)
}

///|
test "detects task items in loose lists" {
  let html = render("- [ ] a\n\n- [x] b\n\n  paragraph")
  assert_eq(count_occurrences(html, "task-list-item"), 2)
  // The checkbox sits inside the first paragraph of a loose item.
  assert_true(html.contains("<p><input"))
  assert_true(html.contains("aria-label=\"b paragraph\""))
}

///|
test "indexes checkboxes in document order across nesting and quotes" {
  let source = "- [ ] a\n  - [x] b\n\n> 1. [X] quoted\n\n- [ ] c"
  let html = render(source, interactive=true)
  assert_true(html.contains("data-task-index=\"0\""))
  assert_true(html.contains("data-task-index=\"1\""))
  assert_true(html.contains("data-task-index=\"2\""))
  assert_true(html.contains("data-task-index=\"3\""))
  assert_false(html.contains("disabled=\"\""))
}

///|
test "ignores task markers inside fenced code" {
  let html = render(
    "```md\n- [ ] code\n```\n\n- [ ] real",
    interactive=true,
  )
  assert_eq(count_occurrences(html, "<input"), 1)
  assert_true(html.contains("- [ ] code"))
}

///|
test "gives each checkbox an accessible label" {
  let html = render("- [ ] write the report\n- [x] ship it")
  assert_true(html.contains("aria-label=\"write the report\""))
  assert_true(html.contains("aria-label=\"ship it\""))
}

///|
test "wraps fenced code with a language label and copy button" {
  let html = render("```go\nfmt.Println(\"hi\")\n```")
  assert_eq(
    html,
    "<div class=\"md-code-block\"><div class=\"md-code-head\"><span class=\"md-code-lang\">go</span><button type=\"button\" class=\"md-code-copy\" aria-label=\"Copy go code\">Copy</button></div><pre class=\"language-go\"><code class=\"language-go\">fmt.Println(\"hi\")\n</code></pre></div>\n",
  )
}

///|
test "omits the language label when no language is given" {
  let html = render("```\nplain\n```")
  assert_false(html.contains("md-code-lang"))
  assert_true(html.contains("button.md-code-copy") || html.contains("md-code-copy"))
}

///|
test "never injects markup from a hostile language tag" {
  let html = render("```go\" onmouseover=\"alert(1)\ncode\n```")
  assert_false(ascii_lower(html).contains("onmouseover"))
  assert_false(html.contains("md-code-lang"))
}

///|
test "adds one copy button per code block" {
  let html = render("```\na\n```\n\ntext\n\n```js\nb\n```")
  assert_eq(count_occurrences(html, "md-code-copy"), 2)
  assert_eq(count_occurrences(html, "md-code-block"), 2)
}

///|
test "renders sanitized markup with a heading and a disabled task" {
  let html = render("# Title\n\n- [ ] task")
  assert_true(html.contains("<h1>Title</h1>"))
  assert_true(html.contains("disabled=\"\""))
}

///|
test "render is pure across calls" {
  let first = render("<input type=\"checkbox\" checked>")
  let second = render("<input type=\"checkbox\" checked>")
  assert_eq(first, second)
  // A previous sanitize run must not make a later task list interactive.
  let tasks = render("- [ ] a")
  assert_true(tasks.contains("disabled=\"\""))
}

///|
test "a forged raw checkbox never shifts the interactive index mapping" {
  let source = "<input type=\"checkbox\">\n\n- [ ] real"
  let html = render(source, interactive=true)
  assert_eq(count_occurrences(html, "<input"), 1)
  assert_true(html.contains("data-task-index=\"0\""))
  assert_false(html.contains("disabled=\"\""))
}

///|
test "same-line nested and lazily continued quote lists stay interactive" {
  for source in [
    "- - [ ] nested\n- [ ] next",
    "> before\nlazy\n- [ ] item\n\n- [ ] next",
  ] {
    let html = render(source, interactive=true)
    assert_true(html.contains("<input"))
    assert_false(html.contains("disabled=\"\""))
  }
}
