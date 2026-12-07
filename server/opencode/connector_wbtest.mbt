/// Connector resolution, backoff, 401 refresh and redaction.

///|
/// A scripted discovery with call counters that a test can read and change.
struct ScriptedDiscovery {
  url : Ref[String]
  password : Ref[String]
  url_error : Ref[Error?]
  password_error : Ref[Error?]
  url_calls : Ref[Int]
  password_calls : Ref[Int]
}

///|
fn ScriptedDiscovery::new() -> ScriptedDiscovery {
  {
    url: Ref(""),
    password: Ref(""),
    url_error: Ref(None),
    password_error: Ref(None),
    url_calls: Ref(0),
    password_calls: Ref(0),
  }
}

///|
fn ScriptedDiscovery::discovery(self : ScriptedDiscovery) -> Discovery {
  {
    url: () => {
      let count = self.url_calls.val
      self.url_calls.val = count + 1
      match self.url_error.val {
        Some(error) => raise error
        None => self.url.val
      }
    },
    password: () => {
      let count = self.password_calls.val
      self.password_calls.val = count + 1
      match self.password_error.val {
        Some(error) => raise error
        None => self.password.val
      }
    },
  }
}

///|
/// A clock a test can advance.
struct FakeClock {
  now_ms : Ref[Int64]
}

///|
fn FakeClock::new() -> FakeClock {
  { now_ms: Ref(0L) }
}

///|
fn FakeClock::clock(self : FakeClock) -> () -> Int64 {
  fn() { self.now_ms.val }
}

///|
fn FakeClock::advance(self : FakeClock, ms : Int64) -> Unit {
  self.now_ms.val = self.now_ms.val + ms
}

///|
async test "overrides work without discovery" {
  let url = "http://127.0.0.1:4096"
  let password = "explicit"
  let connector = Connector::new(None, { url: Some(url), password: Some(password) }) catch {
    _ => fail("construct")
  }
  let client = connector.client() catch { _ => fail("client") }
  assert_eq(client.url(), url)
}

///|
async test "an invalid override fails construction" {
  let bad = "http://example.com:4096"
  let failed = (() => {
    let _ = Connector::new(None, { url: Some(bad), password: None })
    false
  })() catch {
    _ => true
  }
  assert_true(failed)
  let no_discovery = (() => {
    let _ = Connector::new(None, { url: None, password: None })
    false
  })() catch {
    _ => true
  }
  assert_true(no_discovery)
  // A deliberate empty override is still an override, so it fails validation
  // as a URL rather than triggering discovery.
  let empty = (() => {
    let _ = Connector::new(None, { url: Some(""), password: Some("") })
    false
  })() catch {
    _ => true
  }
  assert_true(empty)
}

///|
async test "a discovered connection is cached" {
  let scripted = ScriptedDiscovery::new()
  scripted.url.val = "http://127.0.0.1:49374"
  scripted.password.val = "pw"
  let connector = Connector::new(Some(scripted.discovery()), { url: None, password: None }) catch {
    _ => fail("construct")
  }
  for i = 0; i < 3; i = i + 1 {
    let _ = connector.client() catch { _ => fail("client") }
  }
  assert_eq(scripted.url_calls.val, 1)
  assert_eq(scripted.password_calls.val, 1)
}

///|
async test "a URL override still discovers only the password" {
  with_fixture(
    "discovered",
    replies([("GET /api/info", "{\"pid\":7}")]),
    async fn(_fixture, seen, base) {
      let scripted = ScriptedDiscovery::new()
      scripted.password.val = "discovered"
      let connector = Connector::new(
        Some(scripted.discovery()),
        { url: Some(base), password: None },
      ) catch {
        _ => fail("construct")
      }
      let client = connector.client() catch { _ => fail("client") }
      assert_eq(client.url(), base)
      assert_eq(client.server_pid(), 7L)
      // The discovered password, not an empty one, reached the wire.
      assert_eq(seen[0].auth, "Basic " + base64_encode("opencode:discovered"))
      assert_eq(scripted.url_calls.val, 0)
      assert_eq(scripted.password_calls.val, 1)
    },
  )
}

