/// Discovery of the managed OpenCode service through the `opencode` CLI.
///
/// Discovery only reads service state; it never starts the service. Every
/// invocation is bounded by a 10 s budget and a non-zero exit is a failure
/// even when stdout looks like a URL, so a crashing CLI can never be trusted.

///|
pub const DISCOVER_TIMEOUT_MS : Int = 10_000

///|
const MAX_CLI_OUTPUT : Int = 65_536

///|
/// The `opencode` executable to run. `path` is looked up on `PATH` when it
/// names a bare command and used as-is when it contains a slash.
pub(all) struct Cli {
  path : String
  timeout_ms : Int
}

///|
pub fn Cli::default() -> Cli {
  { path: "opencode", timeout_ms: DISCOVER_TIMEOUT_MS, }
}

///|
/// The URL reported by `opencode service status`, or `ServiceStopped`.
pub async fn Cli::url(self : Cli) -> String raise Error {
  let args = ["service", "status"]
  let stdout = self.exec(args)
  parse_service_status(stdout)
}

///|
/// The password printed by `opencode service get password`.
pub async fn Cli::password(self : Cli) -> String raise Error {
  let args = ["service", "get", "password"]
  let stdout = self.exec(args)
  parse_service_password(stdout)
}

///|
/// What one CLI invocation produced.
pub(all) enum CliOutcome {
  Succeeded(stdout~ : String)
  Failed(stdout~ : String, stderr~ : String, reason~ : String)
  Missing
  TimedOut
}

///|
async fn Cli::exec(self : Cli, args : Array[String]) -> String raise Error {
  let outcome = self.invoke(args)
  cli_result(args, outcome)
}

///|
async fn Cli::invoke(self : Cli, args : Array[String]) -> CliOutcome {
  // PATH lookup and execution share one deadline: a lookup on a slow mounted
  // directory must not outlive the 10s budget.
  let run = async fn() -> CliOutcome {
    let exe = match self.locate() {
      Some(path) => path
      None => return Missing
    }
    invoke_once(exe, args)
  }
  let result = @async.with_timeout_opt(self.timeout_ms, run)
  match result {
    Some(outcome) => outcome
    None => TimedOut
  }
}

///|
/// The executable for this CLI: an explicit path when it contains a slash,
/// otherwise a `PATH` lookup.
async fn Cli::locate(self : Cli) -> String? {
  if self.path.contains_char('/') {
    let present = @fs.exists(self.path) catch { _ => false }
    if present {
      Some(self.path)
    } else {
      None
    }
  } else {
    look_path(self.path, @env.get_env_var("PATH").unwrap_or(""))
  }
}

///|
/// Run the executable once, capturing both streams.
async fn invoke_once(exe : String, args : Array[String]) -> CliOutcome {
  let (r_out, w_out) = @process.read_from_process() catch {
    e => return Failed(stdout="", stderr="", reason=error_message(e))
  }
  defer r_out.close()
  let (r_err, w_err) = @process.read_from_process() catch {
    e => {
      w_out.close()
      return Failed(stdout="", stderr="", reason=error_message(e))
    }
  }
  defer r_err.close()
  let mut spawn_error : String? = None
  let captured : (Int32, Bytes, Bytes) = @async.with_task_group(async fn(group) {
    let code = group.spawn(async fn() -> Int32 {
      let spawned : Int32? = try {
        Some(
          @process.run(
            exe,
            args,
            stdout=w_out,
            stderr=w_err,
            cancel_handler=@process.hard_cancel(),
          ),
        )
      } catch {
        e => {
          spawn_error = Some(error_message(e))
          None
        }
      }
      match spawned {
        Some(value) => value
        None => -1
      }
    })
    let out = group.spawn(async fn() { read_capped(r_out) })
    let err = group.spawn(async fn() { read_capped(r_err) })
    let status = code.wait()
    (status, out.wait(), err.wait())
  })
  let (status, stdout_bytes, stderr_bytes) = captured
  let stdout = @utf8.decode_lossy(stdout_bytes)
  let stderr = @utf8.decode_lossy(stderr_bytes)
  if status == 0 {
    Succeeded(stdout~)
  } else if status < 0 {
    // A negative status is a signal, unless the launch itself failed: then the
    // underlying error is the useful detail.
    let reason = match spawn_error {
      Some(message) => message
      None => "signal: " + (0 - status).to_string()
    }
    Failed(stdout~, stderr~, reason~)
  } else {
    Failed(stdout~, stderr~, reason="exit status " + status.to_string())
  }
}

///|
/// Read a process pipe, keeping at most `MAX_CLI_OUTPUT` bytes but draining the
/// rest so the child never blocks on a full pipe.
async fn read_capped(reader : &@io.Reader) -> Bytes {
  let kept : Array[Byte] = []
  for ;; {
    let chunk = reader.read_some(max_len=8192) catch { _ => break }
    match chunk {
      None => break
      Some(bytes) =>
        for i = 0; i < bytes.length(); i = i + 1 {
          if kept.length() < MAX_CLI_OUTPUT {
            kept.push(bytes[i])
          }
        }
    }
  }
  FixedArray::from_array(kept).unsafe_reinterpret_as_bytes()
}

