///|
/// End-to-end route, method and header matrix against a real HTTP server. This
/// is the port's version of main's `localhttp_test.go`: it asserts observable
/// status codes and headers, not internal shapes.

///|
/// A tiny HTTP client result used by the tests below.
priv struct HttpResult {
  status : Int32
  headers : Map[String, String]
  body : String
}

///|
fn header_of(result : HttpResult, name : String) -> String? {
  result.headers.get(name)
}

///|
fn header_eq(result : HttpResult, name : String, want : String) -> Unit raise {
  match result.headers.get(name) {
    Some(value) => assert_eq(value, want)
    None => fail("missing header \{name}")
  }
}

///|
async fn http_request(
  port : Int32,
  request_method : @http.RequestMethod,
  path : String,
  headers : Map[@http.CaseInsensitiveString, String],
  body : Bytes,
) -> HttpResult {
  let (response, response_body) = @http.request(
    "http://127.0.0.1:\{port}" + path,
    request_method,
    headers,
    body,
  )
  let text = response_body.text() catch { _ => "" }
  let flat : Map[String, String] = Map([])
  for key, value in response.headers {
    flat[key.0.to_lower()] = value
  }
  { status: response.code, headers: flat, body: text }
}

///|
fn json_headers() -> Map[@http.CaseInsensitiveString, String] {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  headers
}

///|
/// Open a store in a fresh directory, build the app and run a web bundle for
/// the duration of `f`. The server is started on an ephemeral loopback port.
async fn with_server(
  web : Web?,
  f : async (Int32) -> Unit,
) -> Unit {
  let dir = @fs.tmpdir(prefix="gilir-http-test-")
  defer @fs.rmdir(dir, recursive=true)
  let store = @store.Store::open(dir + "/store.sqlite")
  defer store.close()
  let app = App::new(store) catch { _ => fail("app") }
  let addr = @socket.Addr::parse("127.0.0.1:0") catch { _ => fail("addr") }
  let server = @http.Server::Server(addr, reuse_addr=true) catch {
    _ => fail("bind")
  }
  let port = server.addr.port()
  // Run the server as an explicit task so the body's failure propagates and the
  // server can be cancelled afterwards. A `return_immediately` in the body's
  // catch would mark the group successful and swallow an assertion failure.
  @async.with_task_group(async fn(group) {
    let serving = group.spawn(async fn() {
      server.run_forever((req, body, conn) => {
        handle(app, store, web, req, body, conn)
      }) catch {
        _ => ()
      }
    })
    f(port)
    serving.cancel()
  })
}

///|
fn index_files() -> Map[String, Bytes] {
  let files : Map[String, Bytes] = Map([])
  files["index.html"] = @utf8.encode("<!doctype html><title>gilir app</title>")
  files["app.js"] = @utf8.encode("console.log('gilir')")
  files["assets/style.css"] = @utf8.encode("body { color: black; }")
  files
}

///|
async test "RPC requires JSON and answers main's transport errors" {
  let web : Web = Web::from_files(index_files())
  with_server(Some(web), async fn(port) {
    // GET, PUT, OPTIONS and HEAD on the RPC path are 405 with Allow: POST.
    for request_method in [
      @http.RequestMethod::Get, @http.RequestMethod::Put,
      @http.RequestMethod::Options, @http.RequestMethod::Head,
    ] {
      let result = http_request(
        port, request_method, "/api/v1/rpc", json_headers(), b"{}",
      )
      assert_eq(result.status, 405)
      header_eq(result, "allow", "POST")
      assert_eq(header_of(result, "access-control-allow-origin"), None)
    }
    // A missing, plain-text or malformed content type is 415.
    let status_body = b"{\"command\":\"project.list\"}"
    for content_type in [None, Some("text/plain"), Some("application/jsonx")] {
      let headers : Map[@http.CaseInsensitiveString, String] = Map([])
      match content_type {
        Some(value) =>
          headers[@http.CaseInsensitiveString("content-type")] = value
        None => ()
      }
      let result = http_request(port, Post, "/api/v1/rpc", headers, status_body)
      assert_eq(result.status, 415)
      assert_true(result.body.contains("unsupported_media_type"))
    }
    // A valid request succeeds, and an unknown command is 400.
    let ok = http_request(port, Post, "/api/v1/rpc", json_headers(), status_body)
    assert_eq(ok.status, 200)
    assert_true(ok.body.contains("\"ok\":true"))
    let unknown = http_request(
      port,
      Post,
      "/api/v1/rpc",
      json_headers(),
      b"{\"command\":\"bogus.command\",\"args\":{}}",
    )
    assert_eq(unknown.status, 400)
    assert_true(unknown.body.contains("unknown command"))
    // A body over 1 MiB is 413.
    let huge = Bytes::make((1 << 20) + 1, b'a')
    let too_large = http_request(port, Post, "/api/v1/rpc", json_headers(), huge)
    assert_eq(too_large.status, 413)
    assert_true(too_large.body.contains("request_too_large"))
  })
}

