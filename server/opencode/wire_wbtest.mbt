/// Wire-level tests: exact request bytes, response framing, the response cap,
/// failure classification and the dial path, against a raw socket peer.

///|
async test "a status line split across reads is parsed" {
  // Regression: a line straddling two reads used to spin without awaiting,
  // freezing the event loop so not even the request timeout could fire.
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r", "\nContent-Length: 12\r\n\r\n{\"pid\":4242}",
    ]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 4242L)
    },
  )
}

///|
async test "a body-less GET sends exactly the canonical head" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{\"pid\":1}"]),
    async fn(base, requests) {
      let _ = raw_client(base).server_pid()
      let authority = base["http://".length():].to_owned()
      // No Content-Type, no Content-Length, no Authorization without a password.
      assert_eq(
        requests,
        [
          "GET /api/info HTTP/1.1\r\nHost: " +
          authority +
          "\r\nAccept: application/json\r\nConnection: close\r\n\r\n",
        ],
      )
    },
  )
}

///|
async test "a POST sends its JSON with a UTF-8 byte count and Basic auth" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"]),
    async fn(base, requests) {
      let client = Client::new(base, "pw") catch { _ => fail("client") }
      let body = @json.Json::object({ "title": @json.Json::string("café ✓") })
      let _ = client.call(@http.RequestMethod::Post, "/api/x?a=b%20c", Some(body))
      let authority = base["http://".length():].to_owned()
      // 21 bytes, though the text is 18 UTF-16 code units.
      assert_eq(
        requests,
        [
          "POST /api/x?a=b%20c HTTP/1.1\r\nHost: " +
          authority +
          "\r\nAccept: application/json\r\nContent-Type: application/json" +
          "\r\nAuthorization: Basic b3BlbmNvZGU6cHc=\r\nContent-Length: 21" +
          "\r\nConnection: close\r\n\r\n{\"title\":\"café ✓\"}",
        ],
      )
    },
  )
}

///|
async test "headers match case-insensitively and keep colons in values" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r\nX-Note: a:b: c\r\ncontent-LENGTH: \t 12 \t\r\n" +
      "Content-Length: 12\r\n\r\n{\"pid\":4242}",
    ]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 4242L)
    },
  )
}

///|
async test "bare LF line endings are accepted" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\nContent-Length: 9\n\n{\"pid\":5}"]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 5L)
    },
  )
}

///|
async test "a chunked body with extensions, split chunks and trailers is decoded" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n", "4;name=value\r\n{\"pi\r",
      "\nA \r\nd\":4242}  \r\n0\r\nX-Trailer: done\r\n\r\n",
    ]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 4242L)
    },
  )
}

///|
async test "chunked framing wins over a Content-Length" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n" +
      "9\r\n{\"pid\":6}\r\n0\r\n\r\n",
    ]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 6L)
    },
  )
}

///|
async test "a close-delimited body is read to the end of the stream" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\n\r\n{\"pid\":", "77}"]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 77L)
    },
  )
}

///|
async test "a 1xx interim response is skipped" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 100 Continue\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{\"pid\":8}",
    ]),
    async fn(base, _requests) {
      assert_eq(raw_client(base).server_pid(), 8L)
    },
  )
}

///|
async test "a 204 has no body even while the connection stays open" {
  // The peer holds the connection open well past the client timeout; a reader
  // that waited for a close-delimited body would time out instead.
  with_raw_server(
    async fn(conn) {
      conn.write("HTTP/1.1 204 No Content\r\n\r\n")
      @async.sleep(2000)
      conn.close()
    },
    async fn(base, _requests) {
      let client = { ..raw_client(base), timeout_ms: 1000 }
      let message = pid_failure(client)
      assert_true(message.contains("malformed response"))
    },
  )
}

///|
async test "the deadline is reported as a timeout before and during the body" {
  // A read cancelled by the deadline must surface as the timeout, not as the
  // framing error the interrupted read would otherwise turn into.
  let stalls = [
    "", "HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n{\"pid\"", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
  ]
  for stall in stalls {
    with_raw_server(
      async fn(conn) {
        if stall.length() > 0 {
          conn.write(stall)
        }
        @async.sleep(2000)
        conn.close()
      },
      async fn(base, _requests) {
        let client = { ..raw_client(base), timeout_ms: 200 }
        assert_eq(
          pid_failure(client),
          "opencode: GET /api/info: request timed out",
        )
        assert_true(pid_unreachable(client))
      },
    )
  }
}

///|
async test "an empty Content-Length body is a malformed response" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"]),
    async fn(base, _requests) {
      assert_eq(
        pid_failure(raw_client(base)),
        "opencode: GET /api/info: malformed response",
      )
    },
  )
}

///|
async test "a truncated Content-Length body is a body read error" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n{\"pid\":1"]),
    async fn(base, _requests) {
      let client = raw_client(base)
      assert_false(pid_unreachable(client))
      assert_eq(
        pid_failure(client),
        "opencode: GET /api/info: reading response: unexpected EOF",
      )
    },
  )
}

///|
async test "a truncated chunked body is a body read error" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\n{\"pid\":6}\r\n",
    ]),
    async fn(base, _requests) {
      let client = raw_client(base)
      assert_false(pid_unreachable(client))
      assert_eq(
        pid_failure(client),
        "opencode: GET /api/info: reading response: unexpected EOF",
      )
    },
  )
}

