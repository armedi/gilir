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
fn alive(pid : Int32) -> Bool {
  @sys.signal_process(pid, 0)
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
  let dir = ensure_data_dir()
  let (path, log, lock_path) = service_paths()
  let lock = acquire_lock(lock_path)
  match read_service_record() {
    Some(record) =>
      if alive(record.pid) {
        lock.close()
        raise @protocol.Conflict(
          "service is already running (pid \{record.pid})",
        )
      }
    None => ()
  }
  let exe = match @env.args() {
    [first, ..] => first
    [] => raise @protocol.Internal("cannot determine executable path")
  }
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
    lock.close()
    raise @protocol.Internal("cannot start the service: \{detail}")
  }
  let pid_text = (stdout.text() catch { _ => "" }).trim().to_string()
  let pid = @string.parse_int(pid_text) catch {
    _ => raise @protocol.Internal("cannot determine the service pid")
  }
  let record : ServiceRecord = {
    pid: pid.to_int(),
    host,
    port,
    db,
    url: "http://" + host + ":" + port.to_string(),
    started_at: @store.Store::now(),
  }
  @fs.write_file(path, record_json(record).stringify()) catch {
    _ => raise @protocol.Internal("cannot write service.json")
  }
  // Give the server a moment to bind, then verify it is alive.
  @async.sleep(300)
  if !alive(record.pid) {
    lock.close()
    raise @protocol.Internal("service exited during startup; see \{log}")
  }
  lock.close()
}

///|
async fn stop_service() -> Unit raise @protocol.AppError {
  let (path, _, lock_path) = service_paths()
  let lock = acquire_lock(lock_path)
  match read_service_record() {
    None => ()
    Some(record) => {
      if alive(record.pid) {
        let _ = @sys.signal_process(record.pid, @sys.SIGTERM)
        let mut waited = 0
        while waited < 50 && alive(record.pid) {
          @async.sleep(100)
          waited = waited + 1
        }
        if alive(record.pid) {
          let _ = @sys.signal_process(record.pid, @sys.SIGKILL)
        }
      }
      @fs.remove(path, allow_missing=true) catch {
        _ => ()
      }
    }
  }
  lock.close()
}

///|
fn default_db() -> String raise @protocol.AppError {
  data_dir() + "/gilir.sqlite"
}

///|
fn configured_port() -> Int32 {
  match @env.get_env_var("GILIR_SERVICE_PORT") {
    Some(value) => @string.parse_int(value) catch { _ => 44547 }
    None => 44547
  }
}

///|
fn configured_db() -> String raise @protocol.AppError {
  @env.get_env_var("GILIR_SERVICE_DB").unwrap_or(default_db())
}

///|
async fn lifecycle_run(action : String) -> Unit raise @protocol.AppError {
  match action {
    "start" => start_service("127.0.0.1", configured_port(), configured_db())
    "stop" => stop_service()
    "restart" => {
      stop_service()
      start_service("127.0.0.1", configured_port(), configured_db())
    }
    "status" =>
      match read_service_record() {
        Some(record) =>
          if alive(record.pid) {
            println(
              @json.Json::object({
                "running": @json.Json::boolean(true),
                "pid": @json.Json::number(record.pid.to_double()),
                "url": @json.Json::string(record.url),
                "db": @json.Json::string(record.db),
              }).stringify(indent=2),
            )
          } else {
            println(
              @json.Json::object({ "running": @json.Json::boolean(false) }).stringify(),
            )
          }
        None =>
          println(
            @json.Json::object({ "running": @json.Json::boolean(false) }).stringify(),
          )
      }
    _ => raise @protocol.Invalid("unknown lifecycle action \{action}")
  }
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
