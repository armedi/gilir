///|
/// Listen addresses for `serve` and the managed service.
///
/// Everything here is pure: a requested bind is canonicalized once, so the
/// identity checks in `service start` compare spellings that cannot differ
/// for the same address (`[::0]` and `::` name one listener).

///|
const DEFAULT_HOST : String = "127.0.0.1"

///|
const DEFAULT_PORT : Int = 44547

///|
/// A requested bind address. `port` 0 asks the kernel for an ephemeral port;
/// the actual port is read from the listener.
priv struct Listen {
  host : String
  port : Int
}

///|
/// `host:port`, with an IPv6 literal bracketed, as `net.JoinHostPort` writes it.
fn Listen::address(self : Listen) -> String {
  join_host_port(self.host, self.port)
}

///|
/// Whether two requested binds name the same listener: the host is compared
/// case-insensitively (`localhost` and `LOCALHOST`) and the port exactly.
fn Listen::matches(self : Listen, other : Listen) -> Bool {
  self.host.to_lower() == other.host.to_lower() && self.port == other.port
}

///|
fn join_host_port(host : String, port : Int) -> String {
  if host.contains_char(':') {
    "[\{host}]:\{port}"
  } else {
    "\{host}:\{port}"
  }
}

///|
/// Canonicalize a listen host: surrounding space and one pair of brackets are
/// dropped, an IP literal is rewritten the way Go's `net.IP.String` spells it
/// (compressed lowercase IPv6, an IPv4-mapped address as dotted IPv4), and
/// `localhost` in any case is kept as written. Anything else is `None`.
fn canonical_host(value : String) -> String? {
  let host = normalize_host(value)
  if host.to_lower() == "localhost" {
    return Some(host)
  }
  if host.contains_char(':') {
    match ipv6_groups(host) {
      Some(groups) => Some(format_ipv6(groups))
      None => None
    }
  } else {
    match ipv4_octets(host) {
      Some(octets) => Some(format_ipv4(octets))
      None => None
    }
  }
}

///|
/// Resolve a requested bind from optional flag values, applying the
/// `127.0.0.1:44547` defaults. The port is text so a value from the
/// environment is validated with the same rule as a flag.
fn resolve_listen(host : String?, port : String?) -> Listen raise Failure {
  let host = match host {
    Some(value) if value.length() > 0 => value
    _ => DEFAULT_HOST
  }
  let port = match port {
    Some(value) if value.length() > 0 => value
    _ => DEFAULT_PORT.to_string()
  }
  let canonical = match canonical_host(host) {
    Some(value) => value
    None =>
      raise Failure(
        "listen host \{go_quote(normalize_host(host))}: must be an IP address or localhost",
      )
  }
  { host: canonical, port: parse_listen_port(port) }
}

///|
/// A decimal port from 0 to 65535 with no sign or leading zero, as main's
/// `strconv.Itoa(n) == port` round-trip requires.
fn parse_listen_port(text : String) -> Int raise Failure {
  let invalid = "listen port \{go_quote(text)}: must be a number from 0 to 65535"
  if text.length() == 0 || text.length() > 5 {
    raise Failure(invalid)
  }
  let mut value = 0
  for ch in text {
    if ch < '0' || ch > '9' {
      raise Failure(invalid)
    }
    value = value * 10 + (ch.to_int() - '0'.to_int())
  }
  if value.to_string() != text || value > 65535 {
    raise Failure(invalid)
  }
  value
}

///|
/// Split `host:port` the way `net.SplitHostPort` does: an IPv6 host must be
/// bracketed, and the brackets are removed.
fn split_host_port(text : String) -> (String, String) raise Failure {
  if text.has_prefix("[") {
    guard text.find("]:") is Some(close) else {
      raise Failure("address \{text}: missing port in address")
    }
    let host = text[1:close].to_owned()
    if host.contains_char('[') || host.contains_char(']') {
      raise Failure("address \{text}: unexpected bracket in address")
    }
    return (host, text[close + 2:].to_owned())
  }
  guard text.rev_find(":") is Some(colon) else {
    raise Failure("address \{text}: missing port in address")
  }
  let host = text[:colon].to_owned()
  if host.contains_char(':') {
    raise Failure("address \{text}: too many colons in address")
  }
  (host, text[colon + 1:].to_owned())
}

///|
/// The address part of a listener's `Addr::to_string` (`127.0.0.1:80`,
/// `[::1]:80`), without brackets or port.
fn bound_ip(bound : String) -> String {
  if bound.has_prefix("[") {
    match bound.find("]") {
      Some(close) => bound[1:close].to_owned()
      None => bound
    }
  } else {
    match bound.rev_find(":") {
      Some(colon) => bound[:colon].to_owned()
      None => bound
    }
  }
}

