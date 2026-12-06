///|
/// Locate the start tag that carries `needle`, from the `<` before it to the
/// closing `>`. Rabbita renders attributes in map order, so tests inspect one
/// tag at a time rather than a fixed attribute sequence.
fn tag_of(html : String, needle : String) -> String {
  let at = match html.find(needle) {
    Some(value) => value
    None => return ""
  }
  let mut start = at
  while start > 0 {
    if html.get_char(start - 1).unwrap() == '<' {
      break
    }
    start = start - 1
  }
  let end = match html[start:].find(">") {
    Some(value) => value
    None => return html[start:].to_owned()
  }
  html[start:start + end + 1].to_owned()
}

///|
/// The header renders main's brand mark as a real SVG inside `span.brand-mark`.
test "the brand mark is main's SVG" {
  let html = render(initial())
  assert_true(html.contains("class=\"brand-mark\""))
  assert_true(
    html.contains("<svg width=\"24\" height=\"24\" viewBox=\"0 0 64 64\""),
  )
  assert_true(html.contains("id=\"gilir-header-mark-bg\""))
  assert_true(html.contains("M24 13H49C50.1046 13 51 13.8954 51 15V19"))
  assert_true(html.contains("M31.4 28H47C49.2091 28 51 29.7909 51 32V40"))
}

///|
/// The concurrency stepper draws main's minus and plus glyphs, not text.
test "the concurrency stepper draws main's minus and plus glyphs" {
  let html = render(initial())
  assert_true(
    html.contains("<svg width=\"11\" height=\"11\" viewBox=\"0 0 12 12\""),
  )
  assert_true(html.contains("d=\"M2.5 6H9.5\""))
  assert_true(html.contains("d=\"M6 2.5V9.5M2.5 6H9.5\""))
  // Both stepper buttons carry the tooltip and the accessible label main has.
  let minus = tag_of(html, "aria-label=\"Decrease max concurrency\"")
  assert_true(minus.contains("title=\"Decrease max concurrency\""))
  let plus = tag_of(html, "aria-label=\"Increase max concurrency\"")
  assert_true(plus.contains("title=\"Increase max concurrency\""))
  // The old text glyphs are gone.
  assert_false(html.contains(">−<"))
  assert_false(html.contains(">+<"))
}

///|
/// The queue footer shows the folder icon, the label and the repo/project count.
test "the queue footer shows the folder icon" {
  let html = render(initial())
  let footer = tag_of(html, "panel-foot-link")
  assert_true(footer.contains("class=\"panel-foot-link\""))
  assert_true(
    html.contains("<svg width=\"14\" height=\"14\" viewBox=\"0 0 16 16\""),
  )
  assert_true(html.contains("M2.25 4.25C2.25 3.42 2.92 2.75 3.75 2.75H6.4"))
  // The label and count still render, from the trusted fragment.
  assert_true(html.contains("<span>Projects &amp; Repos</span>"))
  assert_true(html.contains("class=\"panel-foot-meta\""))
}