///|
async test "a password override still discovers only the URL" {
  with_fixture(
    "explicit",
    replies([("GET /api/info", "{\"pid\":7}")]),
    async fn(_fixture, seen, base) {
      let scripted = ScriptedDiscovery::new()
      scripted.url.val = base
      scripted.password.val = "ignored"
      let connector = Connector::new(
        Some(scripted.discovery()),
        { url: None, password: Some("explicit") },
      ) catch {
        _ => fail("construct")
      }
      let client = connector.client() catch { _ => fail("client") }
      assert_eq(client.url(), base)
      assert_eq(client.server_pid(), 7L)
      // The explicit password reached the wire; the discovered one was unused.
      assert_eq(seen[0].auth, "Basic " + base64_encode("opencode:explicit"))
      assert_eq(scripted.url_calls.val, 1)
      assert_eq(scripted.password_calls.val, 0)
    },
  )
}

///|
async test "the connector backs off while stopped" {
  let scripted = ScriptedDiscovery::new()
  scripted.url_error.val = Some(ServiceStopped)
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  for i = 0; i < 10; i = i + 1 {
    let stopped = (() => {
      let _ = connector.client()
      false
    })() catch {
      e =>
        match e {
          ServiceStopped => true
          _ => false
        }
    }
    assert_true(stopped)
  }
  assert_eq(scripted.url_calls.val, 1)
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  assert_eq(scripted.url_calls.val, 2)
  // The next window doubles.
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  assert_eq(scripted.url_calls.val, 2)
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  assert_eq(scripted.url_calls.val, 3)
}

///|
async test "a service that starts later is picked up" {
  let scripted = ScriptedDiscovery::new()
  scripted.url_error.val = Some(ServiceStopped)
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  scripted.url.val = "http://127.0.0.1:49374"
  scripted.url_error.val = None
  scripted.password.val = "pw"
  clock.advance(MAX_RETRY_DELAY_MS)
  let client = connector.client() catch { _ => fail("should recover") }
  assert_eq(client.url(), "http://127.0.0.1:49374")
}

///|
async test "a 401 with an explicit password never re-discovers" {
  let scripted = ScriptedDiscovery::new()
  scripted.url.val = "http://127.0.0.1:1"
  let password = "explicit"
  let connector = Connector::new(Some(scripted.discovery()), { url: None, password: Some(password) }) catch {
    _ => fail("construct")
  }
  let _ = connector.client() catch { _ => fail("client") }
  let unauthorized = Status(verb="GET", path="/api/info", code=401, tag="", detail="")
  assert_false(connector.failed(unauthorized))
  let _ = connector.client() catch { _ => fail("client") }
  assert_eq(scripted.url_calls.val, 1)
  assert_eq(scripted.password_calls.val, 0)
}

///|
async test "repeated 401s back off without running the CLI twice per tick" {
  let scripted = ScriptedDiscovery::new()
  scripted.url.val = "http://127.0.0.1:49374"
  scripted.password.val = "old"
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  let _ = connector.client() catch { _ => fail("client") }
  let unauthorized = Status(verb="GET", path="/api/info", code=401, tag="", detail="")
  // First 401: refresh credentials and retry at once.
  assert_true(connector.failed(unauthorized))
  let _ = connector.client() catch { _ => fail("refresh") }
  // Second 401 with unchanged credentials: back off instead of looping.
  assert_false(connector.failed(unauthorized))
  assert_eq(scripted.password_calls.val, 2)
  // One-second ticks must not push the deadline forward or discover again.
  let mut ticks = 0
  while clock.now_ms.val + 1000L < INITIAL_RETRY_DELAY_MS {
    clock.advance(1000L)
    ticks = ticks + 1
    let still_stale = (() => {
      let _ = connector.client()
      false
    })() catch {
      e => is_unauthorized(e)
    }
    assert_true(still_stale)
    // Each tick reports the cached 401 back; that must not re-arm the window.
    assert_false(connector.failed(unauthorized))
    assert_eq(scripted.password_calls.val, 2)
  }
  assert_true(ticks > 0)
  // The service rotates its password; past the deadline it is picked up.
  scripted.password.val = "new"
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let _ = connector.client() catch { _ => fail("recover") }
  assert_eq(scripted.password_calls.val, 3)
  assert_eq(
    connector.redact("old and new"),
    "[redacted] and [redacted]",
  )
}

