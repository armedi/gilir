///|
/// Managed service lifecycle: a per-user singleton under the data directory.
/// The service is started detached, writes service.json/service.log, and is
/// controlled through the same typed RPC as any other client.
pub struct ServiceRecord {
  pid : Int32
  host : String
  port : Int32
  db : String
  url : String
  started_at : Int64
}

///|
fn service_paths() -> (String, String, String) raise @protocol.AppError {
  let dir = data_dir()
  (dir + "/service.json", dir + "/service.log", dir + "/service.lock")
}

///|
pub async fn read_service_record() -> ServiceRecord? raise @protocol.AppError {
  let (path, _, _) = service_paths()
  let text = @fs.read_file(path).text() catch { _ => return None }
  let value = @json.parse(text) catch { _ => return None }
  match value {
    @json.Json::Object(fields) => {
      let pid = match fields.get("pid") {
        Some(@json.Json::Number(n, ..)) => n.to_int()
        _ => 0
      }
      if pid <= 0 {
        return None
      }
      Some({
        pid,
        host: match fields.get("host") {
          Some(@json.Json::String(s)) => s
          _ => "127.0.0.1"
        },
        port: match fields.get("port") {
          Some(@json.Json::Number(n, ..)) => n.to_int()
          _ => 44547
        },
        db: match fields.get("db") {
          Some(@json.Json::String(s)) => s
          _ => ""
        },
        url: match fields.get("url") {
          Some(@json.Json::String(s)) => s
          _ => "http://127.0.0.1:44547"
        },
        started_at: match fields.get("started_at") {
          Some(@json.Json::Number(n, ..)) => n.to_int64()
          _ => 0L
        },
      })
    }
    _ => None
  }
}

///|
fn record_json(record : ServiceRecord) -> @json.Json {
  @json.Json::object({
    "pid": @json.Json::number(record.pid.to_double()),
    "host": @json.Json::string(record.host),
    "port": @json.Json::number(record.port.to_double()),
    "db": @json.Json::string(record.db),
    "url": @json.Json::string(record.url),
    "started_at": @json.Json::number(record.started_at.to_double()),
  })
}

///|
/// The absolute path of the running gilir binary. `argv[0]` is often a bare
/// name, which would not be resolvable from the detached child's directory.
async fn current_executable_path() -> String raise @protocol.AppError {
  match @env.args() {
    [first, ..] => {
      let path = first.to_string()
      let resolved : String = if path.has_prefix("/") {
        path
      } else if path.contains_char('/') {
        match @env.current_dir() {
          Some(dir) => dir + "/" + path
          None => path
        }
      } else {
        match @env.get_env_var("PATH") {
          Some(value) => {
            for dir in value.split(":") {
              let candidate = dir.to_owned() + "/" + path
              let found = file_exists(candidate) catch { _ => false }
              if found {
                return candidate
              }
            }
            raise @protocol.Internal("cannot resolve \{path} on PATH")
          }
          None => raise @protocol.Internal("cannot determine executable path")
        }
      }
      resolved
    }
    [] => raise @protocol.Internal("cannot determine executable path")
  }
}

///|
async fn file_exists(path : String) -> Bool {
  let file = @fs.open(
    path,
    mode=@fs.Mode::ReadOnly,
    create_mode=@fs.CreateMode::OpenExisting,
  ) catch {
    _ => return false
  }
  file.close()
  true
}

///|
fn alive(pid : Int32) -> Bool {
  @sys.signal_process(pid, 0)
}

///|
/// True only when `pid` is still the gilir service this record describes. A
/// bare liveness check could signal an unrelated process that reused the pid.
async fn is_service(record : ServiceRecord) -> Bool noraise {
  if !alive(record.pid) {
    return false
  }
  // A pid is reusable, so matching a bare command substring is not enough.
  // Require the process to be the gilir executable that is running now, with
  // this service's port and database, so a recycled pid is not signalled.
  let result = @process.collect_output("ps", [
    "-o",
    "command=",
    "-p",
    record.pid.to_string(),
  ]) catch {
    _ => return false
  }
  let (code, stdout, _) = result
  if code != 0 {
    return false
  }
  let command = stdout.text() catch { _ => "" }
  let exe = current_executable_path() catch { _ => "" }
  (exe.length() == 0 || command.contains(exe)) &&
  command.contains(" serve ") &&
  command.contains("--port " + record.port.to_string()) &&
  command.contains(record.db)
}

///|
fn shell_quote(value : String) -> String {
  "'" + value.replace_all(old="'", new="'\\''") + "'"
}

