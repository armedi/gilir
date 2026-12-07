///|
/// Tests for the eligibility gate: which builds may replace themselves, and
/// the exact reason a refusal gives. Every case builds the environment
/// explicitly, so none depends on where the test runs.

///|
fn test_env(
  os : String,
  arch : String,
  display : String,
  stamped : String,
  executable : String,
) -> InstallEnv {
  {
    os,
    arch,
    display,
    stamped,
    npm_marker: false,
    executable,
    cache_root: "",
  }
}

///|
let writable : async (String) -> Bool = fn(_dir) { true }

///|
let read_only : async (String) -> Bool = fn(_dir) { false }

///|
/// The supported platforms map to the port's asset names, and nothing else is
/// published.
test "release assets follow the port's platform table" {
  assert_eq(release_asset("linux", "x64").unwrap(), "gilir-linux-x64")
  assert_eq(release_asset("linux", "arm64").unwrap(), "gilir-linux-arm64")
  assert_eq(release_asset("macos", "arm64").unwrap(), "gilir-macos-arm64")
  assert_true(release_asset("macos", "x64") is None)
  assert_true(release_asset("windows", "x64") is None)
}

///|
test "platform names normalize from uname and Go spellings" {
  assert_eq(normalize_os("Darwin"), "macos")
  assert_eq(normalize_os("Linux"), "linux")
  assert_eq(normalize_os("MINGW64_NT-10.0"), "windows")
  assert_eq(normalize_arch("x86_64"), "x64")
  assert_eq(normalize_arch("amd64"), "x64")
  assert_eq(normalize_arch("aarch64"), "arm64")
  assert_eq(normalize_arch("arm64"), "arm64")
  assert_eq(normalize_arch("riscv64"), "riscv64")
}