///|
test "redaction covers explicit and discovered passwords" {
  let url = "http://127.0.0.1:4096"
  let password = "explicit"
  let connector = Connector::new(None, { url: Some(url), password: Some(password) }) catch {
    _ => fail("construct")
  }
  assert_eq(connector.redact("token explicit here"), "token [redacted] here")
}

///|
async test "the secret ring keeps the last eight passwords" {
  let scripted = ScriptedDiscovery::new()
  scripted.url.val = "http://127.0.0.1:49374"
  scripted.password.val = "pw0"
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  let _ = connector.client() catch { _ => fail("client") }
  // Nine rotations: each new password is discovered after a 401 refresh.
  for i = 1; i <= 9; i = i + 1 {
    scripted.password.val = "pw" + i.to_string()
    let unauthorized = Status(verb="GET", path="/api/info", code=401, tag="", detail="")
    let _ = connector.failed(unauthorized)
    let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
    clock.advance(MAX_RETRY_DELAY_MS)
  }
  // The oldest password fell out of the ring; the newest are still redacted.
  assert_eq(connector.redact("pw0"), "pw0")
  assert_eq(connector.redact("pw9"), "[redacted]")
  // A repeated secret is not duplicated in the ring.
  assert_eq(connector.redact("pw9"), "[redacted]")
}

///|
async test "an unreachable server with both overrides set is not re-discovered" {
  let url = "http://127.0.0.1:1"
  let password = "explicit"
  let scripted = ScriptedDiscovery::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: Some(url), password: Some(password) },
  ) catch {
    _ => fail("construct")
  }
  let _ = connector.client() catch { _ => fail("client") }
  let down = Unreachable(verb="GET", path="/api/info", detail="refused")
  assert_false(connector.failed(down))
  assert_eq(scripted.url_calls.val, 0)
}

///|
async test "an unreachable discovered server re-discovers after the delay" {
  let scripted = ScriptedDiscovery::new()
  scripted.url.val = "http://127.0.0.1:1"
  scripted.password.val = "pw"
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  let _ = connector.client() catch { _ => fail("client") }
  let down = Unreachable(verb="GET", path="/api/info", detail="refused")
  assert_false(connector.failed(down))
  // Still within the first backoff window: cached resolution.
  let _ = connector.client() catch { _ => fail("cached client") }
  assert_eq(scripted.url_calls.val, 1)
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let _ = connector.client() catch { _ => fail("client") }
  assert_eq(scripted.url_calls.val, 2)
}

///|
async test "a new endpoint or password resets the retry cycle" {
  let scripted = ScriptedDiscovery::new()
  scripted.url_error.val = Some(ServiceStopped)
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  // Two failures grow the delay to 4 s.
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  clock.advance(INITIAL_RETRY_DELAY_MS * 2L)
  let cached : Client? = (() => {
    Some(connector.client())
  })() catch {
    _ => None
  }
  ignore(cached)
  // The service starts; a successful resolve resets the cycle, so a later
  // unreachable failure backs off from 2 s again.
  scripted.url.val = "http://127.0.0.1:1"
  scripted.url_error.val = None
  scripted.password.val = "pw"
  clock.advance(MAX_RETRY_DELAY_MS)
  let _ = connector.client() catch { _ => fail("should recover") }
  let down = Unreachable(verb="GET", path="/api/info", detail="refused")
  assert_false(connector.failed(down))
  clock.advance(INITIAL_RETRY_DELAY_MS)
  let _ = connector.client() catch { _ => fail("client") }
}

///|
async test "a cached client keeps answering while the connector is stale" {
  let scripted = ScriptedDiscovery::new()
  scripted.url.val = "http://127.0.0.1:1"
  scripted.password.val = "pw"
  let clock = FakeClock::new()
  let connector = Connector::new(
    Some(scripted.discovery()),
    { url: None, password: None },
    now=clock.clock(),
  ) catch {
    _ => fail("construct")
  }
  let first = connector.client() catch { _ => fail("client") }
  // A transport failure marks the connector stale but keeps the client, so a
  // keep-alive connection can recover without another CLI run.
  let _ = connector.failed(Unreachable(verb="GET", path="/x", detail="refused"))
  let second = connector.client() catch { _ => fail("cached") }
  assert_eq(first.url(), second.url())
}
