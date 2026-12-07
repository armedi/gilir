///|
/// End-to-end tests of one self-update against an in-process fake release
/// server, from the eligibility gate through the rename. Every case starts from
/// a copied stub binary, so nothing here can touch a real install.
///
/// The fixture serves the port's layout: `<base>/VERSION`, `<base>/SHA256SUMS`
/// and `<base>/<asset>`, with a redirect from the `latest/download` base to the
/// pinned tag directory, so the redirect path is exercised too.

///|
struct Fixture {
  version : String
  asset : String
  mut body : String
  mut sums : String
  /// Status overrides for the refusal tests; 0 means "serve normally".
  asset_status : Int
  /// Send the asset headers but never the body, so a download stalls.
  mut stall_body : Bool
  mut sums_status : Int
  version_status : Int
  /// Set once any request arrives, so a read-only or gated command can prove
  /// it never asked the network anything.
  mut requests : Int
  paths : Array[String]
}

///|
fn checksum_line(body : String, asset : String) -> String {
  hex(@crypto.sha256(@utf8.encode(body))) + "  " + asset + "\n"
}

///|
/// The asset is a shell script answering `--version`, so the real smoke test
/// runs without a build step.
fn release_script(version : String) -> String {
  "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'gilir " +
  version +
  "'; exit 0; fi\necho stub\n"
}

///|
fn fixture_for(version : String, asset : String) -> Fixture {
  let body = release_script(version)
  {
    version,
    asset,
    body,
    sums: checksum_line(body, asset),
    asset_status: 0,
    stall_body: false,
    sums_status: 0,
    version_status: 0,
    requests: 0,
    paths: [],
  }
}

///|
/// Run a fake release server on a loopback port for the duration of `body`.
async fn with_release_server(
  fixture : Fixture,
  body : async (String) -> Unit,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let port = server.addr.port()
  @async.with_task_group(async fn(group) {
    group.spawn_bg(no_wait=true, async fn() {
      server.run_forever(async fn(request, _body, conn) {
        fixture.requests = fixture.requests + 1
        fixture.paths.push(request.path)
        let path = request.path
        // The latest base redirects to the pinned tag directory, the way a
        // real release does, so every download exercises redirect resolution.
        let latest_prefix = "/releases/latest/download/"
        let tag_prefix = "/releases/download/v" + fixture.version + "/"
        if path.has_prefix(latest_prefix) {
          conn
          ..send_response(
            302, "Found",
            extra_headers={
              "Location": tag_prefix + path[latest_prefix.length():].to_owned(),
            },
          )
          .end_response()
          return
        }
        if path == tag_prefix + "VERSION" {
          if fixture.version_status != 0 {
            conn..send_response(fixture.version_status, "Status").end_response()
            return
          }
          conn.send_response(200, "OK")
          conn.write(fixture.version + "\n")
          conn.end_response()
          return
        }
        if path == tag_prefix + "SHA256SUMS" {
          if fixture.sums_status != 0 {
            conn..send_response(fixture.sums_status, "Status").end_response()
            return
          }
          conn.send_response(200, "OK")
          conn.write(fixture.sums)
          conn.end_response()
          return
        }
        if path == tag_prefix + fixture.asset {
          if fixture.asset_status != 0 {
            conn..send_response(fixture.asset_status, "Status").end_response()
            return
          }
          if fixture.stall_body {
            // Promise a body, send nothing, and keep the connection open so
            // the client waits until its own timeout fires.
            conn.send_response(200, "OK", extra_headers={
              "Content-Length": "1048576",
            })
            conn.flush()
            @async.sleep(30000)
            return
          }
          conn.send_response(200, "OK")
          conn.write(fixture.body)
          conn.end_response()
          return
        }
        conn..send_response(404, "Not Found").end_response()
      })
    })
    body("http://127.0.0.1:\{port}/releases/latest/download")
  })
}

