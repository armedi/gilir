/// URL validation, canonical origin, link encoding and the small string codecs.

///|
test "New accepts only loopback base URLs" {
  for raw in [
    "http://127.0.0.1:4096",
    "http://localhost:4096/",
    "https://[::1]:4096",
    "http://127.0.0.2",
  ] {
    let client = Client::new(raw, "") catch {
      _ => fail("Client::new(" + quote(raw) + ") failed but should be accepted")
    }
    assert_true(client.url().length() > 0)
  }
}

///|
test "New rejects every non-loopback or malformed base URL" {
  let cases : Array[(String, String)] = [
    ("http://example.com:4096", "opencode: server host \"example.com\" is not loopback"),
    ("http://10.0.0.1", "opencode: server host \"10.0.0.1\" is not loopback"),
    ("http://0.0.0.0:4096", "opencode: server host \"0.0.0.0\" is not loopback"),
    ("ftp://127.0.0.1", "opencode: server URL scheme must be http or https, got \"ftp\""),
    ("http://127.0.0.1/api", "opencode: server URL must not contain a path, query or fragment"),
    ("http://127.0.0.1/?x=1", "opencode: server URL must not contain a path, query or fragment"),
    ("http://127.0.0.1/#f", "opencode: server URL must not contain a path, query or fragment"),

    ("http://localhost.example.com", "opencode: server host \"localhost.example.com\" is not loopback"),
    ("http://127.0.0.1:", "opencode: server URL has an empty port"),
    ("http://[::1]:", "opencode: server URL has an empty port"),
    ("http://127.0.0.1:0", "opencode: server URL port \"0\" is out of range"),
    ("http://127.0.0.1:65536", "opencode: server URL port \"65536\" is out of range"),
    ("http://[::ffff:127.0.0.1]:4096", "opencode: server host \"::ffff:127.0.0.1\" is an IPv4-mapped IPv6 address"),
    ("", "opencode: server URL scheme must be http or https, got \"\""),
    ("foo", "opencode: server URL scheme must be http or https, got \"\""),
    ("http://[::1]4096", "opencode: invalid server URL"),
    ("127.0.0.1:4096", "opencode: invalid server URL"),
    ("http://u:secret@127.0.0.1", "opencode: server URL must not contain credentials"),
    ("http://localhost:12x", "opencode: server URL port \"12x\" is out of range"),
  ]
  for entry in cases {
    let (raw, want) = entry
    let message : String = (() => {
      let _ = Client::new(raw, "")
      ""
    })() catch {
      e => error_message(e)
    }
    assert_eq(message, want)
    assert_false(message.contains("secret"))
  }
}

///|
test "credentials in the URL are refused without echoing them" {
  let message = (() => {
    let _ = Client::new("http://u:secret@127.0.0.1", "")
    ""
  })() catch {
    e => error_message(e)
  }
  assert_eq(message, "opencode: server URL must not contain credentials")
  assert_false(message.contains("secret"))
}

///|
test "Link uses the raw-url-safe base64 origin" {
  let client = Client::new("http://127.0.0.1:4096/", "secret") catch {
    _ => fail("build")
  }
  assert_eq(
    client.link("ses_abc"),
    "http://127.0.0.1:4096/server/aHR0cDovLzEyNy4wLjAuMTo0MDk2/session/ses_abc",
  )
}

///|
test "Link embeds the browser origin" {
  let cases : Array[(String, String)] = [
    ("http://LOCALHOST:4096", "http://localhost:4096"),
    ("HTTP://LocalHost:4096/", "http://localhost:4096"),
    ("http://[0:0:0:0:0:0:0:1]:4096", "http://[::1]:4096"),
    ("https://[0000::0001]", "https://[::1]"),
    ("http://127.0.0.1:80", "http://127.0.0.1"),
    ("https://localhost:443", "https://localhost"),
    ("https://localhost:80", "https://localhost:80"),
    ("http://127.0.0.1:04096", "http://127.0.0.1:4096"),
  ]
  for entry in cases {
    let (raw, origin) = entry
    let client = Client::new(raw, "") catch {
      _ => fail("Client::new(" + quote(raw) + ") failed")
    }
    let want = origin +
      "/server/" +
      base64_encode(origin, url_safe=true, pad=false) +
      "/session/ses_abc"
    assert_eq(client.link("ses_abc"), want)
  }
}

