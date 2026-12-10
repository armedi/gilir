/// A single HTTP/1.1 exchange over a socket this module dialed itself.
///
/// Owning the dial is what makes the loopback guard real: the host is resolved
/// once, every candidate that is not loopback is discarded, and only a checked
/// address is connected. The canonical Host header and TLS server name still
/// come from the validated origin, so the request looks like main's.
///
/// Only the framing OpenCode uses is implemented: one request per connection,
/// `Connection: close`, and a body delimited by `Content-Length`, chunked
/// transfer encoding, or the end of the stream. Interim 1xx responses are
/// skipped, and 1xx/204/304 responses carry no body.
///
/// Failures are classified the way main's `net/http` client reports them: any
/// failure before the response head is complete (write, status line, headers)
/// means no response arrived and is `NoResponse`; a failure reading the body is
/// `BodyRead`; a body over the cap is `TooLarge`.

///|
const MAX_HEAD_BYTES : Int32 = 65_536

///|
/// The longest line (status, header or chunk size) the reader buffers while
/// looking for its terminator, so a peer that never sends one cannot grow the
/// buffer without bound.
const MAX_LINE_BYTES : Int32 = 65_536

///|
const READ_BLOCK : Int32 = 16_384

///|
/// How a response exchange failed.
priv suberror WireError {
  /// The response head never fully arrived.
  NoResponse(String)
  /// The head arrived but the body could not be read.
  BodyRead(String)
  /// The body is larger than the cap.
  TooLarge
}

///|
/// A connected stream, plain or TLS. A TLS link keeps its socket because
/// closing the TLS state does not close the transport under it.
priv enum Link {
  Plain(@socket.Tcp)
  Secure(@tls.Tls, @socket.Tcp)
}

///|
async fn Link::read(
  self : Link,
  buffer : FixedArray[Byte],
  max_len : Int32,
) -> Int32 {
  match self {
    Plain(stream) => stream.read(buffer, offset=0, max_len~)
    Secure(stream, _) => stream.read(buffer, offset=0, max_len~)
  }
}

///|
async fn Link::write(self : Link, data : Bytes) -> Unit {
  match self {
    Plain(stream) => stream.write(data)
    Secure(stream, _) => stream.write(data)
  }
}

///|
fn Link::close(self : Link) -> Unit {
  match self {
    Plain(stream) => stream.close()
    Secure(stream, socket) => {
      stream.close()
      socket.close()
    }
  }
}

///|
/// A buffered connection that never hands out more than `limit` body bytes.
/// Unread bytes are `buffer[start:]`.
priv struct Wire {
  link : Link
  buffer : Array[Byte]
  mut start : Int32
  limit : Int32
}

///|
fn Wire::new(link : Link, limit : Int32) -> Wire {
  { link, buffer: [], start: 0, limit }
}

///|
fn as_bytes(items : Array[Byte]) -> Bytes {
  FixedArray::from_array(items).unsafe_reinterpret_as_bytes()
}

///|
fn Wire::buffered(self : Wire) -> Int32 {
  self.buffer.length() - self.start
}

///|
/// Append one more block from the socket to the unread bytes. False at end of
/// stream. A read error is raised rather than read as end of stream, so a reset
/// connection cannot pass for a complete close-delimited body.
async fn Wire::fill(self : Wire) -> Bool {
  if self.start > 0 {
    let rest : Array[Byte] = self.buffer[self.start:].to_owned()
    self.buffer.clear()
    self.buffer.push_iter(rest.iter())
    self.start = 0
  }
  let block = FixedArray::make(READ_BLOCK, b'\x00')
  let count = self.link.read(block, READ_BLOCK)
  if count <= 0 {
    return false
  }
  for i = 0; i < count; i = i + 1 {
    self.buffer.push(block[i])
  }
  true
}

///|
/// Move up to `count` unread bytes into `into`, returning how many moved.
fn Wire::take_into(self : Wire, count : Int32, into : Array[Byte]) -> Int32 {
  let moved = if self.buffered() < count { self.buffered() } else { count }
  for i = 0; i < moved; i = i + 1 {
    into.push(self.buffer[self.start + i])
  }
  self.start = self.start + moved
  moved
}