///|
fn test_deps(
  base : String,
  executable : String,
  display : String,
  stamped : String,
) -> Deps {
  {
    env: {
      os: "linux",
      arch: "x64",
      display,
      stamped,
      npm_marker: false,
      executable,
      cache_root: "",
    },
    origin: { base, https_only: false, allow_http: true },
    asset_override: None,
    lock_dir: dynamic_lock_dir(),
    smoke_test: async fn(path) { run_version(path, SMOKE_TIMEOUT_MS) },
    dir_writable: fn(_dir) { true },
    probe_service: fn() { false },
  }
}

///|
fn dynamic_lock_dir() -> String {
  match @env.get_env_var("TMPDIR") {
    Some(value) if value.length() > 0 => value
    _ => "/tmp"
  }
}

///|
/// A copied stub binary in a private directory plus the directory that must
/// stay free of staging leftovers.
async fn install_target(version : String) -> (String, String) {
  let dir = @fs.tmpdir(prefix="gilir-update-") catch { _ => panic() }
  let path = dir + "/gilir"
  @fs.write_file(
    path,
    "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'gilir " +
    version +
    "'; fi\n",
    permission=0o755,
  ) catch {
    _ => panic()
  }
  (dir, path)
}

///|
async fn staging_leftovers(dir : String) -> Array[String] {
  let entries = @fs.readdir(dir, include_hidden=true) catch { _ => [] }
  let leftovers : Array[String] = []
  for entry in entries {
    if entry.has_prefix(".gilir-self-update-") {
      leftovers.push(entry)
    }
  }
  leftovers
}

///|
async fn read_text(path : String) -> String {
  @fs.read_file(path).text() catch { _ => "" }
}

///|
async fn cleanup_dir(dir : String) -> Unit {
  @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
}

///|
/// The message of a raised protocol error. A caught `Error` prints as its
/// constructor name, so the message has to be taken out explicitly.
fn message_of(error : Error) -> String {
  match error {
    @protocol.NotFound(message)
    | @protocol.Invalid(message)
    | @protocol.Conflict(message)
    | @protocol.Internal(message)
    | @protocol.Refused(message~, ..) => message
    _ => error.to_string()
  }
}

///|
fn result_field(value : @json.Json, key : String) -> @json.Json {
  match value {
    @json.Json::Object(fields) => fields.get(key).unwrap_or(@json.Json::null())
    _ => @json.Json::null()
  }
}

///|
fn result_string(value : @json.Json, key : String) -> String {
  match result_field(value, key) {
    @json.Json::String(text) => text
    _ => ""
  }
}

///|
fn result_bool(value : @json.Json, key : String) -> Bool {
  match result_field(value, key) {
    @json.Json::True => true
    _ => false
  }
}

///|
fn result_has(value : @json.Json, key : String) -> Bool {
  match value {
    @json.Json::Object(fields) => fields.get(key) is Some(_)
    _ => false
  }
}

///|
/// A real update replaces the copied binary atomically, reports the resolved
/// path, and leaves no staging directory behind.
async test "an update replaces the binary atomically" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let value = self_update(false, None, deps) catch { _ => panic() }
    assert_true(result_bool(value, "updated"))
    assert_true(result_bool(value, "update_available"))
    assert_true(result_bool(value, "can_self_update"))
    assert_eq(result_string(value, "target"), "0.6.0")
    assert_eq(result_string(value, "path"), @fs.realpath(path) catch { _ => "" })
    let installed = read_text(path)
    assert_true(installed.contains("gilir 0.6.0"))
    let leftovers = staging_leftovers(dir)
    assert_eq(leftovers.length(), 0)
    // The replacement is executable.
    assert_true(@fs.can_execute(path))
  })
}

///|
/// An up-to-date binary is a no-op: it never fetches the checksum or the asset,
/// and the file is untouched.
async test "an up-to-date install is a no-op" {
  let (dir, path) = install_target("0.6.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.6.0", "0.6.0")
    let value = self_update(false, None, deps) catch { _ => panic() }
    assert_false(result_bool(value, "updated"))
    assert_false(result_bool(value, "update_available"))
    assert_eq(read_text(path), before)
    for requested in fixture.paths {
      assert_false(requested.contains("/SHA256SUMS"))
    }
  })
}

