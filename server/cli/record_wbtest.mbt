///|
fn sample_record() -> ServiceRecord {
  {
    version: 1,
    instance: "0123456789abcdef0123456789abcdef",
    pid: 4242,
    requested_host: "127.0.0.1",
    requested_port: 0,
    host: "127.0.0.1",
    port: 41234,
    url: "http://127.0.0.1:41234",
    control_port: 41235,
    token: "secret-token",
    db_path: "/data/gilir.sqlite",
    log_path: "/data/gilir/service.log",
    // 2026-12-06T13:47:04.060Z: wider than Int32.
    started_at: 1796564824060L,
  }
}

///|
fn record_text(edit : (Map[String, @json.Json]) -> Unit) -> String {
  guard sample_record().to_json() is @json.Json::Object(fields) else {
    abort("record is an object")
  }
  edit(fields)
  @json.Json::object(fields).stringify()
}

///|
test "service.json is indented JSON in main's field order with a newline" {
  let text = encode_record(sample_record())
  assert_true(text.has_suffix("}\n"))
  inspect(
    text,
    content=(
      #|{
      #|  "version": 1,
      #|  "instance": "0123456789abcdef0123456789abcdef",
      #|  "pid": 4242,
      #|  "requested_host": "127.0.0.1",
      #|  "requested_port": 0,
      #|  "host": "127.0.0.1",
      #|  "port": 41234,
      #|  "url": "http://127.0.0.1:41234",
      #|  "control_port": 41235,
      #|  "token": "secret-token",
      #|  "db_path": "/data/gilir.sqlite",
      #|  "log_path": "/data/gilir/service.log",
      #|  "started_at": 1796564824060
      #|}
      #|
    ),
  )
}

///|
test "a record round-trips and only a complete version-1 record is valid" {
  let decoded = decode_record(encode_record(sample_record()))
  guard decoded is Some(record) else { fail("valid record rejected") }
  assert_true(record.instance == sample_record().instance)
  assert_true(record.started_at == 1796564824060L)
  assert_true(record.control_port == 41235)
  let invalid = [
    ("wrong version", record_text(fn(f) { f["version"] = @json.Json::number(2.0) })),
    ("no version", record_text(fn(f) { f.remove("version") })),
    ("empty token", record_text(fn(f) { f["token"] = @json.Json::string("") })),
    ("empty instance", record_text(fn(f) { f["instance"] = @json.Json::string("") })),
    ("empty url", record_text(fn(f) { f["url"] = @json.Json::string("") })),
    ("empty db", record_text(fn(f) { f["db_path"] = @json.Json::string("") })),
    ("port 0", record_text(fn(f) { f["port"] = @json.Json::number(0.0) })),
    (
      "control port 0",
      record_text(fn(f) { f["control_port"] = @json.Json::number(0.0) }),
    ),
    ("pid as text", record_text(fn(f) { f["pid"] = @json.Json::string("1") })),
    ("fractional port", record_text(fn(f) { f["port"] = @json.Json::number(1.5) })),
    ("garbage", "{not json"),
    ("array", "[]"),
    ("empty", ""),
  ]
  for case in invalid {
    if decode_record(case.1) is Some(_) {
      fail("accepted \{case.0}")
    }
  }
  // An old port-era record (pid/host/port/db/url) is stale, not usable.
  assert_true(
    decode_record(
      "{\"pid\":1,\"host\":\"127.0.0.1\",\"port\":44547,\"db\":\"/x\",\"url\":\"http://127.0.0.1:44547\"}",
    )
    is None,
  )
}

///|
test "an exiting worker removes only its own or an unreadable record" {
  let text = encode_record(sample_record())
  assert_true(record_owned_by(text, sample_record().instance))
  // Another worker's record survives.
  assert_false(record_owned_by(text, "ffffffffffffffffffffffffffffffff"))
  // Nothing to protect in an invalid record.
  assert_true(record_owned_by("{garbage", "anything"))
  assert_true(
    record_owned_by(
      record_text(fn(f) { f["version"] = @json.Json::number(9.0) }),
      "other",
    ),
  )
}

