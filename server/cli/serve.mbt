///|
/// The service process: SQLite store, HTTP RPC/SSE, passive watcher and
/// hooks. `gilir serve` runs it in the foreground; the managed worker runs the
/// same code detached, publishes `service.json` and serves a private stop
/// endpoint.

///|
/// The private argv marker `service start` re-execs this binary with. The
/// executable checks it before CLI parsing, so it never reaches the command
/// table, never appears in help and cannot collide with a command.
pub const SERVICE_WORKER_COMMAND : String = "__service-worker"

///|
/// How long a requested stop lets in-flight requests finish before the
/// listener and store close, as main's `shutdownTimeout`.
const SHUTDOWN_GRACE_MS : Int32 = 10_000

///|
/// The resources a serve run acquired, released in reverse order on every
/// exit path: a clean stop, a signal during startup, or a failure.
priv struct ServeResources {
  mut lock : @fs.File?
  mut store : @store.Store?
  mut published : (ServicePaths, String)?
  mut serving : Bool
  mut bound : @httpd.BoundServer?
}

///|
/// SIGINT and SIGTERM are a requested stop: the runtime turns them into a
/// cancellation of the whole program, which the serve path treats as a clean
/// exit. They are installed before any slow startup work, so a signal during
/// OpenCode discovery or store open still exits 0.
fn install_stop_signals() -> Unit {
  let signals : ReadOnlyArray[@signal.Signal] = [
    @signal.SIGINT,
    @signal.SIGTERM,
  ]
  @signal.set_global_cancellation_signals(signals)
}

///|
/// Run the foreground server. Nothing is printed on stdout; the startup and
/// shutdown lines go to stderr. A signal is a clean return; a failure raises
/// and becomes exit 1.
async fn serve_foreground(
  host : String?,
  port : Int?,
  db : String?,
) -> Unit raise @protocol.AppError {
  install_stop_signals()
  serve_until_stopped(managed=false, fn() raise @protocol.AppError {
    let listen = resolve_listen(host, port.map(fn(value) { value.to_string() })) catch {
      Failure(message) => raise @protocol.Invalid(message)
    }
    (listen, db.unwrap_or(""))
  })
}

///|
/// The detached managed worker, entered through `SERVICE_WORKER_COMMAND`.
/// Its bind address and database arrive through the launcher's private
/// environment, so no inherited client setting can retarget it. Returns the
/// process exit code.
pub async fn service_worker() -> Int {
  // The launcher cannot ask the runtime's spawn for a new session, so the
  // worker leaves the launcher's session itself, before anything else, and
  // a terminal's process-group signals no longer reach it.
  let _ = @sys.setsid()
  install_stop_signals()
  let outcome = try {
    serve_until_stopped(managed=true, fn() raise @protocol.AppError {
      let listen = match @env.get_env_var("GILIR_SERVICE_LISTEN") {
        Some(value) if value.length() > 0 =>
          try {
            let (host, port) = split_host_port(value)
            resolve_listen(Some(host), Some(port))
          } catch {
            Failure(message) =>
              raise @protocol.Invalid(
                "GILIR_SERVICE_LISTEN \{go_quote(value)}: \{message}",
              )
          }
        _ =>
          resolve_listen(None, None) catch {
            Failure(message) => raise @protocol.Invalid(message)
          }
      }
      (listen, "")
    })
    None
  } catch {
    error => Some(error)
  }
  match outcome {
    None => 0
    Some(error) => {
      eprintln("gilir: " + error_text(error))
      1
    }
  }
}

