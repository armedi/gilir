/// Discovery parsing, CLI invocation and the `Describe` texts.

///|
test "parse_service_status accepts the documented output" {
  let valid : Array[(String, String)] = [
    ("http://127.0.0.1:49374\n", "http://127.0.0.1:49374"),
    ("  https://[::1]:4096  \n", "https://[::1]:4096"),
    ("advisory line\nhttp://127.0.0.1:9\n", "http://127.0.0.1:9"),
    ("http://localhost:49374\r\n", "http://localhost:49374"),
    ("HTTP://127.0.0.1:4096\n", "HTTP://127.0.0.1:4096"),
  ]
  for entry in valid {
    let (raw, want) = entry
    let got = parse_service_status(raw) catch {
      e => "error: " + error_message(e)
    }
    assert_eq(got, want)
  }
}

///|
test "parse_service_status reports a stopped service" {
  for raw in ["stopped\n", "STOPPED", "not running\n", "  service is not running  \n"] {
    let stopped = (() => {
      let _ = parse_service_status(raw)
      false
    })() catch {
      e =>
        match e {
          ServiceStopped => true
          _ => false
        }
    }
    assert_true(stopped)
  }
}

///|
test "parse_service_status rejects anything else" {
  for raw in ["", "\n\n", "something else\n", "127.0.0.1:49374\n", "ftp://127.0.0.1\n", "http://\n"] {
    let message = (() => {
      let _ = parse_service_status(raw)
      ""
    })() catch {
      e =>
        match e {
          ServiceStopped => ""
          _ => error_message(e)
        }
    }
    assert_eq(message, "opencode: unexpected output from opencode service status")
  }
}

///|
test "parse_service_password requires one nonblank line" {
  assert_eq(parse_service_password("s3cret\n") catch { _ => "" }, "s3cret")
  assert_eq(parse_service_password("  s3cret  \r\n\n") catch { _ => "" }, "s3cret")
  assert_eq(
    parse_service_password("") catch { e => error_message(e) },
    "opencode: opencode service get password printed no password",
  )
  assert_eq(
    parse_service_password("\n\n") catch { e => error_message(e) },
    "opencode: opencode service get password printed no password",
  )
  assert_eq(
    parse_service_password("first\nsecond\n") catch { e => error_message(e) },
    "opencode: opencode service get password printed unexpected output",
  )
}

///|
test "cli_result renders each failure" {
  let missing = cli_result(["service", "status"], CliOutcome::Missing) catch {
    e => error_message(e)
  }
  assert_eq(
    missing,
    "opencode: the opencode CLI is not installed: install OpenCode or set GILIR_OPENCODE_URL and OPENCODE_PASSWORD",
  )
  assert_false(missing.contains("exec:"))
  let timed_out = cli_result(["service", "status"], CliOutcome::TimedOut) catch {
    e => error_message(e)
  }
  assert_true(timed_out.contains("did not respond"))
  let multi = cli_result(
    ["service", "get", "password"],
    CliOutcome::Failed(
      stdout="",
      stderr="\nError: Unknown service config key: password\nmore detail\n",
      reason="exit status 1",
    ),
  ) catch {
    e => error_message(e)
  }
  assert_true(multi.contains("Unknown service config key"))
  assert_false(multi.contains("more detail"))
  let fallback = cli_result(
    ["service", "status"],
    CliOutcome::Failed(stdout="http://127.0.0.1:9\n", stderr="", reason="exit status 1"),
  ) catch {
    e => error_message(e)
  }
  assert_true(fallback.contains("http://127.0.0.1:9"))
  let reason_only = cli_result(
    ["service", "status"],
    CliOutcome::Failed(stdout="", stderr="", reason="exit status 1"),
  ) catch {
    e => error_message(e)
  }
  assert_true(reason_only.contains("exit status 1"))
  let long = "x".repeat(300)
  let truncated = cli_result(
    ["service", "status"],
    CliOutcome::Failed(stdout=long, stderr="", reason="exit status 1"),
  ) catch {
    e => error_message(e)
  }
  assert_true(truncated.contains("..."))
  let success = cli_result(["service", "status"], CliOutcome::Succeeded(stdout="ok")) catch {
    _ => ""
  }
  assert_eq(success, "ok")
}