///|
/// Read one line without its terminator, or `None` if the stream ends before
/// one. LF ends a line and a CR before it is dropped, as Go's reader does.
async fn Wire::read_line(self : Wire) -> String? {
  // Offset from `start` already searched, so a long line is scanned once.
  let mut scanned = 0
  for ;; {
    let available = self.buffered()
    for i = scanned; i < available; i = i + 1 {
      if self.buffer[self.start + i] == b'\n' {
        let mut stop = i
        if stop > 0 && self.buffer[self.start + stop - 1] == b'\r' {
          stop = stop - 1
        }
        let line : Array[Byte] = self.buffer[self.start:self.start + stop].to_owned()
        self.start = self.start + i + 1
        return Some(@utf8.decode_lossy(as_bytes(line)))
      }
    }
    scanned = available
    if available > MAX_LINE_BYTES {
      raise Failure("line exceeds " + MAX_LINE_BYTES.to_string() + " bytes")
    }
    if !self.fill() {
      return None
    }
  }
}

///|
/// Append exactly `count` bytes to `into`, failing if the stream ends first.
async fn Wire::read_exact(self : Wire, count : Int32, into : Array[Byte]) -> Unit {
  let mut needed = count
  while needed > 0 {
    if self.buffered() == 0 && !self.fill() {
      raise Failure("unexpected EOF")
    }
    needed = needed - self.take_into(needed, into)
  }
}

///|
/// How the body of a response is delimited.
priv enum Framing {
  /// No body (1xx, 204, 304).
  Bodiless
  /// Exactly this many bytes.
  Length(Int32)
  /// Chunked transfer encoding.
  Chunked
  /// Everything until the peer closes.
  UntilClose
}

///|
/// A parsed response head.
priv struct Head {
  status : Int32
  framing : Framing
}

///|
/// One parsed response.
priv struct HttpResponse {
  status : Int32
  body : Bytes
}

///|
/// The request head: the request line, the canonical `Host`, `Accept`, the
/// caller's headers in order, and `Connection: close`.
fn request_head(
  verb : String,
  path : String,
  authority : String,
  headers : Array[(String, String)],
) -> String {
  let head = StringBuilder()
  head.write_string(verb + " " + path + " HTTP/1.1\r\n")
  head.write_string("Host: " + authority + "\r\n")
  head.write_string("Accept: application/json\r\n")
  for entry in headers {
    head.write_string(entry.0 + ": " + entry.1 + "\r\n")
  }
  head.write_string("Connection: close\r\n\r\n")
  head.to_string()
}

///|
/// Read the response head, skipping interim 1xx responses.
async fn Wire::read_head(self : Wire) -> Head {
  let mut head_bytes = 0
  for ;; {
    let status_line = match self.read_line() {
      Some(line) => line
      None => raise Failure("connection closed before the response")
    }
    head_bytes = head_bytes + status_line.length() + 2
    let status = parse_status_line(status_line)
    let mut length : Int32? = None
    let mut chunked = false
    for ;; {
      let line = match self.read_line() {
        Some(line) => line
        None => raise Failure("connection closed in the response headers")
      }
      head_bytes = head_bytes + line.length() + 2
      if head_bytes > MAX_HEAD_BYTES {
        raise Failure(
          "response headers exceed " + MAX_HEAD_BYTES.to_string() + " bytes",
        )
      }
      if line.length() == 0 {
        break
      }
      let (name, value) = match split_header(line) {
        Some(entry) => entry
        None => raise Failure("malformed header line " + quote(line))
      }
      let lower = ascii_lower(name)
      if lower == "content-length" {
        let parsed = match parse_decimal(value) {
          Some(parsed) => parsed
          None => raise Failure("invalid Content-Length " + quote(value))
        }
        if length is Some(previous) && previous != parsed {
          raise Failure("conflicting Content-Length headers")
        }
        length = Some(parsed)
      } else if lower == "transfer-encoding" &&
        ascii_lower(value).contains("chunked") {
        chunked = true
      }
    }
    let interim = status >= 100 && status < 200
    if interim && status != 101 {
      // An interim response precedes the final one on the same connection.
      continue
    }
    // Chunked framing wins over a Content-Length that comes with it.
    let framing = if interim || status == 204 || status == 304 {
      Bodiless
    } else if chunked {
      Chunked
    } else {
      match length {
        Some(count) => Length(count)
        None => UntilClose
      }
    }
    return { status, framing }
  }
}

///|
/// Append a chunked body to `into`, consuming the trailers.
async fn Wire::read_chunked_body(self : Wire, into : Array[Byte]) -> Unit {
  for ;; {
    let size_line = match self.read_line() {
      Some(line) => line
      None => raise Failure("unexpected EOF")
    }
    // A chunk size may carry extensions after ';'.
    let size_text = match size_line.find(";") {
      Some(index) => size_line[:index].to_owned()
      None => size_line
    }
    let size = parse_hex(size_text.trim(chars=" \t").to_owned())
    if size == 0 {
      // Trailers end with an empty line; a peer that closes instead has still
      // delivered the whole body.
      for ;; {
        match self.read_line() {
          Some("") | None => return
          Some(_) => ()
        }
      }
    }
    if into.length() + size > self.limit {
      raise TooLarge
    }
    self.read_exact(size, into)
    match self.read_line() {
      Some("") => ()
      Some(_) => raise Failure("malformed chunked encoding")
      None => raise Failure("unexpected EOF")
    }
  }
}