///|
async test "origins are checked on the API and static paths" {
  let web : Web = Web::from_files(index_files())
  with_server(Some(web), async fn(port) {
    let with_origin = fn(origin : String) -> Map[@http.CaseInsensitiveString, String] {
      let headers = json_headers()
      headers[@http.CaseInsensitiveString("origin")] = origin
      headers
    }
    // Matching origin, any host: accepted (no host allowlist).
    let good = http_request(
      port,
      Post,
      "/api/v1/rpc",
      with_origin("http://127.0.0.1:\{port}"),
      b"{\"command\":\"project.list\"}",
    )
    assert_eq(good.status, 200)
    // Foreign origin: rejected on the API and on static.
    let bad_api = http_request(
      port,
      Post,
      "/api/v1/rpc",
      with_origin("http://evil.example"),
      b"{\"command\":\"project.list\"}",
    )
    assert_eq(bad_api.status, 403)
    let bad_static_headers : Map[@http.CaseInsensitiveString, String] = Map([])
    bad_static_headers[@http.CaseInsensitiveString("origin")] = "http://evil.example"
    let bad_static = http_request(port, Get, "/", bad_static_headers, b"")
    assert_eq(bad_static.status, 403)
    assert_true(bad_static.body.contains("forbidden"))
    header_eq(bad_static, "cross-origin-resource-policy", "same-origin")
  })
}

///|
async test "static serving follows main's page fallback and headers" {
  let web : Web = Web::from_files(index_files())
  with_server(Some(web), async fn(port) {
    let pages = [
      "/", "/tasks/GILIR-42", "/tasks/GILIR-42/", "/tasks/gilir-7",
      "/tasks/new", "/projects", "/projects/repos/new", "/TASKS/NEW",
      "/Tasks/GILIR-1",
    ]
    for page in pages {
      let result = http_request(port, Get, page, Map([]), b"")
      assert_eq(result.status, 200)
      assert_true(result.body.contains("gilir app"))
      assert_true(
        match header_of(result, "content-type") {
          Some(value) => value.has_prefix("text/html")
          None => false
        },
      )
      header_eq(result, "cross-origin-resource-policy", "same-origin")
      header_eq(result, "x-frame-options", "DENY")
    }
    let unknown = [
      "/tasks", "/tasks/not-a-task", "/tasks/GILIR-0", "/tasks/GILIR-042",
      "/tasks/42", "/tasks/GILIR-42/extra", "/tasks/missing.js",
      "/projects/missing", "/projects/repos", "/projects/repos/new/extra",
      "//", "//projects", "/assets/missing.js", "/api/other", "/random",
    ]
    for path in unknown {
      let result = http_request(port, Get, path, Map([]), b"")
      assert_eq(result.status, 404)
      assert_false(result.body.contains("gilir app"))
      assert_true(result.body.contains("not found"))
    }
    // A directory request never lists or answers.
    let directory = http_request(port, Get, "/assets/", Map([]), b"")
    assert_eq(directory.status, 404)
    // Non-GET/HEAD on static is 405 with Allow: GET, HEAD.
    let post = http_request(port, Post, "/", Map([]), b"")
    assert_eq(post.status, 405)
    header_eq(post, "allow", "GET, HEAD")
    // A real file wins over the page fallback: /projects is a page path, but a
    // real "projects" file in the bundle answers instead of index.html.
    let asset = http_request(port, Get, "/app.js", Map([]), b"")
    assert_eq(asset.status, 200)
    assert_true(asset.body.contains("gilir"))
    let cache_control = match header_of(asset, "cache-control") {
      Some(value) => value
      None => ""
    }
    assert_false(cache_control.contains("max-age"))
  })
}

///|
async test "HEAD carries no body and the right length" {
  let web : Web = Web::from_files(index_files())
  with_server(Some(web), async fn(port) {
    let head = http_request(port, Head, "/", Map([]), b"")
    assert_eq(head.status, 200)
    assert_eq(head.body, "")
    header_eq(head, "content-length", "39")
    let missing = http_request(port, Head, "/nope", Map([]), b"")
    assert_eq(missing.status, 404)
    assert_eq(missing.body, "")
  })
}

///|
async test "no web bundle answers the API and the unavailable text" {
  with_server(None, async fn(port) {
    let root = http_request(port, Get, "/", Map([]), b"")
    assert_eq(root.status, 404)
    assert_true(root.body.contains("web interface not available"))
    let page = http_request(port, Get, "/projects", Map([]), b"")
    assert_eq(page.status, 404)
    assert_true(page.body.contains("web interface not available"))
    let asset = http_request(port, Get, "/app.js", Map([]), b"")
    assert_eq(asset.status, 404)
    assert_true(asset.body.contains("not found"))
    assert_false(asset.body.contains("web interface"))
    // The API still works without a UI.
    let api = http_request(
      port,
      Post,
      "/api/v1/rpc",
      json_headers(),
      b"{\"command\":\"project.list\"}",
    )
    assert_eq(api.status, 200)
  })
}