///|
async test "an implicit update never downgrades" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let fixture = fixture_for("0.4.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    // A local binary ahead of the latest release: the latest is not newer, so
    // an unpinned update must not move it backwards.
    let deps = test_deps(base, path, "0.9.0", "0.9.0")
    let value = self_update(false, None, deps) catch { _ => panic() }
    assert_false(result_bool(value, "updated"))
    assert_eq(read_text(path), before)
  })
}

///|
/// The on-disk version wins over the startup version: a binary already replaced
/// by another run is read from the file, not remembered from this process.
async test "the installed version is re-read under the lock" {
  let (dir, path) = install_target("0.6.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  // The process still thinks it is 0.5.0, but the file already reports 0.6.0,
  // and the latest release is 0.5.5: newer than the startup version but older
  // than the file. Reading the file is what stops a downgrade here.
  let fixture = fixture_for("0.5.5", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let value = self_update(false, None, deps) catch { _ => panic() }
    assert_false(result_bool(value, "updated"))
    assert_eq(result_string(value, "current"), "0.6.0")
    assert_eq(read_text(path), before)
  })
}

///|
/// An explicit target may move backwards: that is how a rollback works.
async test "an explicit version allows a rollback" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.4.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let value = self_update(false, Some("v0.4.0"), deps) catch { _ => panic() }
    assert_true(result_bool(value, "updated"))
    assert_false(result_bool(value, "update_available"))
    assert_true(read_text(path).contains("gilir 0.4.0"))
  })
}

///|
async test "an explicit same version is a no-op" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let fixture = fixture_for("0.5.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let value = self_update(false, Some("0.5.0"), deps) catch { _ => panic() }
    assert_false(result_bool(value, "updated"))
    assert_eq(read_text(path), before)
  })
}

///|
/// A missing SHA256SUMS is a different failure from a checksum mismatch, and
/// neither replaces the binary.
async test "checksum failures leave the install alone" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let missing = fixture_for("0.6.0", "gilir-linux-x64")
  missing.sums_status = 404
  with_release_server(missing, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let failed = try {
      let _ = self_update(false, None, deps)
      false
    } catch {
      error => {
        message_of(error).contains("SHA256SUMS")
      }
    }
    assert_true(failed)
    assert_eq(read_text(path), before)
    assert_eq(staging_leftovers(dir).length(), 0)
  })

  let mismatched = fixture_for("0.6.0", "gilir-linux-x64")
  mismatched.sums = "0000000000000000000000000000000000000000000000000000000000000000  gilir-linux-x64\n"
  with_release_server(mismatched, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let failed = try {
      let _ = self_update(false, None, deps)
      false
    } catch {
      error => {
        message_of(error).contains("checksum mismatch")
      }
    }
    assert_true(failed)
    assert_eq(read_text(path), before)
    assert_eq(staging_leftovers(dir).length(), 0)
  })
}

///|
/// A downloaded binary that reports the wrong version, or does not run, must
/// never land on disk.
async test "a bad staged binary is rejected" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let wrong = fixture_for("0.6.0", "gilir-linux-x64")
  wrong.body = "#!/bin/sh\necho 'gilir 0.0.1'\n"
  wrong.sums = checksum_line(wrong.body, wrong.asset)
  with_release_server(wrong, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let failed = try {
      let _ = self_update(false, None, deps)
      false
    } catch {
      error => {
        message_of(error).contains("reports")
      }
    }
    assert_true(failed)
    assert_eq(read_text(path), before)
    assert_eq(staging_leftovers(dir).length(), 0)
  })

  let broken = fixture_for("0.6.0", "gilir-linux-x64")
  broken.body = "#!/bin/sh\nexit 3\n"
  broken.sums = checksum_line(broken.body, broken.asset)
  with_release_server(broken, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let message = try {
      let _ = self_update(false, None, deps)
      ""
    } catch {
      error => message_of(error)
    }
    // The reason survives: an exit status, not just the constructor name and
    // not a claim that the child timed out.
    assert_true(message.contains("does not run"))
    assert_true(message.contains("exit status 3"), msg=message)
    assert_false(message.contains("timed out"), msg=message)
    assert_eq(read_text(path), before)
    assert_eq(staging_leftovers(dir).length(), 0)
  })
}

