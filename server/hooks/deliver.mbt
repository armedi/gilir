///|
/// How long one delivery may run before the hook is killed and reported.
pub const HOOK_TIMEOUT_MS : Int32 = 30_000

///|
/// How much of a hook's output is captured for the retry report.
const OUTPUT_LIMIT : Int32 = 4 * 1024

///|
/// How long a finished hook's output pipes may stay open (a detached
/// descendant holding them) before the reader is abandoned.
const WAIT_DELAY_MS : Int32 = 5_000

///|
/// How much of a webhook response body is drained before the connection is
/// released.
const RESPONSE_LIMIT : Int32 = 4 * 1024

///|
/// Variables replaced or withheld from hook processes. A hook that runs
/// `gilir` must reach the service and attribute its write to the hook, and no
/// inherited value may shadow the ones set here.
fn hidden_environment(key : String) -> Bool {
  key == "GILIR_ACTOR" ||
  key == "GILIR_EVENT_ID" ||
  key == "GILIR_URL" ||
  key == "OPENCODE_PASSWORD" ||
  key == "OPENCODE_SERVER_PASSWORD"
}

///|
/// The complete environment for a command hook. It inherits the service's
/// environment minus the hidden list, then sets the hook's actor, the event id
/// and (when known) the service URL.
fn command_environment(
  name : String,
  service_url : String,
  event_id : Int64,
) -> Array[String] {
  let entries : Array[String] = []
  for entry in @env.get_env_vars() {
    if !hidden_environment(entry.0) {
      entries.push(entry.0 + "=" + entry.1)
    }
  }
  entries.push("GILIR_ACTOR=hook:" + name)
  entries.push("GILIR_EVENT_ID=" + event_id.to_string())
  if service_url.length() > 0 {
    entries.push("GILIR_URL=" + service_url)
  }
  entries
}

///|
/// Encode `KEY=VALUE` (or argv) entries as a NUL-separated, NUL-terminated
/// UTF-8 block for the native spawn helper.
fn nul_block(entries : Array[String]) -> Bytes {
  let mut text = ""
  for entry in entries {
    text = text + entry + "\u{0000}"
  }
  @utf8.encode(text)
}

///|
/// The leading bytes of a hook's merged output, with a truncation marker when
/// more arrived than fits. Bytes are kept raw and decoded once, so a multi-byte
/// character split across two reads is not mangled into replacement characters.
priv struct OutputCapture {
  limit : Int32
  bytes : Array[Byte]
  mut truncated : Bool
}

///|
fn OutputCapture::new(limit : Int32) -> OutputCapture {
  { limit, bytes: [], truncated: false }
}

///|
fn OutputCapture::push(
  self : OutputCapture,
  buffer : FixedArray[Byte],
  length : Int32,
) -> Unit {
  let room = self.limit - self.bytes.length()
  if room <= 0 {
    self.truncated = true
    return
  }
  let kept = if length <= room {
    length
  } else {
    self.truncated = true
    room
  }
  for i = 0; i < kept; i = i + 1 {
    self.bytes.push(buffer[i])
  }
}

///|
fn OutputCapture::text(self : OutputCapture) -> String {
  let text = @utf8.decode_lossy(Bytes::from_array(self.bytes)[:])
  if self.truncated {
    text + "...(truncated)"
  } else {
    text
  }
}

///|
/// Read a hook's combined output until EOF, keeping only what the cap allows.
async fn drain_output(
  reader : @pipe.PipeRead,
  capture : OutputCapture,
) -> Unit {
  defer reader.close()
  let buffer = FixedArray::make(8192, b'\x00')
  while true {
    let length = reader.read(buffer) catch { _ => -1 }
    if length <= 0 {
      break
    }
    capture.push(buffer, length)
  }
}

///|
/// Kill everything left in the hook's process group and reap the leader. Runs
/// for every delivery, so a hook that leaves background work or is killed on
/// timeout never outlives its delivery.
async fn reap_hook(pid : Int32) -> Unit {
  let _ = @sys.kill_group(pid, @sys.SIGKILL)
  let _ = @process.wait_pid(pid) catch { _ => 0 }
}

