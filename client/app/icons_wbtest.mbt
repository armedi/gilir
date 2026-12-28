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
