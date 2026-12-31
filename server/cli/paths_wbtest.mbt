///|
fn canonical(value : String) -> String {
  canonical_host(value).unwrap_or("<invalid>")
}

///|
fn listen_address(host : String?, port : String?) -> String {
  resolve_listen(host, port).address() catch {
    Failure(message) => "error: " + message
  }
}

///|
test "listen hosts are canonicalized so one address has one spelling" {
  inspect(canonical("127.0.0.1"), content="127.0.0.1")
  inspect(canonical(" [::1] "), content="::1")
  inspect(canonical("[::0]"), content="::")
  inspect(canonical("[0:0:0:0:0:0:0:0]"), content="::")
  inspect(canonical("[::ffff:0.0.0.0]"), content="0.0.0.0")
  inspect(canonical("::FFFF:127.0.0.1"), content="127.0.0.1")
  inspect(canonical("2001:DB8:0:0:1:0:0:1"), content="2001:db8::1:0:0:1")
  inspect(canonical("1:0:0:2:0:0:0:3"), content="1:0:0:2::3")
  inspect(canonical("1:0:2:3:4:5:6:7"), content="1:0:2:3:4:5:6:7")
  inspect(canonical("fe80::"), content="fe80::")
  inspect(canonical("::7f00:1"), content="::7f00:1")
  // localhost is kept as written; matching is case-insensitive.
  inspect(canonical("localhost"), content="localhost")
  inspect(canonical("LocalHost"), content="LocalHost")
  inspect(canonical("example.com"), content="<invalid>")
  inspect(canonical("127.0.0.1:4718"), content="<invalid>")
  inspect(canonical("01.2.3.4"), content="<invalid>")
  inspect(canonical("1.2.3.256"), content="<invalid>")
  inspect(canonical("::1%eth0"), content="<invalid>")
  inspect(canonical("1::2::3"), content="<invalid>")
  inspect(canonical("1:2:3:4:5:6:7:8:9"), content="<invalid>")
  inspect(canonical(""), content="<invalid>")
}

///|
test "resolved listen addresses follow main's table" {
  inspect(listen_address(None, None), content="127.0.0.1:44547")
  inspect(listen_address(Some("[::1]"), Some("4718")), content="[::1]:4718")
  inspect(listen_address(Some("[::]"), Some("4718")), content="[::]:4718")
  inspect(listen_address(Some("[::0]"), Some("4718")), content="[::]:4718")
  inspect(
    listen_address(Some("[0:0:0:0:0:0:0:0]"), Some("4718")),
    content="[::]:4718",
  )
  inspect(
    listen_address(Some("[::ffff:0.0.0.0]"), Some("4718")),
    content="0.0.0.0:4718",
  )
  inspect(listen_address(Some("localhost"), Some("4718")), content="localhost:4718")
  inspect(listen_address(Some("127.0.0.1"), Some("0")), content="127.0.0.1:0")
  inspect(
    listen_address(Some("example.com"), Some("4718")),
    content="error: listen host \"example.com\": must be an IP address or localhost",
  )
  for port in ["+80", "080", "65536", "http", "-1", ""] {
    let got = listen_address(Some("127.0.0.1"), Some(port))
    if port == "" {
      // An empty port is the default, as an unset flag.
      inspect(got, content="127.0.0.1:44547")
    } else {
      assert_true(got.has_prefix("error: listen port"))
    }
  }
}

///|
test "worker listen addresses split like net.SplitHostPort" {
  let split = fn(text : String) -> String {
    let (host, port) = split_host_port(text) catch {
      Failure(message) => return "error: " + message
    }
    "\{host}|\{port}"
  }
  inspect(split("127.0.0.1:44547"), content="127.0.0.1|44547")
  inspect(split("[::1]:0"), content="::1|0")
  inspect(split("localhost:80"), content="localhost|80")
  inspect(split("::1:80"), content="error: address ::1:80: too many colons in address")
  inspect(split("127.0.0.1"), content="error: address 127.0.0.1: missing port in address")
  inspect(split("[::1]"), content="error: address [::1]: missing port in address")
}

