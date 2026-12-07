///|
/// Transport-level unit tests for the validation, header and static rules the
/// handler applies. The route/method/header matrix runs against a real server
/// in `http_server_wbtest.mbt`.

///|
test "IPv6 authorities match in any spelling" {
  inspect(normalize_authority("[0:0:0:0:0:0:0:1]:44547"), content="[::1]:44547")
  inspect(
    normalize_authority("[2001:DB8:0:0:0:0:0:1]"),
    content="[2001:db8::1]",
  )
  inspect(
    normalize_authority("[::ffff:127.0.0.1]:80"),
    content="[::ffff:7f00:1]:80",
  )
  inspect(normalize_authority("Gilir.LAN:80"), content="gilir.lan:80")
  inspect(normalize_authority("[not-an-ip]:80"), content="[not-an-ip]:80")
}

///|
test "forwarded HTTPS is trusted only from loopback" {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("host")] = "gilir.example.ts.net"
  headers[@http.CaseInsensitiveString("origin")] = "https://gilir.example.ts.net"
  headers[@http.CaseInsensitiveString("x-forwarded-proto")] = "https"
  let req : @http.Request = { meth: Post, path: "/api/v1/rpc", headers, }
  assert_true(valid_origin(req, @socket.Addr::parse("127.0.0.1:1234")))
  assert_true(valid_origin(req, @socket.Addr::parse("[::1]:1234")))
  assert_true(valid_origin(req, @socket.Addr::parse("[::ffff:127.0.0.1]:1234")))
  assert_false(valid_origin(req, @socket.Addr::parse("192.0.2.1:1234")))
  headers[@http.CaseInsensitiveString("x-forwarded-proto")] = "https,https"
  assert_false(valid_origin(req, @socket.Addr::parse("127.0.0.1:1234")))
}

///|
/// Any Host is accepted when the Origin matches it, and a request without an
/// Origin is accepted too: main has no host allowlist (R21).
test "origin check accepts any matching host" {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("host")] = "gilir.lan:44547"
  headers[@http.CaseInsensitiveString("origin")] = "http://gilir.lan:44547"
  let req : @http.Request = { meth: Get, path: "/", headers, }
  let peer = @socket.Addr::parse("192.0.2.10:1234")
  assert_true(valid_origin(req, peer))

  // A foreign Origin is rejected even from a LAN address.
  headers[@http.CaseInsensitiveString("origin")] = "http://evil.example"
  assert_false(valid_origin(req, peer))

  // No Origin at all is a same-origin navigation and is accepted.
  let bare : Map[@http.CaseInsensitiveString, String] = Map([])
  bare[@http.CaseInsensitiveString("host")] = "gilir.lan:44547"
  let bare_req : @http.Request = { meth: Get, path: "/", headers: bare, }
  assert_true(valid_origin(bare_req, peer))

  // Origin without Host cannot match.
  let no_host : Map[@http.CaseInsensitiveString, String] = Map([])
  no_host[@http.CaseInsensitiveString("origin")] = "http://gilir.lan:44547"
  let no_host_req : @http.Request = { meth: Get, path: "/", headers: no_host, }
  assert_false(valid_origin(no_host_req, peer))
}

///|
test "JSON content type matches main's media type gate" {
  assert_true(is_json_content_type(Some("application/json")))
  assert_true(is_json_content_type(Some("Application/JSON")))
  assert_true(is_json_content_type(Some("application/json; charset=utf-8")))
  assert_true(is_json_content_type(Some("application/json;")))
  assert_true(is_json_content_type(Some("application/json; charset=\"utf-8\"")))
  assert_false(is_json_content_type(None))
  assert_false(is_json_content_type(Some("")))
  assert_false(is_json_content_type(Some("text/plain")))
  assert_false(is_json_content_type(Some("application/jsonx")))
  assert_false(is_json_content_type(Some("application/json; charset")))
  assert_false(
    is_json_content_type(Some("application/json,application/json")),
  )
  // Go accepts a quoted parameter containing a semicolon, a repeated parameter
  // whose values agree, and a trailing `;`, but rejects `;;` and a conflicting
  // repeat.
  assert_true(is_json_content_type(Some("application/json; note=\"a;b\"")))
  assert_true(is_json_content_type(Some("application/json; a=1; a=1")))
  assert_false(is_json_content_type(Some("application/json;;charset=utf-8")))
  assert_false(is_json_content_type(Some("application/json; a=1; a=2")))
}

