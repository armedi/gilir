///|
test "relative redirects resolve against the base path" {
  assert_eq(resolve_location("https://host/a/b/c", "d"), "https://host/a/b/d")
  assert_eq(resolve_location("https://host/a/b/c", "/x"), "https://host/x")
  assert_eq(
    resolve_location("https://host/a/b", "https://other/z"),
    "https://other/z",
  )
  assert_eq(resolve_location("https://host/a/b", "//cdn/x"), "https://cdn/x")
  assert_eq(
    resolve_location(
      "https://host/releases/latest/download/VERSION", "SHA256SUMS",
    ),
    "https://host/releases/latest/download/SHA256SUMS",
  )
}

///|
test "an explicit release replaces latest/download" {
  let base = "https://github.com/armedi/gilir/releases/latest/download"
  let version = @domain.SemVer::parse("0.6.0").unwrap()
  assert_eq(
    release_base_for(base, version),
    "https://github.com/armedi/gilir/releases/download/v0.6.0",
  )
  // A pinned or local base is used as-is.
  let pinned = "https://example.test/releases/download/v0.6.0"
  assert_eq(release_base_for(pinned, version), pinned)
  let loopback = "http://127.0.0.1:1/release"
  assert_eq(release_base_for(loopback, version), loopback)
}

///|
test "query-only and dot-segment redirects resolve correctly" {
  assert_eq(
    resolve_location("https://host/a/b?old=1", "?new=2"),
    "https://host/a/b?new=2",
  )
  assert_eq(resolve_location("https://host/a/b", "../c"), "https://host/c")
}

///|
/// A staging step removes its partial download when it fails, and keeps the
/// renamed target on success. Cancellation is covered by the same `defer`.
async test "staging removes a partial download on failure" {
  let dir = @fs.tmpdir(prefix="gilir-staging-test-")
  defer @fs.rmdir(dir, recursive=true)
  let temp = dir + "/.gilir-update-partial"
  let outcome = try {
    Ok(
      with_staging(temp, async fn() raise @protocol.AppError {
        @fs.write_file(temp, "partial", permission=0o700) catch {
          _ => raise @protocol.Internal("write staging file")
        }
        raise @protocol.Internal("download failed")
      }),
    )
  } catch {
    (error : @protocol.AppError) => Err(error)
  }
  match outcome {
    Ok(_) => fail("the failing step must not succeed")
    Err(error) => assert_true(error.message().contains("download failed"))
  }
  assert_false(@fs.exists(temp) catch { _ => false })
}

///|
async test "staging keeps the target after a successful rename" {
  let dir = @fs.tmpdir(prefix="gilir-staging-rename-")
  defer @fs.rmdir(dir, recursive=true)
  let temp = dir + "/.gilir-update-renamed"
  let target = dir + "/gilir"
  with_staging(temp, async fn() raise @protocol.AppError {
    @fs.write_file(temp, "binary", permission=0o700) catch {
      _ => raise @protocol.Internal("write staging file")
    }
    @fs.rename(temp, target, replace=true) catch {
      _ => raise @protocol.Internal("rename")
    }
  }) catch {
    _ => fail("a successful rename must not raise")
  }
  assert_true(@fs.exists(target) catch { _ => false })
  assert_false(@fs.exists(temp) catch { _ => false })
}
