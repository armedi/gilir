///|
/// Byte-range and conditional-request rules for static serving. main delegates
/// both to `http.ServeContent`; the observable contract is what a client sees:
/// a single satisfiable `Range` is a 206 with `Content-Range`, an unsatisfiable
/// one is a 416 that advertises the size, a stale validator produces a 304,
/// and a failed `If-Match`/`If-Unmodified-Since` produces a 412.

///|
#derive(Debug)
pub enum RangePlan {
  Full
  Partial(start~ : Int64, length~ : Int64)
  Unsatisfiable
}

///|
/// Interpret a `Range` header against a file of `size` bytes. Only single
/// ranges are honored; a multi-range request falls back to the full body, which
/// RFC 9110 permits and a browser never depends on (main would send
/// `multipart/byteranges`).
pub fn plan_range(range : String?, size : Int64) -> RangePlan {
  let value = match range {
    None => return Full
    Some(text) => text.trim()
  }
  guard value.has_prefix("bytes=") || value.has_prefix("Bytes=") else {
    return Unsatisfiable
  }
  let spec = value[6:].to_owned().trim()
  let parts : Array[String] = []
  for part in spec.split(",") {
    let trimmed = part.trim().to_owned()
    if trimmed.length() > 0 {
      parts.push(trimmed)
    }
  }
  if parts.length() == 0 {
    return Unsatisfiable
  }
  if parts.length() > 1 {
    return Full
  }
  let spec = parts[0]
  let dash = match spec.find("-") {
    Some(index) => index
    None => return Unsatisfiable
  }
  let first = spec[:dash].to_owned().trim()
  let last = spec[dash + 1:].to_owned().trim()
  if first.length() == 0 {
    // suffix-byte-range-spec: the last N bytes.
    let suffix = match span_decimal(last) {
      Some(n) => n
      None => return Unsatisfiable
    }
    if suffix == 0L || size == 0L {
      return Unsatisfiable
    }
    let start = if suffix >= size { 0L } else { size - suffix }
    return Partial(start~, length=size - start)
  }
  let start = match span_decimal(first) {
    Some(n) => n
    None => return Unsatisfiable
  }
  let mut end = size - 1L
  if last.length() > 0 {
    let requested_end = match span_decimal(last) {
      Some(n) => n
      None => return Unsatisfiable
    }
    if requested_end < start {
      return Unsatisfiable
    }
    if requested_end < end {
      end = requested_end
    }
  }
  if start >= size {
    return Unsatisfiable
  }
  Partial(start~, length=end - start + 1L)
}

///|
fn span_decimal(text : StringView) -> Int64? {
  if text.length() == 0 {
    return None
  }
  let mut value = 0L
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if ch < '0' || ch > '9' {
      return None
    }
    // Saturate rather than overflow on an absurd range bound.
    if value > 9007199254740991L {
      return Some(9007199254740991L)
    }
    value = value * 10L + (ch.to_int() - '0').to_int64()
  }
  Some(value)
}

///|
/// The precondition outcome for a static response.
pub enum Precondition {
  /// Serve the body, honoring `range` when it is present.
  Proceed(range~ : String?)
  NotModified
  Failed
}

///|
/// Evaluate the conditional request headers. `mtime` is the file's modification
/// time in Unix seconds, or `None` for a source without one (the embedded
/// bundle), where every date-based precondition is ignored.
pub fn check_preconditions(
  request_method : @http.RequestMethod,
  headers : Map[@http.CaseInsensitiveString, String],
  mtime : Int64?,
) -> Precondition {
  let header = fn(name : String) -> String? {
    headers.get(@http.CaseInsensitiveString(name))
  }
  // If-Match wins over everything; this server sends no ETags, so any value
  // other than `*` can never match.
  match header("if-match") {
    Some(value) =>
      if value.trim() != "*" {
        return Failed
      }
    None => ()
  }
  match mtime {
    Some(modified) => {
      match header("if-unmodified-since") {
        Some(value) =>
          match parse_http_date(value) {
            Some(since) =>
              if modified > since {
                return Failed
              }
            None => ()
          }
        None => ()
      }
      // A present, non-`*` ETag can never match, but its presence still
      // suppresses If-Modified-Since per RFC 9110.
      let skip_modified_since = match header("if-none-match") {
        Some(value) => {
          if value.trim() == "*" {
            return NotModified
          }
          true
        }
        None => false
      }
      if !skip_modified_since {
        match header("if-modified-since") {
          Some(value) =>
            match parse_http_date(value) {
              Some(since) =>
                if modified <= since {
                  return NotModified
                }
              None => ()
            }
          None => ()
        }
      }
    }
    None => ()
  }
  // If-Range: honor the range only when it names this exact modification time.
  let range = match header("range") {
    None => None
    Some(value) =>
      match header("if-range") {
        Some(condition) =>
          match (mtime, parse_http_date(condition)) {
            (Some(modified), Some(expected)) if modified == expected => Some(value)
            _ => None
          }
        None => Some(value)
      }
  }
  let _ = request_method
  Proceed(range~)
}
