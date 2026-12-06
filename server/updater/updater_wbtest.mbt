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

///|
/// A build that cannot replace itself must classify as a refusal before any
/// network access, and must carry the reason in its hint. This is the branch
/// the real `self-update` takes on a local or pseudo-version build.
test "a non-release build is refused with a hint" {
  for display in ["0.4.2-0.20261205051303-82debe0466b8", "0.5.0", "1.0.0+dirty"] {
    let state = classify_install_for(display)
    if display == "0.5.0" {
      assert_true(state.can_self_update)
      assert_eq(state.is_release, true)
      assert_eq(state.hint, "")
    } else {
      assert_false(state.can_self_update)
      assert_eq(state.is_release, false)
      assert_true(
        state.hint.contains("self-update only applies to release binaries"),
      )
      assert_true(state.hint.contains(display), msg="hint quotes the build")
    }
  }
}

///|
/// `--check` must not order a local build against a release: it has no place
/// in the ordering, so the answer stays false and the hint explains why.
async test "check never guesses for a local build" {
  let state = classify_install_for("0.4.2-0.20261205051303-82debe0466b8")
  assert_false(state.can_self_update)
  assert_false(state.is_release)
}
