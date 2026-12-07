///|
/// A release version, MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD], as published on
/// GitHub Releases.
///
/// Build metadata is kept so the value prints back exactly as it parsed, but it
/// takes no part in ordering, as the specification requires. The core numbers
/// are unsigned 64-bit so a version compares correctly across the whole range
/// main accepts; the version itself is immutable.
#derive(Eq, @debug.Debug)
pub(all) struct SemVer {
  major : UInt64
  minor : UInt64
  patch : UInt64
  prerelease : Array[String]
  build : String
}

///|
/// Parse a bare release version such as `0.3.5` or `1.0.0-rc.1+build.7`.
///
/// A leading `v` is not accepted: release tags carry one and the stamper does
/// not, so each caller strips its own tag prefix exactly once. Accepting it here
/// as well would let `vv1.2.3` through and build a URL for a tag that does not
/// exist.
pub fn SemVer::parse(text : String) -> SemVer? {
  if text.length() == 0 {
    return None
  }

  let mut core = text[:]
  let mut build = ""
  match core.find("+") {
    Some(index) => {
      let suffix = core[index + 1:]
      guard valid_identifiers(suffix) else { return None }
      build = suffix.to_owned()
      core = core[:index]
    }
    None => ()
  }

  let prerelease : Array[String] = []
  match core.find("-") {
    Some(index) => {
      let suffix = core[index + 1:]
      for identifier in suffix.split(".") {
        guard identifier.length() > 0 && valid_identifier(identifier) else {
          return None
        }
        // A numeric prerelease identifier must not contain leading zeroes, so
        // "1.1.0-01" is not a version rather than an alias for -1.
        guard !numeric_has_leading_zero(identifier) else { return None }
        prerelease.push(identifier.to_owned())
      }
      core = core[:index]
    }
    None => ()
  }

  let parts = core.split(".").to_array()
  guard parts.length() == 3 else { return None }
  let major = match parse_numeric(parts[0]) {
    Some(number) => number
    None => return None
  }
  let minor = match parse_numeric(parts[1]) {
    Some(number) => number
    None => return None
  }
  let patch = match parse_numeric(parts[2]) {
    Some(number) => number
    None => return None
  }
  Some({ major, minor, patch, prerelease, build, })
}

///|
/// Render the version without a leading `v`, round-tripping what `parse`
/// accepted.
pub fn SemVer::to_string(self : SemVer) -> String {
  let mut text = self.major.to_string() +
    "." +
    self.minor.to_string() +
    "." +
    self.patch.to_string()
  if self.prerelease.length() > 0 {
    text = text + "-" + self.prerelease.join(".")
  }
  if self.build.length() > 0 {
    text = text + "+" + self.build
  }
  text
}

///|
/// Order two versions: -1 when `self` sorts before `other`, 0 when they have
/// the same precedence, and 1 when `self` sorts after. Build metadata is
/// ignored, and the result is always one of those three values.
pub fn SemVer::compare(self : SemVer, other : SemVer) -> Int32 {
  let major = compare_u64(self.major, other.major)
  if major != 0 {
    return major
  }
  let minor = compare_u64(self.minor, other.minor)
  if minor != 0 {
    return minor
  }
  let patch = compare_u64(self.patch, other.patch)
  if patch != 0 {
    return patch
  }
  compare_prerelease(self.prerelease, other.prerelease)
}

///|
/// Report whether `self` has strictly higher precedence than `than`.
pub fn SemVer::is_newer(self : SemVer, than : SemVer) -> Bool {
  self.compare(than) > 0
}

///|
/// Report whether the version looks like a Go pseudo-version. Its last
/// prerelease identifier is `<14-digit UTC timestamp>-<revision>`, which names a
/// commit rather than a published release.
pub fn SemVer::is_pseudo(self : SemVer) -> Bool {
  let last = match self.prerelease.last() {
    Some(identifier) => identifier
    None => return false
  }
  let (timestamp, revision) = match last.split_once("-") {
    Some(pair) => pair
    None => return false
  }
  if timestamp.length() != 14 || !is_digits(timestamp) {
    return false
  }
  revision.length() >= 12 && is_lower_hex(revision)
}

///|
/// Report whether build metadata marks a working tree as modified. Git's
/// `go build` records it as the `dirty` identifier; other metadata such as
/// `+vendor` names the same release and stays eligible.
pub fn SemVer::is_dirty(self : SemVer) -> Bool {
  for identifier in self.build.split(".") {
    if identifier.equal_ignore_ascii_case("dirty") {
      return true
    }
  }
  false
}