///|
test "the dialable URL comes from the actual listener" {
  inspect(
    dialable_url("127.0.0.1", bound_ip("127.0.0.1:44547"), 44547),
    content="http://127.0.0.1:44547",
  )
  // A wildcard bind maps to loopback in the requested family.
  inspect(
    dialable_url("0.0.0.0", bound_ip("0.0.0.0:41234"), 41234),
    content="http://127.0.0.1:41234",
  )
  inspect(
    dialable_url("0.0.0.0", bound_ip("[::]:41234"), 41234),
    content="http://127.0.0.1:41234",
  )
  inspect(
    dialable_url("::", bound_ip("[::]:41234"), 41234),
    content="http://[::1]:41234",
  )
  inspect(
    dialable_url("::1", bound_ip("[::1]:41234"), 41234),
    content="http://[::1]:41234",
  )
  // A resolved name dials the address it bound, not the name.
  inspect(
    dialable_url("localhost", bound_ip("127.0.0.1:41234"), 41234),
    content="http://127.0.0.1:41234",
  )
  // Port 0 asked for an ephemeral port; the URL carries the bound one.
  let requested = resolve_listen(Some("127.0.0.1"), Some("0"))
  inspect(requested.port, content="0")
  inspect(
    dialable_url(requested.host, bound_ip("127.0.0.1:41234"), 41234),
    content="http://127.0.0.1:41234",
  )
}

///|
test "requested binds match case-insensitively on host and exactly on port" {
  let a : Listen = { host: "localhost", port: 44547 }
  assert_true(a.matches({ host: "LOCALHOST", port: 44547 }))
  assert_false(a.matches({ host: "localhost", port: 44548 }))
  assert_false(a.matches({ host: "127.0.0.1", port: 44547 }))
}

///|
test "paths are cleaned like filepath.Clean" {
  inspect(clean_path("/a/b/../c/./d/"), content="/a/c/d")
  inspect(clean_path("/../a"), content="/a")
  inspect(clean_path("a//b"), content="a/b")
  inspect(clean_path("../a/.."), content="..")
  inspect(clean_path(""), content=".")
  inspect(clean_path("/"), content="/")
}

///|
test "OS error text keeps Go's op path: reason form" {
  // The MoonBit error displays as `OSError("<call>: <path>": <reason>)`; only
  // the reason belongs in a message, lowercased as Go's syscall text is.
  inspect(
    os_cause(
      "open",
      "/tmp/db",
      @os_error.OSError(2, context="@fs.open(): \"/tmp/db\": No such file or directory"),
    ),
    content="open /tmp/db: no such file or directory",
  )
  inspect(
    os_cause(
      "mkdir",
      "/tmp/f",
      @os_error.OSError(21, context="@fs.mkdir(): \"/tmp/f\": Is a directory"),
    ),
    content="mkdir /tmp/f: is a directory",
  )
  inspect(
    os_cause(
      "flock",
      "/tmp/l",
      @os_error.OSError(13, context="@fs.File::try_lock(): \"/tmp/l\": Permission denied"),
    ),
    content="flock /tmp/l: permission denied",
  )
  inspect(
    error_text(
      @os_error.OSError(2, context="@fs.open(): \"/tmp/db\": No such file or directory"),
    ),
    content="no such file or directory",
  )
  inspect(error_text(Failure("plain")), content="plain")
}

///|
async test "a database under a regular file reports Go's ENOTDIR" {
  let dir = @fs.tmpdir(prefix="gilir-enotdir-test-")
  defer @fs.rmdir(dir, recursive=true)
  let blocker = dir + "/blocker"
  @fs.write_file(blocker, "")
  let got = try {
    let _ = prepare_database(blocker + "/sub/x.sqlite")
    "<no error>"
  } catch {
    @protocol.Internal(message)
    | @protocol.Invalid(message)
    | @protocol.Conflict(message)
    | @protocol.NotFound(message) => message
  }
  inspect(got, content="create database directory: mkdir \{blocker}: not a directory")
}

///|
async test "prepare_database canonicalizes and keeps an existing mode" {
  let dir = @fs.tmpdir(prefix="gilir-prepare-test-")
  defer @fs.rmdir(dir, recursive=true)
  let dir = @fs.realpath(dir)
  let real = dir + "/real/db.sqlite"
  @fs.mkdir(dir + "/real", permission=0o700, recursive=true)
  @fs.write_file(real, "")
  @fs.chmod(real, 0o640)
  @fs.symlink(target=real, dir + "/link.sqlite")
  let canonical = prepare_database(dir + "/link.sqlite")
  // The symlink resolves to its target, so the lock and record name one file.
  inspect(canonical, content=real)
  assert_true(@fs.can_read(real))
}

