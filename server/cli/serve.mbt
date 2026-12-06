///|
/// Foreground server bootstrap: SQLite store, HTTP RPC/SSE, passive watcher
/// and hooks, all cancelled together on SIGINT/SIGTERM.
///
/// The flags arrive already validated by the command table, so this only
/// resolves defaults and binds. A clean signal shutdown returns normally; a
/// failed bind or component raises, and the caller turns that into exit 1.
async fn serve_run(
  host? : String? = None,
  port? : Int? = None,
  db? : String? = None,
) -> Unit raise @protocol.AppError {
  let host = host.unwrap_or("127.0.0.1")
  let port = match port {
    Some(value) => value
    None => 44547
  }
  let db = match db {
    Some(value) => value
    None => default_db()
  }
  ensure_parent_dir(db)
  let lock = acquire_lock(db + ".lock")
  let store = {
    errdefer lock.close()
    @store.Store::open(db)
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
  eprintln(
    "gilir: service listening on \{host}:\{port}, local URL \{service_url} (database \{db}, OpenCode \{client.url()}, \{hooks_configs.length()} hooks)",
  )
  // SIGINT and SIGTERM are a *requested* stop. The runtime turns them into a
  // cancellation of the async main, so the group is wrapped in
  // `handle_cancellation` and a cancellation is a normal return instead of an
  // error.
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
      raise @protocol.Internal("the service stopped unexpectedly")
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
    None => ()
    Some(_) => ()
  }
}

///|
async fn ensure_parent_dir(path : String) -> Unit raise @protocol.AppError {
  // The last `/` before the file name; its result slices `path`, so it must be
  // a code-unit offset, which `rev_find` reports.
  match path.rev_find("/") {
    Some(slash) if slash > 0 =>
      {
        let dir = path[:slash].to_owned()
        @fs.mkdir(dir, permission=0o755, recursive=true, allow_exist=true) catch {
          _ => raise @protocol.Internal("cannot create database directory \{dir}")
        }
      }
    _ => ()
  }
}
