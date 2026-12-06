///|
/// The vendored dashboard fonts are embedded, referenced by the served
/// stylesheet, and reachable under the CSP.
test "the stylesheet declares the two family faces main loads" {
  let css = styles_css()
  assert_true(css.contains("font-family: 'Instrument Sans Variable'"))
  assert_true(css.contains("font-family: 'JetBrains Mono Variable'"))
  // The @font-face rules come ahead of main's own stylesheet, which still ends
  // the response byte-for-byte.
  assert_true(css.has_suffix(embedded_styles_css))
}

///|
/// Every font URL in the served CSS resolves to embedded bytes, and each body
/// is a real WOFF2 file, so the browser never asks for a missing asset.
test "every declared font URL is embedded as WOFF2" {
  let css = styles_css()
  let paths = font_paths()
  assert_eq(paths.length(), 8)
  for path in paths {
    assert_true(css.contains("url(" + path + ")"))
    match font(path) {
      Some(body) => {
        assert_true(body.length() > 1000)
        // WOFF2 files start with the magic `wOF2`.
        assert_true(body[0:4] == b"wOF2")
      }
      None => fail(path + " has no embedded body")
    }
  }
  // No declared URL points outside the embedded set.
  assert_false(css.contains("url(data:"))
  assert_false(css.contains("url(./files/"))
}
