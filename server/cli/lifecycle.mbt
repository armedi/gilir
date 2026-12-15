///|
/// The managed service lifecycle: a per-user singleton under
/// `<dataDir>/gilir`. `service start` launches a detached worker and waits
/// for it to publish `service.json` and answer `service.status` as the
/// instance it was launched as; `service stop` asks that instance to stop
/// over its private control endpoint and waits for the database lock to be
/// released.
///
/// Identity is the recorded instance and control token, never a pid or a
/// process listing: a recycled pid or an unrelated server on a reused port
/// must never be stopped or reconfigured.

///|
/// How long `service start` waits for the worker; printed as Go's
/// `time.Duration` spells it.
const START_TIMEOUT_MS : Int64 = 60000L

///|
const START_TIMEOUT_TEXT : String = "1m0s"

///|
const STOP_TIMEOUT_MS : Int64 = 30000L

///|
const STOP_TIMEOUT_TEXT : String = "30s"

///|
const POLL_INTERVAL_MS : Int = 100

///|
/// Bound on one probe or control request.
const REQUEST_TIMEOUT_MS : Int = 5000

///|
/// The requested bind for `start`/`restart`: the flags over the defaults,
/// where `GILIR_SERVICE_PORT` is the port-only default port.
fn requested_listen(
  host : String?,
  port : Int?,
  carried : Listen?,
) -> Listen raise @protocol.AppError {
  let host = match (host, carried) {
    (Some(value), _) => Some(value)
    (None, Some(listen)) => Some(listen.host)
    (None, None) => None
  }
  let port = match (port, carried) {
    (Some(value), _) => Some(value.to_string())
    (None, Some(listen)) => Some(listen.port.to_string())
    (None, None) => @env.get_env_var("GILIR_SERVICE_PORT")
  }
  resolve_listen(host, port) catch {
    Failure(message) => raise @protocol.Invalid(message)
  }
}

///|
/// The database a `start` launches: `--db`, then the port-only
/// `GILIR_SERVICE_DB`, then `GILIR_DB` or the default.
async fn requested_database(db : String?) -> String raise @protocol.AppError {
  match db {
    Some(value) => prepare_database(value)
    None =>
      match @env.get_env_var("GILIR_SERVICE_DB") {
        Some(value) if value.length() > 0 => prepare_database(value)
        _ => prepare_database("")
      }
  }
}

///|
async fn start_service(
  host : String?,
  port : Int?,
  db : String?,
) -> @json.Json raise @protocol.AppError {
  let requested = requested_listen(host, port, None)
  let paths = service_paths()
  let db_path = requested_database(db)
  paths.prepare()
  let lock = lock_operations(paths)
  defer lock.close()
  start_locked(paths, db_path, requested)
}

///|
async fn start_locked(
  paths : ServicePaths,
  db_path : String,
  requested : Listen,
) -> @json.Json raise @protocol.AppError {
  match read_record(paths) {
    Some(record) => {
      let live = try_probe(record.url)
      match live {
        Some(live) if live.instance == record.instance => {
          if record_matches(record, requested, db_path) {
            return running_status(record, live)
          }
          raise @protocol.Conflict(
            "gilir service is already running at \{record.url} for \{record.db_path}; run \"gilir service stop\" first",
          )
        }
        _ => ()
      }
      if database_lock_held(record.db_path) {
        raise @protocol.Conflict(
          "\{record.db_path} is in use by another gilir process (not the managed service at \{record.url}); stop it or run \"gilir service stop\" to clear the stale record \{paths.state}",
        )
      }
      remove_record(paths)
    }
    None => {
      if database_lock_held(db_path) {
        raise @protocol.Conflict(
          "\{db_path} is in use by another gilir process (not the managed service recorded in \{paths.state}); stop it first",
        )
      }
      remove_record(paths)
    }
  }
  // A foreground `gilir serve` may own the database without publishing
  // managed state. Refuse before spawning a worker that would only fail the
  // same way.
  if database_lock_held(db_path) {
    raise @protocol.Conflict(
      "another gilir process is already using \{db_path}; stop it or choose a different --db",
    )
  }
  launch_worker(paths, db_path, requested)
}