///|
/// Run one service until a signal, a control stop or a failure, and release
/// everything it acquired on every path. `prepare` resolves the bind address
/// and requested database inside the cancellable region, so a signal that
/// arrives while it runs is also a clean stop.
async fn serve_until_stopped(
  managed~ : Bool,
  prepare : () -> (Listen, String) raise @protocol.AppError,
) -> Unit raise @protocol.AppError {
  let resources : ServeResources = {
    lock: None,
    store: None,
    published: None,
    serving: false,
    bound: None,
  }
  let failure : @protocol.AppError? = try {
    let _ = @async.handle_cancellation(async fn() {
      try {
        let (listen, requested_db) = prepare()
        serve_body(resources, listen, requested_db, managed)
      } catch {
        // A requested stop can surface as a component's own error (a
        // cancelled discovery or file open reports a failure of its own);
        // it is still a requested stop.
        error => if !@async.is_being_cancelled() { raise error }
      }
    })
    None
  } catch {
    error => Some(as_app_error(error))
  }
  @async.protect_from_cancel(async fn() noraise {
    // Announce first, as main does, so the line is present even if draining a
    // slow client has to be cut short.
    if resources.serving {
      eprintln("gilir: service shutting down")
    }
    // Stop accepting and give requests that already arrived a bounded drain;
    // a client whose request was in flight still gets its response.
    if resources.bound is Some(bound) {
      bound.shutdown(SHUTDOWN_GRACE_MS) catch { _ => () }
    }
    if resources.published is Some((paths, instance)) {
      remove_record_if(paths, instance)
    }
    if resources.store is Some(store) {
      store.close()
    }
    if resources.lock is Some(lock) {
      lock.close()
    }
  }) catch {
    _ => ()
  }
  if failure is Some(error) {
    raise error
  }
}

///|
/// Resolve the active hook configurations: explicit `GILIR_HOOKS` always wins
/// (single JSON array file); otherwise managed `gilir service` loads drop-in
/// `*.json` hook objects from `<data dir>/hooks/`, while standalone `gilir serve`
/// stays isolated with no hooks.
async fn load_service_hooks(
  managed : Bool,
) -> Array[@hooks.HookConfig] raise @protocol.AppError {
  match @env.get_env_var("GILIR_HOOKS") {
    Some(path) if path.trim().length() > 0 =>
      @hooks.load_configs(path) catch {
        (error : @protocol.AppError) =>
          raise @protocol.Invalid("GILIR_HOOKS: \{error.message()}")
      }
    _ =>
      if managed {
        let paths = service_paths()
        @hooks.load_dir_configs(paths.hooks_dir)
      } else {
        []
      }
  }
}

///|
/// Startup in main's order: hooks validation, OpenCode connection, database
/// preparation and lock, store, hook cursors, web UI resolution, HTTP bind,
/// then (managed only) the private control listener and the published record,
/// and finally the announcement.
async fn serve_body(
  resources : ServeResources,
  listen : Listen,
  requested_db : String,
  managed : Bool,
) -> Unit raise @protocol.AppError {
  // Hooks are configuration, not service state: a bad hooks file must fail
  // startup before the service creates a database or takes its lock.
  let hook_configs = load_service_hooks(managed)
  // Resolve the OpenCode connection before the store and lock, as main does: a
  // bad explicit URL fails startup without creating a database file, and a
  // stopped service is reported immediately while the watcher keeps retrying in
  // the background.
  let overrides = opencode_overrides(@env.get_env_var)
  let startup = connect_opencode(overrides, @opencode.Discovery::cli())
  let connector = startup.connector
  match startup.warning {
    Some(line) => eprintln(line)
    None => ()
  }
  let db_path = prepare_database(requested_db)
  match lock_file(db_path + ".lock") {
    Acquired(file) => resources.lock = Some(file)
    Held =>
      raise @protocol.Conflict(
        "another gilir service is already running for \{db_path}",
      )
    Failed(cause) => raise @protocol.Internal("acquire service lock: \{cause}")
  }
  let store = @store.Store::open(db_path)
  resources.store = Some(store)
  for config in hook_configs {
    @hooks.initialize_cursor(store, config)
  }
  // main mounts a disk bundle when GILIR_WEB_DIR is set (or when the binary has
  // no embedded bundle) and otherwise serves the embedded dashboard; a bundle
  // without an index.html means the API runs without a web UI.
  let (web, web_note) = @httpd.resolve_web(
    Some(@httpd.Web::embedded()),
    @env.get_env_var("GILIR_WEB_DIR"),
  ) catch {
    _ => (None, "no web UI")
  }
  let instance = if managed {
    match @env.get_env_var("GILIR_SERVICE_INSTANCE") {
      Some(value) if value.length() > 0 => value
      _ =>
        random_hex(16) catch {
          Failure(message) =>
            raise @protocol.Internal("generate service identity: \{message}")
        }
    }
  } else {
    ""
  }
  let app = @httpd.App::new(store, instance~)
  let bound = @httpd.bind(app, store, listen.host, listen.port, web~)
  resources.bound = Some(bound)
  let bound_addr = bound.addr()
  // Hooks and the watcher are local clients and need a dialable URL even on
  // a wildcard bind or an ephemeral port.
  let url = dialable_url(
    listen.host,
    bound_ip(bound_addr.to_string()),
    bound_addr.port(),
  )
  let control = if managed {
    errdefer bound.server.close()
    Some(
      start_control(resources, listen, bound_addr.port(), url, db_path, instance),
    )
  } else {
    None
  }
  let reloader = @hooks.Reloader::new()
  @async.with_task_group(fn(group) {
    group.spawn_bg(async fn() { bound.serve(app, store) })
    if control is Some((server, token)) {
      group.spawn_bg(async fn() {
        server.run_forever((request, _body, conn) => {
          if handle_control(token, reloader, managed, request, conn) {
            group.return_immediately(())
          }
        }) catch {
          _ => ()
        }
      })
    }
    group.spawn_bg(async fn() {
      // The watcher owns the published `occupied` count: it is the number
      // the scheduler compares with `max_concurrency`, and only its own
      // tick can tell whether the count is known.
      @watcher.run(store, connector, @watcher.TICK_INTERVAL_MS, fn(status) {
        app.set_runtime(status.occupied, status.error, status.revision)
      })
    })
    group.spawn_bg(async fn() {
      @hooks.run_reloadable_to_stderr(store, hook_configs, url, reloader)
    })
    eprintln(
      "gilir: service listening on \{bound_addr}, local URL \{url} (database \{db_path}, OpenCode \{opencode_endpoint(overrides)}, \{web_note}, \{hook_configs.length()} hooks)",
    )
    resources.serving = true
  }) catch {
    error => {
      resources.serving = true
      raise @protocol.Internal("http server: \{error_text(error)}")
    }
  }
}

