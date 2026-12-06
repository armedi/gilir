///|
/// Regression tests for the parity findings this task fixes: D24 (sanitized raw
/// HTML), N60 (GFM tables and link policy), web_task N13 (fail-closed checkbox
/// alignment) and N17/N19 (list start, escaping, code newline, images, labels).

///|
test "raw html is sanitized and rendered" {
  assert_eq(render("<b>bold</b>"), "<p><b>bold</b></p>\n")
  assert_eq(render("<em>e</em> <i>i</i> <u>u</u>"), "<p><em>e</em> <i>i</i> <u>u</u></p>\n")
  assert_eq(
    render("<p>p</p><h2>h</h2><ul><li>li</li></ul>"),
    "<p>p</p><h2>h</h2><ul><li>li</li></ul>",
  )
  assert_eq(
    render("<details open><summary>s</summary>body</details>"),
    "<details open=\"\"><summary>s</summary>body</details>",
  )
  assert_eq(
    render("<span class=\"a\" style=\"color:red\">s</span>"),
    "<p><span class=\"a\">s</span></p>\n",
  )
}

///|
test "forbidden tags follow the browser's content rules" {
  // Raw text: the content is not markup and is dropped with the tag.
  assert_eq(render("<script>alert(1)</script>after"), "after")
  assert_eq(render("<style>p{}</style>after"), "after")
  assert_eq(render("<iframe src=\"x\">fallback</iframe>"), "")
  assert_eq(render("<textarea>text</textarea>"), "text")
  // FORBID_CONTENTS: the whole subtree goes.
  assert_eq(render("<video src=\"x\">v</video>"), "<p></p>\n")
  assert_eq(render("<audio src=\"x\">a</audio>"), "<p></p>\n")
  assert_eq(render("<svg><circle /></svg>"), "<p></p>\n")
  assert_eq(render("<math><mi>x</mi></math>"), "<p></p>\n")
  // Unwrapped: the tag disappears, its text stays.
  assert_eq(render("<button>b</button>"), "<p>b</p>\n")
  assert_eq(render("<select><option>o</option></select>"), "<p>o</p>\n")
  assert_eq(render("<custom-tag>x</custom-tag>"), "<p>x</p>\n")
  assert_eq(render("<img src=\"x\" alt=\"a\">"), "")
}

///|
test "an unclosed dropping element swallows the rest of its block" {
  let html = render("a <script> b\n\nnext para\n\n- [ ] task")
  assert_true(html.has_prefix("<p>a "))
  assert_false(html.contains("<input"))
  assert_false(html.contains("next para"))
}

///|
test "attribute policy keeps safe names and drops the rest" {
  assert_eq(
    render("<p title=\"  spaced  \" aria-hidden=\"true\" data-x=\"1\" onclick=\"x\" style=\"c\">p</p>"),
    "<p title=\"spaced\" aria-hidden=\"true\">p</p>",
  )
  assert_eq(render("<p hidden>x</p>"), "<p hidden=\"\">x</p>")
  assert_eq(render("<label for=\"x\">l</label>"), "<p><label for=\"x\">l</label></p>\n")
  assert_eq(render("<div for=\"x\">d</div>"), "<div>d</div>")
  assert_eq(render("<p class=\"a\" class=\"b\">p</p>"), "<p class=\"a\">p</p>")
  assert_eq(render("<p lang=\"x:y\">p</p>"), "<p>p</p>")
  assert_eq(render("<p title=\"a &amp; b\">x</p>"), "<p title=\"a &amp; b\">x</p>")
}

///|
test "raw html links are hardened like generated ones" {
  assert_eq(
    render("<a href=\"https://e.test\">a</a>"),
    "<p><a href=\"https://e.test\" target=\"_blank\" rel=\"noopener noreferrer\">a</a></p>\n",
  )
  assert_eq(
    render("<a href=\"mailto:a@b.co\">m</a>"),
    "<p><a href=\"mailto:a@b.co\" rel=\"noopener noreferrer\">m</a></p>\n",
  )
  assert_eq(
    render("<a href=\"javascript:alert(1)\">js</a>"),
    "<p><a rel=\"noopener noreferrer\">js</a></p>\n",
  )
  assert_eq(
    render("<a>no href</a>"),
    "<p><a rel=\"noopener noreferrer\">no href</a></p>\n",
  )
}

///|
test "comments and declarations are dropped" {
  assert_eq(render("<!--c-->text<!---->more<?pi?>x"), "textmorex")
}

///|
test "gfm tables need no leading pipe" {
  assert_eq(
    render("a | b\n--- | ---\n1 | 2"),
    "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody><tr>\n<td>1</td>\n<td>2</td>\n</tr>\n</tbody></table>\n",
  )
}