///|
async test "chunk data longer than its size is malformed" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\n{\"pid\":6}\r\n0\r\n\r\n",
    ]),
    async fn(base, _requests) {
      assert_eq(
        pid_failure(raw_client(base)),
        "opencode: GET /api/info: reading response: malformed chunked encoding",
      )
    },
  )
}

///|
async test "a connection closed before any response is unreachable" {
  with_raw_server(raw_reply([]), async fn(base, _requests) {
    assert_true(pid_unreachable(raw_client(base)))
  })
}

///|
async test "a response that ends inside its headers is unreachable" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Len"]),
    async fn(base, _requests) {
      assert_true(pid_unreachable(raw_client(base)))
    },
  )
}

///|
async test "a non-HTTP reply is unreachable" {
  with_raw_server(raw_reply(["SSH-2.0-OpenSSH_9.6\r\n"]), async fn(base, _requests) {
    let client = raw_client(base)
    assert_true(pid_unreachable(client))
    assert_true(pid_failure(client).contains("malformed HTTP status line"))
  })
}

///|
async test "an invalid Content-Length is not read as a close-delimited body" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Length: 9x\r\n\r\n{\"pid\":1}"]),
    async fn(base, _requests) {
      assert_true(pid_unreachable(raw_client(base)))
    },
  )
}

///|
/// A chunked reply carrying `size` bytes of `x` in 1 MiB chunks.
fn chunked_reply(size : Int) -> String {
  let out = StringBuilder()
  out.write_string("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
  let mut left = size
  while left > 0 {
    let step = if left > 1048576 { 1048576 } else { left }
    out.write_string(step.to_string(radix=16) + "\r\n" + "x".repeat(step) + "\r\n")
    left = left - step
  }
  out.write_string("0\r\n\r\n")
  out.to_string()
}

///|
async test "the cap is exact for chunked bodies" {
  with_raw_server(raw_reply([chunked_reply(8388608)]), async fn(base, _requests) {
    assert_eq(
      pid_failure(raw_client(base)),
      "opencode: GET /api/info: malformed response",
    )
  })
  with_raw_server(raw_reply([chunked_reply(8388609)]), async fn(base, _requests) {
    assert_eq(
      pid_failure(raw_client(base)),
      "opencode: GET /api/info: response exceeds 8388608 bytes",
    )
  })
}

///|
async test "an enormous chunk size is refused as too large" {
  with_raw_server(
    raw_reply([
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffff\r\nxx",
    ]),
    async fn(base, _requests) {
      assert_eq(
        pid_failure(raw_client(base)),
        "opencode: GET /api/info: response exceeds 8388608 bytes",
      )
    },
  )
}

///|
async test "the cap is exact for close-delimited bodies" {
  let head = "HTTP/1.1 200 OK\r\n\r\n"
  with_raw_server(
    raw_reply([head + "x".repeat(8388608)]),
    async fn(base, _requests) {
      assert_eq(
        pid_failure(raw_client(base)),
        "opencode: GET /api/info: malformed response",
      )
    },
  )
  with_raw_server(
    raw_reply([head + "x".repeat(8388609)]),
    async fn(base, _requests) {
      assert_eq(
        pid_failure(raw_client(base)),
        "opencode: GET /api/info: response exceeds 8388608 bytes",
      )
    },
  )
}

///|
async test "a TLS handshake failure is unreachable" {
  // The peer answers the ClientHello with plain HTTP.
  with_raw_server(
    async fn(conn) {
      conn.write("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
      @async.sleep(200)
      conn.close()
    },
    async fn(base, _requests) {
      let secure = "https" + base["http".length():].to_owned()
      let client = Client::new(secure, "") catch { _ => fail("client") }
      let message = pid_failure(client)
      assert_true(pid_unreachable(client))
      assert_false(message.contains("timed out"))
    },
    read_request=false,
  )
}

///|
async test "localhost dials a checked loopback address" {
  with_raw_server(
    raw_reply(["HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{\"pid\":3}"]),
    async fn(base, requests) {
      let port = base["http://127.0.0.1:".length():].to_owned()
      let client = Client::new("http://LOCALHOST:" + port, "") catch {
        _ => fail("client")
      }
      let candidates = client.loopback_addresses("GET", "/api/info")
      assert_true(candidates.length() > 0)
      for address in candidates {
        assert_true(is_loopback_addr(address))
      }
      assert_eq(client.server_pid(), 3L)
      // The Host header is the canonical origin, not the dialed address.
      assert_true(requests[0].contains("\r\nHost: localhost:" + port + "\r\n"))
    },
  )
}

///|
test "an IP literal dials itself, with the scheme's default port" {
  let cases = [
    ("http://[::1]", Some("[::1]:80")),
    ("https://127.0.0.1", Some("127.0.0.1:443")),
    ("http://[0:0:0:0:0:0:0:1]:4096", Some("[::1]:4096")),
    ("http://127.0.0.2:4096", Some("127.0.0.2:4096")),
    ("http://localhost:4096", None),
  ]
  for entry in cases {
    let client = Client::new(entry.0, "") catch { _ => fail(entry.0) }
    assert_eq(
      client.origin.literal_address().map(fn(a) { a.to_string() }),
      entry.1,
    )
  }
}

///|
test "the TLS server name has no port and no brackets" {
  let cases = [
    ("https://[::1]:8443", "::1"),
    ("https://127.0.0.1:8443", "127.0.0.1"),
    ("https://localhost", "localhost"),
  ]
  for entry in cases {
    let client = Client::new(entry.0, "") catch { _ => fail(entry.0) }
    assert_eq(client.origin.server_name(), entry.1)
  }
}
