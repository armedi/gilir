///|
test "relative redirects resolve against the base path" {
  assert_eq(resolve_location("https://host/a/b/c", "d"), "https://host/a/b/d")
  assert_eq(resolve_location("https://host/a/b/c", "/x"), "https://host/x")
  assert_eq(
    resolve_location("https://host/a/b", "https://other/z"),
    "https://other/z",
  )
  assert_eq(resolve_location("https://host/a/b", "//cdn/x"), "https://cdn/x")
  assert_eq(
    resolve_location(
      "https://host/releases/latest/download/VERSION", "SHA256SUMS",
    ),
    "https://host/releases/latest/download/SHA256SUMS",
  )
}

///|
test "an explicit release replaces latest/download" {
  let base = "https://github.com/armedi/gilir/releases/latest/download"
  let version = @domain.SemVer::parse("0.6.0").unwrap()
  assert_eq(
    release_base_for(base, version),
    "https://github.com/armedi/gilir/releases/download/v0.6.0",
  )
  // A pinned or local base is used as-is.
  let pinned = "https://example.test/releases/download/v0.6.0"
  assert_eq(release_base_for(pinned, version), pinned)
  let loopback = "http://127.0.0.1:1/release"
  assert_eq(release_base_for(loopback, version), loopback)
}

///|
test "query-only and dot-segment redirects resolve correctly" {
  assert_eq(
    resolve_location("https://host/a/b?old=1", "?new=2"),
    "https://host/a/b?new=2",
  )
  assert_eq(resolve_location("https://host/a/b", "../c"), "https://host/c")
}
