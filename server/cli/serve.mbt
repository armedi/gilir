///|
/// Foreground server bootstrap: SQLite store, HTTP RPC/SSE, passive watcher
/// and hooks, all cancelled together on SIGINT/SIGTERM.
async fn serve_run(options : Options) -> Unit raise @protocol.AppError {
  let host = flag(options, "host").unwrap_or("127.0.0.1")
  let port = match flag(options, "port") {
    Some(value) => {
      let parsed = @string.parse_int(value) catch {
        _ => raise @protocol.Invalid("--port must be a number")
      }
      parsed
    }
    None => 44547
  }
  let db = match flag(options, "db") {
    Some(value) => value
    None => {
      let dir = ensure_data_dir()
      dir + "/gilir.sqlite"
    }
  }
  ensure_parent_dir(db)
  let lock = acquire_lock(db + ".lock")
  let store = @store.Store::open(db)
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
  let service_url = "http://" + host + ":" + port.to_string()
  // Bind before announcing: a port conflict must fail loudly instead of
  // printing "listening" and exiting 0 with no server.
  let bound = @httpd.bind(app, store, host, port) catch {
    (error : @protocol.AppError) => {
      store.close()
      lock.close()
      raise error
    }
  }
  println(
    "gilir: service listening on \{host}:\{port}, local URL \{service_url} (database \{db}, OpenCode \{client.url()}, \{hooks_configs.length()} hooks)",
  )
  let signals : ReadOnlyArray[@signal.Signal] = [
    @signal.SIGINT,
    @signal.SIGTERM,
  ]
  @signal.set_global_cancellation_signals(signals)
  @async.with_task_group(fn(group) {
    group.spawn_bg(fn() { bound.serve(app, store) })
    group.spawn_bg(fn() { @watcher.run(store, client, 500) })
    group.spawn_bg(fn() { @hooks.run(store, hooks_configs, service_url) })
    group.spawn_bg(fn() {
      while true {
        @async.sleep(1000)
        let _ = app.refresh_runtime() catch { _ => () }
      }
    })
  }) catch {
    _ => ()
  }
  store.close()
  lock.close()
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
