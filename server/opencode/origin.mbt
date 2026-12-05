/// URL validation and canonicalisation for an OpenCode server address, plus
/// the small string codecs the client and discovery share.
///
/// The web UI link embeds the server *origin*, and a browser serializes an
/// origin in exactly one way (lowercase scheme and host, compressed bracketed
/// IPv6, default port omitted). Deriving both the request base and the link
/// from the same canonical origin is what makes an `HTTP://LocalHost:4096`
/// address produce a link the browser accepts.

///|
/// A parsed, validated loopback origin. `host` is the canonical host with the
/// port only when it is not the scheme default.
pub(all) struct Origin {
  scheme : String
  host : String
  /// The canonical host without the port, used by the dial guard.
  name : String
  port : Int
}

///|
pub fn Origin::to_string(self : Origin) -> String {
  self.scheme + "://" + self.host
}

///|
/// ASCII-only lowercase, as `url.Parse` does to a scheme.
pub fn ascii_lower(text : String) -> String {
  let out = StringBuilder()
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if ch >= 'A' && ch <= 'Z' {
      out.write_char(Int32::unsafe_to_char(ch.to_int() + 32))
    } else {
      out.write_char(ch)
    }
  }
  out.to_string()
}

///|
/// Validate `raw` and return its canonical loopback origin.
pub fn parse_origin(raw : String) -> Origin raise Error {
  let invalid = () => raise Failure("opencode: invalid server URL")
  for i = 0; i < raw.length(); i = i + 1 {
    let code = raw.get_char(i).unwrap().to_int()
    if code < 0x20 || code == 0x7F {
      invalid()
    }
  }
  // Split the scheme off. A leading run of scheme characters ending in `:`
  // before any `/`, `?` or `#` is a scheme.
  let mut scheme_end = -1
  for i = 0; i < raw.length(); i = i + 1 {
    let ch = raw.get_char(i).unwrap()
    if ch == ':' {
      scheme_end = i
      break
    }
    if ch == '/' || ch == '?' || ch == '#' {
      break
    }
  }
  let mut scheme = ""
  let mut rest = raw
  if scheme_end > 0 {
    let candidate = raw[:scheme_end].to_owned()
    if scheme_is_valid(candidate) {
      scheme = ascii_lower(candidate)
      rest = raw[scheme_end + 1:].to_owned()
    }
  }
  let mut authority = ""
  let mut has_path = false
  let mut path_text = ""
  let mut has_query = false
  let mut has_fragment = false
  if rest.has_prefix("//") {
    let after = rest[2:].to_owned()
    let mut end = after.length()
    for i = 0; i < after.length(); i = i + 1 {
      let ch = after.get_char(i).unwrap()
      if ch == '/' || ch == '?' || ch == '#' {
        end = i
        break
      }
    }
    authority = after[:end].to_owned()
    let tail = after[end:].to_owned()
    if tail.length() > 0 {
      if tail.get_char(0).unwrap() == '/' {
        has_path = true
        let mut path_end = tail.length()
        for i = 0; i < tail.length(); i = i + 1 {
          let ch = tail.get_char(i).unwrap()
          if ch == '?' || ch == '#' {
            path_end = i
            break
          }
        }
        path_text = tail[:path_end].to_owned()
        let more = tail[path_end:].to_owned()
        if more.length() > 0 {
          let ch = more.get_char(0).unwrap()
          if ch == '?' {
            has_query = true
          }
          if ch == '#' {
            has_fragment = true
          }
        }
      } else {
        let ch = tail.get_char(0).unwrap()
        if ch == '?' {
          has_query = true
        }
        if ch == '#' {
          has_fragment = true
        }
      }
    }
  } else if scheme_end > 0 {
    // A scheme followed by something that is not `//` is opaque.
    has_path = rest.length() > 0
    path_text = rest
  } else {
    // No scheme at all: `127.0.0.1:4096` or `foo`.
    has_path = rest.length() > 0
    path_text = rest
  }
  // Split userinfo off the authority.
  let mut userinfo = false
  let mut hostport = authority
  let mut at = -1
  for i = 0; i < authority.length(); i = i + 1 {
    if authority.get_char(i).unwrap() == '@' {
      at = i
    }
  }
  if at >= 0 {
    userinfo = true
    hostport = authority[at + 1:].to_owned()
  }
  if scheme != "http" && scheme != "https" {
    raise Failure(
      "opencode: server URL scheme must be http or https, got " + quote(scheme),
    )
  }
  if userinfo {
    raise Failure("opencode: server URL must not contain credentials")
  }
  if !authority_was_present(raw) ||
    (has_path && path_text != "/") ||
    has_query ||
    has_fragment {
    raise Failure("opencode: server URL must not contain a path, query or fragment")
  }
  let (raw_host, raw_port) = split_host_port(hostport)
  if raw_port == "invalid" {
    raise Failure("opencode: invalid server URL")
  }
  let name = canonical_host_name(raw_host, scheme)
  if hostport.has_suffix(":") {
    raise Failure("opencode: server URL has an empty port")
  }
  let port = if raw_port.length() > 0 {
    canonical_port(raw_port)
  } else {
    default_port(scheme)
  }
  let host = if port == default_port(scheme) ||
    raw_port.length() == 0 {
    name
  } else {
    name + ":" + port.to_string()
  }
  { scheme, host, name, port, }
}