///|
/// Spawn the detached worker and wait for it to become ready as the instance
/// it was launched as.
async fn launch_worker(
  paths : ServicePaths,
  db_path : String,
  requested : Listen,
) -> @json.Json raise @protocol.AppError {
  // The worker's stdout and stderr are the log, opened for append, so the
  // log fills as the worker writes and a startup error can quote what it
  // wrote since `offset`.
  let log = @process.redirect_to_file(
    paths.log,
    append=true,
    create_mode=@fs.CreateMode::OpenOrCreate,
    permission=0o600,
  ) catch {
    error =>
      raise @protocol.Internal(
        "open service log: \{os_cause("open", paths.log, error)}",
      )
  }
  let offset = @fs.file_size(paths.log) catch {
    error => {
      log.close()
      raise @protocol.Internal(
        "read service log: \{os_cause("stat", paths.log, error)}",
      )
    }
  }
  let exe = current_executable_path() catch {
    error => {
      log.close()
      raise @protocol.Internal("locate gilir executable: \{error_text(error)}")
    }
  }
  let instance = random_hex(16) catch {
    Failure(message) => {
      log.close()
      raise @protocol.Internal("generate service identity: \{message}")
    }
  }
  let stdin = @process.redirect_from_file("/dev/null") catch {
    error => {
      log.close()
      raise @protocol.Internal("start gilir service: \{error_text(error)}")
    }
  }
  let pid = @process.spawn_orphan(
    exe,
    [SERVICE_WORKER_COMMAND],
    extra_env=worker_env(
      @env.get_env_vars(),
      instance,
      requested.address(),
      db_path,
    ),
    inherit_env=false,
    stdin~,
    stdout=log,
    stderr=log,
  ) catch {
    error => {
      log.close()
      raise @protocol.Internal("start gilir service: \{error_text(error)}")
    }
  }
  let child = ChildProcess::of(pid)
  wait_until_ready(paths, child, instance, offset)
}

///|
/// A pid plus the OS start time captured at spawn. Signalling compares the
/// start time first, so a pid that was reaped and reused by another process is
/// never signalled; the identity check is what makes the kill safe even when
/// the child has already exited.
priv struct ChildProcess {
  pid : Int32
  start_time : Int64?
}

///|
/// Capture the child's identity right after spawn, while it is certainly alive
/// (an unreaped zombie still reports its original start time).
fn ChildProcess::of(pid : Int32) -> ChildProcess {
  { pid, start_time: @sys.start_time(pid) }
}

///|
/// Whether this pid is still the process that was spawned: the same start
/// time, or an unreadable one on a platform without /proc, in which case the
/// caller falls back to the unreaped-zombie guarantee.
fn ChildProcess::is_original(self : ChildProcess) -> Bool {
  match self.start_time {
    None => true
    Some(expected) =>
      match @sys.start_time(self.pid) {
        Some(actual) => actual == expected
        None => false
      }
  }
}

///|
/// Kill the spawned child, but only while it is still that child.
fn ChildProcess::kill(self : ChildProcess) -> Unit {
  if self.is_original() {
    let _ = @sys.signal_process(self.pid, @sys.SIGKILL)
  }
}