///|
test "table alignment is preserved and cells clamp to the header" {
  assert_eq(
    render("a | b | c\n:-- | :-: | --:\n1 | 2 | 3 | 4"),
    "<table>\n<thead>\n<tr>\n<th align=\"left\">a</th>\n<th align=\"center\">b</th>\n<th align=\"right\">c</th>\n</tr>\n</thead>\n<tbody><tr>\n<td align=\"left\">1</td>\n<td align=\"center\">2</td>\n<td align=\"right\">3</td>\n</tr>\n</tbody></table>\n",
  )
  assert_eq(
    render("a | b\n--- | ---\n1"),
    "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody><tr>\n<td>1</td>\n<td></td>\n</tr>\n</tbody></table>\n",
  )
}

///|
test "a header-only table has no body" {
  assert_eq(
    render("|a|b|\n|-|-|"),
    "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n</table>\n",
  )
}

///|
test "mismatched column counts stay a paragraph" {
  assert_eq(render("a | b | c\n--- | ---\n1 | 2"), "<p>a | b | c<br>--- | ---<br>1 | 2</p>\n")
}

///|
test "a table needs a real delimiter row" {
  assert_eq(render("| a | b |\ntext"), "<p>| a | b |<br>text</p>\n")
  assert_eq(render("abc\n:--"), "<table>\n<thead>\n<tr>\n<th align=\"left\">abc</th>\n</tr>\n</thead>\n</table>\n")
}

///|
test "tables render inside quotes and list items" {
  let quoted = render("> a | b\n> --- | ---\n> 1 | 2")
  assert_true(quoted.contains("<blockquote>"))
  assert_true(quoted.contains("<th>a</th>"))
  let listed = render("- a | b\n  --- | ---\n  1 | 2")
  assert_true(listed.contains("<li><table>") || listed.contains("<li><p>"))
  assert_true(listed.contains("<th>a</th>"))
}

///|
test "table cells keep inline syntax and never become tasks" {
  assert_eq(
    render("| a | b |\n| --- | --- |\n| **1** | - [ ] not a task |"),
    "<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody><tr>\n<td><strong>1</strong></td>\n<td>- [ ] not a task</td>\n</tr>\n</tbody></table>\n",
  )
  assert_eq(task_offsets("| a |\n|---|\n| - [ ] x |").unwrap().length(), 0)
}

///|
test "table markup never wraps in a div" {
  let html = render("| a |\n|---|\n| 1 |")
  assert_false(html.contains("md-table"))
  assert_true(html.contains("<table>"))
}

///|
test "relative and safe-scheme links keep their href" {
  assert_eq(
    render("[c](/rel) [a](./x) [b](//x.test/y) [m](mailto:a@b.co) [f](#frag) [t](tel:+1)"),
    "<p><a href=\"/rel\" rel=\"noopener noreferrer\">c</a> <a href=\"./x\" rel=\"noopener noreferrer\">a</a> <a href=\"//x.test/y\" rel=\"noopener noreferrer\">b</a> <a href=\"mailto:a@b.co\" rel=\"noopener noreferrer\">m</a> <a href=\"#frag\" rel=\"noopener noreferrer\">f</a> <a href=\"tel:+1\" rel=\"noopener noreferrer\">t</a></p>\n",
  )
}

///|
test "data and unknown schemes keep the anchor without a href" {
  assert_eq(
    render("[d](data:text/plain,hi) [j](javascript:alert(1)) [x](foo:bar)"),
    "<p><a rel=\"noopener noreferrer\">d</a> <a rel=\"noopener noreferrer\">j</a> <a rel=\"noopener noreferrer\">x</a></p>\n",
  )
}

///|
test "a link title is preserved" {
  assert_eq(
    render("[t](https://e.test \"ti\")"),
    "<p><a href=\"https://e.test\" title=\"ti\" target=\"_blank\" rel=\"noopener noreferrer\">t</a></p>\n",
  )
}

///|
test "link destinations are percent-encoded" {
  assert_eq(
    render("[a](https://x.test/\u{00E4})"),
    "<p><a href=\"https://x.test/%C3%A4\" target=\"_blank\" rel=\"noopener noreferrer\">a</a></p>\n",
  )
  assert_eq(
    render("[a](https://x.test/a%20b)"),
    "<p><a href=\"https://x.test/a%20b\" target=\"_blank\" rel=\"noopener noreferrer\">a</a></p>\n",
  )
}

///|
test "bare autolinks become links" {
  assert_eq(
    render("see https://x.test/a. and www.y.test, a@b.co ok"),
    "<p>see <a href=\"https://x.test/a\" target=\"_blank\" rel=\"noopener noreferrer\">https://x.test/a</a>. and <a href=\"http://www.y.test\" target=\"_blank\" rel=\"noopener noreferrer\">www.y.test</a>, <a href=\"mailto:a@b.co\" rel=\"noopener noreferrer\">a@b.co</a> ok</p>\n",
  )
  assert_eq(
    render("(https://x.test/p) and https://x.test/q_b."),
    "<p>(<a href=\"https://x.test/p\" target=\"_blank\" rel=\"noopener noreferrer\">https://x.test/p</a>) and <a href=\"https://x.test/q_b\" target=\"_blank\" rel=\"noopener noreferrer\">https://x.test/q_b</a>.</p>\n",
  )
}