///|
/// Bind the private loopback control listener and publish the record that
/// names it. The control listener is separate from the public API, so a
/// public bind never exposes process shutdown.
async fn start_control(
  resources : ServeResources,
  listen : Listen,
  bound_port : Int,
  url : String,
  db_path : String,
  instance : String,
) -> (@http.Server, String) raise @protocol.AppError {
  let paths = service_paths()
  let loopback = @socket.Addr::parse("127.0.0.1:0") catch {
    _ => raise @protocol.Internal("listen for service control: invalid address")
  }
  let server = @http.Server::Server(loopback) catch {
    error =>
      raise @protocol.Internal(
        "listen for service control: \{error_text(error)}",
      )
  }
  let published = {
    errdefer server.close()
    let token = random_hex(32) catch {
      Failure(message) =>
        raise @protocol.Internal("generate service token: \{message}")
    }
    let record : ServiceRecord = {
      version: SERVICE_VERSION,
      instance,
      pid: current_pid(),
      requested_host: listen.host,
      requested_port: listen.port,
      host: listen.host,
      port: bound_port,
      url,
      control_port: server.addr.port(),
      token,
      db_path,
      log_path: paths.log,
      started_at: @store.Store::now(),
    }
    write_record(paths, record)
    token
  }
  resources.published = Some((paths, instance))
  (server, published)
}