///|
test "static names reject directories and traversal" {
  assert_eq(static_name("/"), Some("index.html"))
  assert_eq(static_name(""), Some("index.html"))
  assert_eq(static_name("/app.js"), Some("app.js"))
  assert_eq(static_name("/assets/style.css"), Some("assets/style.css"))
  assert_eq(static_name("/assets/"), None)
  assert_eq(static_name("//"), None)
  assert_eq(static_name("/../outside.txt"), None)
  assert_eq(static_name("/nested/./x"), None)
  assert_eq(static_name("/..\\outside"), None)
  assert_eq(static_name("no-leading-slash"), None)
}

///|
test "page paths are the router's shapes only" {
  for page in [
    "/", "/tasks/GILIR-42", "/tasks/GILIR-42/", "/tasks/gilir-7",
    "/tasks/new", "/projects", "/projects/repos/new", "/TASKS/NEW",
    "/Tasks/GILIR-1", "/tasks/GILIR-9223372036854775807",
  ] {
    assert_true(is_page_path(page))
  }
  for not_page in [
    "/tasks", "/tasks/not-a-task", "/tasks/GILIR-0", "/tasks/GILIR-042",
    "/tasks/42", "/tasks/GILIR-42/extra", "/tasks/missing.js",
    "/tasks/GILIR-9223372036854775808", "/projects/missing",
    "/projects/repos", "/projects/repos/new/extra", "//", "//projects",
    "/assets/missing.js", "/api/other", "/random",
  ] {
    assert_false(is_page_path(not_page))
  }
}

///|
fn range_plan_text(range : String?) -> String {
  match plan_range(range, 100L) {
    Full => "full"
    Partial(start~, length~) => "partial:\{start}:\{length}"
    Unsatisfiable => "unsatisfiable"
  }
}

///|
test "single byte ranges follow the HTTP rules" {
  assert_eq(range_plan_text(None), "full")
  assert_eq(range_plan_text(Some("bytes=0-9")), "partial:0:10")
  assert_eq(range_plan_text(Some("bytes=90-")), "partial:90:10")
  assert_eq(range_plan_text(Some("bytes=-10")), "partial:90:10")
  assert_eq(range_plan_text(Some("bytes=0-999")), "partial:0:100")
  assert_eq(range_plan_text(Some("bytes=100-")), "unsatisfiable")
  assert_eq(range_plan_text(Some("bytes=5-2")), "unsatisfiable")
  assert_eq(range_plan_text(Some("items=0-1")), "unsatisfiable")
  assert_eq(range_plan_text(Some("bytes=0-9,20-29")), "full")
}

///|
test "HTTP dates round-trip in IMF-fixdate form" {
  inspect(format_http_date(784111777L), content="Sun, 06 Nov 1994 08:49:37 GMT")
  assert_eq(parse_http_date("Sun, 06 Nov 1994 08:49:37 GMT"), Some(784111777L))
  assert_true(parse_http_date("garbage") is None)
  assert_true(parse_http_date("Sunday, 06-Nov-94 08:49:37 GMT") is None)
  inspect(format_http_date(0L), content="Thu, 01 Jan 1970 00:00:00 GMT")
}