///|
/// Poll every 100 ms for a record naming `instance` whose URL answers as
/// `instance`. A stale record may name a port another service now answers on,
/// so the live identity is required, not just a reachable URL.
async fn wait_until_ready(
  paths : ServicePaths,
  child : ChildProcess,
  instance : String,
  offset : Int64,
) -> @json.Json raise @protocol.AppError {
  let exit_code : Ref[Int?] = { val: None }
  let ready : @json.Json? = try {
    // A signal during the wait cancels the launch. The worker we spawned must
    // not be left running to bind later, so its own deadline is not the only
    // path that kills it.
    @async.handle_cancellation(async fn() {
      @async.with_task_group(async fn(group) {
        group.spawn_bg(no_wait=true, async fn() {
          let code = @process.wait_pid(child.pid) catch { _ => return }
          exit_code.val = Some(code)
        })
        let deadline = @sys.monotonic_ms() + START_TIMEOUT_MS
        while true {
          @async.sleep(POLL_INTERVAL_MS)
          let exited = exit_code.val
          if read_record(paths) is Some(record) && record.instance == instance {
            let live = try_probe(record.url)
            // The launched worker's own identity is required on every success
            // path: a stale record may name a port another database's service
            // now answers on, so a mere successful probe is not enough.
            match live {
              Some(live) if live.instance == instance =>
                return running_status(record, live)
              _ => ()
            }
          }
          if exited is Some(code) {
            let detail = if code == 0 {
              "gilir service exited before becoming ready"
            } else {
              "gilir service failed to start: \{exit_description(code)}"
            }
            raise @protocol.Internal(
              "\{detail} (see \{paths.log})\{log_tail(paths.log, offset)}",
            )
          }
          if @sys.monotonic_ms() >= deadline {
            child.kill()
            raise @protocol.Internal(
              "gilir service did not become ready within \{START_TIMEOUT_TEXT} (see \{paths.log})\{log_tail(paths.log, offset)}",
            )
          }
        }
        @json.Json::null()
      })
    })
  } catch {
    error => raise as_app_error(error)
  }
  match ready {
    Some(value) => value
    None => {
      // A requested stop arrived while waiting: kill the worker we launched so
      // it cannot bind later, then report the cancelled launch the way main
      // does (`context canceled`, exit 1). Raising is synchronous, so it is
      // not swallowed by the cancellation.
      child.kill()
      raise @protocol.Internal("context canceled")
    }
  }
}

///|
/// An exit status as Go's `exec.ExitError` prints it.
fn exit_description(code : Int) -> String {
  if code >= 0 {
    return "exit status \{code}"
  }
  let name = match -code {
    1 => "hangup"
    2 => "interrupt"
    6 => "aborted"
    9 => "killed"
    11 => "segmentation fault"
    15 => "terminated"
    other => "signal \{other}"
  }
  "signal: \{name}"
}

///|
async fn stop_service() -> @json.Json raise @protocol.AppError {
  let paths = service_paths()
  // Without a data directory nothing can be running, and stop creates
  // nothing.
  if !(@fs.exists(paths.dir) catch { _ => false }) {
    return stopped_result(false)
  }
  let lock = match lock_file(paths.op_lock) {
    Acquired(file) => file
    Held =>
      raise @protocol.Conflict("another gilir service operation is in progress")
    Failed(cause) => {
      if !(@fs.exists(paths.dir) catch { _ => false }) {
        return stopped_result(false)
      }
      raise @protocol.Internal("lock service state: \{cause}")
    }
  }
  defer lock.close()
  stop_locked(paths)
}

///|
async fn stop_locked(paths : ServicePaths) -> @json.Json raise @protocol.AppError {
  guard read_record(paths) is Some(record) else {
    remove_record(paths)
    return stopped_result(false)
  }
  if !database_lock_held(record.db_path) {
    remove_record(paths)
    return stopped_result(false)
  }
  let control_error = request_stop(record)
  if control_error is Some(_) {
    // A stale record (the worker was killed, then something else took the
    // database) cannot answer as its instance, and its lock will never be
    // released by this record's owner: drop the record instead of waiting on
    // an unrelated process.
    let live = try_probe(record.url)
    match live {
      Some(live) if live.instance == record.instance => ()
      _ => {
        remove_record(paths)
        return stopped_result(false)
      }
    }
  }
  // The listener closes before the watcher, hooks and store finish, so wait
  // for the database lock rather than for HTTP to fail.
  let deadline = @sys.monotonic_ms() + STOP_TIMEOUT_MS
  while database_lock_held(record.db_path) {
    if @sys.monotonic_ms() >= deadline {
      match control_error {
        Some(cause) =>
          raise @protocol.Internal(
            "stop gilir service at \{record.url}: \{cause} (see \{record.log_path})",
          )
        None =>
          raise @protocol.Internal(
            "gilir service at \{record.url} did not stop within \{STOP_TIMEOUT_TEXT}",
          )
      }
    }
    @async.sleep(POLL_INTERVAL_MS)
  }
  remove_record(paths)
  stopped_result(true)
}