///|
fn authority_was_present(raw : String) -> Bool {
  // `http:///x` has an empty authority; Go reports the path error for it.
  let mut i = 0
  let mut saw_colon = false
  while i < raw.length() {
    let ch = raw.get_char(i).unwrap()
    if ch == ':' {
      saw_colon = true
      i = i + 1
      break
    }
    if ch == '/' {
      return false
    }
    i = i + 1
  }
  if !saw_colon {
    return false
  }
  if i + 1 < raw.length() &&
    raw.get_char(i).unwrap() == '/' &&
    raw.get_char(i + 1).unwrap() == '/' {
    return true
  }
  // An opaque URL has no authority.
  false
}

///|
fn scheme_is_valid(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  let first = text.get_char(0).unwrap()
  if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z')) {
    return false
  }
  for i = 1; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '+' ||
      ch == '-' ||
      ch == '.'
    if !ok {
      return false
    }
  }
  true
}

///|
fn default_port(scheme : String) -> Int {
  if scheme == "https" {
    443
  } else {
    80
  }
}

///|
/// Split `hostport` into host text and the raw port text. A bracketed host
/// keeps its brackets; the port is the part after the final `:`.
fn split_host_port(hostport : String) -> (String, String) {
  if hostport.has_prefix("[") {
    match hostport.find("]") {
      Some(close) => {
        let host = hostport[:close + 1].to_owned()
        let tail = hostport[close + 1:].to_owned()
        if tail.length() == 0 {
          (host, "")
        } else if tail.has_prefix(":") {
          (host, tail[1:].to_owned())
        } else {
          // `[::1]4096` is not a valid authority.
          ("", "invalid")
        }
      }
      None => (hostport, "")
    }
  } else {
    let mut colon = -1
    for i = 0; i < hostport.length(); i = i + 1 {
      if hostport.get_char(i).unwrap() == ':' {
        colon = i
      }
    }
    if colon >= 0 {
      (hostport[:colon].to_owned(), hostport[colon + 1:].to_owned())
    } else {
      (hostport, "")
    }
  }
}

