///|
/// `GILIR_URL` validation.
///
/// The CLI reaches the service through exactly one setting: the origin in
/// `GILIR_URL` (or the loopback default). Validating it here means a typo
/// fails with one clear reason before any request is made, and nothing from
/// the value is echoed back, since a malformed URL may still carry
/// credentials.
///
/// The rules match main's `commandEndpoint`: an http or https origin with an
/// optional port and an optional trailing slash. A path, query, fragment,
/// credentials, an unbracketed IPv6 literal or a padded port are all rejected.

///|
pub const DEFAULT_COMMAND_ORIGIN : String = "http://127.0.0.1:44547"

///|
pub const COMMAND_PATH : String = "/api/v1/rpc"

///|
/// One validated endpoint: the bare origin used in messages and the full URL
/// the CLI posts to. The port's typed RPC lives at `/api/v1/rpc`.
pub(all) struct CommandEndpoint {
  origin : String
  url : String
}

///|
fn invalid_endpoint(reason : String) -> @protocol.AppError {
  @protocol.Invalid(
    "invalid GILIR_URL: \{reason} (expected an http:// or https:// origin, for example \{DEFAULT_COMMAND_ORIGIN})",
  )
}

///|
/// True when `text` is a valid scheme: a letter, then letters, digits, `+`,
/// `.` or `-`.
fn is_scheme(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  let first = text.get_char(0).unwrap()
  if !is_alpha(first) {
    return false
  }
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if !(is_alpha(ch) || (ch >= '0' && ch <= '9') || ch == '+' || ch == '-' ||
      ch == '.') {
      return false
    }
  }
  true
}