///|
/// The URL a local client dials to reach a listener. It is derived from the
/// actual bound address, so `--port 0` and a resolved `localhost` produce a
/// usable URL; a wildcard bind maps to loopback in the requested family.
fn dialable_url(requested_host : String, bound_ip : String, port : Int) -> String {
  let ip = canonical_host(bound_ip).unwrap_or(bound_ip)
  let host = if ip == "0.0.0.0" || ip == "::" {
    if ip == "0.0.0.0" || requested_host == "0.0.0.0" {
      "127.0.0.1"
    } else {
      "::1"
    }
  } else {
    ip
  }
  "http://" + join_host_port(host, port)
}

///|
/// Dotted-quad IPv4 with no leading zeros, as Go's `net.ParseIP` accepts.
fn ipv4_octets(text : String) -> Array[Int]? {
  let parts = text.split(".").collect()
  if parts.length() != 4 {
    return None
  }
  let octets = []
  for part in parts {
    if part.length() == 0 || part.length() > 3 {
      return None
    }
    if part.length() > 1 && part.has_prefix("0") {
      return None
    }
    let mut value = 0
    for ch in part {
      if ch < '0' || ch > '9' {
        return None
      }
      value = value * 10 + (ch.to_int() - '0'.to_int())
    }
    if value > 255 {
      return None
    }
    octets.push(value)
  }
  Some(octets)
}

///|
fn format_ipv4(octets : Array[Int]) -> String {
  octets.map(fn(octet) { octet.to_string() }).join(".")
}

///|
/// The eight 16-bit groups of an IPv6 literal with optional `::` compression
/// and an optional dotted IPv4 tail. Zones are rejected.
fn ipv6_groups(text : String) -> Array[Int]? {
  if text.contains_char('%') {
    return None
  }
  let (head, tail, compressed) = match text.find("::") {
    Some(at) => {
      let rest = text[at + 2:].to_owned()
      if rest.contains("::") {
        return None
      }
      (text[:at].to_owned(), rest, true)
    }
    None => (text, "", false)
  }
  guard ipv6_part(head, !compressed) is Some(front) else { return None }
  guard ipv6_part(tail, true) is Some(back) else { return None }
  let total = front.length() + back.length()
  if compressed {
    if total > 7 {
      return None
    }
    let groups = front.copy()
    for _ in 0..<(8 - total) {
      groups.push(0)
    }
    for group in back {
      groups.push(group)
    }
    Some(groups)
  } else if total == 8 {
    Some(front)
  } else {
    None
  }
}

///|
/// One side of a `::`. Only the last group of the whole address may be a
/// dotted IPv4 tail; `allow_ipv4` says whether this side ends the address.
fn ipv6_part(text : String, allow_ipv4 : Bool) -> Array[Int]? {
  let groups = []
  if text.length() == 0 {
    return Some(groups)
  }
  let parts = text.split(":").collect()
  for i, part in parts {
    if part.contains_char('.') {
      if !allow_ipv4 || i != parts.length() - 1 {
        return None
      }
      guard ipv4_octets(part.to_owned()) is Some(octets) else { return None }
      groups.push(octets[0] * 256 + octets[1])
      groups.push(octets[2] * 256 + octets[3])
      continue
    }
    if part.length() == 0 || part.length() > 4 {
      return None
    }
    let mut value = 0
    for ch in part {
      let digit = match ch {
        '0'..='9' => ch.to_int() - '0'.to_int()
        'a'..='f' => ch.to_int() - 'a'.to_int() + 10
        'A'..='F' => ch.to_int() - 'A'.to_int() + 10
        _ => return None
      }
      value = value * 16 + digit
    }
    groups.push(value)
  }
  Some(groups)
}

///|
/// Go's `net.IP.String`: an IPv4-mapped address prints as dotted IPv4, and
/// the longest run of two or more zero groups (the first on a tie) is `::`.
fn format_ipv6(groups : Array[Int]) -> String {
  let mapped = groups[5] == 0xffff &&
    groups[0] == 0 &&
    groups[1] == 0 &&
    groups[2] == 0 &&
    groups[3] == 0 &&
    groups[4] == 0
  if mapped {
    return format_ipv4([
      groups[6] / 256,
      groups[6] % 256,
      groups[7] / 256,
      groups[7] % 256,
    ])
  }
  let mut best_start = -1
  let mut best_len = 0
  let mut i = 0
  while i < 8 {
    if groups[i] == 0 {
      let start = i
      while i < 8 && groups[i] == 0 {
        i = i + 1
      }
      if i - start > best_len {
        best_start = start
        best_len = i - start
      }
    } else {
      i = i + 1
    }
  }
  if best_len < 2 {
    best_start = -1
  }
  let out = StringBuilder()
  let mut j = 0
  while j < 8 {
    if j == best_start {
      out.write_string("::")
      j = j + best_len
      continue
    }
    // No separator right after `::`, which already ends in a colon.
    if j > 0 && (best_start < 0 || j != best_start + best_len) {
      out.write_char(':')
    }
    out.write_string(groups[j].to_string(radix=16))
    j = j + 1
  }
  out.to_string()
}
