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
  ensure_parent_dir(db)
  let lock = acquire_lock(db + ".lock")
  let store = @store.Store::open(db) catch {
    error => {
      lock.close()
      raise error
    }
  }
  let app = @httpd.App::new(store)
  let discovery = @opencode.discover() catch { _ => { url: "", password: "", } }
  let client = @opencode.Client::new(discovery)
  let hooks_configs = match @env.get_env_var("GILIR_HOOKS") {
    Some(path) if path.trim().length() > 0 => {
      let configs = @hooks.load_configs(path)
      for config in configs {
        @hooks.initialize_cursor(store, config)
      }
      configs
    }
    _ => []
  }
  let service_url = service_url(host, port)
  let allowed_hosts = []
  for value in @env.get_env_var("GILIR_ALLOWED_HOSTS").unwrap_or("").split(",") {
    let authority = value.trim()
    if authority.length() > 0 {
      allowed_hosts.push(authority.to_owned())
    }
  }
  // Bind before announcing: a port conflict must fail loudly instead of
  // printing "listening" and exiting 0 with no server.
  let bound = @httpd.bind(app, store, host, port, allowed_hosts~) catch {
    (error : @protocol.AppError) => {
      store.close()
      lock.close()
      raise error
    }
  }
  println(
    "gilir: service listening on \{host}:\{port}, local URL \{service_url} (database \{db}, OpenCode \{client.url()}, \{hooks_configs.length()} hooks)",
  )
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
    @async.with_task_group(async fn(group) {
      group.spawn_bg(async fn() { bound.serve(app, store) })
      group.spawn_bg(async fn() {
        // The watcher owns the published `occupied` count: it is the number the
        // scheduler actually compares with `max_concurrency`, and only its own
        // tick can tell whether the count is known.
        @watcher.run(store, client, service_url, 500, fn(status) {
          app.set_runtime(status.occupied, status.error)
        })
      })
      group.spawn_bg(async fn() {
        @hooks.run(store, hooks_configs, service_url)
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
  @async.protect_from_cancel(async fn() -> Unit {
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
    let dir = path.substring(end=slash)
    @fs.mkdir(dir, permission=0o755, recursive=true, allow_exist=true) catch {
      _ => raise @protocol.Internal("cannot create database directory \{dir}")
    }
  }
}