///|
test "conditional requests follow If-Modified-Since and If-Range" {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  let modified = 784111777L
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Proceed(_) => true
      _ => false
    },
  )
  headers[@http.CaseInsensitiveString("if-modified-since")] = format_http_date(
    modified,
  )
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      NotModified => true
      _ => false
    },
  )
  headers[@http.CaseInsensitiveString("if-modified-since")] = format_http_date(
    modified - 10L,
  )
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Proceed(_) => true
      _ => false
    },
  )
  // If-None-Match suppresses If-Modified-Since when it is not `*`.
  headers[@http.CaseInsensitiveString("if-modified-since")] = format_http_date(
    modified,
  )
  headers[@http.CaseInsensitiveString("if-none-match")] = "\"x\""
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Proceed(_) => true
      _ => false
    },
  )
  // If-Unmodified-Since in the past fails.
  headers.remove(@http.CaseInsensitiveString("if-none-match"))
  headers.remove(@http.CaseInsensitiveString("if-modified-since"))
  headers[@http.CaseInsensitiveString("if-unmodified-since")] =
    format_http_date(modified - 10L)
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Failed => true
      _ => false
    },
  )
  // If-Match with an unknown ETag fails.
  headers.remove(@http.CaseInsensitiveString("if-unmodified-since"))
  headers[@http.CaseInsensitiveString("if-match")] = "\"x\""
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Failed => true
      _ => false
    },
  )
}

///|
test "If-Range honors the range only when the date matches" {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  let modified = 784111777L
  headers[@http.CaseInsensitiveString("range")] = "bytes=0-9"
  // A matching date keeps the range.
  headers[@http.CaseInsensitiveString("if-range")] = format_http_date(modified)
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Proceed(range=Some(_)) => true
      _ => false
    },
  )
  // A stale date drops the range (full body).
  headers[@http.CaseInsensitiveString("if-range")] = format_http_date(
    modified - 10L,
  )
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Proceed(range=None) => true
      _ => false
    },
  )
  // An empty If-Range is not a validator; the range stays.
  headers[@http.CaseInsensitiveString("if-range")] = ""
  assert_true(
    match check_preconditions(Get, headers, Some(modified)) {
      Proceed(range=Some(_)) => true
      _ => false
    },
  )
}

///|
test "a 5xx error never exposes the internal message" {
  let json = error_json(@protocol.Internal("database password secret")).stringify()
  assert_false(json.contains("password"))
  assert_true(json.contains("\"code\":\"internal_error\""))
  assert_true(json.contains("internal server error"))
  let invalid = error_json(@protocol.Invalid("value is invalid")).stringify()
  assert_true(invalid.contains("value is invalid"))
}

///|
test "static headers match main" {
  let headers = static_headers()
  let csp = headers["content-security-policy"]
  for want in [
    "default-src 'self'", "script-src 'self'", "connect-src 'self'",
    "object-src 'none'", "frame-ancestors 'none'", "font-src 'self'",
    "form-action 'self'",
  ] {
    assert_true(csp.contains(want))
  }
  assert_false(csp.contains("unsafe-inline"))
  assert_eq(headers["cross-origin-resource-policy"], "same-origin")
  assert_eq(headers["x-frame-options"], "DENY")
}

///|
async test "remote bundles resolve from disk or fall back to the embedded one" {
  let embedded = Web::embedded()
  let (web, note) = resolve_web(Some(embedded), None)
  assert_eq(note, "embedded web UI")
  assert_true(web is Some(_))
  // A directory without an index.html is not a web interface.
  let dir = @fs.tmpdir(prefix="gilir-webdir-test-")
  defer @fs.rmdir(dir, recursive=true)
  let (missing, missing_note) = resolve_web(Some(embedded), Some(dir))
  assert_true(missing is None)
  assert_true(missing_note.contains("index.html not found"))
  // A directory with an index.html is served from disk.
  @fs.write_file(
    dir + "/index.html",
    "<!doctype html><title>disk</title>",
  )
  let (disk, disk_note) = resolve_web(Some(embedded), Some(dir))
  assert_true(disk is Some(_))
  assert_true(disk_note.contains("web UI from"))
}

///|
test "percent escapes decode and reject malformed input" {
  assert_eq(decode_path("/plain"), Some("/plain"))
  assert_eq(decode_path("/a%20b"), Some("/a b"))
  assert_eq(decode_path("/%zz"), None)
  assert_eq(decode_path("/%2"), None)
  assert_eq(decode_path("/%00"), None)
}

///|
test "percent escapes decode to UTF-8 bytes" {
  // A UTF-8 escaped path round-trips to the same string.
  assert_eq(decode_path("/a%20b"), Some("/a b"))
  assert_eq(decode_path("/caf%C3%A9"), Some("/café"))
}

