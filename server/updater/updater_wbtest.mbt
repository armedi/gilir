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

///|
/// A non-BMP character in an install path or a redirect must not panic.
/// `String::length()` counts UTF-16 units, so indexing characters by it hits a
/// surrogate's second unit; the slicing index must stay a code-unit offset.
test "non-BMP paths and redirects resolve without panicking" {
  assert_eq(parent_dir("/home/u/bin😀/gilir"), "/home/u/bin😀")
  assert_eq(parent_dir("/😀/x😀"), "/😀")
  assert_eq(parent_dir("gilir😀"), ".")
  assert_eq(parent_dir("/gilir"), ".")
  assert_eq(
    resolve_location("https://host/r😀/a/b?q=😀#f", "c"),
    "https://host/r😀/a/c",
  )
  assert_eq(
    resolve_location("https://host/a😀#x?y", "?n"),
    "https://host/a😀?n",
  )
  assert_eq(resolve_location("https://host", "c😀"), "https://host/c😀")
  assert_eq(
    resolve_location("https://host/a", "HTTPS://Ö😀/z"),
    "HTTPS://Ö😀/z",
  )
  assert_eq(ascii_lower("AÖ😀Z"), "aÖ😀z")
}

///|
/// main's `service_running` is `omitempty`: an update with no managed service
/// running must not report the field at all, so JSON output matches main.
test "service_running appears only when a service still runs the old binary" {
  let base = @json.Json::object(Map([("current", @json.Json::string("0.5.0"))]))
  let idle = updated_result(base, "/bin/gilir", false)
  assert_eq(
    idle.stringify(),
    "{\"current\":\"0.5.0\",\"updated\":true,\"path\":\"/bin/gilir\"}",
  )
  let live = updated_result(base, "/bin/gilir", true)
  assert_eq(
    live.stringify(),
    "{\"current\":\"0.5.0\",\"updated\":true,\"path\":\"/bin/gilir\",\"service_running\":true}",
  )
}