///|
test "percent and base64 encodings are exact" {
  assert_eq(base64_encode("a"), "YQ==")
  assert_eq(base64_encode("ab"), "YWI=")
  assert_eq(base64_encode("abc"), "YWJj")
  assert_eq(base64_encode("é"), "w6k=")
  assert_eq(base64_encode("http://x", url_safe=true, pad=false), "aHR0cDovL3g")
  assert_eq(query_escape("/tmp/x y"), "%2Ftmp%2Fx+y")
  assert_eq(query_escape("café"), "caf%C3%A9")
  assert_eq(escape_segment("ses/x"), "ses%2Fx")
  assert_eq(escape_segment("ses 1"), "ses%201")
  assert_eq(escape_segment("ses_1"), "ses_1")
  // Go's PathEscape keeps the sub-delims `$&+:=@` bare.
  assert_eq(escape_segment("a$&+:=@b"), "a$&+:=@b")
}

///|
test "UTF-8 byte lengths are counted, not code units" {
  assert_eq(@utf8.encode("café").length(), 5)
  assert_eq(@utf8.encode("日本").length(), 6)
  assert_eq(@utf8.encode("😀").length(), 4)
}

///|
test "clean_path matches filepath.Clean for absolute paths" {
  assert_eq(clean_path("/work/./repo//"), "/work/repo")
  assert_eq(clean_path("/a/../b"), "/b")
  assert_eq(clean_path("/.."), "/")
  assert_eq(clean_path("/"), "/")
  assert_eq(clean_path("/tmp/x/"), "/tmp/x")
  assert_eq(clean_path("/a/b/../c/./"), "/a/c")
}

///|
test "quote escapes quotes, backslashes and control characters" {
  assert_eq(quote("a\"b"), "\"a\\\"b\"")
  assert_eq(quote("a\\b"), "\"a\\\\b\"")
  assert_eq(quote("plain"), "\"plain\"")
  assert_eq(quote("a\nb"), "\"a\\nb\"")
  assert_eq(quote("a\u{01}b"), "\"a\\x01b\"")
}

///|
test "a bare trailing hash is accepted, a fragment is not" {
  let accepted = Client::new("http://localhost:4096/#", "") catch {
    _ => fail("bare # should be accepted")
  }
  assert_eq(accepted.url(), "http://localhost:4096")
  let rejected = (() => {
    let _ = Client::new("http://localhost:4096/#f", "")
    false
  })() catch {
    _ => true
  }
  assert_true(rejected)
}

///|
test "a non-ASCII URL reports an error instead of aborting" {
  let message = (() => {
    let _ = Client::new("http://localhost/😀", "")
    ""
  })() catch {
    e => error_message(e)
  }
  assert_eq(message, "opencode: server URL must not contain a path, query or fragment")
  // A non-ASCII host is not loopback, and must not abort either.
  let host = (() => {
    let _ = Client::new("http://héllo:4096", "")
    ""
  })() catch {
    e => error_message(e)
  }
  assert_true(host.contains("is not loopback"))
}

///|
test "truncate_bytes cuts on a character boundary" {
  assert_eq(truncate_bytes("short", 10), "short")
  // "é" is two bytes, so a one-byte cut keeps nothing but the ellipsis.
  // Go cuts at the exact byte limit even when it splits a character, so the
  // first byte of "é" is rendered lossily.
  let split = truncate_bytes("é", 1)
  assert_true(split.has_suffix("..."))
  assert_false(split == "é...")
  assert_eq(truncate_bytes("abcdef", 3), "abc...")
}

///|
test "is_loopback_addr recognises loopback addresses" {
  let non_loopback = @socket.Addr::parse("10.0.0.1:1") catch {
    _ => fail("parse")
  }
  assert_false(is_loopback_addr(non_loopback))
  let v4 = @socket.Addr::parse("127.0.0.2:1") catch { _ => fail("parse") }
  assert_true(is_loopback_addr(v4))
  let v6 = @socket.Addr::parse("[::1]:1") catch { _ => fail("parse") }
  assert_true(is_loopback_addr(v6))
  let mapped = @socket.Addr::parse("[::ffff:127.0.0.1]:1") catch {
    _ => fail("parse")
  }
  assert_true(is_loopback_addr(mapped))
}