///|
/// Report whether `candidate` is a strictly newer release than `current`.
/// Either side failing to parse means "no", so a development build never looks
/// newer than a release.
pub fn semver_newer(candidate : String, current : String) -> Bool {
  match (SemVer::parse(candidate), SemVer::parse(current)) {
    (Some(candidate), Some(current)) => candidate.is_newer(current)
    _ => false
  }
}

///|
/// Report whether two version strings have the same precedence, which treats
/// build metadata as presentational. Either side failing to parse means "no".
pub fn semver_equal(left : String, right : String) -> Bool {
  match (SemVer::parse(left), SemVer::parse(right)) {
    (Some(left), Some(right)) => left.compare(right) == 0
    _ => false
  }
}

///|
/// Report whether the value is a non-empty dot-separated identifier list.
/// A numeric identifier may not carry leading zeroes, in build metadata too.
fn valid_identifiers(value : StringView) -> Bool {
  if value.length() == 0 {
    return false
  }
  for identifier in value.split(".") {
    if identifier.length() == 0 || !valid_identifier(identifier) {
      return false
    }
    if numeric_has_leading_zero(identifier) {
      return false
    }
  }
  true
}

///|
/// Read a numeric core identifier without leading zeroes. The specification
/// forbids "01", which would otherwise compare equal to "1" and make two
/// distinct releases indistinguishable. Digits beyond uint64 are refused so two
/// versions cannot compare equal by saturation.
fn parse_numeric(value : StringView) -> UInt64? {
  if !is_digits(value) || numeric_has_leading_zero(value) {
    return None
  }
  Some(@string.parse_uint64(value, radix=10) catch { _ => return None })
}

///|
/// Report whether the value carries digits only.
fn is_digits(value : StringView) -> Bool {
  if value.length() == 0 {
    return false
  }
  for ch in value {
    if ch < '0' || ch > '9' {
      return false
    }
  }
  true
}

///|
/// Report whether a numeric identifier other than a single "0" starts with a
/// zero, which the specification forbids. Alphanumeric identifiers such as
/// "0a" keep their leading zero.
fn numeric_has_leading_zero(value : StringView) -> Bool {
  is_digits(value) && value.length() > 1 && value.get_char(0) == Some('0')
}

///|
/// Report whether every character is an ASCII digit, letter or hyphen.
fn valid_identifier(value : StringView) -> Bool {
  for ch in value {
    if !((ch >= '0' && ch <= '9') ||
      (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      ch == '-') {
      return false
    }
  }
  true
}

///|
/// Report whether every character is a lowercase hexadecimal digit.
fn is_lower_hex(value : StringView) -> Bool {
  for ch in value {
    if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')) {
      return false
    }
  }
  true
}

///|
fn compare_u64(a : UInt64, b : UInt64) -> Int32 {
  if a < b {
    -1
  } else if a > b {
    1
  } else {
    0
  }
}

///|
/// Order two prerelease identifier lists. A version without a prerelease
/// outranks one with it, and a shorter prefix sorts first.
fn compare_prerelease(a : Array[String], b : Array[String]) -> Int32 {
  if a.length() == 0 && b.length() == 0 {
    return 0
  }
  if a.length() == 0 {
    return 1
  }
  if b.length() == 0 {
    return -1
  }
  let mut index = 0
  while index < a.length() && index < b.length() {
    let order = compare_identifier(a[index], b[index])
    if order != 0 {
      return order
    }
    index = index + 1
  }
  if a.length() < b.length() {
    -1
  } else if a.length() > b.length() {
    1
  } else {
    0
  }
}

///|
/// Order two prerelease identifiers. Numeric identifiers sort below
/// alphanumeric ones and compare by magnitude; alphanumerics compare by ASCII
/// code point, not by length first.
fn compare_identifier(a : String, b : String) -> Int32 {
  let a_numeric = is_digits(a[:])
  let b_numeric = is_digits(b[:])
  if a_numeric && b_numeric {
    return compare_digits(a, b)
  } else if a_numeric {
    return -1
  } else if b_numeric {
    return 1
  }
  sign(a.lexical_compare(b))
}

///|
/// Compare two digit-only strings by magnitude. Parsing rejects leading
/// zeroes, so equal lengths compare lexically; comparing lengths first keeps
/// arbitrarily long numbers correct without overflow.
fn compare_digits(a : String, b : String) -> Int32 {
  if a.length() != b.length() {
    return if a.length() < b.length() { -1 } else { 1 }
  }
  sign(a.lexical_compare(b))
}

///|
fn sign(value : Int32) -> Int32 {
  if value < 0 {
    -1
  } else if value > 0 {
    1
  } else {
    0
  }
}