///|
async test "an exiting worker cannot claim another instance's record" {
  let dir = @fs.tmpdir(prefix="gilir-claim-test-")
  defer @fs.rmdir(dir, recursive=true)
  let paths : ServicePaths = {
    dir,
    hooks_dir: dir + "/hooks",
    state: dir + "/service.json",
    log: dir + "/service.log",
    op_lock: dir + "/service.lock",
  }
  let write = async fn(instance : String) {
    @fs.write_file(
      paths.state,
      encode_record({ ..sample_record(), instance }),
    )
  }
  // A worker that lost its record must leave the replacement's file alone.
  write("worker-b")
  remove_record_if(paths, "worker-a")
  let survivor = @fs.read_file(paths.state).text() catch { _ => "" }
  guard decode_record(survivor) is Some(record) else {
    fail("foreign record was deleted")
  }
  inspect(record.instance, content="worker-b")
  // Its own record is removed.
  remove_record_if(paths, "worker-b")
  inspect(@fs.exists(paths.state), content="false")
  // An unreadable record is not protected.
  @fs.write_file(paths.state, "{garbage")
  remove_record_if(paths, "anyone")
  inspect(@fs.exists(paths.state), content="false")
}

///|
/// Path rules: only an absolute `XDG_DATA_HOME` is honoured, a relative
/// database path is made absolute, and `prepare_database` creates a 0700
/// directory and a 0600 file then canonicalises symlinks.

///|
test "an absolute XDG_DATA_HOME is used verbatim" {
  inspect(
    data_dir_from(Some("/srv/data"), Some("/home/me")),
    content="/srv/data/gilir",
  )
}

///|
test "a relative or empty XDG_DATA_HOME falls back to the home directory" {
  inspect(
    data_dir_from(Some("reldata"), Some("/home/me")),
    content="/home/me/.local/share/gilir",
  )
  inspect(
    data_dir_from(Some(""), Some("/home/me")),
    content="/home/me/.local/share/gilir",
  )
  inspect(
    data_dir_from(None, Some("/home/me")),
    content="/home/me/.local/share/gilir",
  )
}

///|
test "a missing home directory is reported, not guessed" {
  let outcome = try {
    Ok(data_dir_from(None, None))
  } catch {
    (error : @protocol.AppError) => Err(error)
  }
  match outcome {
    Ok(value) => fail("expected an error, got \{value}")
    // Main's `os.UserHomeDir` text, which `service_paths` wraps with
    // "locate data directory".
    Err(error) => assert_true(error.message().contains("$HOME is not defined"))
  }
}

///|
test "relative paths are made absolute and cleaned" {
  inspect(
    absolute_path("gilir.sqlite", "/work/dir"),
    content="/work/dir/gilir.sqlite",
  )
  inspect(
    absolute_path("./nested/../a.sqlite", "/work/dir"),
    content="/work/dir/a.sqlite",
  )
  inspect(
    absolute_path("/already/absolute.sqlite", "/ignored"),
    content="/already/absolute.sqlite",
  )
  inspect(absolute_path("../up.sqlite", "/work/dir"), content="/work/up.sqlite")
}

///|
test "the database path prefers the flag, then GILIR_DB, then the data dir" {
  inspect(
    database_path_from(
      Some("flag.sqlite"),
      Some("/env/env.sqlite"),
      "/work",
      fn() { "/data/gilir" },
    ),
    content="/work/flag.sqlite",
  )
  inspect(
    database_path_from(None, Some("/env/env.sqlite"), "/work", fn() { "/data/gilir" }),
    content="/env/env.sqlite",
  )
  inspect(
    database_path_from(None, Some("env.sqlite"), "/work", fn() { "/data/gilir" }),
    content="/work/env.sqlite",
  )
  inspect(
    database_path_from(None, None, "/work", fn() { "/data/gilir" }),
    content="/data/gilir/gilir.sqlite",
  )
  // An empty GILIR_DB must not shadow the default.
  inspect(
    database_path_from(None, Some(""), "/work", fn() { "/data/gilir" }),
    content="/data/gilir/gilir.sqlite",
  )
}

///|
test "parent_path finds the containing directory" {
  inspect(parent_path("/a/b/c.sqlite"), content="/a/b")
  inspect(parent_path("/c.sqlite"), content="/")
  inspect(parent_path("c.sqlite"), content=".")
}

///|
/// Read a file's permission bits with `stat`, since `@fs` exposes no mode
/// query. Returns `None` on a platform without `stat -c`.
async fn file_mode(path : String) -> String? {
  let (code, stdout, _) = @process.collect_output("stat", [
    "-c",
    "%a",
    path,
  ]) catch {
    _ => return None
  }
  if code != 0 {
    return None
  }
  let text = (stdout.text() catch { _ => "" }).trim().to_owned()
  if text.length() == 0 {
    None
  } else {
    Some(text)
  }
}