///|
async test "range and conditional requests on a disk file" {
  let dir = @fs.tmpdir(prefix="gilir-range-test-")
  defer @fs.rmdir(dir, recursive=true)
  let data = "x".repeat(1 << 16)
  @fs.write_file(dir + "/index.html", data)
  let web = match Web::open_dir(dir) {
    Some(web) => web
    None => fail("open dir")
  }
  with_server(Some(web), async fn(port) {
    let range_headers = fn(value : String) -> Map[@http.CaseInsensitiveString, String] {
      let headers : Map[@http.CaseInsensitiveString, String] = Map([])
      headers[@http.CaseInsensitiveString("range")] = value
      headers
    }
    let partial = http_request(port, Get, "/", range_headers("bytes=0-3"), b"")
    assert_eq(partial.status, 206)
    assert_eq(partial.body, "xxxx")
    header_eq(partial, "content-range", "bytes 0-3/65536")
    let suffix = http_request(port, Get, "/", range_headers("bytes=-3"), b"")
    assert_eq(suffix.status, 206)
    let unsatisfiable = http_request(
      port, Get, "/", range_headers("bytes=70000-"), b"",
    )
    assert_eq(unsatisfiable.status, 416)
    header_eq(unsatisfiable, "content-range", "bytes */65536")
    let malformed = http_request(port, Get, "/", range_headers("bytes=5-2"), b"")
    assert_eq(malformed.status, 416)

    // Last-Modified and If-Modified-Since.
    let head = http_request(port, Head, "/", Map([]), b"")
    let modified = match header_of(head, "last-modified") {
      Some(value) => value
      None => fail("missing last-modified")
    }
    let conditional : Map[@http.CaseInsensitiveString, String] = Map([])
    conditional[@http.CaseInsensitiveString("if-modified-since")] = modified
    let not_modified = http_request(port, Get, "/", conditional, b"")
    assert_eq(not_modified.status, 304)
    assert_eq(not_modified.body, "")
    assert_eq(header_of(not_modified, "content-type"), None)
    assert_eq(header_of(not_modified, "content-length"), None)
  })
}

///|
async test "static response headers are present on every status" {
  let web : Web = Web::from_files(index_files())
  with_server(Some(web), async fn(port) {
    for path in ["/", "/missing"] {
      let result = http_request(port, Get, path, Map([]), b"")
      let csp = match header_of(result, "content-security-policy") {
      Some(value) => value
      None => ""
    }
      assert_true(csp.contains("object-src 'none'"))
      assert_false(csp.contains("unsafe-inline"))
      header_eq(result, "x-frame-options", "DENY")
      header_eq(result, "referrer-policy", "no-referrer")
      header_eq(result, "x-content-type-options", "nosniff")
      header_eq(result, "cross-origin-resource-policy", "same-origin")
    }
  })
}

///|
/// A static asset is served as raw bytes. Non-UTF-8 payloads (fonts, images,
/// a favicon) must survive instead of being run through a text decoder.
async test "binary static assets are served byte-for-byte" {
  let raw : Array[Byte] = [b'\xff', b'\xfe', b'\x00', b'\x80']
  let files : Map[String, Bytes] = Map([])
  files["index.html"] = @utf8.encode("<html></html>")
  files["font.woff2"] = Bytes::from_array(raw)
  let web = Web::from_files(files)
  with_server(Some(web), async fn(port) {
    let (response, body) = @http.get("http://127.0.0.1:\{port}/font.woff2") catch {
      _ => fail("get")
    }
    assert_eq(response.code, 200)
    let bytes = body.binary()
    assert_eq(bytes.length(), 4)
    assert_eq(bytes[0].to_int(), 255)
    assert_eq(bytes[1].to_int(), 254)
    assert_eq(bytes[3].to_int(), 128)
  })
}

///|
/// A regular file at a page path beats the entry point (main's
/// TestStaticPageFallbackPrefersRealFile).
async test "a real file at a page path wins over the entry point" {
  let files : Map[String, Bytes] = Map([])
  files["index.html"] = @utf8.encode("entry point")
  files["projects"] = @utf8.encode("real projects file")
  let web = Web::from_files(files)
  with_server(Some(web), async fn(port) {
    let result = http_request(port, Get, "/projects", Map([]), b"")
    assert_eq(result.status, 200)
    assert_eq(result.body, "real projects file")
  })
}

///|
/// A duplicated Origin header arrives comma-joined from the async server and is
/// rejected, as main rejects more than one Origin value.
async test "a duplicate Origin header is rejected" {
  let web : Web = Web::from_files(index_files())
  with_server(Some(web), async fn(port) {
    let headers : Map[@http.CaseInsensitiveString, String] = Map([])
    headers[@http.CaseInsensitiveString("origin")] =
      "http://127.0.0.1:\{port},http://127.0.0.1:\{port}"
    headers[@http.CaseInsensitiveString("content-type")] = "application/json"
    let result = http_request(
      port,
      Post,
      "/api/v1/rpc",
      headers,
      b"{\"command\":\"project.list\"}",
    )
    assert_eq(result.status, 403)
  })
}