///|
async fn restart_service(
  host : String?,
  port : Int?,
  db : String?,
) -> @json.Json raise @protocol.AppError {
  let paths = service_paths()
  paths.prepare()
  let lock = lock_operations(paths)
  defer lock.close()
  // Only a live instance's address and database carry over; a stale record
  // must not make restart reuse a port that no longer belongs to it.
  let live_record = match read_record(paths) {
    Some(record) => {
      let live = try_probe(record.url)
      match live {
        Some(live) if live.instance == record.instance => Some(record)
        _ => None
      }
    }
    None => None
  }
  let carried = live_record.map(fn(record) {
    { host: record.requested_host, port: record.requested_port }
  })
  let requested = requested_listen(host, port, carried)
  let db_path = match (db, live_record) {
    (None, Some(record)) => prepare_database(record.db_path)
    _ => requested_database(db)
  }
  let _ = stop_locked(paths)
  start_locked(paths, db_path, requested)
}

///|
/// `service status` reads only the local record and that instance; it never
/// consults `GILIR_URL`.
async fn query_service_status() -> @json.Json raise @protocol.AppError {
  let paths = service_paths()
  guard read_record(paths) is Some(record) else {
    return stopped_status(paths.log)
  }
  let live = try {
    Some(probe_status(record.url))
  } catch {
    error => {
      if database_lock_held(record.db_path) {
        raise @protocol.Internal(
          "gilir service is running but not responding at \{record.url}: \{error_text(error)} (see \{record.log_path})",
        )
      }
      return stopped_status(paths.log)
    }
  }
  match live {
    // Another service reused this address; this record is stale.
    Some(live) if live.instance == record.instance =>
      running_status(record, live)
    _ => stopped_status(paths.log)
  }
}

///|
/// Ask the running managed service to reload its hook configuration in place
/// over the private control endpoint.
async fn reload_service() -> @json.Json raise @protocol.AppError {
  let paths = service_paths()
  guard read_record(paths) is Some(record) else {
    raise @protocol.Conflict(
      "gilir service is not running; start it with \"gilir service start\"",
    )
  }
  if !database_lock_held(record.db_path) {
    raise @protocol.Conflict(
      "gilir service is not running (stale state file \{paths.state}); start it with \"gilir service start\"",
    )
  }
  let live = try {
    Some(probe_status(record.url))
  } catch {
    error =>
      raise @protocol.Internal(
        "gilir service is not responding at \{record.url}: \{error_text(error)}",
      )
  }
  match live {
    Some(live) if live.instance == record.instance => ()
    _ =>
      raise @protocol.Conflict(
        "gilir service at \{record.url} is not the one recorded in \{paths.state}; run \"gilir service status\"",
      )
  }
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("authorization")] = "Bearer " +
    record.token
  let url = "http://127.0.0.1:\{record.control_port}/v1/reload"
  let answer = try {
    @async.with_timeout_opt(REQUEST_TIMEOUT_MS, async fn() {
      let client = @http.post_stream(url, headers~)
      defer client.close()
      let response = client.end_request()
      let text = read_bounded(client, MAX_RESPONSE_BYTES)
      (response.code, text)
    })
  } catch {
    error =>
      raise @protocol.Internal(
        "reload gilir service: \{error_text(error)}",
      )
  }
  match answer {
    None =>
      raise @protocol.Internal(
        "reload gilir service: context deadline exceeded",
      )
    Some((200, text)) =>
      @json.parse(text) catch {
        _ =>
          raise @protocol.Internal(
            "reload gilir service: invalid control response",
          )
      }
    Some((code, text)) => {
      let parsed : @json.Json? = try Some(@json.parse(text)) catch {
        _ => None
      }
      let detail = match parsed {
        Some(@json.Json::Object(fields)) =>
          match fields.get("error") {
            Some(@json.Json::String(message)) => message
            _ => "control endpoint returned HTTP \{code}"
          }
        _ => "control endpoint returned HTTP \{code}"
      }
      if code == 400 {
        raise @protocol.Invalid(detail)
      }
      raise @protocol.Internal(detail)
    }
  }
}

