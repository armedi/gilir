///|
/// Scenarios from main's `internal/semver/semver_test.go`, asserted against the
/// port's observable parse, print and order behavior.

///|
test "semver accepts release versions" {
  let accepted : Array[(String, UInt64, UInt64, UInt64, Array[String], String)] = [
    ("0.3.5", 0UL, 3UL, 5UL, [], ""),
    ("1.0.0-alpha", 1UL, 0UL, 0UL, ["alpha"], ""),
    ("1.0.0-alpha.1", 1UL, 0UL, 0UL, ["alpha", "1"], ""),
    ("1.0.0-0.3.7", 1UL, 0UL, 0UL, ["0", "3", "7"], ""),
    ("1.0.0-x.7.z.92", 1UL, 0UL, 0UL, ["x", "7", "z", "92"], ""),
    ("1.0.0+20130313144700", 1UL, 0UL, 0UL, [], "20130313144700"),
    ("1.0.0-beta+exp.sha.5114f85", 1UL, 0UL, 0UL, ["beta"], "exp.sha.5114f85"),
    ("18446744073709551615.0.0", 18446744073709551615UL, 0UL, 0UL, [], ""),
    (
      "0.3.3-0.20261128120000-803e23255e1a+dirty",
      0UL,
      3UL,
      3UL,
      ["0", "20261128120000-803e23255e1a"],
      "dirty",
    ),
    ("1.2.3+vendor", 1UL, 2UL, 3UL, [], "vendor"),
  ]
  for entry in accepted {
    let (input, major, minor, patch, prerelease, build) = entry
    let version = match SemVer::parse(input) {
      Some(version) => version
      None => fail("Parse(\{input}) failed")
    }
    assert_eq(version.major, major)
    assert_eq(version.minor, minor)
    assert_eq(version.patch, patch)
    assert_eq(version.prerelease, prerelease)
    assert_eq(version.build, build)
    assert_eq(version.to_string(), input)
  }
}

///|
test "semver rejects invalid versions" {
  for
    input in [
      "", "v", "1", "1.2", "1.2.3.4", "1.2.x", "1.2.-3", "01.2.3", "1.02.3", "1.2.03",
      "1.2.3-", "1.2.3-alpha..1", "1.2.3-alpha_1", "1.2.3+", "1.2.3+build+extra",
      "1.2.3+build_extra", "1.1.0-01", "vv1.2.3", "v1.2.3", "dev", "99999999999999999999.0.0",
      "18446744073709551616.0.0",
      // Port-only extra rejects: main rejects a leading v and any whitespace.
       " 1.2.3", "1.2.3 ", "1.2.3\n", "1.0.0+001", "1.0.0+00", "1.2.3-é",
    ] {
    assert_eq(SemVer::parse(input), None, msg="expected reject: \{input}")
  }
}

///|
test "semver orders versions per the specification" {
  // Cases from the SemVer 2.0.0 specification, in ascending order.
  let ordered = [
    "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2",
    "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "1.0.1", "1.1.0", "2.0.0",
  ]
  let mut index = 1
  while index < ordered.length() {
    let previous = SemVer::parse(ordered[index - 1]).unwrap()
    let current = SemVer::parse(ordered[index]).unwrap()
    assert_eq(
      previous.compare(current),
      -1,
      msg="Compare(\{ordered[index - 1]}, \{ordered[index]})",
    )
    assert_eq(
      current.compare(previous),
      1,
      msg="Compare(\{ordered[index]}, \{ordered[index - 1]})",
    )
    index = index + 1
  }
}