///|
/// Two overlapping updates must not race. A held lock refuses the second run
/// before it downloads anything.
async test "a second concurrent update is refused" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let resolved = @fs.realpath(path) catch { _ => path }
    let lock_path = self_update_lock_path(deps.lock_dir, resolved)
    let holder = @fs.open(
      lock_path,
      mode=@fs.Mode::ReadWrite,
      create_mode=@fs.CreateMode::OpenOrCreate,
      permission=0o600,
    ) catch {
      _ => panic()
    }
    let locked = holder.try_lock(@fs.Lock::Exclusive) catch { _ => false }
    assert_true(locked)
    let refused = try {
      let _ = self_update(false, None, deps)
      false
    } catch {
      error => {
        message_of(error).contains("already running")
      }
    }
    holder.close()
    assert_true(refused)
    assert_eq(read_text(path), before)
    assert_eq(staging_leftovers(dir).length(), 0)
  })
}

///|
/// A build that cannot replace itself is refused before any network access, and
/// the refusal still carries the result shape and its reason.
async test "an ineligible build is refused before any request" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "dev", "")
    let refused = try {
      let _ = self_update(false, None, deps)
      panic()
    } catch {
      @protocol.Refused(result~, message~) => (result, message)
      _ => panic()
    }
    let (result, message) = refused
    assert_false(result_bool(result, "can_self_update"))
    assert_false(result_bool(result, "updated"))
    assert_true(message.contains("install.sh"))
    assert_eq(fixture.requests, 0)
  })
}

///|
/// `--check` is permissive and read-only: it resolves the metadata only, never
/// the asset or the checksum, and it explains a build it cannot order.
async test "check is read-only and explains a local build" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let before = read_text(path)
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let value = self_update(true, None, deps) catch { _ => panic() }
    assert_eq(result_string(value, "target"), "0.6.0")
    assert_true(result_bool(value, "update_available"))
    assert_false(result_bool(value, "updated"))
    assert_eq(read_text(path), before)
    // A read-only check resolves metadata only: the redirect plus the final
    // VERSION, never SHA256SUMS or the asset.
    assert_eq(fixture.paths.length(), 2)
    for requested in fixture.paths {
      assert_true(requested.has_suffix("/VERSION"))
    }
  })

  let local_build = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(local_build, async fn(base) {
    let deps = test_deps(base, path, "dev", "")
    let value = self_update(true, None, deps) catch { _ => panic() }
    assert_eq(result_string(value, "target"), "0.6.0")
    assert_false(result_bool(value, "update_available"))
    assert_false(result_bool(value, "can_self_update"))
    // The gate already explained why this build is not a release, so the
    // specific hint wins over the generic "--check cannot tell" one.
    assert_true(result_string(value, "hint").contains("install.sh"))
  })
}

///|
/// `service_running` appears only after an update that a live service can hold.
async test "service_running appears only when a service keeps the old binary" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let mut deps = test_deps(base, path, "0.5.0", "0.5.0")
    deps = { ..deps, probe_service: fn() { true } }
    let value = self_update(false, None, deps) catch { _ => panic() }
    assert_true(result_bool(value, "updated"))
    assert_true(result_has(value, "service_running"))
    assert_eq(
      value.stringify(),
      "{\"current\":\"0.5.0\",\"target\":\"0.6.0\",\"update_available\":true,\"updated\":true,\"can_self_update\":true,\"path\":\"" +
      (@fs.realpath(path) catch { _ => "" }) +
      "\",\"service_running\":true}",
    )
  })
}