///|
/// Serve one control request. `POST /v1/stop` stops the service and
/// `POST /v1/reload` reloads hooks in place; both require the record's bearer
/// token compared in constant time. Returns whether the caller should stop.
async fn handle_control(
  token : String,
  reloader : @hooks.Reloader,
  managed : Bool,
  request : @http.Request,
  conn : @http.ServerConnection,
) -> Bool noraise {
  // The request path arrives percent-encoded; Go routes on the decoded
  // `URL.Path`, so `/%73top` reaches the same handler as `/stop`.
  let path = percent_decode(match request.path.find("?") {
    Some(at) => request.path[:at].to_owned()
    None => request.path
  })
  let (status, reason, headers, body, stop) = if path != "/v1/stop" &&
    path != "/v1/reload" {
    (
      404,
      "Not Found",
      [
        ("content-type", "text/plain; charset=utf-8"),
        ("x-content-type-options", "nosniff"),
      ],
      "404 page not found\n",
      false,
    )
  } else if request.meth != @http.RequestMethod::Post {
    (405, "Method Not Allowed", [("allow", "POST")], "", false)
  } else {
    // Go compares the parsed header value, which has its surrounding optional
    // whitespace removed; an exact raw compare would reject a valid client
    // that pads the field.
    let presented = go_trim_space(
      request.headers
      .get(@http.CaseInsensitiveString("authorization"))
      .unwrap_or(""),
    )
    if !constant_time_equal(presented, "Bearer " + token) {
      (403, "Forbidden", [], "", false)
    } else if path == "/v1/stop" {
      (
        200,
        "OK",
        [("content-type", "application/json")],
        "{\"stopping\":true}\n",
        true,
      )
    } else {
      let reloaded : Result[Array[String], @protocol.AppError] = try {
        let configs = load_service_hooks(managed)
        let names = reloader.reload(configs)
        Ok(names)
      } catch {
        (error : @protocol.AppError) => Err(error)
      }
      match reloaded {
        Ok(names) => {
          eprintln("gilir: reloaded \{names.length()} hooks")
          let payload = @json.Json::object({
            "reloaded": @json.Json::boolean(true),
            "count": @json.Json::number(names.length().to_double()),
            "hooks": @json.Json::array(names.map(@json.Json::string)),
          })
          (
            200,
            "OK",
            [("content-type", "application/json")],
            payload.stringify() + "\n",
            false,
          )
        }
        Err(error) => {
          let code = match error {
            @protocol.AppError::Invalid(_) => (400, "Bad Request")
            _ => (500, "Internal Server Error")
          }
          let payload = @json.Json::object({
            "error": @json.Json::string(error.message()),
          })
          (
            code.0,
            code.1,
            [("content-type", "application/json")],
            payload.stringify() + "\n",
            false,
          )
        }
      }
    }
  }
  let extra : Map[@http.CaseInsensitiveString, String] = Map([])
  for header in headers {
    extra[@http.CaseInsensitiveString(header.0)] = header.1
  }
  try {
    conn.skip_request_body()
    conn.send_response(status, reason, extra_headers=extra)
    if body.length() > 0 {
      conn.write_string(body)
    }
    conn.end_response()
  } catch {
    _ => ()
  }
  stop
}

///|
/// Decode `%XX` escapes, leaving invalid sequences literal. The control
/// listener has one fixed route, so this only needs to accept the spellings a
/// conforming client could send for it.
fn percent_decode(text : String) -> String {
  if !text.contains_char('%') {
    return text
  }
  let bytes = @utf8.encode(text)
  let out = StringBuilder()
  let mut i = 0
  while i < bytes.length() {
    let byte = bytes[i].to_int()
    if byte == '%' && i + 2 < bytes.length() {
      let high = hex_value(bytes[i + 1].to_int())
      let low = hex_value(bytes[i + 2].to_int())
      if high >= 0 && low >= 0 {
        out.write_char((high * 16 + low).unsafe_to_char())
        i = i + 3
        continue
      }
    }
    out.write_char(bytes[i].to_int().unsafe_to_char())
    i = i + 1
  }
  out.to_string()
}

///|
fn hex_value(byte : Int) -> Int {
  if byte >= '0' && byte <= '9' {
    byte - '0'
  } else if byte >= 'a' && byte <= 'f' {
    byte - 'a' + 10
  } else if byte >= 'A' && byte <= 'F' {
    byte - 'A' + 10
  } else {
    -1
  }
}

///|
/// Any raised error as a protocol error, keeping its class and message.
fn as_app_error(error : Error) -> @protocol.AppError {
  match error {
    @protocol.NotFound(message) => @protocol.NotFound(message)
    @protocol.Invalid(message) => @protocol.Invalid(message)
    @protocol.Conflict(message) => @protocol.Conflict(message)
    @protocol.Internal(message) => @protocol.Internal(message)
    other => @protocol.Internal(error_text(other))
  }
}