///|
/// A release build on a published platform is eligible, and the path it would
/// replace is the resolved real file.
async test "an eligible install resolves its real path" {
  let dir = @fs.tmpdir(prefix="gilir-gate-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let target = dir + "/gilir"
  @fs.write_file(target, "#!/bin/sh\n", permission=0o755) catch { _ => panic() }
  let state = classify_install(
    test_env("linux", "x64", "0.5.0", "0.5.0", target), writable,
  )
  assert_true(state.can_self_update)
  assert_eq(state.hint, "")
  assert_eq(state.asset, "gilir-linux-x64")
  assert_eq(state.path, @fs.realpath(target) catch { _ => "" })
  assert_eq(state.is_release, true)
  assert_true(state.current is Some(_))
}

///|
/// Every refusal names its reason, and every one happens before any network
/// access because the gate reads only local state.
async test "ineligible installs carry a precise hint" {
  let dir = @fs.tmpdir(prefix="gilir-gate-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let target = dir + "/gilir"
  @fs.write_file(target, "#!/bin/sh\n", permission=0o755) catch { _ => panic() }

  let cases : Array[(InstallEnv, String)] = [
    (
      test_env("windows", "x64", "0.5.0", "0.5.0", target),
      "not available on Windows",
    ),
    (
      test_env("freebsd", "x64", "0.5.0", "0.5.0", target),
      "not supported on freebsd",
    ),
    (
      test_env("linux", "riscv64", "0.5.0", "0.5.0", target),
      "no prebuilt binary for linux/riscv64",
    ),
    (
      test_env("macos", "x64", "0.5.0", "0.5.0", target),
      "no prebuilt binary for macos/x64",
    ),
    (
      test_env("linux", "x64", "dev", "", target),
      "self-update only applies to release binaries",
    ),
    (
      test_env("linux", "x64", "0.5.0+dirty", "0.5.0+dirty", target),
      "self-update only applies to release binaries",
    ),
    (
      test_env(
        "linux", "x64", "0.4.2-0.20261205051303-82debe0466b8",
        "0.4.2-0.20261205051303-82debe0466b8", target,
      ),
      "self-update only applies to release binaries",
    ),
  ]
  for (env, hint) in cases {
    let state = classify_install(env, writable)
    assert_false(state.can_self_update)
    assert_true(state.hint.contains(hint), msg="hint for \{env.os}/\{env.arch}")
    assert_eq(state.path, "")
    assert_eq(state.asset, "")
  }
}

///|
async test "the npm marker is refused with an update hint" {
  let dir = @fs.tmpdir(prefix="gilir-gate-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let target = dir + "/gilir"
  @fs.write_file(target, "#!/bin/sh\n", permission=0o755) catch { _ => panic() }
  let mut env = test_env("linux", "x64", "0.5.0", "0.5.0", target)
  env = { ..env, npm_marker: true }
  let state = classify_install(env, writable)
  assert_false(state.can_self_update)
  assert_true(state.hint.contains("npm install -g @armedi/gilir@latest"))
}

///|
/// The older launcher has no marker; its cache layout is enough. The digest
/// segment must be 64 lowercase hex characters, so a lookalike directory is not
/// mistaken for npm's.
async test "the npm cache layout is recognized by its shape" {
  let root = @fs.tmpdir(prefix="gilir-cache-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(root) })
  let digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  let managed_dir = root + "/gilir/0.5.0/" + digest
  @fs.mkdir(managed_dir, permission=0o755, recursive=true, allow_exist=true) catch {
    _ => panic()
  }
  let managed = managed_dir + "/gilir"
  @fs.write_file(managed, "#!/bin/sh\n", permission=0o755) catch { _ => panic() }
  assert_true(is_npm_managed_path(managed, root))

  let lookalike_dir = root + "/gilir/0.5.0/nothex"
  @fs.mkdir(lookalike_dir, permission=0o755, recursive=true, allow_exist=true) catch {
    _ => panic()
  }
  let lookalike = lookalike_dir + "/gilir"
  @fs.write_file(lookalike, "#!/bin/sh\n", permission=0o755) catch { _ => panic() }
  assert_false(is_npm_managed_path(lookalike, root))
}

///|
/// A symlink is resolved rather than replaced: the resolved target is what an
/// update writes, so the link keeps pointing at the new binary. A directory is
/// not a regular file, and a read-only directory is refused before download.
async test "symlinks, directories and read-only directories are handled" {
  let dir = @fs.tmpdir(prefix="gilir-gate-") catch { _ => panic() }
  defer @async.protect_from_cancel(async fn() { cleanup_dir(dir) })
  let real_dir = dir + "/real"
  @fs.mkdir(real_dir, permission=0o755, recursive=true, allow_exist=true) catch {
    _ => panic()
  }
  let real = real_dir + "/gilir"
  @fs.write_file(real, "#!/bin/sh\n", permission=0o755) catch { _ => panic() }
  let link = dir + "/gilir"
  let linked = try {
    @fs.symlink(target=real, link)
    true
  } catch {
    // A filesystem that cannot make a symlink skips only this assertion.
    _ => false
  }
  if linked {
    let state = classify_install(
      test_env("linux", "x64", "0.5.0", "0.5.0", link), writable,
    )
    assert_true(state.can_self_update)
    assert_eq(state.path, @fs.realpath(real) catch { _ => "" })
  }

  // A directory target is not a regular file.
  let as_dir = classify_install(
    test_env("linux", "x64", "0.5.0", "0.5.0", real_dir), writable,
  )
  assert_false(as_dir.can_self_update)
  assert_true(as_dir.hint.contains("not a regular file"))

  // A read-only directory is refused with the writable-directory hint. The
  // probe is injected because root ignores directory permissions.
  let read_only_state = classify_install(
    test_env("linux", "x64", "0.5.0", "0.5.0", real), read_only,
  )
  assert_false(read_only_state.can_self_update)
  assert_true(read_only_state.hint.contains("writable"))
}

///|
async test "an empty executable path is refused" {
  let state = classify_install(
    test_env("linux", "x64", "0.5.0", "0.5.0", ""), writable,
  )
  assert_false(state.can_self_update)
  assert_true(state.hint.contains("cannot replace this binary"))
  assert_true(state.hint.contains("cannot locate"))
}
