///|
/// The embedded HTML shell is main's `web/index.html`: the same `#root` mount
/// point, `color-scheme`, `theme-color` and favicon, so a browser treats the
/// port's page like main's.
test "the shell is main's index.html with a root mount point" {
  let html = index_html()
  assert_true(html.contains("<div id=\"root\"></div>"))
  assert_true(html.contains("name=\"color-scheme\" content=\"light\""))
  assert_true(html.contains("name=\"theme-color\" content=\"#f2f3f0\""))
  assert_true(
    html.contains(
      "rel=\"icon\" type=\"image/svg+xml\" href=\"/assets/favicon.svg\"",
    ),
  )
  assert_true(html.contains("<title>Gilir</title>"))
  // The port used to mount on `#app` and carry a `<noscript>` block main does
  // not have; both are gone.
  assert_false(html.contains("id=\"app\""))
  assert_false(html.contains("<noscript>"))
}

///|
/// The favicon is main's brand asset, not a placeholder.
test "the favicon is the Gilir brand mark" {
  let svg = favicon_svg()
  assert_true(svg.contains("gilir-favicon-bg"))
  assert_true(svg.contains("viewBox=\"0 0 64 64\""))
}