///|
/// Append the body described by `framing` to `into`.
async fn Wire::read_body(
  self : Wire,
  framing : Framing,
  into : Array[Byte],
) -> Unit {
  match framing {
    Bodiless => ()
    Chunked => self.read_chunked_body(into)
    Length(count) => {
      if count > self.limit {
        raise TooLarge
      }
      self.read_exact(count, into)
    }
    UntilClose =>
      // Stop once past the cap so an oversized body is refused without
      // buffering all of it.
      for ;; {
        let _ = self.take_into(self.buffered(), into)
        if into.length() > self.limit {
          raise TooLarge
        }
        if !self.fill() {
          break
        }
      }
  }
}

///|
/// Send `verb path` with `headers` (already validated name/value pairs) and
/// `body` in one write, then read the response. The caller adds the
/// `opencode: METHOD path` context.
async fn Wire::exchange(
  self : Wire,
  verb : String,
  path : String,
  authority : String,
  headers : Array[(String, String)],
  body : Bytes,
) -> HttpResponse raise WireError {
  // One write, so a small body is not held back behind the head by Nagle.
  let request = @utf8.encode(request_head(verb, path, authority, headers)) +
    body
  self.link.write(request) catch {
    e => raise NoResponse(error_message(e))
  }
  let head = self.read_head() catch { e => raise NoResponse(error_message(e)) }
  let collected : Array[Byte] = []
  self.read_body(head.framing, collected) catch {
    TooLarge => raise TooLarge
    e => raise BodyRead(error_message(e))
  }
  { status: head.status, body: as_bytes(collected) }
}

///|
/// The status code of `HTTP/1.x SP 3DIGIT [SP reason]`.
fn parse_status_line(line : String) -> Int32 raise Error {
  let malformed = Failure("malformed HTTP status line " + quote(line))
  if !line.has_prefix("HTTP/1.") ||
    line.length() < 12 ||
    char_at(line, 8) != ' ' ||
    (line.length() > 12 && char_at(line, 12) != ' ') {
    raise malformed
  }
  let mut status = 0
  for i = 9; i < 12; i = i + 1 {
    let ch = char_at(line, i)
    if ch < '0' || ch > '9' {
      raise malformed
    }
    status = status * 10 + (ch.to_int() - '0'.to_int())
  }
  status
}

///|
/// Split `name: value`, trimming spaces and tabs around the value. The value
/// keeps any further colons.
fn split_header(line : String) -> (String, String)? {
  match line.find(":") {
    Some(index) =>
      Some(
        (
          line[:index].to_owned(),
          line[index + 1:].to_owned().trim(chars=" \t").to_owned(),
        ),
      )
    None => None
  }
}

///|
fn parse_decimal(text : String) -> Int32? {
  if text.length() == 0 {
    return None
  }
  let mut value = 0
  for i = 0; i < text.length(); i = i + 1 {
    let code = char_at(text, i).to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return None
    }
    // Saturate: anything this large is already over the response cap.
    if value <= MAX_RESPONSE_BYTES {
      value = value * 10 + (code - '0'.to_int())
    }
  }
  Some(if value > MAX_RESPONSE_BYTES { MAX_RESPONSE_BYTES + 1 } else { value })
}

///|
/// A chunk size. Like `parse_decimal` it saturates just past the cap, so an
/// enormous chunk is refused as too large rather than as malformed.
fn parse_hex(text : String) -> Int32 raise Error {
  if text.length() == 0 {
    raise Failure("invalid byte in chunk length")
  }
  let mut value = 0
  for i = 0; i < text.length(); i = i + 1 {
    let code = char_at(text, i).to_int()
    let digit = if code >= '0'.to_int() && code <= '9'.to_int() {
      code - '0'.to_int()
    } else if code >= 'a'.to_int() && code <= 'f'.to_int() {
      code - 'a'.to_int() + 10
    } else if code >= 'A'.to_int() && code <= 'F'.to_int() {
      code - 'A'.to_int() + 10
    } else {
      raise Failure("invalid byte in chunk length")
    }
    if value <= MAX_RESPONSE_BYTES {
      value = value * 16 + digit
    }
  }
  if value > MAX_RESPONSE_BYTES {
    MAX_RESPONSE_BYTES + 1
  } else {
    value
  }
}