///|
test "a non-zero exit whose stdout looked like a URL is a failure" {
  let message = (() => {
    let stdout = cli_result(
      ["service", "status"],
      CliOutcome::Failed(stdout="http://127.0.0.1:9\n", stderr="", reason="exit status 3"),
    )
    let _ = parse_service_status(stdout)
    ""
  })() catch {
    e => error_message(e)
  }
  assert_true(message.contains("failed"))
  assert_true(message.contains("http://127.0.0.1:9"))
}

///|
test "Describe maps the known failures" {
  assert_eq(describe(Failure("watcher: boom")), "watcher: boom")
  assert_eq(
    describe(ServiceStopped),
    "OpenCode is not running: start it with \"opencode service start\"",
  )
  assert_eq(
    describe(Status(verb="GET", path="/api/info", code=401, tag="", detail="")),
    "cannot authenticate to OpenCode: check OPENCODE_PASSWORD or the managed service password",
  )
  assert_eq(
    describe(Unreachable(verb="GET", path="/api/info", detail="connection refused")),
    "OpenCode is not reachable: the service may not be running",
  )
}

///|
/// Write an executable fake `opencode` that appends its arguments to
/// `<dir>/calls` and prints canned output per subcommand.
async fn write_fake_cli(dir : String, body : String) -> String raise Error {
  let path = dir + "/opencode"
  let script = "#!/bin/sh\n" +
    "printf '%s\\n' \"$*\" >> \"" +
    dir +
    "/calls\"\n" +
    body
  @fs.write_file(path, script)
  @fs.chmod(path, 0o755)
  path
}

///|
/// Read the recorded calls file, one line per invocation.
async fn read_calls(dir : String) -> Array[String] {
  let data = @fs.read_file(dir + "/calls") catch { _ => return [] }
  let text = data.text() catch { _ => "" }
  let lines : Array[String] = []
  for line in text.split("\n") {
    let trimmed = line.trim().to_owned()
    if trimmed.length() > 0 {
      lines.push(trimmed)
    }
  }
  lines
}

///|
async test "the CLI uses the exact subcommands" {
  let dir = @fs.tmpdir(prefix="fake-cli-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  let path = write_fake_cli(
    dir,
    "case \"$*\" in\n" +
    "  'service status') printf '%s\\n' 'http://127.0.0.1:49374' ;;\n" +
    "  'service get password') printf '%s\\n' 'pw123' ;;\n" +
    "esac\n",
  ) catch {
    _ => fail("write fake cli")
  }
  let cli : Cli = { path, timeout_ms: DISCOVER_TIMEOUT_MS }
  assert_eq(cli.url() catch { _ => "" }, "http://127.0.0.1:49374")
  assert_eq(cli.password() catch { _ => "" }, "pw123")
  let calls = read_calls(dir)
  assert_eq(calls.length(), 2)
  assert_eq(calls[0], "service status")
  assert_eq(calls[1], "service get password")
}

///|
async test "the CLI never starts or restarts the service" {
  let dir = @fs.tmpdir(prefix="fake-cli-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  let path = write_fake_cli(
    dir,
    "case \"$*\" in\n" +
    "  'service status') printf '%s\\n' 'stopped' ;;\n" +
    "  'service get password') printf '%s\\n' 'pw' ;;\n" +
    "esac\n",
  ) catch {
    _ => fail("write fake cli")
  }
  let cli : Cli = { path, timeout_ms: DISCOVER_TIMEOUT_MS }
  let _ = cli.url() catch { _ => "" }
  let _ = cli.password() catch { _ => "" }
  for call in read_calls(dir) {
    assert_false(call.contains("service start"))
    assert_false(call.contains("service restart"))
  }
}

///|
async test "a non-zero exit is a failure even when stdout held a URL" {
  let dir = @fs.tmpdir(prefix="fake-cli-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  let path = write_fake_cli(
    dir,
    "printf '%s\\n' 'http://127.0.0.1:9'\nexit 3\n",
  ) catch {
    _ => fail("write fake cli")
  }
  let cli : Cli = { path, timeout_ms: DISCOVER_TIMEOUT_MS }
  let message = cli.url() catch { e => error_message(e) }
  assert_true(message.contains("failed"))
  // The detail is the first stdout line, which looks like a URL but came from a
  // failing command; the exit status is what names the failure.
  assert_true(message.contains("http://127.0.0.1:9"))
}