///|
test "an identical start matches the running record; anything else does not" {
  let record = sample_record()
  let same : Listen = { host: "127.0.0.1", port: 0 }
  assert_true(record_matches(record, same, "/data/gilir.sqlite"))
  assert_false(record_matches(record, { ..same, port: 9000 }, "/data/gilir.sqlite"))
  assert_false(
    record_matches(record, { ..same, host: "0.0.0.0" }, "/data/gilir.sqlite"),
  )
  assert_false(record_matches(record, same, "/data/other.sqlite"))
  let named = { ..record, requested_host: "localhost" }
  assert_true(
    record_matches(named, { host: "LocalHost", port: 0 }, "/data/gilir.sqlite"),
  )
}

///|
test "status results follow main's serviceStatus shape" {
  let live : LiveStatus = {
    paused: true,
    max_concurrency: 3,
    occupied: Some(2),
    watcher_error: "",
    instance: "ignored",
  }
  inspect(
    running_status(sample_record(), live).stringify(),
    content=(
      #|{"running":true,"pid":4242,"host":"127.0.0.1","port":41234,"url":"http://127.0.0.1:41234","db_path":"/data/gilir.sqlite","started_at":"2026-12-06T13:47:04Z","log_path":"/data/gilir/service.log","paused":true,"max_concurrency":3,"occupied":2}
    ),
  )
  // The watcher error appears only when there is one; unknown occupancy is null.
  let failing = { ..live, occupied: None, watcher_error: "cannot read" }
  inspect(
    running_status(sample_record(), failing).stringify(),
    content=(
      #|{"running":true,"pid":4242,"host":"127.0.0.1","port":41234,"url":"http://127.0.0.1:41234","db_path":"/data/gilir.sqlite","started_at":"2026-12-06T13:47:04Z","log_path":"/data/gilir/service.log","paused":true,"max_concurrency":3,"occupied":null,"watcher_error":"cannot read"}
    ),
  )
  inspect(
    stopped_status("/data/gilir/service.log").stringify(),
    content=(
      #|{"running":false,"log_path":"/data/gilir/service.log","paused":false,"max_concurrency":0,"occupied":null}
    ),
  )
  inspect(stopped_result(true).stringify(), content="{\"stopped\":true}")
}

///|
test "the live status decodes the fields lifecycle commands use" {
  let value = @json.parse(
    "{\"running\":true,\"paused\":false,\"max_concurrency\":1,\"occupied\":null,\"watcher_error\":\"x\",\"instance\":\"abc\"}",
  )
  let live = decode_live_status(value)
  assert_true(live.instance == "abc")
  assert_true(live.occupied is None)
  assert_true(live.watcher_error == "x")
  let bad = try {
    let _ = decode_live_status(@json.parse("{\"paused\":\"yes\"}"))
    false
  } catch {
    _ => true
  }
  assert_true(bad)
}

///|
fn window(size : Int64, offset : Int64) -> String {
  let (start, length) = log_tail_window(size, offset)
  "\{start}+\{length}"
}

///|
test "a startup error quotes at most 12 lines of the last 8 KiB since the offset" {
  // The window starts at the offset, capped to the last 8 KiB.
  inspect(window(100L, 40L), content="40+60")
  inspect(window(10000L, 0L), content="1808+8192")
  inspect(window(10000L, 9000L), content="9000+1000")
  inspect(window(100L, 100L), content="100+0")
  inspect(window(100L, -5L), content="0+100")
  // Empty or blank logs add nothing.
  inspect(log_tail_suffix(""), content="")
  inspect(log_tail_suffix(" \n\t\n"), content="")
  inspect(log_tail_suffix("gilir: cannot bind\n"), content="\ngilir: cannot bind")
  let many = StringBuilder()
  for i in 1..=20 {
    many.write_string("line \{i}\n")
  }
  let tail = log_tail_suffix(many.to_string())
  assert_true(tail.has_prefix("\nline 9\n"))
  assert_true(tail.has_suffix("\nline 20"))
  inspect(tail.split("\n").count(), content="13")
}

