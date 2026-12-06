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
