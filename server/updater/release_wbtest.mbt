///|
/// Tests for the release layer: origin canonicalisation, redirect resolution,
/// SHA256SUMS parsing and the release-version rules. The download cap and the
/// bounded smoke test need a process or a stream, so they live in
/// `update_wbtest.mbt`.
///
/// These run without a network: the pure parsers are called directly, and the
/// HTTP paths use an in-process server bound to 127.0.0.1.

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
test "query-only and dot-segment redirects resolve correctly" {
  assert_eq(
    resolve_location("https://host/a/b?old=1", "?new=2"),
    "https://host/a/b?new=2",
  )
  assert_eq(resolve_location("https://host/a/b", "../c"), "https://host/c")
}

///|
/// A non-BMP character in a redirect must not panic. `String::length()` counts
/// UTF-16 units, so slicing must stay a code-unit offset.
test "non-BMP redirects resolve without panicking" {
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
/// The default origin is recognized however it is spelled, and canonicalised to
/// the HTTPS form; every other base is a mirror and keeps its own scheme.
test "origin from env canonicalises GitHub spellings to https" {
  let cases : Array[(String?, String?, String, Bool)] = [
    (None, None, DEFAULT_RELEASE_ORIGIN, true),
    (Some(""), None, DEFAULT_RELEASE_ORIGIN, true),
    (
      Some("https://github.com/armedi/gilir/releases/latest/download/"),
      None,
      DEFAULT_RELEASE_ORIGIN,
      true,
    ),
    (
      Some("http://github.com/armedi/gilir/releases/latest/download"),
      Some("1"),
      DEFAULT_RELEASE_ORIGIN,
      true,
    ),
    (
      Some("https://GitHub.com/armedi/gilir/releases/latest/download"),
      None,
      DEFAULT_RELEASE_ORIGIN,
      true,
    ),
    (
      Some("https://github.com:443/armedi/gilir/releases/latest/download"),
      None,
      DEFAULT_RELEASE_ORIGIN,
      true,
    ),
  ]
  for (base, allow, want_base, want_https_only) in cases {
    let origin = origin_from(base, allow)
    assert_eq(origin.base, want_base)
    assert_eq(origin.https_only, want_https_only)
  }
}

///|
test "a mirror keeps its own scheme and needs the http opt-in" {
  let https_mirror = origin_from(
    Some("https://mirror.test/releases/latest/download"), None,
  )
  assert_eq(https_mirror.base, "https://mirror.test/releases/latest/download")
  assert_eq(https_mirror.https_only, false)
  assert_eq(https_mirror.allow_http, false)

  let http_mirror = origin_from(
    Some("http://127.0.0.1:8080/releases/latest/download/"),
    Some("1"),
  )
  assert_eq(http_mirror.base, "http://127.0.0.1:8080/releases/latest/download")
  assert_eq(http_mirror.allow_http, true)
}

///|
/// A lookalike path is a mirror, not the default: the whole releases prefix
/// must match, so a re-hosted fork cannot inherit the default's guarantees.
test "an origin that only looks like GitHub's is a mirror" {
  assert_false(is_default_origin(
    "https://github.com/other/repo/releases/latest/download",
  ))
  assert_false(is_default_origin("https://github.com/armedi/gilir/releases"))
  assert_false(is_default_origin("ftp://github.com/armedi/gilir"))
}

///|
test "the default origin refuses plain HTTP on any hop" {
  let origin = origin_from(None, Some("1"))
  // ALLOW_HTTP must not open the canonical origin: the opt-in is for mirrors.
  let refused = try {
    ensure_scheme_allowed(origin, "http://github.com/x")
    false
  } catch {
    _ => true
  }
  assert_true(refused)
  // An https hop is always fine.
  ensure_scheme_allowed(origin, "https://github.com/x")
}

///|
test "a mirror needs the opt-in before a plain HTTP hop" {
  let strict = origin_from(Some("https://mirror.test/releases/latest/download"), None)
  let refused = try {
    ensure_scheme_allowed(strict, "http://mirror.test/x")
    false
  } catch {
    _ => true
  }
  assert_true(refused)

  let allowed = origin_from(
    Some("http://mirror.test/releases/latest/download"), Some("1"),
  )
  ensure_scheme_allowed(allowed, "http://mirror.test/x")
}

///|
/// SHA256SUMS is read the sha256sum way: two whitespace-separated fields, an
/// optional `*` binary marker, CRLF tolerated, first match wins, and the digest
/// must be 64 hexadecimal characters after lowercasing.
test "SHA256SUMS parsing is strict about names and digests" {
  let digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  let body = fn(text) { @utf8.encode(text) }

  // Plain two-space form.
  assert_eq(
    parse_sha256sums(body("\{digest}  gilir-linux-x64\n"), "gilir-linux-x64"),
    digest,
  )
  // The binary marker and CRLF.
  assert_eq(
    parse_sha256sums(
      body("\{digest} *gilir-linux-x64\r\n"), "gilir-linux-x64",
    ),
    digest,
  )
  // A tab between fields is whitespace too.
  assert_eq(
    parse_sha256sums(body("\{digest}\tgilir-linux-x64\n"), "gilir-linux-x64"),
    digest,
  )
  // Uppercase digests are normalised, as main does.
  let upper = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"
  assert_eq(
    parse_sha256sums(body("\{upper}  gilir-linux-x64\n"), "gilir-linux-x64"),
    digest,
  )
  // Other assets do not match, and the first matching line wins.
  assert_eq(
    parse_sha256sums(
      body(
        "\{digest}  gilir-linux-arm64\n" +
        "\{digest}  gilir-linux-x64\n" +
        "\{digest}  gilir-linux-x64\n",
      ),
      "gilir-linux-x64",
    ),
    digest,
  )
  // A line whose name merely ends with the asset is not a match.
  let suffix_miss = try {
    let _ = parse_sha256sums(
      body("\{digest}  not-gilir-linux-x64\n"), "gilir-linux-x64",
    )
    false
  } catch {
    _ => true
  }
  assert_true(suffix_miss)
}

///|
test "SHA256SUMS rejects malformed, short and oversized entries" {
  let digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  let body = fn(text) { @utf8.encode(text) }
  // Three fields is not the sha256sum format.
  let three = try {
    let _ = parse_sha256sums(body("\{digest}  x  gilir-linux-x64\n"), "gilir-linux-x64")
    false
  } catch {
    _ => true
  }
  assert_true(three)
  // A short digest names the asset but cannot be used.
  let short = try {
    let _ = parse_sha256sums(body("abc  gilir-linux-x64\n"), "gilir-linux-x64")
    false
  } catch {
    _ => true
  }
  assert_true(short)
  // Non-hex characters are invalid, not a matching checksum.
  let non_hex = try {
    let _ = parse_sha256sums(
      body("\{digest[:63]}z  gilir-linux-x64\n"), "gilir-linux-x64",
    )
    false
  } catch {
    _ => true
  }
  assert_true(non_hex)
  // No entry at all.
  let absent = try {
    let _ = parse_sha256sums(body("\{digest}  other\n"), "gilir-linux-x64")
    false
  } catch {
    _ => true
  }
  assert_true(absent)
  // The cap is exact: a document at the limit is read, one byte past is not.
  // The valid line sits at the front, so the padded document is otherwise
  // blank lines and still parses.
  let line = digest + "  gilir-linux-x64\n"
  let padding = "0".repeat(MAX_CHECKSUM_BYTES - line.length())
  let exact_doc = line + padding
  assert_true(exact_doc.length() == MAX_CHECKSUM_BYTES)
  assert_eq(
    parse_sha256sums(body(exact_doc), "gilir-linux-x64"),
    digest,
  )
  let oversized = try {
    let _ = parse_sha256sums(
      body(exact_doc + "0"), "gilir-linux-x64",
    )
    false
  } catch {
    _ => true
  }
  assert_true(oversized)
}

///|
/// A pinned release needs a base that can address a tag. The latest base is
/// rewritten; a base that already names the tag is kept; anything else fails
/// rather than installing whatever it happens to serve.
test "release_base_for rewrites latest/download and fails closed otherwise" {
  let latest = "https://github.com/armedi/gilir/releases/latest/download"
  assert_eq(
    release_base_for(latest, "0.6.0") catch { _ => "" },
    "https://github.com/armedi/gilir/releases/download/v0.6.0",
  )
  let flat = "https://example.test/releases"
  assert_eq(release_base_for(flat, "0.6.0") catch { _ => "unreachable" }, "unreachable")
  // The same tag base reads fine, so a retry after a mid-update pin works.
  assert_eq(
    release_base_for("https://example.test/download/v0.6.0", "0.6.0") catch {
      _ => ""
    },
    "https://example.test/download/v0.6.0",
  )
}

///|
test "the lock path is per-target and short" {
  let a = self_update_lock_path("/tmp", "/usr/local/bin/gilir")
  let b = self_update_lock_path("/tmp", "/opt/gilir/gilir")
  assert_true(a != b)
  assert_true(a.has_prefix("/tmp/gilir-self-update-"))
  assert_true(a.has_suffix(".lock"))
  // Eight bytes of digest, so sixteen hex characters, keeps the name short.
  let stem = a[:a.length() - 5]
  let digest = stem[stem.rev_find("-").unwrap() + 1:]
  assert_eq(digest.length(), 16)
}

///|
/// The published limits are main's: a 1 MiB SHA256SUMS, a 128 MiB asset and a
/// 15 s smoke test. A change here is a behavior change, not a detail.
test "release limits match main" {
  assert_eq(MAX_CHECKSUM_BYTES, 1 << 20)
  assert_eq(MAX_ASSET_BYTES, 128L << 20)
  assert_eq(SMOKE_TIMEOUT_MS, 15_000)
  assert_eq(MAX_REDIRECTS, 10)
}

///|
test "the release-version rules decide what is a release" {
  let version = release_version("0.6.0")
  assert_true(version is Some(_))
  // The versions the gate must refuse are exactly those that name no release.
  assert_true(release_version("") is None)
  assert_true(release_version("dev") is None)
  assert_true(release_version("0.5.0+dirty") is None)
  assert_true(release_version("0.4.2-0.20261205051303-82debe0466b8") is None)
  // A release candidate and other build metadata are still releases.
  assert_true(release_version("1.0.0-rc.1") is Some(_))
  assert_true(release_version("0.5.0+vendor") is Some(_))
  // A stamped leading v is stripped exactly once.
  assert_true(release_version("v0.6.0") is Some(_))
  assert_true(release_version("vv0.6.0") is None)
}
