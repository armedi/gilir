///|
/// Foreground server bootstrap: SQLite store, HTTP RPC/SSE, passive watcher
/// and hooks, all cancelled together on SIGINT/SIGTERM.
async fn serve_run(options : Options) -> Unit raise @protocol.AppError {
  let host = server_flag(options, "host").unwrap_or("127.0.0.1")
  let port = server_port(options).unwrap_or(44547)
  let db = match server_flag(options, "db") {
    Some(value) => value
    None => default_db()
  }
  // Hooks are configuration, not service state: a bad hooks file must fail
  // startup before the service creates a database or takes its lock.
  let hooks_configs = match @env.get_env_var("GILIR_HOOKS") {
    Some(path) if path.trim().length() > 0 =>
      @hooks.load_configs(path) catch {
        (error : @protocol.AppError) =>
          raise @protocol.Invalid("GILIR_HOOKS: \{error.message()}")
      }
    _ => []
  }
  ensure_parent_dir(db)
  // Resolve the OpenCode connection before the store and lock, as main does: a
  // bad explicit URL fails startup without creating a database file, and a
  // stopped service is reported immediately while the watcher keeps retrying in
  // the background.
  let overrides = opencode_overrides(@env.get_env_var)
  let startup = connect_opencode(overrides, @opencode.Discovery::cli())
  let connector = startup.connector
  match startup.warning {
    Some(line) => @stdio.stderr.write(line + "\n") catch { _ => () }
    None => ()
  }
  let lock = acquire_lock(db + ".lock")
  let store = {
    errdefer lock.close()
    @store.Store::open(db)
  }
  let app = @httpd.App::new(store)
  for config in hooks_configs {
    @hooks.initialize_cursor(store, config)
  }
  let service_url = service_url(host, port)
  // main mounts a disk bundle when GILIR_WEB_DIR is set (or when the binary has
  // no embedded bundle) and otherwise serves the embedded dashboard; a bundle
  // without an index.html means the API runs without a web UI.
  let (web, web_note) = @httpd.resolve_web(
    Some(@httpd.Web::embedded()),
    @env.get_env_var("GILIR_WEB_DIR"),
  ) catch {
    _ => (None, "no web UI")
  }
  // Bind before announcing: a port conflict must fail loudly instead of
  // printing "listening" and exiting 0 with no server.
  let bound = @httpd.bind(app, store, host, port, web~) catch {
    (error : @protocol.AppError) => {
      store.close()
      lock.close()
      raise error
    }
  }
  @stdio.stderr.write(
    "gilir: service listening on \{host}:\{port}, local URL \{service_url} (database \{db}, OpenCode \{opencode_endpoint(overrides)}, \{hooks_configs.length()} hooks, \{web_note})\n",
  ) catch { _ => () }
  // SIGINT and SIGTERM are a *requested* stop. The runtime turns them into a
  // cancellation of the async main, so the group is wrapped in
  // `handle_cancellation` and a cancellation maps to exit 0 instead of the
  // "killed by signal" status the runtime would otherwise report.
  let signals : ReadOnlyArray[@signal.Signal] = [
    @signal.SIGINT,
    @signal.SIGTERM,
  ]
  @signal.set_global_cancellation_signals(signals)
  let result : Int32? = @async.handle_cancellation(async fn() -> Int32 {
    @async.with_task_group(fn(group) {
      group.spawn_bg(async fn() { bound.serve(app, store) })
      group.spawn_bg(async fn() {
        // The watcher owns the published `occupied` count: it is the number the
        // scheduler actually compares with `max_concurrency`, and only its own
        // tick can tell whether the count is known.
        @watcher.run(store, connector, @watcher.TICK_INTERVAL_MS, fn(status) {
          app.set_runtime(status.occupied, status.error, status.revision)
        })
      })
      group.spawn_bg(async fn() {
        @hooks.run_to_stderr(store, hooks_configs, service_url)
      })
    })
    0
  }) catch {
    _ => {
      // A component failed before shutdown; report it as an error exit.
      store.close()
      lock.close()
      @env.exit(1)
    }
  }
  // Cleanup must run outside the cancelled context.
  @async.protect_from_cancel(fn() -> Unit {
    store.close()
    lock.close()
  }) catch {
    _ => ()
  }
  match result {
    // Cancelled by a requested signal: clean shutdown.
    None => @env.exit(0)
    Some(code) => @env.exit(code)
  }
}

///|
fn server_flag(
  options : Options,
  name : String,
) -> String? raise @protocol.AppError {
  match flag(options, name) {
    Some(value) if value.trim().length() > 0 => Some(value)
    _ =>
      if has_flag(options, name) {
        raise @protocol.Invalid("--\{name} requires a value")
      } else {
        None
      }
  }
}

///|
fn server_port(options : Options) -> Int32? raise @protocol.AppError {
  guard server_flag(options, "port") is Some(value) else { return None }
  let message = "--port must be an integer between 1 and 65535"
  let port = @string.parse_int(value) catch {
    _ => raise @protocol.Invalid(message)
  }
  if port < 1 || port > 65535 {
    raise @protocol.Invalid(message)
  }
  Some(port)
}

///|
async fn ensure_parent_dir(path : String) -> Unit raise @protocol.AppError {
  let mut slash = -1
  for i = 0; i < path.length(); i = i + 1 {
    if path.get_char(i).unwrap() == '/' {
      slash = i
    }
  }
  if slash > 0 {
    let dir = path[:slash].to_owned()
    @fs.mkdir(dir, permission=0o755, recursive=true, allow_exist=true) catch {
      _ => raise @protocol.Internal("cannot create database directory \{dir}")
    }
  }
}