///|
/// A symlinked install replaces the resolved file and leaves the link alone.
async test "a symlinked install replaces its target, not the link" {
  let dir = @fs.tmpdir(prefix="gilir-update-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let real_dir = dir + "/real"
  @fs.mkdir(real_dir, permission=0o755, recursive=true, allow_exist=true) catch {
    _ => panic()
  }
  let real = real_dir + "/gilir"
  @fs.write_file(
    real,
    "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'gilir 0.5.0'; fi\n",
    permission=0o755,
  ) catch {
    _ => panic()
  }
  let link = dir + "/gilir"
  let linked = try {
    @fs.symlink(target=real, link)
    true
  } catch {
    _ => false
  }
  if linked {
    let fixture = fixture_for("0.6.0", "gilir-linux-x64")
    with_release_server(fixture, async fn(base) {
      let deps = test_deps(base, link, "0.5.0", "0.5.0")
      let value = self_update(false, None, deps) catch { _ => panic() }
      assert_true(result_bool(value, "updated"))
      // The link is still a symlink, and the real file is the new release.
      let kind = @fs.kind(link, follow_symlink=false) catch {
        _ => @fs.FileKind::Unknown
      }
      assert_eq(kind, @fs.FileKind::SymLink)
      assert_true(read_text(real).contains("gilir 0.6.0"))
    })
  }
}

///|
/// The download cap is enforced while streaming and detected one byte over,
/// not by buffering the whole body first. `stage_binary` takes the cap as an
/// argument so this runs against a small limit instead of 128 MiB.
async test "the streamed download stops one byte past its cap" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  let body = String::repeat("x", 4096)
  fixture.body = body
  fixture.sums = checksum_line(fixture.body, fixture.asset)
  with_release_server(fixture, async fn(base) {
    let origin = { base, https_only: false, allow_http: true }
    let tag_base = base[:base.length() - "/latest/download".length()].to_owned() +
      "/download/v0.6.0"
    // Exactly the cap is allowed.
    let exact = try {
      let staged = stage_binary(
        origin, tag_base, fixture.asset, path,
        checksum_line(fixture.body, fixture.asset).split(" ").to_array()[0].to_owned(),
        body.length().to_int64(),
        DOWNLOAD_TIMEOUT_MS,
      )
      @fs.rmdir(staged.dir, recursive=true, allow_missing=true) catch {
        _ => ()
      }
      true
    } catch {
      _ => false
    }
    assert_true(exact)
    // One byte over is refused, and names the limit.
    let over = try {
      let _ = stage_binary(
        origin, tag_base, fixture.asset, path, "unused",
        body.length().to_int64() - 1L,
        DOWNLOAD_TIMEOUT_MS,
      )
      ""
    } catch {
      error => message_of(error)
    }
    assert_true(over.contains("larger than"))
    assert_eq(staging_leftovers(dir).length(), 0)
  })
}