///|
test "the control token compare is exact" {
  assert_true(constant_time_equal("Bearer abc", "Bearer abc"))
  assert_false(constant_time_equal("Bearer abd", "Bearer abc"))
  assert_false(constant_time_equal("Bearer ab", "Bearer abc"))
  assert_false(constant_time_equal("", "Bearer abc"))
}

///|
test "the worker environment cannot be retargeted by inherited settings" {
  let base : Map[String, String] = Map([
    ("PATH", "/bin"),
    ("GILIR_DB", "/elsewhere.sqlite"),
    ("gilir_listen", "0.0.0.0:1"),
    ("GILIR_SERVICE_INSTANCE", "forged"),
    ("GILIR_SERVICE_LISTEN", "0.0.0.0:2"),
    ("GILIR_URL", "http://127.0.0.1:1"),
  ])
  let env = worker_env(base, "inst", "127.0.0.1:44547", "/data/gilir.sqlite")
  inspect(env.get("PATH").unwrap_or("<unset>"), content="/bin")
  inspect(env.get("GILIR_URL").unwrap_or("<unset>"), content="http://127.0.0.1:1")
  inspect(env.get("gilir_listen").unwrap_or("<unset>"), content="<unset>")
  inspect(env.get("GILIR_SERVICE_INSTANCE").unwrap_or("<unset>"), content="inst")
  inspect(env.get("GILIR_SERVICE_LISTEN").unwrap_or("<unset>"), content="127.0.0.1:44547")
  inspect(env.get("GILIR_DB").unwrap_or("<unset>"), content="/data/gilir.sqlite")
}

///|
test "worker exits are described as Go's exec.ExitError" {
  inspect(exit_description(1), content="exit status 1")
  inspect(exit_description(-9), content="signal: killed")
  inspect(exit_description(-15), content="signal: terminated")
}

///|
test "identities are lowercase hex" {
  inspect(hex_bytes(b"\x00\x0f\xa5\xff"), content="000fa5ff")
  let instance = random_hex(16)
  inspect(instance.length(), content="32")
}

///|
test "a launch identity is the pid plus its captured start time" {
  let own = ChildProcess::of(@sys.getpid())
  // Whether `/proc` is readable varies by platform; either way the captured
  // identity describes this process, so a timeout may signal it.
  assert_true(own.is_original())
  // A captured start time that no process can have means the pid was reused:
  // the timeout must not signal it.
  let stale : ChildProcess = { pid: own.pid, start_time: Some(-1L) }
  assert_false(stale.is_original())
}

///|
async test "a readable /proc yields a stable start time" {
  // Where `/proc` exists the identity must carry a start time, or a reused pid
  // could never be told apart from the child it replaced.
  if !@fs.can_read("/proc/self/stat") {
    return
  }
  let first = @sys.start_time(@sys.getpid())
  assert_true(first is Some(_))
  assert_eq(@sys.start_time(@sys.getpid()), first)
}

///|
test "queue results print updated_at as RFC 3339, other shapes pass through" {
  let value = @json.parse(
    "{\"paused\":true,\"max_concurrency\":3,\"updated_at\":1796564824060}",
  )
  inspect(
    format_queue_result(value).stringify(),
    content=(
      #|{"paused":true,"max_concurrency":3,"updated_at":"2026-12-06T13:47:04.060Z"}
    ),
  )
  // A result without that field is unchanged.
  let other = @json.parse("{\"ok\":true}")
  inspect(format_queue_result(other).stringify(), content="{\"ok\":true}")
  inspect(format_queue_result(@json.null).stringify(), content="null")
}

///|
test "the control path is compared after percent-decoding" {
  inspect(percent_decode("/v1/stop"), content="/v1/stop")
  inspect(percent_decode("/v1/%73top"), content="/v1/stop")
  inspect(percent_decode("/v1/%73%74op"), content="/v1/stop")
  // An invalid escape stays literal instead of vanishing.
  inspect(percent_decode("/v1/%zz"), content="/v1/%zz")
  inspect(percent_decode("/v1/%7"), content="/v1/%7")
  inspect(hex_value('0'.to_int()), content="0")
  inspect(hex_value('F'.to_int()), content="15")
  inspect(hex_value('g'.to_int()), content="-1")
}