///|
async test "prepare_database creates private files and keeps an existing mode" {
  let dir = @fs.tmpdir(prefix="gilir-paths-test-")
  defer @fs.rmdir(dir, recursive=true)
  let nested = dir + "/data/gilir.sqlite"
  let canonical = prepare_database(nested)
  // The path is canonical: on a plain directory the realpath matches, so
  // `.` and `..` never leak into the recorded location.
  assert_true(canonical.has_suffix("gilir.sqlite"))
  match file_mode(dir + "/data") {
    Some(mode) => assert_eq(mode, "700")
    None => ()
  }
  match file_mode(canonical) {
    Some(mode) => assert_eq(mode, "600")
    None => ()
  }
  // An existing file keeps its mode; preparation does not clobber it.
  @fs.chmod(canonical, 0o640) catch { _ => () }
  let again = prepare_database(nested)
  assert_eq(again, canonical)
  match file_mode(canonical) {
    Some(mode) => assert_eq(mode, "640")
    None => ()
  }
}

///|
async test "prepare_database resolves a symlinked database" {
  let dir = @fs.tmpdir(prefix="gilir-paths-link-")
  defer @fs.rmdir(dir, recursive=true)
  let target = dir + "/real.sqlite"
  let target_canonical = prepare_database(target)
  let link = dir + "/link.sqlite"
  @fs.symlink(target~, link) catch { _ => return }
  let via_link = prepare_database(link)
  assert_eq(via_link, target_canonical)
}

///|
test "a relative GILIR_DB is resolved against the working directory" {
  inspect(
    database_path_from(None, Some("relative.sqlite"), "/work", fn() { "/data/gilir" }),
    content="/work/relative.sqlite",
  )
}

///|
test "an absolute --db does not need HOME to resolve the data directory" {
  // `prepare_database` only calls the data-directory helper for the default, so
  // an absolute override must resolve even with HOME absent.
  let path = database_path_from(
    Some("/abs/gilir.sqlite"),
    None,
    "/work",
    fn() raise @protocol.AppError {
      raise @protocol.Internal("the default data directory must not be resolved")
    },
  )
  assert_eq(path, "/abs/gilir.sqlite")
  let from_env = database_path_from(
    None,
    Some("/abs/env.sqlite"),
    "/work",
    fn() raise @protocol.AppError {
      raise @protocol.Internal("the default data directory must not be resolved")
    },
  )
  assert_eq(from_env, "/abs/env.sqlite")
}

///|
async test "prepare_database keeps an existing read-only file" {
  let dir = @fs.tmpdir(prefix="gilir-paths-readonly-")
  defer @fs.rmdir(dir, recursive=true)
  let dir = @fs.realpath(dir)
  let path = dir + "/readonly.sqlite"
  @fs.write_file(path, "", permission=0o600) catch {
    _ => fail("seed the database file")
  }
  @fs.chmod(path, 0o400) catch { _ => () }
  // Preparation must not fail on an existing read-only database; it carries on
  // and only reads the canonical path.
  let canonical = prepare_database(path)
  assert_eq(canonical, path)
  @fs.chmod(path, 0o600) catch { _ => () }
}

///|
test "a relative path needs a working directory to resolve" {
  let refused = try {
    Ok(absolute_path("rel.sqlite", ""))
  } catch {
    (error : @protocol.AppError) => Err(error)
  }
  match refused {
    Ok(value) => fail("expected an error, got \{value}")
    Err(error) =>
      assert_true(error.message().contains("working directory is unknown"))
  }
}

///|
test "an empty GILIR_DB means unset, so the default path is used" {
  // An empty environment value must not turn into a bare "/gilir.sqlite";
  // main treats it as unset and uses the data directory.
  let path = database_path_from(None, Some(""), "/work", fn() { "/data/gilir" })
  assert_eq(path, "/data/gilir/gilir.sqlite")
  // `prepare_database` applies the same rule by dropping the empty value before
  // reaching the resolver.
}

///|
test "a home directory of / does not produce a double slash" {
  inspect(data_dir_from(None, Some("/")), content="/.local/share/gilir")
  inspect(data_dir_from(Some("/"), None), content="/gilir")
}

///|
test "a relative HOME is reported rather than used" {
  let outcome = try {
    Ok(data_dir_from(None, Some("relative/home")))
  } catch {
    (error : @protocol.AppError) => Err(error)
  }
  match outcome {
    Ok(value) => fail("expected an error, got \{value}")
    Err(error) =>
      assert_true(error.message().contains("HOME must be an absolute path"))
  }
}
