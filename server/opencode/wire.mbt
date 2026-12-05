/// A single HTTP/1.1 exchange over a socket this module dialed itself.
///
/// Owning the dial is what makes the loopback guard real: the host is resolved
/// once, every candidate that is not loopback is discarded, and only a checked
/// address is connected. The canonical Host header and TLS server name still
/// come from the validated origin, so the request looks like main's.
///
/// Only the framing OpenCode uses is implemented: one request per connection,
/// `Connection: close`, and a body delimited by `Content-Length`, chunked
/// transfer encoding, or the end of the stream.

///|
/// A connected stream, plain or TLS.
priv enum Link {
  Plain(@socket.Tcp)
  Secure(@tls.Tls)
}

///|
async fn Link::read(
  self : Link,
  buffer : FixedArray[Byte],
  max_len : Int32,
) -> Int32 {
  match self {
    Plain(stream) => stream.read(buffer, offset=0, max_len~)
    Secure(stream) => stream.read(buffer, offset=0, max_len~)
  }
}

///|
async fn Link::write(self : Link, data : Bytes) -> Unit {
  match self {
    Plain(stream) => stream.write(data)
    Secure(stream) => stream.write(data)
  }
}

///|
fn Link::close(self : Link) -> Unit {
  match self {
    Plain(stream) => stream.close()
    Secure(stream) => stream.close()
  }
}

///|
/// A buffered connection that never hands out more than `limit` body bytes.
priv struct Wire {
  link : Link
  pending : Array[Byte]
  limit : Int32
}

///|
fn Wire::new(link : Link, limit : Int32) -> Wire {
  { link, pending: [], limit, }
}

///|
fn as_bytes(items : Array[Byte]) -> Bytes {
  FixedArray::from_array(items).unsafe_reinterpret_as_bytes()
}

///|
/// Pull one block from the socket into the buffer. False at end of stream.
async fn Wire::fill(self : Wire) -> Bool {
  if self.pending.length() > 0 {
    return true
  }
  let buffer = FixedArray::make(4096, b'\x00')
  let count = self.link.read(buffer, 4096) catch { _ => 0 }
  if count <= 0 {
    return false
  }
  for i = 0; i < count; i = i + 1 {
    self.pending.push(buffer[i])
  }
  true
}

///|
/// Take at most `max_len` buffered bytes, refilling once if the buffer is
/// empty. Empty at end of stream.
async fn Wire::read_chunk(self : Wire, max_len : Int32) -> Array[Byte] {
  let ready = self.fill()
  if !ready {
    return []
  }
  let take = if self.pending.length() < max_len {
    self.pending.length()
  } else {
    max_len
  }
  let head : Array[Byte] = self.pending[:take].to_owned()
  let rest : Array[Byte] = self.pending[take:].to_owned()
  self.pending.clear()
  for byte in rest {
    self.pending.push(byte)
  }
  head
}

///|
/// Read one CRLF-terminated line without the terminator, or `None` at end of
/// stream.
async fn Wire::read_line(self : Wire) -> String? {
  for ;; {
    let mut index = 0
    let mut found = -1
    while index + 1 < self.pending.length() {
      if self.pending[index] == b'\r' && self.pending[index + 1] == b'\n' {
        found = index
        break
      }
      index = index + 1
    }
    if found >= 0 {
      let line : Array[Byte] = self.pending[:found].to_owned()
      let rest : Array[Byte] = self.pending[found + 2:].to_owned()
      self.pending.clear()
      for byte in rest {
        self.pending.push(byte)
      }
      return Some(@utf8.decode_lossy(as_bytes(line)))
    }
    if !self.fill() {
      if self.pending.length() > 0 {
        let line : Array[Byte] = self.pending.copy()
        self.pending.clear()
        return Some(@utf8.decode_lossy(as_bytes(line)))
      }
      return None
    }
  }
}

///|
/// Read exactly `count` bytes, failing if the stream ends first.
async fn Wire::read_exact(self : Wire, count : Int32) -> Array[Byte] raise Error {
  let collected : Array[Byte] = []
  while collected.length() < count {
    let want = count - collected.length()
    let chunk = self.read_chunk(want)
    if chunk.length() == 0 {
      raise Failure("unexpected end of response body")
    }
    for byte in chunk {
      collected.push(byte)
    }
  }
  collected
}

///|
/// One parsed response.
priv struct HttpResponse {
  status : Int32
  body : Bytes
}