///|
/// The host-local path for pause, resume and concurrency: the singleton
/// record, never `GILIR_URL`, checked for a held database lock and the live
/// instance before `service.update` is forwarded.
async fn update_service_queue(
  actor : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  let paths = service_paths()
  guard read_record(paths) is Some(record) else {
    raise @protocol.Conflict(
      "gilir service is not running; start it with \"gilir service start\"",
    )
  }
  if !database_lock_held(record.db_path) {
    raise @protocol.Conflict(
      "gilir service is not running (stale state file \{paths.state}); start it with \"gilir service start\"",
    )
  }
  let live = try {
    Some(probe_status(record.url))
  } catch {
    error =>
      raise @protocol.Internal(
        "gilir service is not responding at \{record.url}: \{error_text(error)}",
      )
  }
  match live {
    Some(live) if live.instance == record.instance => ()
    _ =>
      raise @protocol.Conflict(
        "gilir service at \{record.url} is not the one recorded in \{paths.state}; run \"gilir service status\"",
      )
  }
  let result = call_service(record.url, "service.update", actor, args)
  // Queue settings are stored as epoch milliseconds, but main prints
  // `updated_at` as RFC 3339 text, so the CLI boundary formats it.
  format_queue_result(result)
}

///|
/// Replace a queue result's numeric `updated_at` with main's RFC 3339 text.
/// A result of any other shape is passed through unchanged.
fn format_queue_result(value : @json.Json) -> @json.Json {
  guard value is @json.Json::Object(fields) else { return value }
  guard fields.get("updated_at") is Some(@json.Json::Number(ms, ..)) else {
    return value
  }
  let formatted : Map[String, @json.Json] = Map([])
  for key, field in fields {
    if key == "updated_at" {
      formatted[key] = @json.Json::string(@domain.format_time(ms.to_int64()))
    } else {
      formatted[key] = field
    }
  }
  @json.Json::object(formatted)
}

///|
/// Largest reply a lifecycle probe reads. Commands return small objects; a
/// larger body is not Gilir's and must not be buffered.
const MAX_RESPONSE_BYTES : Int32 = 1 << 20

///|
/// Most bytes a stop request drains from the control reply.
const MAX_CONTROL_BYTES : Int32 = 1 << 10

///|
/// The first `limit` bytes of a reader, decoded as UTF-8. Truncated text is
/// still decoded lossily so a malformed envelope reports a parse failure
/// instead of a codec error.
async fn read_bounded(body : &@io.Reader, limit : Int32) -> String {
  let chunks : Array[Bytes] = []
  let mut total = 0
  while total < limit {
    let chunk = body.read_some(max_len=limit - total)
    match chunk {
      None => break
      Some(bytes) => {
        if bytes.length() == 0 {
          break
        }
        total = total + bytes.length()
        chunks.push(bytes)
      }
    }
  }
  let buffer = StringBuilder()
  for chunk in chunks {
    buffer.write_string(@utf8.decode_lossy(chunk[:]))
  }
  buffer.to_string()
}

///|
/// Ask a service for `service.status` over its public API.
async fn probe_status(url : String) -> LiveStatus raise @protocol.AppError {
  let value = call_service(url, "service.status", "", @json.Json::object(Map([])))
  decode_live_status(value) catch {
    Failure(message) => raise @protocol.Internal(message)
  }
}

///|
/// The live status at `url`, or `None` when it does not answer as a service.
async fn try_probe(url : String) -> LiveStatus? noraise {
  Some(probe_status(url)) catch {
    _ => None
  }
}