///|
/// The canonical host form a browser would serialize, or a loopback error.
fn canonical_host_name(raw_host : String, scheme : String) -> String raise Error {
  let _ = scheme
  if raw_host.length() == 0 {
    raise Failure("opencode: server host \"\" is not loopback")
  }
  if raw_host.has_prefix("[") {
    if !raw_host.has_suffix("]") {
      raise Failure(
        "opencode: server host " + quote(raw_host) + " is not loopback",
      )
    }
    let inner = raw_host[1:raw_host.length() - 1].to_owned()
    if inner.contains_char('%') {
      raise Failure(
        "opencode: server host " + quote(raw_host) + " is not loopback",
      )
    }
    let canonical = @socket.Addr::parse("[" + inner + "]:0") catch {
      _ =>
        raise Failure(
          "opencode: server host " + quote(raw_host) + " is not loopback",
        )
    }
    let text = canonical.to_string()
    // Strip the `:0` port we added.
    let host = match text.find("]:") {
      Some(close) => text[:close + 1].to_owned()
      None => text
    }
    if host == "[::1]" {
      return host
    }
    if host.has_prefix("[::ffff:") && host.contains_char('.') {
      raise Failure(
        "opencode: server host " + quote(raw_host) + " is an IPv4-mapped IPv6 address",
      )
    }
    raise Failure(
      "opencode: server host " + quote(raw_host) + " is not loopback",
    )
  }
  let lower = ascii_lower(raw_host)
  if lower == "localhost" {
    return "localhost"
  }
  match parse_ipv4(lower) {
    Some(octets) =>
      if octets[0] == 127 {
        lower
      } else {
        raise Failure(
          "opencode: server host " + quote(raw_host) + " is not loopback",
        )
      }
    None =>
      raise Failure(
        "opencode: server host " + quote(raw_host) + " is not loopback",
      )
  }
}