///|
/// The canned version read is bounded and keeps its reason. A child that never
/// exits times out, a flood of output is capped, and a program that cannot run
/// reports why instead of a timeout.
async test "the smoke test is bounded and keeps its reason" {
  let dir = @fs.tmpdir(prefix="gilir-smoke-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })

  // A child that never exits is killed by the timeout.
  let hang = dir + "/hang"
  @fs.write_file(hang, "#!/bin/sh\nsleep 30\n", permission=0o755) catch {
    _ => panic()
  }
  let timeout_message = try {
    let _ = run_version(hang, 200)
    ""
  } catch {
    error => message_of(error)
  }
  assert_true(timeout_message.contains("timed out"), msg=timeout_message)

  // A flood of output is kept only up to the cap.
  let flood = dir + "/flood"
  @fs.write_file(
    flood,
    "#!/bin/sh\nprintf 'gilir '; yes aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa | head -c 100000\n",
    permission=0o755,
  ) catch {
    _ => panic()
  }
  let reported = run_version(flood, SMOKE_TIMEOUT_MS) catch { _ => "" }
  assert_true(reported.length() <= SMOKE_OUTPUT_CAP + 16)

  // A non-zero exit reports the status, not a timeout.
  let fail = dir + "/fail"
  @fs.write_file(fail, "#!/bin/sh\nexit 7\n", permission=0o755) catch {
    _ => panic()
  }
  let status_message = try {
    let _ = run_version(fail, SMOKE_TIMEOUT_MS)
    ""
  } catch {
    error => message_of(error)
  }
  assert_true(status_message.contains("exit status 7"), msg=status_message)
  assert_false(status_message.contains("timed out"), msg=status_message)
}

///|
/// A download that stalls mid-body is bounded by the download timeout and says
/// so, instead of hanging. The timeout is an argument so the test uses a
/// fraction of a second rather than five minutes.
async test "a stalled download times out and cleans up" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  fixture.stall_body = true
  with_release_server(fixture, async fn(base) {
    let origin = { base, https_only: false, allow_http: true }
    let tag_base = base[:base.length() - "/latest/download".length()].to_owned() +
      "/download/v0.6.0"
    let message = try {
      let _ = stage_binary(
        origin, tag_base, fixture.asset, path, "unused", MAX_ASSET_BYTES, 300,
      )
      ""
    } catch {
      error => message_of(error)
    }
    // The timeout names the reason, not a bare "download failed".
    assert_true(message.contains("timed out"), msg=message)
    assert_eq(staging_leftovers(dir).length(), 0)
  })
}

///|
/// An oversized SHA256SUMS reports the parser's size message for any size past
/// the cap, not an asset-download message. `fetch_checksum` is called directly
/// so the assertion is about the manifest, not the update flow.
async test "an oversized SHA256SUMS keeps its own message" {
  // Every size past the cap, not just one byte over, must reach the parser's
  // message. The sizes are the cap, the cap + 1, the cap + 2 and a few KiB.
  for excess in [1, 2, 4096] {
    let fixture = fixture_for("0.6.0", "gilir-linux-x64")
    fixture.sums = "0".repeat(MAX_CHECKSUM_BYTES + excess)
    with_release_server(fixture, async fn(base) {
      let origin = { base, https_only: false, allow_http: true }
      let tag_base = base[:base.length() - "/latest/download".length()].to_owned() +
        "/download/v0.6.0"
      let message = try {
        let _ = fetch_checksum(origin, tag_base, "0.6.0", fixture.asset)
        ""
      } catch {
        error => message_of(error)
      }
      assert_true(message.contains("larger than expected"), msg=message)
      // The asset-download wording must not leak into a manifest error.
      assert_false(message.contains("release asset"), msg=message)
    })
  }
}

///|
/// A failed download leaves no staging directory beside the install. The
/// staging directory is private and its cleanup runs even on cancellation, so
/// a Ctrl-C during the download cannot strand a half-written binary.
async test "a failed staging attempt removes its partial download" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = { ..fixture_for("0.6.0", "gilir-linux-x64"), asset_status: 500 }
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let outcome = try {
      Ok(self_update(false, None, deps))
    } catch {
      error => Err(message_of(error))
    }
    match outcome {
      Ok(_) => fail("a failed download must not succeed")
      Err(message) => assert_true(message.contains("HTTP 500"), msg=message)
    }
    assert_eq(staging_leftovers(dir), [])
  })
}

///|
/// A successful update keeps the renamed target and removes the staging
/// directory that held the download.
async test "a successful update leaves only the renamed target" {
  let (dir, path) = install_target("0.5.0")
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let fixture = fixture_for("0.6.0", "gilir-linux-x64")
  with_release_server(fixture, async fn(base) {
    let deps = test_deps(base, path, "0.5.0", "0.5.0")
    let value = self_update(false, None, deps) catch { _ => panic() }
    assert_true(result_bool(value, "updated"))
    assert_true(@fs.exists(path) catch { _ => false })
    assert_eq(staging_leftovers(dir), [])
  })
}