///|
/// Resolve a bare command name on `search` (`:`-separated directories, where
/// an empty entry means the current directory), keeping only a regular,
/// executable file.
pub async fn look_path(name : String, search : String) -> String? {
  for entry in search.split(":") {
    let dir = entry.to_owned()
    // Go refuses to run a `PATH` hit found through a relative entry (ErrDot);
    // skipping it keeps a cwd binary from being executed.
    if dir.length() == 0 || !dir.has_prefix("/") {
      continue
    }
    let candidate = if dir == "/" {
      "/" + name
    } else {
      dir + "/" + name
    }
    let kind = @fs.kind(candidate) catch { _ => continue }
    if kind != @fs.FileKind::Regular {
      continue
    }
    let executable = @fs.can_execute(candidate) catch { _ => false }
    if executable {
      return Some(candidate)
    }
  }
  None
}

///|
/// Render one CLI outcome, or return the stdout to parse. A non-zero exit
/// never reaches the parser.
pub fn cli_result(args : Array[String], outcome : CliOutcome) -> String raise Error {
  match outcome {
    Succeeded(stdout~) => stdout
    Missing =>
      raise Failure(
        "opencode: the opencode CLI is not installed: install OpenCode or set GILIR_OPENCODE_URL and OPENCODE_PASSWORD",
      )
    TimedOut => raise Failure("opencode: the opencode CLI did not respond in time")
    Failed(stdout~, stderr~, reason~) => {
      let mut detail = first_line(stderr)
      if detail.length() == 0 {
        detail = first_line(stdout)
      }
      if detail.length() == 0 {
        detail = reason
      }
      raise Failure(
        "opencode: opencode " +
        args.join(" ") +
        " failed: " +
        truncate_bytes(detail, 200),
      )
    }
  }
}

///|
/// The first non-blank line of `text`.
fn first_line(text : String) -> String {
  for line in text.split("\n") {
    let trimmed = line.trim().to_owned()
    if trimmed.length() > 0 {
      return trimmed
    }
  }
  ""
}

///|
/// Accept the documented single-line output (`<url>` or `stopped`) and stay
/// tolerant of extra advisory lines before it.
pub fn parse_service_status(output : String) -> String raise Error {
  let mut stopped = false
  for line in output.split("\n") {
    let trimmed = line.trim().to_owned()
    if trimmed.length() == 0 {
      continue
    }
    let lower = ascii_lower(trimmed)
    if lower == "stopped" || lower.contains("not running") {
      stopped = true
      continue
    }
    if valid_http_url_syntax(trimmed) {
      return trimmed
    }
  }
  if stopped {
    raise ServiceStopped
  }
  raise Failure("opencode: unexpected output from opencode service status")
}

///|
/// Whether a line is a syntactically valid http/https URL with a non-empty
/// authority and a numeric port, as `url.Parse` plus main's scheme/host check
/// require. A malformed candidate is skipped so a later valid line still wins.
pub fn valid_http_url_syntax(text : String) -> Bool {
  for i = 0; i < text.length(); i = i + 1 {
    let code = char_at(text, i).to_int()
    // url.Parse rejects spaces and control characters.
    if code <= 0x20 || code == 0x7F {
      return false
    }
  }
  let lower = ascii_lower(text)
  let rest = if lower.has_prefix("http://") {
    text[7:].to_owned()
  } else if lower.has_prefix("https://") {
    text[8:].to_owned()
  } else {
    return false
  }
  let mut end = rest.length()
  for i = 0; i < rest.length(); i = i + 1 {
    let ch = char_at(rest, i)
    if ch == '/' || ch == '?' || ch == '#' {
      end = i
      break
    }
  }
  let authority = rest[:end].to_owned()
  if authority.length() == 0 {
    return false
  }
  // Strip userinfo, then validate the host and port the way url.Parse does.
  let mut hostport = authority
  let mut at = -1
  for i = 0; i < authority.length(); i = i + 1 {
    if char_at(authority, i) == '@' {
      at = i
    }
  }
  if at >= 0 {
    hostport = authority[at + 1:].to_owned()
  }
  if hostport.length() == 0 {
    return false
  }
  let (host, port) = split_host_port(hostport)
  if port == "invalid" || host.length() == 0 {
    return false
  }
  for i = 0; i < port.length(); i = i + 1 {
    let code = char_at(port, i).to_int()
    if code < '0'.to_int() || code > '9'.to_int() {
      return false
    }
  }
  true
}

///|
/// Require exactly one nonblank line so an advisory line can never be mistaken
/// for the secret.
pub fn parse_service_password(output : String) -> String raise Error {
  let lines : Array[String] = []
  for line in output.split("\n") {
    let trimmed = line.trim().to_owned()
    if trimmed.length() > 0 {
      lines.push(trimmed)
    }
  }
  match lines.length() {
    0 =>
      raise Failure(
        "opencode: opencode service get password printed no password",
      )
    1 => lines[0]
    _ =>
      raise Failure(
        "opencode: opencode service get password printed unexpected output",
      )
  }
}