///|
fn is_alpha(ch : Char) -> Bool {
  (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')
}

///|
fn is_digit(ch : Char) -> Bool {
  ch >= '0' && ch <= '9'
}

///|
/// Characters a host may contain outside brackets. Go's URL parser accepts
/// sub-delimiters and percent escapes in a host; the endpoint only needs the
/// characters a real origin uses, and rejecting the rest keeps a stray space
/// or control character out.
fn is_host_char(ch : Char) -> Bool {
  is_alpha(ch) ||
  is_digit(ch) ||
  ch == '-' ||
  ch == '.' ||
  ch == '_' ||
  ch == '~' ||
  ch == '%'
}

///|
/// Validate one `GILIR_URL` value and return its command endpoint.
pub fn command_endpoint(value : String) -> CommandEndpoint raise @protocol.AppError {
  let value = if value == "" {
    DEFAULT_COMMAND_ORIGIN
  } else {
    value
  }
  if value.trim() != value {
    raise invalid_endpoint("it must not contain surrounding whitespace")
  }
  if value.contains_char('#') {
    raise invalid_endpoint("it must not contain a fragment")
  }
  // Split the query off first: a query is rejected, but only after the
  // authority and path have been read, so the reported reason is the most
  // specific one.
  let without_query = match value.find("?") {
    Some(at) => value[:at].to_owned()
    None => value
  }
  let has_query = value.find("?") != None
  // A scheme ends at the first `:` that precedes the first `/`.
  let first_slash = without_query.find("/").unwrap_or(without_query.length())
  let colon = without_query.find(":")
  let scheme_end = match colon {
    Some(at) if at < first_slash => Some(at)
    _ => None
  }
  let scheme = match scheme_end {
    Some(at) => without_query[:at].to_owned().to_lower()
    None => {
      // Go's parser rejects a colon in the first path segment, which is how a
      // bare `host:port` fails; a colon in a later segment is just a path.
      let first_segment = without_query[:first_slash].to_owned()
      if first_segment.contains_char(':') {
        raise invalid_endpoint("it is not a valid URL")
      }
      ""
    }
  }
  if scheme.length() == 0 {
    // A leading `:` (as in `:44547`) is not a scheme at all; Go reports the
    // parse as invalid rather than "missing scheme".
    if without_query.has_prefix(":") {
      raise invalid_endpoint("it is not a valid URL")
    }
    raise invalid_endpoint("it must start with http:// or https://")
  }
  if !is_scheme(scheme) {
    raise invalid_endpoint("it is not a valid URL")
  }
  // Scheme before shape, as main orders its checks: a non-http scheme fails on
  // the scheme even when it is also opaque.
  if scheme != "http" && scheme != "https" {
    raise invalid_endpoint("it must start with http:// or https://")
  }
  let after_scheme = without_query[scheme_end.unwrap() + 1:].to_owned()
  if !after_scheme.has_prefix("//") {
    // With no `//`, Go reads either an empty authority (`http:`, `http:/x`)
    // or an opaque URL (`http:example.com`). Only the latter is an origin
    // error; the former fails the host check below.
    if after_scheme.length() == 0 || after_scheme.has_prefix("/") {
      raise invalid_endpoint("it must include a host")
    }
    raise invalid_endpoint("it must be an http:// or https:// origin")
  }
  let authority_and_path = after_scheme[2:].to_owned()
  let path_start = authority_and_path.find("/").unwrap_or(
    authority_and_path.length(),
  )
  let authority = authority_and_path[:path_start].to_owned()
  let path = authority_and_path[path_start:].to_owned()
  if authority.contains_char('@') {
    raise invalid_endpoint("it must not contain credentials")
  }
  // Split the port from the host. A bracketed IPv6 literal may contain colons
  // of its own, so only the text after `]` is a port.
  let host : String = if authority.has_prefix("[") {
    match authority.find("]") {
      None => raise invalid_endpoint("it is not a valid URL")
      Some(close) => {
        let rest = authority[close + 1:].to_owned()
        if rest.length() > 0 && !rest.has_prefix(":") {
          raise invalid_endpoint("it is not a valid URL")
        }
        authority[:close + 1].to_owned()
      }
    }
  } else {
    match authority.rev_find(":") {
      Some(at) => authority[:at].to_owned()
      None => authority
    }
  }
  let port_text : String = if authority.has_prefix("[") {
    // The text after `]` starts with the port separator when there is a port.
    match authority.find("]") {
      Some(close) => {
        let rest = authority[close + 1:].to_owned()
        if rest.has_prefix(":") {
          rest[1:].to_owned()
        } else {
          rest
        }
      }
      None => ""
    }
  } else {
    match authority.rev_find(":") {
      Some(at) => authority[at + 1:].to_owned()
      None => ""
    }
  }
  let has_port_separator = if authority.has_prefix("[") {
    authority.find("]").unwrap() + 1 < authority.length()
  } else {
    authority.contains_char(':')
  }
  let hostname = if host.has_prefix("[") {
    host[1:host.length() - 1].to_owned()
  } else {
    host
  }
  if hostname.length() == 0 {
    raise invalid_endpoint("it must include a host")
  }
  // An unbracketed colon means an IPv6 literal (the last colon looked like a
  // port separator). Report the brackets rule before the character check.
  if !host.has_prefix("[") && hostname.contains_char(':') {
    raise invalid_endpoint("an IPv6 address must be enclosed in brackets")
  }
  if host.has_prefix("[") && hostname.length() == 0 {
    raise invalid_endpoint("it is not a valid URL")
  }
  if !host.has_prefix("[") {
    for i = 0; i < hostname.length(); i = i + 1 {
      let ch = hostname.get_char(i).unwrap()
      if !is_host_char(ch) {
        raise invalid_endpoint("it is not a valid URL")
      }
    }
  } else {
    for i = 0; i < hostname.length(); i = i + 1 {
      let ch = hostname.get_char(i).unwrap()
      if !(is_alpha(ch) || is_digit(ch) || ch == ':' || ch == '.') {
        raise invalid_endpoint("it is not a valid URL")
      }
    }
  }
  if has_port_separator && port_text.length() == 0 {
    raise invalid_endpoint("its port must not be empty")
  }
  if has_query {
    raise invalid_endpoint("it must not contain a query")
  }
  if path.length() > 0 && path != "/" {
    raise invalid_endpoint("it must not contain a path")
  }
  if has_port_separator {
    for i = 0; i < port_text.length(); i = i + 1 {
      if !is_digit(port_text.get_char(i).unwrap()) {
        // A non-numeric port fails URL parsing, not the numeric range check.
        raise invalid_endpoint("it is not a valid URL")
      }
    }
    // All digits are validated, so a parse failure only means the value is
    // too large: that is the range error, not a URL-format error.
    let port = @string.parse_int64(port_text) catch {
      _ => raise invalid_endpoint("its port must be a number from 1 to 65535")
    }
    if port < 1L || port > 65535L {
      raise invalid_endpoint("its port must be a number from 1 to 65535")
    }
    if port_text != port.to_string() {
      raise invalid_endpoint("its port must be written without leading zeros")
    }
  }
  let host_field = if has_port_separator {
    host + ":" + port_text
  } else {
    host
  }
  let origin = scheme + "://" + host_field
  { origin, url: origin + COMMAND_PATH }
}

///|
/// The endpoint named by `GILIR_URL`, defaulting to loopback when unset or
/// empty.
pub fn env_command_endpoint() -> CommandEndpoint raise @protocol.AppError {
  command_endpoint(@env.get_env_var("GILIR_URL").unwrap_or(""))
}
