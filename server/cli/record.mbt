///|
/// The managed service record (`service.json`) and the shapes lifecycle
/// commands print. The functions in this file are pure; the I/O around them
/// lives in `paths.mbt` and `lifecycle.mbt`.

///|
const SERVICE_VERSION : Int = 1

///|
/// Published by the running managed worker and read by lifecycle commands.
/// It carries the private control credential, so the file is 0600 and its
/// token never appears in command output.
priv struct ServiceRecord {
  version : Int
  instance : String
  pid : Int
  requested_host : String
  requested_port : Int
  host : String
  port : Int
  url : String
  control_port : Int
  token : String
  db_path : String
  log_path : String
  /// Epoch milliseconds; formatted as RFC 3339 only in the status result.
  started_at : Int64
}

///|
/// The record as written to disk: main's field names, in main's order.
fn ServiceRecord::to_json(self : ServiceRecord) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["version"] = @json.Json::number(self.version.to_double())
  fields["instance"] = @json.Json::string(self.instance)
  fields["pid"] = @json.Json::number(self.pid.to_double())
  fields["requested_host"] = @json.Json::string(self.requested_host)
  fields["requested_port"] = @json.Json::number(self.requested_port.to_double())
  fields["host"] = @json.Json::string(self.host)
  fields["port"] = @json.Json::number(self.port.to_double())
  fields["url"] = @json.Json::string(self.url)
  fields["control_port"] = @json.Json::number(self.control_port.to_double())
  fields["token"] = @json.Json::string(self.token)
  fields["db_path"] = @json.Json::string(self.db_path)
  fields["log_path"] = @json.Json::string(self.log_path)
  fields["started_at"] = @json.Json::number(self.started_at.to_double())
  @json.Json::object(fields)
}

///|
/// The exact bytes of `service.json`: indented JSON and a trailing newline.
fn encode_record(record : ServiceRecord) -> String {
  record.to_json().stringify(indent=2) + "\n"
}

///|
/// Decode and validate a record. Like Go's decoder, a missing field is its
/// zero value and a field of the wrong type rejects the whole record. Only a
/// record that names an instance, URL, database, token and both ports is
/// usable; anything else is stale.
fn decode_record(text : String) -> ServiceRecord? {
  let value = @json.parse(text) catch { _ => return None }
  guard value is @json.Json::Object(fields) else { return None }
  let record = try {
    {
      version: record_int(fields, "version"),
      instance: record_string(fields, "instance"),
      pid: record_int(fields, "pid"),
      requested_host: record_string(fields, "requested_host"),
      requested_port: record_int(fields, "requested_port"),
      host: record_string(fields, "host"),
      port: record_int(fields, "port"),
      url: record_string(fields, "url"),
      control_port: record_int(fields, "control_port"),
      token: record_string(fields, "token"),
      db_path: record_string(fields, "db_path"),
      log_path: record_string(fields, "log_path"),
      started_at: record_int64(fields, "started_at"),
    }
  } catch {
    _ => return None
  }
  if record_valid(record) {
    Some(record)
  } else {
    None
  }
}

///|
/// Whether a running service was started with this request: an identical
/// `start` is then idempotent instead of a conflict.
fn record_matches(
  record : ServiceRecord,
  requested : Listen,
  db_path : String,
) -> Bool {
  let current : Listen = {
    host: record.requested_host,
    port: record.requested_port,
  }
  current.matches(requested) && record.db_path == db_path
}

///|
fn record_valid(record : ServiceRecord) -> Bool {
  record.version == SERVICE_VERSION &&
  record.instance.length() > 0 &&
  record.port > 0 &&
  record.control_port > 0 &&
  record.token.length() > 0 &&
  record.url.length() > 0 &&
  record.db_path.length() > 0
}

///|
fn record_int(fields : Map[String, @json.Json], key : String) -> Int raise Failure {
  let value = record_int64(fields, key)
  if value > 2147483647L || value < -2147483648L {
    raise Failure("\{key} is out of range")
  }
  value.to_int()
}

///|
/// An integral JSON number. Epoch milliseconds exceed `Int`, so this is the
/// wide form `int_field` narrows.
fn record_int64(
  fields : Map[String, @json.Json],
  key : String,
) -> Int64 raise Failure {
  match fields.get(key) {
    None | Some(@json.Json::Null) => 0L
    Some(@json.Json::Number(value, ..)) => {
      if value != value.floor() || value.abs() > 9007199254740991.0 {
        raise Failure("\{key} is not an integer")
      }
      value.to_int64()
    }
    _ => raise Failure("\{key} is not a number")
  }
}

///|
fn record_string(
  fields : Map[String, @json.Json],
  key : String,
) -> String raise Failure {
  match fields.get(key) {
    None | Some(@json.Json::Null) => ""
    Some(@json.Json::String(value)) => value
    _ => raise Failure("\{key} is not a string")
  }
}

///|
/// The live `service.status` answer a lifecycle command needs.
priv struct LiveStatus {
  paused : Bool
  max_concurrency : Int
  occupied : Int?
  watcher_error : String
  instance : String
}