///|
test "semver orders prerelease identifiers numerically and by ASCII" {
  // N48: a plain shortlex compare puts "beta" after "rc"; ASCII puts it before.
  let beta = SemVer::parse("1.2.3-beta").unwrap()
  let rc = SemVer::parse("1.2.3-rc").unwrap()
  assert_eq(beta.compare(rc), -1)
  assert_eq(rc.compare(beta), 1)

  // ASCII code-point order, not length first ("ab" < "b" even though longer).
  assert_eq(
    SemVer::parse("1.0.0-ab")
    .unwrap()
    .compare(SemVer::parse("1.0.0-b").unwrap()),
    -1,
  )
  // Uppercase sorts before lowercase in ASCII.
  assert_eq(
    SemVer::parse("1.0.0-Z").unwrap().compare(SemVer::parse("1.0.0-a").unwrap()),
    -1,
  )

  // Numeric identifiers sort below alphanumeric ones.
  assert_eq(
    SemVer::parse("1.0.0-999")
    .unwrap()
    .compare(SemVer::parse("1.0.0-a").unwrap()),
    -1,
  )
  assert_eq(
    SemVer::parse("1.0.0-1")
    .unwrap()
    .compare(SemVer::parse("1.0.0-0a").unwrap()),
    -1,
  )

  // Numbers compare by magnitude with no overflow, regardless of digit count.
  assert_eq(
    SemVer::parse("1.0.0-beta.2")
    .unwrap()
    .compare(SemVer::parse("1.0.0-beta.11").unwrap()),
    -1,
  )
  assert_eq(
    SemVer::parse("1.0.0-beta.11")
    .unwrap()
    .compare(SemVer::parse("1.0.0-beta.2").unwrap()),
    1,
  )
  let long = SemVer::parse("1.0.0-99999999999999999999999").unwrap()
  let short = SemVer::parse("1.0.0-9999999999999999999999").unwrap()
  assert_eq(short.compare(long), -1)
  assert_eq(long.compare(short), 1)
}

///|
test "semver ignores build metadata when ordering" {
  let a = SemVer::parse("1.2.3+exp.sha.5114f85").unwrap()
  let b = SemVer::parse("1.2.3+20130313144700").unwrap()
  assert_eq(a.compare(b), 0)
  let c = SemVer::parse("1.2.3").unwrap()
  assert_eq(a.compare(c), 0)
  assert_true(semver_equal("1.2.3+exp.sha.5114f85", "1.2.3"))
  assert_false(semver_equal("1.2.3", "1.2.4"))
  // Either side failing to parse means "no".
  assert_false(semver_equal("v1.2.3", "1.2.3"))
  assert_false(semver_equal("1.2.3", "v1.2.3"))
  assert_false(semver_equal("dev", "dev"))
}

///|
test "semver detects pseudo versions" {
  let cases = [
    ("0.3.3-0.20261128120000-803e23255e1a", true),
    ("0.3.3-0.20261128120000-803e23255e1a+dirty", true),
    ("0.3.3-rc.1", false),
    ("0.3.3", false),
    ("0.3.3-20261128120000", false),
    ("0.3.3-0.2026112812000-803e23255e1a", false),
    // Revision must be at least 12 lowercase hex characters.
    ("0.3.3-0.20261128120000-803e23255e1", false),
    ("0.3.3-0.20261128120000-803E23255E1A", false),
  ]
  for entry in cases {
    let (input, want) = entry
    let version = match SemVer::parse(input) {
      Some(version) => version
      None => fail("Parse(\{input}) failed")
    }
    assert_eq(version.is_pseudo(), want, msg=input)
  }
}

///|
test "semver detects dirty build metadata" {
  assert_true(SemVer::parse("1.2.3+dirty").unwrap().is_dirty())
  assert_true(SemVer::parse("1.2.3+a.DIRTY").unwrap().is_dirty())
  assert_false(SemVer::parse("1.2.3+vendor").unwrap().is_dirty())
  assert_false(SemVer::parse("1.2.3+dirtyx").unwrap().is_dirty())
  assert_false(SemVer::parse("1.2.3").unwrap().is_dirty())
}

///|
test "semver newer is safe when either side is unparseable" {
  let cases = [
    ("0.3.6", "0.3.5", true),
    ("0.3.5", "0.3.5", false),
    ("0.3.4", "0.3.5", false),
    // Callers strip a release tag's "v" exactly once; a version that still
    // carries one is not parsed, so it never looks newer than anything.
    ("v0.4.0", "0.3.5", false),
    ("1.0.0", "1.0.0-rc.1", true),
    ("dev", "0.3.5", false),
    ("0.3.6", "dev", false),
    ("0.3.3-0.20261128120000-803e23255e1a+dirty", "0.3.3", false),
  ]
  for entry in cases {
    let (candidate, current, want) = entry
    assert_eq(
      semver_newer(candidate, current),
      want,
      msg="Newer(\{candidate}, \{current})",
    )
  }
}
