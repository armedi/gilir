///|
/// Tests for GFM task-list offset collection and toggling, ported from main's
/// `markdown-tasks.test.js`.

///|
test "finds every marker in a basic list" {
  assert_eq(markers("- [ ] todo\n- [x] done"), [' ', 'x'])
}

///|
test "ignores markers in fenced code blocks" {
  let source = "```md\n- [ ] code\n- [x] code\n```\n\n- [ ] real"
  assert_eq(markers(source), [' '])
}

///|
test "fenced code inside a list item never shifts the mapping" {
  let source = "- intro\n  ```\n  - [ ] code\n  ```\n- [ ] real"
  assert_eq(markers(source), [' '])
  assert_eq(
    toggle_task(source, 0),
    "- intro\n  ```\n  - [ ] code\n  ```\n- [x] real",
  )
}

///|
test "indented code inside a list item never shifts the mapping" {
  let source = "- intro\n\n      - [ ] code\n\n- [ ] real"
  assert_eq(markers(source), [' '])
}

///|
test "a same-line nested task list maps both markers" {
  let source = "- - [ ] nested\n- [ ] next"
  assert_eq(markers(source), [' ', ' '])
  assert_eq(toggle_task(source, 0), "- - [x] nested\n- [ ] next")
}

///|
test "a lazily continued blockquote keeps later task items aligned" {
  let source = "> before\nlazy\n> - [ ] item\n\n- [ ] next"
  assert_eq(markers(source), [' ', ' '])
  assert_eq(
    toggle_task(source, 1),
    "> before\nlazy\n> - [ ] item\n\n- [x] next",
  )
}

///|
test "ignores markers in tilde fences" {
  let source = "~~~\n- [ ] code\n~~~\n- [x] real"
  assert_eq(markers(source), ['x'])
}

///|
test "ignores markers in indented and tab-indented code blocks" {
  assert_eq(markers("    - [ ] code\n\n- [ ] real"), [' '])
  assert_eq(markers("\t- [ ] code\n\n- [x] real"), ['x'])
}

///|
test "handles nested lists" {
  let source = "- [ ] a\n  - [x] b\n    - [ ] c"
  assert_eq(markers(source), [' ', 'x', ' '])
}

///|
test "handles mixed bullet and ordered markers" {
  let source = "* [ ] star\n\n+ [x] plus\n\n1. [ ] one\n2. [X] two"
  assert_eq(markers(source), [' ', 'x', ' ', 'X'])
}

///|
test "handles blockquoted task lists" {
  let source = "> - [ ] one\n>   - [x] two\n>     - [ ] three\n\n- [ ] four"
  assert_eq(markers(source), [' ', 'x', ' ', ' '])
}

///|
test "ignores markers inside fenced code in a blockquote" {
  let source = "> ```\n> - [ ] code\n> ```\n\n- [ ] real"
  assert_eq(markers(source), [' '])
}

///|
test "ignores markers inside fenced code nested in a list item" {
  let source = "- item\n  ```md\n  - [ ] fake\n  ```\n  - [ ] real"
  assert_eq(markers(source), [' '])
}

///|
test "ignores inline code markers" {
  let source = "`- [ ] inline`\n\n- [ ] real"
  assert_eq(markers(source), [' '])
}

///|
test "handles loose lists and multi-line items" {
  assert_eq(markers("- [ ] a\n\n- [x] b\n\n  paragraph"), [' ', 'x'])
  assert_eq(markers("- [ ] first\n  continues\n\n- [x] second"), [' ', 'x'])
}

///|
test "handles duplicate item text positionally" {
  assert_eq(markers("- [ ] same\n- [ ] same\n- [ ] same"), [' ', ' ', ' '])
  assert_eq(markers("- [ ] a\n  - [ ] a\n- [ ] b"), [' ', ' ', ' '])
}

///|
test "handles crlf sources" {
  assert_eq(markers("- [ ] a\r\n- [x] b"), [' ', 'x'])
}

///|
test "counts one marker per task token" {
  let source = [
    "### Heading", "", "1. step", "   - [ ] sub", "2. [x] second", "",
    "| a | b |", "|---|---|", "| - [ ] not a task | y |", "", "```",
    "- [ ] fenced", "```", "", "> - [ ] quoted",
  ].join("\n")
  // marked reports three task tokens for this source.
  assert_eq(task_offsets(source).unwrap().length(), 3)
}

///|
test "returns nothing for empty or plain sources" {
  assert_eq(markers(""), [])
  assert_eq(markers("just text\n\n- plain item"), [])
}

///|
test "checks an unchecked item" {
  assert_eq(toggle_task("- [ ] a\n- [x] b", 0), "- [x] a\n- [x] b")
}

///|
test "unchecks a checked item, preserving the letter case" {
  assert_eq(toggle_task("- [ ] a\n- [X] b", 1), "- [ ] a\n- [ ] b")
}

///|
test "never mutates fenced code" {
  let source = "```md\n- [ ] code\n```\n\n- [ ] real"
  assert_eq(
    toggle_task(source, 0),
    "```md\n- [ ] code\n```\n\n- [x] real",
  )
}

///|
test "never mutates indented code" {
  let source = "    - [ ] code\n\n- [ ] real"
  assert_eq(toggle_task(source, 0), "    - [ ] code\n\n- [x] real")
}

///|
test "toggles nested items independently" {
  let source = "- [ ] a\n  - [x] b\n    - [ ] c"
  assert_eq(toggle_task(source, 2), "- [ ] a\n  - [x] b\n    - [x] c")
  assert_eq(toggle_task(source, 1), "- [ ] a\n  - [ ] b\n    - [ ] c")
}

///|
test "toggles blockquoted items" {
  let source = "> - [ ] q\n>   more\n\n- [ ] real"
  assert_eq(
    toggle_task(source, 0),
    "> - [x] q\n>   more\n\n- [ ] real",
  )
}

///|
test "round-trips checked state back to the original source" {
  let source = "- [ ] a\n  - [x] b\n> - [x] q\n\n1. [ ] one"
  let offsets = task_offsets(source).unwrap()
  let mut index = 0
  while index < offsets.length() {
    assert_eq(
      toggle_task(toggle_task(source, index), index),
      source,
    )
    index = index + 1
  }
}

///|
test "normalizes an uppercase X to lowercase when re-checked" {
  assert_eq(toggle_task(toggle_task("- [X] q", 0), 0), "- [x] q")
}

///|
test "returns the source unchanged for out-of-range or invalid indexes" {
  let source = "- [ ] a"
  assert_eq(toggle_task(source, 5), source)
  assert_eq(toggle_task(source, -1), source)
}

///|
test "handles empty input" {
  assert_eq(toggle_task("", 0), "")
}

///|
test "a misaligned document fails closed" {
  // A parsed document whose offsets do not match the source it is rendered
  // against must not offer any interactive checkbox.
  // The parsed document has the same number of markers as the source, but the
  // second source character is `x` where the document says ` `. Alignment
  // fails on the character, so no checkbox may be interactive.
  let parsed = @cmark.Doc::from_string("- [ ] a\n- [ ] b", strict=false, locs=true)
  let html = render_doc(parsed, "- [ ] a\n- [x] b", true)
  assert_eq(count_occurrences(html, "<input"), 2)
  assert_false(html.contains("class=\"task-checkbox\""))
  assert_eq(count_occurrences(html, "disabled=\"\""), 2)
}
