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
    Err(error) => assert_true(error.message().contains("HOME is not set"))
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
  let canonical = prepare_database(Some(nested))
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
  let again = prepare_database(Some(nested))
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
  let target_canonical = prepare_database(Some(target))
  let link = dir + "/link.sqlite"
  @fs.symlink(target~, link) catch { _ => return }
  let via_link = prepare_database(Some(link))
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
  let path = dir + "/readonly.sqlite"
  @fs.write_file(path, "", permission=0o600) catch {
    _ => fail("seed the database file")
  }
  @fs.chmod(path, 0o400) catch { _ => () }
  // Preparation must not fail on an existing read-only database; it carries on
  // and only reads the canonical path.
  let canonical = prepare_database(Some(path))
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