///|
async test "the CLI timeout is reported" {
  let dir = @fs.tmpdir(prefix="fake-cli-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  let path = write_fake_cli(dir, "sleep 30\n") catch {
    _ => fail("write fake cli")
  }
  // A whole second leaves margin for spawning the shell under a loaded test
  // run; the command itself sleeps far longer, so a timeout is unambiguous.
  let cli : Cli = { path, timeout_ms: 1000 }
  let message = cli.url() catch { e => error_message(e) }
  assert_true(message.contains("did not respond in time"))
}

///|
async test "a missing binary is actionable" {
  let cli : Cli = { path: "/nonexistent/opencode", timeout_ms: 1000 }
  let message = cli.url() catch { e => error_message(e) }
  assert_true(message.contains("opencode CLI is not installed"))
}

///|
test "a malformed candidate URL does not hide a later valid one" {
  let output = "http://127.0.0.1:12x\nhttp://127.0.0.1:9\n"
  assert_eq(
    parse_service_status(output) catch { _ => "error" },
    "http://127.0.0.1:9",
  )
  // A bare scheme is not a URL either.
  let output = "http://\nhttps://[::1]:4096\n"
  assert_eq(
    parse_service_status(output) catch { _ => "error" },
    "https://[::1]:4096",
  )
}

///|
async test "a relative PATH entry is not executed" {
  let dir = @fs.tmpdir(prefix="fake-path-rel-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  @fs.write_file(dir + "/opencode", "#!/bin/sh\n")
  @fs.chmod(dir + "/opencode", 0o755)
  // The same directory found through a relative entry is skipped.
  assert_eq(look_path("opencode", dir), Some(dir + "/opencode"))
  let parent = dir + "/.."
  assert_eq(look_path("opencode", parent), None)
  assert_eq(look_path("opencode", ""), None)
}

///|
async test "a launch failure keeps its own detail" {
  let dir = @fs.tmpdir(prefix="fake-cli-bad-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  // A missing interpreter makes the launch itself fail.
  let path = write_fake_cli_plain(dir, "#!/nonexistent/interpreter\n") catch {
    _ => fail("write")
  }
  let cli : Cli = { path, timeout_ms: 2000 }
  let message = cli.url() catch { e => error_message(e) }
  assert_false(message.contains("signal:"))
  assert_true(message.contains("failed"))
}

///|
async test "repeated invocations drain both pipes" {
  let dir = @fs.tmpdir(prefix="fake-cli-chatty-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  // Each run writes far more than a pipe buffer to both streams.
  let path = write_fake_cli_plain(
    dir,
    "#!/bin/sh\ni=0\nwhile [ $i -lt 2000 ]; do echo advisory-line-$i; echo err-line-$i >&2; i=$((i+1)); done\necho 'http://127.0.0.1:9'\n",
  ) catch {
    _ => fail("write")
  }
  let cli : Cli = { path, timeout_ms: 5000 }
  for i = 0; i < 20; i = i + 1 {
    let url = cli.url() catch { e => fail(error_message(e)) }
    assert_eq(url, "http://127.0.0.1:9")
  }
}

///|
async fn write_fake_cli_plain(dir : String, body : String) -> String raise Error {
  let path = dir + "/opencode"
  @fs.write_file(path, body)
  @fs.chmod(path, 0o755)
  path
}

///|
async test "look_path finds an executable and skips a plain file" {
  let dir = @fs.tmpdir(prefix="fake-path-")
  let cleanup = () => {
    @fs.rmdir(dir, recursive=true) catch { _ => () }
  }
  defer cleanup()
  @fs.write_file(dir + "/opencode", "#!/bin/sh\n")
  // Not executable yet: not found.
  assert_eq(look_path("opencode", dir), None)
  @fs.chmod(dir + "/opencode", 0o755)
  assert_eq(look_path("opencode", dir), Some(dir + "/opencode"))
  // A different directory wins when it comes first.
  let other = @fs.tmpdir(prefix="fake-path-")
  let cleanup_other = () => {
    @fs.rmdir(other, recursive=true) catch { _ => () }
  }
  defer cleanup_other()
  @fs.write_file(other + "/opencode", "#!/bin/sh\n")
  @fs.chmod(other + "/opencode", 0o755)
  assert_eq(look_path("opencode", other + ":" + dir), Some(other + "/opencode"))
  assert_eq(look_path("missing", dir), None)
}