///|
/// The error a command raised, or `None` when it returned a result.
async fn execute_error(
  app : App,
  command : @protocol.Command,
) -> @protocol.AppError? {
  let _ = app.execute("alice", command) catch {
    error => return Some(error)
  }
  None
}

///|
/// The command layer rejects a blank project name and repository path with its
/// own short wording before the store's longer messages are reached.
async test "project and repo commands reject blank names and paths" {
  let store = @store.Store::open(":memory:")
  defer store.close()
  let app = App::new(store)
  let blank_name = execute_error(app, @protocol.ProjectCreate(name="   "))
  assert_true(blank_name is Some(@protocol.Invalid("name is required")))
  let blank_rename = execute_error(
    app,
    @protocol.ProjectRename(id=1L, name="  "),
  )
  assert_true(blank_rename is Some(@protocol.Invalid("name is required")))
  let blank_path = execute_error(
    app,
    @protocol.RepoAdd(path="  ", project_id=None),
  )
  assert_true(blank_path is Some(@protocol.Invalid("path is required")))
  // A real project name reaches the store unchanged.
  let created = app.execute("alice", @protocol.ProjectCreate(name="Core"))
  assert_true(created is @protocol.Project(_))
}

///|
/// Before the watcher's first tick the service status must not claim a known,
/// healthy count: it reports "not yet polled", exactly as main does, so the
/// dashboard shows the unknown state rather than a false zero.
async test "service status reports not yet polled before the first tick" {
  let store = @store.Store::open(":memory:")
  defer store.close()
  let app = App::new(store)
  match app.execute("user", @protocol.ServiceStatus) {
    @protocol.Status(status) => {
      assert_eq(status.occupied, None)
      assert_eq(status.watcher_error, "not yet polled")
    }
    _ => fail("ServiceStatus returned the wrong result")
  }
  // A tick that knows the count publishes it with no error.
  app.set_runtime(Some(1), "", 1L)
  match app.execute("user", @protocol.ServiceStatus) {
    @protocol.Status(status) => {
      assert_eq(status.occupied, Some(1))
      assert_eq(status.watcher_error, "")
    }
    _ => fail("ServiceStatus returned the wrong result")
  }
}

///|
async test "an IPv4 wildcard binds a dual-stack listener like Go" {
  let store_dir = @fs.tmpdir(prefix="gilir-wildcard-test-")
  defer @fs.rmdir(store_dir, recursive=true)
  let store = @store.Store::open(store_dir + "/store.sqlite")
  defer store.close()
  let app = App::new(store)
  let listener = bind(app, store, "0.0.0.0", 0)
  defer listener.server.close()
  let addr = listener.addr().to_string()
  let dual = try {
    ipv6_available()
  } catch {
    _ => false
  }
  if dual {
    // Go's `net.Listen("tcp", "0.0.0.0:p")` reports and serves `[::]:p`.
    assert_true(addr.has_prefix("[::]:"))
  } else {
    assert_true(addr.has_prefix("0.0.0.0:"))
  }
  assert_true(listener.addr().port() > 0)
}


///|
/// The static policy allows the vendored fonts and a WOFF2 body gets the right
/// content type, so the browser fetches and applies them.
test "static responses allow same-origin fonts" {
  let headers = static_headers()
  match headers.get("content-security-policy") {
    Some(policy) => assert_true(policy.contains("font-src 'self'"))
    None => fail("static responses must carry a CSP")
  }
  assert_eq(
    content_type_for("/assets/instrument-sans-latin-wght-normal.woff2"),
    "font/woff2",
  )
}

///|
/// The embedded bundle carries every vendored font at the URL the stylesheet
/// asks for, so a release build serves them from memory like the CSS and JS.
async test "the embedded bundle resolves the vendored fonts" {
  let web = Web::embedded()
  for path in @embedded.font_paths() {
    let resolved = web.resolve_static(path)
    let (name, file) = match resolved {
      Some(pair) => pair
      None => fail("embedded bundle is missing " + path)
    }
    assert_eq(name, static_name(path).unwrap())
    assert_true(file.size > 0L)
  }
  // A missing asset still 404s rather than falling back to the page.
  let missing = web.resolve_static("/assets/nope.woff2")
  assert_true(missing is None)
}