///|
fn command_start_error(code : Int32, program : String) -> String {
  let errno = -code
  if errno == 2 && !program.contains("/") {
    // A bare name is resolved against PATH, so "not found" names the program.
    return "command failed: exec: \"\{program}\": executable file not found in $PATH"
  }
  let reason = match errno {
    2 => "no such file or directory"
    8 => "exec format error"
    13 => "permission denied"
    20 => "not a directory"
    22 => "invalid argument"
    _ => "could not be executed"
  }
  "command failed: fork/exec \{program}: \{reason}"
}

///|
/// The OS cannot carry a NUL through argv. Go's exec rejects it instead of
/// silently splitting the argument at the NUL.
fn argv_has_nul(argv : Array[String]) -> Bool {
  for part in argv {
    for i = 0; i < part.length(); i = i + 1 {
      if part.code_unit_at(i).to_int() == 0 {
        return true
      }
    }
  }
  false
}

///|
fn signal_text(signal : Int32) -> String {
  match signal {
    1 => "hangup"
    2 => "interrupt"
    3 => "quit"
    6 => "aborted"
    9 => "killed"
    11 => "segmentation fault"
    13 => "broken pipe"
    14 => "alarm clock"
    15 => "terminated"
    _ => "signal \{signal}"
  }
}

///|
fn command_failure(status : String, output : String) -> String {
  let detail = output.trim()
  if detail.length() > 0 {
    "command failed: \{status}: \{detail}"
  } else {
    "command failed: \{status}"
  }
}

///|
fn status_text(code : Int32) -> String {
  match code {
    200 => "OK"
    201 => "Created"
    202 => "Accepted"
    203 => "Non-Authoritative Information"
    204 => "No Content"
    205 => "Reset Content"
    206 => "Partial Content"
    301 => "Moved Permanently"
    302 => "Found"
    303 => "See Other"
    304 => "Not Modified"
    307 => "Temporary Redirect"
    308 => "Permanent Redirect"
    400 => "Bad Request"
    401 => "Unauthorized"
    402 => "Payment Required"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    406 => "Not Acceptable"
    408 => "Request Timeout"
    409 => "Conflict"
    410 => "Gone"
    413 => "Request Entity Too Large"
    415 => "Unsupported Media Type"
    418 => "I'm a teapot"
    422 => "Unprocessable Entity"
    425 => "Too Early"
    429 => "Too Many Requests"
    500 => "Internal Server Error"
    501 => "Not Implemented"
    502 => "Bad Gateway"
    503 => "Service Unavailable"
    504 => "Gateway Timeout"
    _ => ""
  }
}

///|
/// Run one command hook: the payload on a stdin pipe, merged stdout and stderr
/// captured up to a cap, and the whole process tree killed when it finishes.
async fn run_command(
  config : HookConfig,
  argv : Array[String],
  payload : String,
  service_url : String,
  event_id : Int64,
  capture : OutputCapture,
) -> Int32 raise {
  // Reject before any descriptor exists: a retried bad hook must not leak.
  if argv_has_nul(argv) {
    raise @protocol.Internal(command_start_error(-22, argv[0]))
  }
  let (stdin_read, stdin_write) = @pipe.pipe() catch {
    _ =>
      raise @protocol.Internal(
        "hook \"\{config.name}\": cannot create the stdin pipe",
      )
  }
  let (output_read, output_write) = @pipe.pipe() catch {
    _ => {
      stdin_read.close()
      stdin_write.close()
      raise @protocol.Internal(
        "hook \"\{config.name}\": cannot create the output pipe",
      )
    }
  }
  let argv_block = nul_block(argv)
  let env_block = nul_block(
    command_environment(config.name, service_url, event_id),
  )
  let pid = @sys.spawn_in_group(
    argv_block,
    env_block,
    stdin_read.fd(),
    output_write.fd(),
    output_write.fd(),
  )
  // The child owns its copies now. Drop ours so it sees EOF on stdin and the
  // reader sees EOF once the group is gone.
  stdin_read.close()
  output_write.close()
  if pid <= 0 {
    stdin_write.close()
    output_read.close()
    raise @protocol.Internal(command_start_error(pid, argv[0]))
  }
  // The leader is waited for exactly once. If the body is cancelled or fails
  // before it reaps, the defer kills the group and reaps it instead; waiting
  // twice could touch a recycled pid.
  let finished = Ref(false)
  defer @async.protect_from_cancel(async fn() {
    if !finished.val {
      reap_hook(pid)
    }
  })
  let outcome = @async.with_task_group(async fn(group) -> (Int32, Bool) {
    // The writer is not joined: a hook that stops reading stdin (or a
    // descendant holding it open) must not keep a successful delivery alive.
    // It is cancelled when the body returns.
    group.spawn_bg(no_wait=true, () => {
      defer stdin_write.close()
      stdin_write.write(payload) catch { _ => () }
    })
    let reader = group.spawn(async fn() {
      drain_output(output_read, capture)
    })
    let code = @process.wait_pid(pid)
    // Wait for the output pipes to close, like main's `WaitDelay`: a hook may
    // leave a short-lived background child whose output still belongs to this
    // delivery. Only after the wait delay is the whole group killed.
    let drained = match @async.with_timeout_opt(WAIT_DELAY_MS, async fn() {
      reader.wait()
    }) {
      Some(_) => true
      None => {
        reader.cancel()
        output_read.close()
        false
      }
    }
    let _ = @sys.kill_group(pid, @sys.SIGKILL)
    finished.val = true
    (code, drained)
  })
  let (code, drained) = outcome
  // main treats a wait-delay expiry after a successful command as delivered:
  // only a lingering descendant held the pipes, and re-running would repeat
  // the hook's side effects.
  if !drained && code == 0 {
    0
  } else {
    code
  }
}