///|
async fn Wire::read_chunked_body(
  self : Wire,
  collected : Array[Byte],
) -> Unit raise Error {
  for ;; {
    let size_line = match self.read_line() {
      Some(line) => line
      None => raise Failure("unexpected end of chunked body")
    }
    // A chunk size may carry extensions after ';'.
    let size_text = match size_line.find(";") {
      Some(index) => size_line[:index].to_owned()
      None => size_line
    }
    let size = parse_hex(size_text.trim().to_owned())
    if size == 0 {
      for ;; {
        let trailer = match self.read_line() {
          Some(line) => line
          None => break
        }
        if trailer.length() == 0 {
          break
        }
      }
      return
    }
    if collected.length() + size > self.limit + 1 {
      raise Failure("response too large")
    }
    let data = self.read_exact(size)
    for byte in data {
      collected.push(byte)
    }
    if collected.length() > self.limit {
      raise Failure("response too large")
    }
    // Discard the CRLF after the chunk data.
    let _ = self.read_line()
  }
}

///|
/// Send `verb path` with `headers` (already validated name/value pairs) and
/// `body`, then read the response. Errors here are framing or stream failures;
/// the caller adds the `opencode: METHOD path` context.
async fn Wire::exchange(
  self : Wire,
  verb : String,
  path : String,
  authority : String,
  headers : Array[(String, String)],
  body : Bytes,
) -> HttpResponse raise Error {
  let head = StringBuilder()
  head.write_string(verb + " " + path + " HTTP/1.1\r\n")
  head.write_string("Host: " + authority + "\r\n")
  head.write_string("Accept: application/json\r\n")
  for entry in headers {
    head.write_string(entry.0 + ": " + entry.1 + "\r\n")
  }
  head.write_string("Connection: close\r\n\r\n")
  self.link.write(@utf8.encode(head.to_string())) catch {
    e => raise Failure("sending request: " + error_message(e))
  }
  if body.length() > 0 {
    self.link.write(body) catch {
      e => raise Failure("sending request: " + error_message(e))
    }
  }
  let status_line = match self.read_line() {
    Some(line) => line
    None => raise Failure("empty response")
  }
  let status = parse_status_line(status_line)
  let mut content_length : Int32? = None
  let mut chunked = false
  let mut header_bytes = status_line.length()
  for ;; {
    let line = match self.read_line() {
      Some(line) => line
      None => raise Failure("unexpected end of response headers")
    }
    header_bytes = header_bytes + line.length() + 2
    if header_bytes > 64 * 1024 {
      raise Failure("response headers exceed 65536 bytes")
    }
    if line.length() == 0 {
      break
    }
    match split_header(line) {
      Some(entry) => {
        let (name, value) = entry
        let lower = ascii_lower(name)
        if lower == "content-length" {
          content_length = parse_decimal(value)
        } else if lower == "transfer-encoding" &&
          ascii_lower(value).contains("chunked") {
          chunked = true
        }
      }
      None => ()
    }
  }
  let collected : Array[Byte] = []
  if chunked {
    self.read_chunked_body(collected) catch {
      e => raise Failure(error_message(e))
    }
  } else {
    match content_length {
      Some(count) =>
        if count > self.limit {
          raise Failure("response too large")
        } else {
          let data = self.read_exact(count)
          for byte in data {
            collected.push(byte)
          }
        }
      None => {
        // Close-delimited: read to the end, stopping one byte past the cap so
        // an oversized body is refused without buffering it all.
        for ;; {
          let allowance = self.limit + 1 - collected.length()
          if allowance <= 0 {
            raise Failure("response too large")
          }
          let chunk = self.read_chunk(allowance)
          if chunk.length() == 0 {
            break
          }
          for byte in chunk {
            collected.push(byte)
          }
        }
      }
    }
  }
  if collected.length() > self.limit {
    raise Failure("response too large")
  }
  { status, body: as_bytes(collected) }
}

///|
fn parse_status_line(line : String) -> Int32 raise Error {
  let parts = line.split(" ").collect()
  if parts.length() < 2 {
    raise Failure("malformed status line")
  }
  match parse_decimal(parts[1].to_owned()) {
    Some(value) => value
    None => raise Failure("malformed status line")
  }
}

///|
fn split_header(line : String) -> (String, String)? {
  match line.find(":") {
    Some(index) =>
      Some((
        line[:index].to_owned(),
        line[index + 1:].to_owned().trim().to_owned(),
      ))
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
    value = value * 10 + (code - '0'.to_int())
    // Saturate: anything this large is already over the response cap.
    if value > 8_388_608 + 1 {
      return Some(8_388_609)
    }
  }
  Some(value)
}

///|
fn parse_hex(text : String) -> Int32 raise Error {
  if text.length() == 0 {
    raise Failure("invalid chunk size")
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
      raise Failure("invalid chunk size")
    }
    value = value * 16 + digit
    if value > 8_388_608 + 1 {
      raise Failure("invalid chunk size")
    }
  }
  value
}