///|
/// Strict dotted-quad IPv4: four decimal octets, no leading zeros, each at most
/// 255. `Addr::parse` is looser (`0127.0.0.1`), so the address check needs its
/// own parser.
fn parse_ipv4(text : String) -> Array[Int]? {
  let parts = text.split(".").collect()
  if parts.length() != 4 {
    return None
  }
  let octets : Array[Int] = []
  for part in parts {
    let piece = part.to_owned()
    if piece.length() == 0 || piece.length() > 3 {
      return None
    }
    if piece.length() > 1 && piece.get_char(0).unwrap() == '0' {
      return None
    }
    let mut value = 0
    for i = 0; i < piece.length(); i = i + 1 {
      let ch = piece.get_char(i).unwrap()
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
fn canonical_port(raw : String) -> Int raise Error {
  let mut start = 0
  while start + 1 < raw.length() &&
    raw.get_char(start).unwrap() == '0' {
    start = start + 1
  }
  let digits = raw[start:].to_owned()
  let out_of_range = () =>
    raise Failure(
      "opencode: server URL port " + quote(raw) + " is out of range",
    )
  if digits.length() == 0 || digits.length() > 5 {
    out_of_range()
  }
  let mut value = 0
  for i = 0; i < digits.length(); i = i + 1 {
    let ch = digits.get_char(i).unwrap()
    if ch < '0' || ch > '9' {
      out_of_range()
    }
    value = value * 10 + (ch.to_int() - '0'.to_int())
  }
  if value < 1 || value > 65535 {
    out_of_range()
  }
  value
}

///|
/// Base64 over UTF-8 bytes. Padded standard alphabet by default; the web-UI
/// link uses the URL-safe alphabet without padding.
pub fn base64_encode(
  text : String,
  url_safe~ : Bool = false,
  pad~ : Bool = true,
) -> String {
  let alphabet = if url_safe {
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
  } else {
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  }
  let encoded = @utf8.encode(text)
  let bytes : Array[Int32] = []
  for i = 0; i < encoded.length(); i = i + 1 {
    bytes.push(encoded[i].to_int())
  }
  let out = StringBuilder()
  let mut i = 0
  while i < bytes.length() {
    let a = bytes[i]
    let b = if i + 1 < bytes.length() { bytes[i + 1] } else { 0 }
    let c = if i + 2 < bytes.length() { bytes[i + 2] } else { 0 }
    out.write_char(alphabet.get_char((a >> 2) & 0x3F).unwrap())
    out.write_char(
      alphabet.get_char((((a & 0x03) << 4) | (b >> 4)) & 0x3F).unwrap(),
    )
    if i + 1 < bytes.length() {
      out.write_char(
        alphabet.get_char((((b & 0x0F) << 2) | (c >> 6)) & 0x3F).unwrap(),
      )
    } else if pad {
      out.write_char('=')
    }
    if i + 2 < bytes.length() {
      out.write_char(alphabet.get_char(c & 0x3F).unwrap())
    } else if pad {
      out.write_char('=')
    }
    i = i + 3
  }
  out.to_string()
}

///|
/// Percent-encode one query value over its UTF-8 bytes: only RFC 3986
/// unreserved characters stay bare.
pub fn query_escape(text : String) -> String {
  encode_bytes(text, "", false)
}

///|
/// Percent-encode one path segment the way Go's `url.PathEscape` does: the
/// sub-delims `$&+:=@` stay bare, but `/` is escaped.
pub fn escape_segment(text : String) -> String {
  encode_bytes(text, "$&+:=@", false)
}

///|
fn encode_bytes(text : String, extra_bare : String, _spaces_as_plus : Bool) -> String {
  let out = StringBuilder()
  let digits = "0123456789ABCDEF"
  let bytes = @utf8.encode(text)
  for i = 0; i < bytes.length(); i = i + 1 {
    let value = bytes[i].to_int()
    let alnum = (value >= 0x61 && value <= 0x7A) ||
      (value >= 0x41 && value <= 0x5A) ||
      (value >= 0x30 && value <= 0x39)
    let bare = alnum ||
      value == 0x2D ||
      value == 0x5F ||
      value == 0x2E ||
      value == 0x7E ||
      (extra_bare.length() > 0 &&
        extra_bare.contains_char(Int32::unsafe_to_char(value)))
    if bare {
      out.write_char(Int32::unsafe_to_char(value))
    } else {
      out.write_char('%')
      out.write_char(digits.get_char((value >> 4) & 0xF).unwrap())
      out.write_char(digits.get_char(value & 0xF).unwrap())
    }
  }
  out.to_string()
}

///|
/// Go's `filepath.Clean` for an absolute POSIX path: collapse repeated
/// separators, drop `.`, resolve `..` lexically, drop a trailing slash.
pub fn clean_path(path : String) -> String {
  if path.length() == 0 {
    return "."
  }
  let absolute = path.has_prefix("/")
  let segments : Array[String] = []
  for part in path.split("/") {
    let piece = part.to_owned()
    if piece.length() == 0 || piece == "." {
      continue
    }
    if piece == ".." {
      if segments.length() > 0 && segments[segments.length() - 1] != ".." {
        let _ = segments.pop()
      } else if !absolute {
        segments.push("..")
      }
      continue
    }
    segments.push(piece)
  }
  let joined = segments.join("/")
  if absolute {
    if joined.length() == 0 {
      "/"
    } else {
      "/" + joined
    }
  } else if joined.length() == 0 {
    "."
  } else {
    joined
  }
}

///|
/// Whether `path` is absolute (`/`-rooted).
pub fn is_absolute(path : String) -> Bool {
  path.has_prefix("/")
}

///|
/// Go's `%q` quoting for `"` and `\`, used in messages that echo a value.
pub fn quote(text : String) -> String {
  let out = StringBuilder()
  out.write_char('"')
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    match ch {
      '"' => out.write_string("\\\"")
      '\\' => out.write_string("\\\\")
      _ => out.write_char(ch)
    }
  }
  out.write_char('"')
  out.to_string()
}

///|
/// Cut `text` to at most `limit` UTF-8 bytes without splitting a character,
/// then append `...`, as main's `truncate` does.
pub fn truncate_bytes(text : String, limit : Int32) -> String {
  let bytes = @utf8.encode(text)
  if bytes.length() <= limit {
    return text
  }
  // Back off to a character boundary.
  let mut cut = limit
  while cut > 0 {
    let value = bytes[cut].to_int()
    if (value & 0xC0) != 0x80 {
      break
    }
    cut = cut - 1
  }
  let head : BytesView = bytes[:cut]
  (@utf8.decode_lossy(head)) + "..."
}