///|
/// One typed RPC to a service URL, bounded by `REQUEST_TIMEOUT_MS`, with
/// main's error texts for an not_running service and a failed request.
async fn call_service(
  url : String,
  command : String,
  actor : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  let request_fields : Map[String, @json.Json] = {
    "id": @json.Json::string(@store.Store::now().to_string()),
    "command": @json.Json::string(command),
    "args": args,
  }
  if actor.length() > 0 {
    request_fields["actor"] = @json.Json::string(actor)
  }
  let request = @json.Json::object(request_fields)
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  let not_running = fn(cause : String) {
    @protocol.Internal(
      "service is not running at \{url} (start it with \"gilir service start\"): \{cause}",
    )
  }
  let answer = try {
    @async.with_timeout_opt(REQUEST_TIMEOUT_MS, async fn() {
      // Read at most `MAX_RESPONSE_BYTES`, not the whole body: a stale record
      // may name a port another process reused, and an unrelated server's
      // large response must not be buffered here.
      let client = @http.post_stream(url + "/api/v1/rpc", headers~)
      defer client.close()
      client.write(request.stringify())
      let response = client.end_request()
      (response.code, read_bounded(client, MAX_RESPONSE_BYTES))
    })
  } catch {
    error => raise not_running(error_text(error))
  }
  guard answer is Some((code, text)) else {
    raise not_running("context deadline exceeded")
  }
  let invalid = @protocol.Internal(
    "service at \{url} returned HTTP \{code} without a Gilir response",
  )
  let parsed = @json.parse(text) catch { _ => raise invalid }
  guard parsed is @json.Json::Object(fields) else { raise invalid }
  match (fields.get("ok"), fields.get("result")) {
    (Some(@json.Json::True), Some(result)) if code == 200 => result
    _ => {
      let message = match fields.get("error") {
        Some(@json.Json::Object(error)) =>
          match error.get("message") {
            Some(@json.Json::String(message)) if message.length() > 0 => message
            _ => http_status_text(code)
          }
        _ => http_status_text(code)
      }
      raise @protocol.Internal("service request failed: \{message}")
    }
  }
}

///|
fn http_status_text(code : Int) -> String {
  match code {
    200 => "OK"
    400 => "Bad Request"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    409 => "Conflict"
    413 => "Request Entity Too Large"
    500 => "Internal Server Error"
    _ => "HTTP \{code}"
  }
}

///|
/// POST the private stop endpoint with the record's token. `None` is an
/// accepted request; otherwise the reason it failed.
async fn request_stop(record : ServiceRecord) -> String? noraise {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("authorization")] = "Bearer " +
    record.token
  let url = "http://127.0.0.1:\{record.control_port}/v1/stop"
  let answer = try {
    @async.with_timeout_opt(REQUEST_TIMEOUT_MS, async fn() {
      let client = @http.post_stream(url, headers~)
      defer client.close()
      let response = client.end_request()
      // The status is the whole answer; draining the reply is bounded and a
      // drain failure does not change what the worker decided.
      let _ = read_bounded(client, MAX_CONTROL_BYTES)
      response.code
    })
  } catch {
    error => return Some(error_text(error))
  }
  match answer {
    None => Some("context deadline exceeded")
    Some(200) => None
    Some(code) => Some("control endpoint returned HTTP \{code}")
  }
}

///|
/// The absolute path of the running executable: the kernel's
/// `/proc/self/exe`, else `argv[0]` resolved against the working directory
/// and `PATH`.
async fn current_executable_path() -> String raise @protocol.AppError {
  let linked = @fs.realpath("/proc/self/exe") catch { _ => "" }
  if linked.length() > 0 {
    return linked
  }
  match @env.args() {
    [first, ..] => {
      let path = first.to_string()
      if path.has_prefix("/") {
        return path
      }
      if path.contains_char('/') {
        return match @env.current_dir() {
          Some(dir) => dir + "/" + path
          None => path
        }
      } else {
        match @env.get_env_var("PATH") {
          Some(value) => {
            for dir in value.split(":") {
              let candidate = dir.to_owned() + "/" + path
              let found = @fs.exists(candidate) catch { _ => false }
              if found {
                return candidate
              }
            }
            raise @protocol.Internal("cannot resolve \{path} on PATH")
          }
          None => raise @protocol.Internal("cannot determine executable path")
        }
      }
    }
    [] => raise @protocol.Internal("cannot determine executable path")
  }
}
