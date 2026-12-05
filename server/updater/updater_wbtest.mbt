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
test "a release version tolerates the VERSION artifact newline" {
  // release.yml writes the tag with a trailing newline; the tag itself is bare.
  let plain = match release_version("0.6.0\n") {
    Some(version) => version
    None => fail("release_version(\"0.6.0\\n\") did not parse")
  }
  assert_eq(plain.to_string(), "0.6.0")
  let dirty = match
    release_version("0.3.3-0.20261128120000-803e23255e1a+dirty\n") {
    Some(version) => version
    None => fail("release_version(dirty) did not parse")
  }
  assert_eq(dirty.to_string(), "0.3.3-0.20261128120000-803e23255e1a+dirty")
  // The tag URL the artifact is fetched from carries the same rendering.
  assert_eq(
    release_base_for(
      "https://github.com/armedi/gilir/releases/latest/download", dirty,
    ),
    "https://github.com/armedi/gilir/releases/download/v0.3.3-0.20261128120000-803e23255e1a+dirty",
  )
  assert_eq(release_version("v1.2.3"), None)
  assert_eq(release_version("01.2.3"), None)
}

///|
test "query-only and dot-segment redirects resolve correctly" {
  assert_eq(
    resolve_location("https://host/a/b?old=1", "?new=2"),
    "https://host/a/b?new=2",
  )
  assert_eq(resolve_location("https://host/a/b", "../c"), "https://host/c")
}