///|
/// Deliver the payload to an HTTP(S) webhook. Status text comes from a local
/// table: the response reason phrase is server-controlled and may echo a URL's
/// token.
async fn post_event(
  url : String,
  payload : String,
  event_id : Int64,
) -> Unit raise {
  let body = @utf8.encode(payload)
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  headers[@http.CaseInsensitiveString("content-length")] =
    body.length().to_string()
  headers[@http.CaseInsensitiveString("x-gilir-event-id")] =
    event_id.to_string()
  let target = request_url(url)
  let outcome = @async.with_timeout_opt(HOOK_TIMEOUT_MS, async fn() -> Unit {
    let client = @http.post_stream(target, headers~) catch {
      _ => raise @protocol.Internal("webhook request failed")
    }
    defer client.close()
    client.write(body) catch {
      _ => raise @protocol.Internal("webhook request failed")
    }
    let response = client.end_request() catch {
      _ => raise @protocol.Internal("webhook request failed")
    }
    // Drain a bounded amount so an endless body cannot exhaust memory.
    let buffer = FixedArray::make(4096, b'\x00')
    let mut remaining = RESPONSE_LIMIT
    while remaining > 0 {
      let length = client.read(buffer, max_len=remaining) catch { _ => -1 }
      if length <= 0 {
        break
      }
      remaining = remaining - length
    }
    if response.code < 200 || response.code >= 300 {
      let text = status_text(response.code)
      let message = if text.length() > 0 {
        "webhook returned status \{response.code} \{text}"
      } else {
        "webhook returned status \{response.code}"
      }
      raise @protocol.Internal(message)
    }
  })
  match outcome {
    Some(_) => ()
    None => raise @protocol.Internal("webhook request failed: timed out")
  }
}

///|
/// Deliver one activity to a hook. The payload is the activity row JSON; a
/// webhook receives it as the request body, a command hook on stdin.
async fn deliver(
  config : HookConfig,
  service_url : String,
  activity : @domain.Activity,
) -> Unit raise {
  let payload = @domain.activity_json(activity).stringify()
  match config.destination {
    Webhook(url) => post_event(url, payload, activity.id)
    Command(argv) => {
      let capture = OutputCapture::new(OUTPUT_LIMIT)
      let outcome = @async.with_timeout_opt(HOOK_TIMEOUT_MS, async fn() -> Int32 {
        run_command(config, argv, payload, service_url, activity.id, capture)
      })
      match outcome {
        Some(0) => ()
        Some(code) => {
          let status = if code > 0 {
            "exit status \{code}"
          } else {
            "signal: \{signal_text(-code)}"
          }
          raise @protocol.Internal(command_failure(status, capture.text()))
        }
        None =>
          raise @protocol.Internal(command_failure("timed out", capture.text()))
      }
    }
  }
}