///|
async fn start_service(
  host : String,
  port : Int32,
  db : String,
) -> Unit raise @protocol.AppError {
  let (path, log, _) = service_paths()
  let exe = current_executable_path()
  let command = "nohup " +
    shell_quote(exe) +
    " serve --host " +
    shell_quote(host) +
    " --port " +
    port.to_string() +
    " --db " +
    shell_quote(db) +
    " >> " +
    shell_quote(log) +
    " 2>&1 & echo $!"
  let (code, stdout, stderr) = @process.collect_output("sh", ["-c", command]) catch {
    _ => raise @protocol.Internal("cannot spawn the service")
  }
  if code != 0 {
    let detail = stderr.text() catch { _ => "" }
    raise @protocol.Internal("cannot start the service: \{detail}")
  }
  let pid_text = (stdout.text() catch { _ => "" }).trim().to_owned()
  let pid = @string.parse_int(pid_text) catch {
    _ => raise @protocol.Internal("cannot determine the service pid")
  }
  let record : ServiceRecord = {
    pid: pid.to_int(),
    host,
    port,
    db,
    url: service_url(host, port),
    started_at: @store.Store::now(),
  }
  @fs.write_file(path, record_json(record).stringify()) catch {
    _ => raise @protocol.Internal("cannot write service.json")
  }
  // Give the server a moment to bind, then verify it is alive. Startup may
  // first spend up to the discovery budget (10s) before it binds, so the
  // readiness window has to cover that or a slow `opencode` CLI would look like
  // a failed start.
  @async.sleep(300)
  if !is_service(record) {
    raise @protocol.Internal("service exited during startup; see \{log}")
  }
  // Wait until the RPC surface answers, so `service start` followed by
  // `service status` cannot race the listener coming up.
  let mut ready = false
  let mut tries = 0
  while !ready && tries < 500 {
    let probe = try {
      let (response, _) = @http.get(record.url + "/api/v1/health")
      response.code == 200
    } catch {
      _ => false
    }
    ready = probe
    if !ready {
      @async.sleep(50)
    }
    tries = tries + 1
  }
  if !ready {
    raise @protocol.Internal("service did not become ready; see \{log}")
  }
}

///|
async fn stop_service(
  running : ServiceRecord?,
) -> Unit raise @protocol.AppError {
  let (path, _, _) = service_paths()
  if running is Some(record) {
    let _ = @sys.signal_process(record.pid, @sys.SIGTERM)
    let mut waited = 0
    while waited < 50 && alive(record.pid) {
      @async.sleep(100)
      waited = waited + 1
    }
    if is_service(record) {
      let _ = @sys.signal_process(record.pid, @sys.SIGKILL)
    }
  }
  @fs.remove(path, allow_missing=true) catch {
    _ => ()
  }
}

///|
fn configured_port() -> Int32 {
  match @env.get_env_var("GILIR_SERVICE_PORT") {
    Some(value) => @string.parse_int(value) catch { _ => 44547 }
    None => 44547
  }
}

///|
async fn lifecycle_run(
  options : Options,
  action : String,
) -> Unit raise @protocol.AppError {
  let _ = ensure_data_dir()
  let (_, _, lock_path) = service_paths()
  let lock = acquire_lock(lock_path)
  defer lock.close()
  let running = match read_service_record() {
    Some(record) => if is_service(record) { Some(record) } else { None }
    None => None
  }
  if action == "stop" {
    if has_flag(options, "host") ||
      has_flag(options, "port") ||
      has_flag(options, "db") {
      raise @protocol.Invalid(
        "--host, --port, and --db apply to service start and restart",
      )
    }
    stop_service(running)
    return
  }
  if action == "start" && running is Some(record) {
    raise @protocol.Conflict("service is already running (pid \{record.pid})")
  }
  let host = server_flag(options, "host").unwrap_or(
    running.map(fn(record) { record.host }).unwrap_or("127.0.0.1"),
  )
  let port = server_port(options).unwrap_or(
    running.map(fn(record) { record.port }).unwrap_or(configured_port()),
  )
  let db = match
    (server_flag(options, "db"), running, @env.get_env_var("GILIR_SERVICE_DB")) {
    (Some(path), _, _) => path
    (None, Some(record), _) => record.db
    (None, None, Some(path)) if path.length() > 0 => path
    _ => default_db()
  }
  let db = if db.has_prefix("/") {
    db
  } else {
    match @env.current_dir() {
      Some(dir) => dir + "/" + db
      None => raise @protocol.Internal("cannot resolve database path \{db}")
    }
  }
  let _ = @httpd.listen_address(host, port)
  if action == "restart" {
    stop_service(running)
  }
  start_service(host, port, db)
}

///|
fn print_skill(json : Bool) -> Unit {
  let text = @skill_text.skill_markdown()
  if json {
    println(
      @json.Json::object({ "skill": @json.Json::string(text) }).stringify(),
    )
  } else {
    println(text)
  }
}