///|
fn decode_live_status(value : @json.Json) -> LiveStatus raise Failure {
  guard value is @json.Json::Object(fields) else {
    raise Failure("decode service status: not an object")
  }
  let paused = match fields.get("paused") {
    Some(@json.Json::True) => true
    None | Some(@json.Json::False) | Some(@json.Json::Null) => false
    _ => raise Failure("decode service status: paused is not a boolean")
  }
  let occupied = match fields.get("occupied") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::Number(value, ..)) => Some(value.to_int())
    _ => raise Failure("decode service status: occupied is not a number")
  }
  {
    paused,
    max_concurrency: record_int(fields, "max_concurrency"),
    occupied,
    watcher_error: record_string(fields, "watcher_error"),
    instance: record_string(fields, "instance"),
  }
}

///|
/// The `service start`/`service status` result for a running service, in
/// main's `serviceStatus` field order. `started_at` is RFC 3339 to the
/// second, as Go's `time.RFC3339` prints it.
fn running_status(record : ServiceRecord, live : LiveStatus) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["running"] = @json.Json::boolean(true)
  if record.pid != 0 {
    fields["pid"] = @json.Json::number(record.pid.to_double())
  }
  if record.host.length() > 0 {
    fields["host"] = @json.Json::string(record.host)
  }
  if record.port != 0 {
    fields["port"] = @json.Json::number(record.port.to_double())
  }
  if record.url.length() > 0 {
    fields["url"] = @json.Json::string(record.url)
  }
  if record.db_path.length() > 0 {
    fields["db_path"] = @json.Json::string(record.db_path)
  }
  let seconds = record.started_at - record.started_at % 1000L
  fields["started_at"] = @json.Json::string(@domain.format_time(seconds))
  if record.log_path.length() > 0 {
    fields["log_path"] = @json.Json::string(record.log_path)
  }
  queue_fields(fields, live.paused, live.max_concurrency, live.occupied)
  if live.watcher_error.length() > 0 {
    fields["watcher_error"] = @json.Json::string(live.watcher_error)
  }
  @json.Json::object(fields)
}

///|
/// The result when no managed service is running: only the log path and the
/// zero queue values.
fn stopped_status(log_path : String) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["running"] = @json.Json::boolean(false)
  if log_path.length() > 0 {
    fields["log_path"] = @json.Json::string(log_path)
  }
  queue_fields(fields, false, 0, None)
  @json.Json::object(fields)
}

///|
fn queue_fields(
  fields : Map[String, @json.Json],
  paused : Bool,
  max_concurrency : Int,
  occupied : Int?,
) -> Unit {
  fields["paused"] = @json.Json::boolean(paused)
  fields["max_concurrency"] = @json.Json::number(max_concurrency.to_double())
  fields["occupied"] = match occupied {
    Some(value) => @json.Json::number(value.to_double())
    None => @json.Json::null()
  }
}

///|
fn stopped_result(stopped : Bool) -> @json.Json {
  @json.Json::object({ "stopped": @json.Json::boolean(stopped) })
}

///|
/// Most log bytes a startup error quotes.
const LOG_TAIL_BYTES : Int64 = 8192L

///|
/// Most log lines a startup error quotes.
const LOG_TAIL_LINES : Int = 12

///|
/// The byte range of `service.log` a startup error reads: everything written
/// since `offset`, capped at the last `LOG_TAIL_BYTES`.
fn log_tail_window(size : Int64, offset : Int64) -> (Int64, Int64) {
  let mut start = if offset < 0L { 0L } else { offset }
  if size - start > LOG_TAIL_BYTES {
    start = size - LOG_TAIL_BYTES
  }
  let length = if size > start { size - start } else { 0L }
  (start, length)
}

///|
/// The suffix a startup error appends: a newline and the last few trimmed
/// lines of the window, or nothing when the window is blank.
fn log_tail_suffix(window : String) -> String {
  let text = go_trim_space(window)
  if text.length() == 0 {
    return ""
  }
  let lines = text.split("\n").map(fn(line) { line.to_owned() }).collect()
  let kept = if lines.length() > LOG_TAIL_LINES {
    lines[lines.length() - LOG_TAIL_LINES:].to_owned()
  } else {
    lines
  }
  "\n" + kept.join("\n")
}

///|
/// Constant-time equality, so the control endpoint does not leak how much of
/// a presented token matched.
fn constant_time_equal(a : String, b : String) -> Bool {
  let mut diff = a.length() ^ b.length()
  let n = if a.length() < b.length() { a.length() } else { b.length() }
  for i in 0..<n {
    diff = diff | (a.code_unit_at(i).to_int() ^ b.code_unit_at(i).to_int())
  }
  diff == 0
}

///|
/// The environment of the detached worker: the inherited variables minus the
/// ones that could retarget it, plus the resolved instance, bind and database.
fn worker_env(
  base : Map[String, String],
  instance : String,
  listen : String,
  db_path : String,
) -> Map[String, String] {
  let env : Map[String, String] = Map([])
  for key, value in base {
    match key.to_upper() {
      "GILIR_SERVICE_INSTANCE"
      | "GILIR_SERVICE_LISTEN"
      | "GILIR_LISTEN"
      | "GILIR_DB" => ()
      _ => env[key] = value
    }
  }
  env["GILIR_SERVICE_INSTANCE"] = instance
  env["GILIR_SERVICE_LISTEN"] = listen
  env["GILIR_DB"] = db_path
  env
}

///|
/// Lowercase hex of random bytes.
fn hex_bytes(bytes : Bytes) -> String {
  let digits = "0123456789abcdef"
  let out = StringBuilder()
  for byte in bytes {
    let value = byte.to_int()
    out.write_char(digits.get_char(value >> 4).unwrap())
    out.write_char(digits.get_char(value & 0xF).unwrap())
  }
  out.to_string()
}