///|
test "autolinks stay out of link text and code" {
  assert_eq(
    render("[see https://x.test](/x)"),
    "<p><a href=\"/x\" rel=\"noopener noreferrer\">see https://x.test</a></p>\n",
  )
  assert_eq(render("`https://x.test`"), "<p><code>https://x.test</code></p>\n")
  assert_eq(render("awww.x.test"), "<p>awww.x.test</p>\n")
}

///|
test "ordered lists keep their start number" {
  assert_eq(render("10. ten\n11. eleven"), "<ol start=\"10\">\n<li>ten</li>\n<li>eleven</li>\n</ol>\n")
  assert_eq(render("0. zero\n1. one"), "<ol start=\"0\">\n<li>zero</li>\n<li>one</li>\n</ol>\n")
  assert_eq(render("1. one"), "<ol>\n<li>one</li>\n</ol>\n")
}

///|
test "text escapes only the characters the browser re-encodes" {
  assert_eq(render("it's \"quoted\" & <ok>"), "<p>it's \"quoted\" &amp; </p>\n")
  assert_eq(render("AT&T and &foo; and &amp; here"), "<p>AT&amp;T and &amp;foo; and &amp; here</p>\n")
  assert_eq(render("a > b"), "<p>a &gt; b</p>\n")
}

///|
test "code blocks keep a trailing newline" {
  assert_eq(
    render("```js\na\n\nb\n```"),
    "<div class=\"md-code-block\"><div class=\"md-code-head\"><span class=\"md-code-lang\">js</span><button type=\"button\" class=\"md-code-copy\" aria-label=\"Copy js code\">Copy</button></div><pre class=\"language-js\"><code class=\"language-js\">a\n\nb\n</code></pre></div>\n",
  )
  assert_eq(
    render("    ind\n    code\n"),
    "<div class=\"md-code-block\"><div class=\"md-code-head\"><button type=\"button\" class=\"md-code-copy\" aria-label=\"Copy code\">Copy</button></div><pre><code>ind\ncode\n</code></pre></div>\n",
  )
  assert_eq(
    render("```\n```"),
    "<div class=\"md-code-block\"><div class=\"md-code-head\"><button type=\"button\" class=\"md-code-copy\" aria-label=\"Copy code\">Copy</button></div><pre><code></code></pre></div>\n",
  )
}

///|
test "images are dropped, not replaced by their alt text" {
  assert_eq(render("![alt text](https://e.test/i.png)"), "<p></p>\n")
  assert_eq(render("![`<b>`](x)"), "<p></p>\n")
  assert_eq(render("[![i](x)](y)"), "<p><a href=\"y\" rel=\"noopener noreferrer\"></a></p>\n")
}

///|
test "soft line breaks follow breaks:true" {
  assert_eq(render("a\nb"), "<p>a<br>b</p>\n")
  assert_eq(render("a  \nb"), "<p>a<br>b</p>\n")
  assert_eq(render("a\\\nb"), "<p>a<br>b</p>\n")
}

///|
test "task markers require a label, exactly like marked" {
  // `- [ ]` and `- [ ] ` have no label and stay literal text.
  assert_eq(render("- [ ]\n- [x]"), "<ul>\n<li>[ ]</li>\n<li>[x]</li>\n</ul>\n")
  assert_eq(
    render("- [ ] \n- [ ] a"),
    "<ul class=\"contains-task-list\">\n<li>[ ]</li>\n<li class=\"task-list-item\"><input type=\"checkbox\" data-task-index=\"0\" disabled=\"\" aria-label=\"a\"> a</li>\n</ul>\n",
  )
  // A non-GFM bracket stays text and never takes a checkbox index.
  assert_eq(
    render("- [a] text\n- [ ] real"),
    "<ul class=\"contains-task-list\">\n<li>[a] text</li>\n<li class=\"task-list-item\"><input type=\"checkbox\" data-task-index=\"0\" disabled=\"\" aria-label=\"real\"> real</li>\n</ul>\n",
  )
}

///|
test "checkbox labels collapse whitespace and skip nested lists" {
  assert_eq(render("- [x] a<br>b"), "<ul class=\"contains-task-list\">\n<li class=\"task-list-item\"><input type=\"checkbox\" data-task-index=\"0\" checked=\"\" disabled=\"\" aria-label=\"ab\"> a<br>b</li>\n</ul>\n")
  assert_true(render("- [x] a\n  - [ ] b").contains("aria-label=\"a\""))
  // An item with no text falls back to its list position.
  assert_true(render("- [ ] **b** `c` [l](/x)").contains("aria-label=\"b c l\""))
}

///|
test "a long label is truncated at 120 units" {
  let long = "x".repeat(200)
  let html = render("- [ ] " + long)
  let label = "x".repeat(117) + "…"
  assert_true(html.contains("aria-label=\"" + label + "\""))
}
