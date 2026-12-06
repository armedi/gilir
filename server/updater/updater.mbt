///|
/// Self-update for GitHub Releases. Downloads the platform asset, verifies it
/// against SHA256SUMS, smoke-tests `--version`, then atomically replaces the
/// running binary.
pub const DEFAULT_RELEASE_BASE : String = "https://github.com/armedi/gilir/releases/latest/download"

///|
/// GitHub Release assets redirect to object storage once, so a few hops are
/// normal; more than this is a misconfigured or hostile endpoint.
pub const MAX_REDIRECTS : Int32 = 5

///|
fn ascii_lower(text : String) -> String {
  let out = StringBuilder()
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if ch >= 'A' && ch <= 'Z' {
      out.write_char(Int32::unsafe_to_char(ch.to_int() + 32))
    } else {
      out.write_char(ch)
    }
  }
  out.to_string()
}

///|
fn hex(bytes : FixedArray[Byte]) -> String {
  let digits = "0123456789abcdef"
  let out = StringBuilder()
  for byte in bytes {
    let value = byte.to_int()
    out.write_char(digits.get_char((value >> 4) & 0xF).unwrap())
    out.write_char(digits.get_char(value & 0xF).unwrap())
  }
  out.to_string()
}

///|
async fn platform_asset() -> String raise @protocol.AppError {
  match @env.get_env_var("GILIR_ASSET") {
    Some(value) if value.trim().length() > 0 => value.trim().to_owned()
    _ => {
      let (code, stdout, _) = @process.collect_output("uname", ["-sm"]) catch {
        _ => raise @protocol.Internal("cannot determine the platform")
      }
      if code != 0 {
        raise @protocol.Internal("cannot determine the platform")
      }
      let text = ascii_lower(
        (stdout.text() catch { _ => "" }).trim().to_owned(),
      )
      let os = if text.contains("darwin") {
        "macos"
      } else if text.contains("linux") {
        "linux"
      } else {
        raise @protocol.Internal("unsupported platform: \{text}")
      }
      let arch = if text.contains("arm64") || text.contains("aarch64") {
        "arm64"
      } else {
        "x64"
      }
      "gilir-" + os + "-" + arch
    }
  }
}

///|
/// Errors on a network failure, a non-success status, or a redirect beyond the
/// hop limit. `GILIR_RELEASE_ALLOW_HTTP=1` permits plain HTTP only for a local
/// test server; release installs must be HTTPS.
fn ensure_scheme_allowed(url : String) -> Unit raise @protocol.AppError {
  let lower = ascii_lower(url)
  if lower.has_prefix("https://") {
    return
  }
  let allow_http = @env.get_env_var("GILIR_RELEASE_ALLOW_HTTP").unwrap_or("") ==
    "1"
  if allow_http && lower.has_prefix("http://") {
    return
  }
  raise @protocol.Internal("release URL must use https: \{url}")
}

///|
/// One HTTP GET following at most `MAX_REDIRECTS` redirects. GitHub Release
/// assets answer with a 302 to object storage, which a single request would
/// otherwise treat as a failure.
async fn fetch(url : String) -> (String, String) raise @protocol.AppError {
  let mut target = url
  let mut hops = 0
  while hops <= MAX_REDIRECTS {
    ensure_scheme_allowed(target)
    let (response, body) = @http.get(target) catch {
      _ => raise @protocol.Internal("cannot reach \{target}")
    }
    if response.code >= 300 && response.code < 400 {
      let location = match
        response.headers.get(@http.CaseInsensitiveString("location")) {
        Some(value) => value
        None =>
          raise @protocol.Internal("redirect without Location from \{target}")
      }
      target = resolve_location(target, location)
      hops = hops + 1
      continue
    }
    if response.code < 200 || response.code >= 300 {
      raise @protocol.Internal("download failed: HTTP \{response.code}")
    }
    let text = body.text() catch {
      _ => raise @protocol.Internal("download failed")
    }
    return (target, text)
  }
  raise @protocol.Internal("too many redirects for \{url}")
}

///|
async fn fetch_bytes(url : String) -> Bytes raise @protocol.AppError {
  let mut target = url
  let mut hops = 0
  while hops <= MAX_REDIRECTS {
    ensure_scheme_allowed(target)
    let (response, body) = @http.get(target) catch {
      _ => raise @protocol.Internal("cannot reach \{target}")
    }
    if response.code >= 300 && response.code < 400 {
      let location = match
        response.headers.get(@http.CaseInsensitiveString("location")) {
        Some(value) => value
        None =>
          raise @protocol.Internal("redirect without Location from \{target}")
      }
      target = resolve_location(target, location)
      hops = hops + 1
      continue
    }
    if response.code < 200 || response.code >= 300 {
      raise @protocol.Internal("download failed: HTTP \{response.code}")
    }
    return body.binary()
  }
  raise @protocol.Internal("too many redirects for \{url}")
}

///|
/// Resolve a redirect against the request URL. Relative locations keep the
/// scheme and authority.
fn resolve_location(base : String, location : String) -> String {
  let trimmed = location.trim().to_owned()
  let lower = ascii_lower(trimmed)
  if lower.has_prefix("https://") || lower.has_prefix("http://") {
    return trimmed
  }
  let scheme = match base.split_once("://") {
    Some((scheme, _)) => scheme.to_owned()
    None => return trimmed
  }
  if trimmed.has_prefix("//") {
    return scheme + ":" + trimmed
  }
  // Split the base into origin and path (query dropped, per RFC 3986 §5.3).
  let (origin, path) = match base.split_once("://") {
    Some((scheme, rest)) => {
      let authority_end = match rest.split_once("/") {
        Some((authority, _)) => authority.to_owned()
        None => rest.to_owned()
      }
      let raw_path = rest[authority_end.length():].to_owned()
      let mut path_end = raw_path.length()
      for i = 0; i < raw_path.length(); i = i + 1 {
        let ch = raw_path.get_char(i).unwrap()
        if ch == '?' || ch == '#' {
          path_end = i
          break
        }
      }
      let path = raw_path[:path_end].to_owned()
      let path = if path.length() == 0 { "/" } else { path }
      (scheme.to_owned() + "://" + authority_end, path)
    }
    None => return trimmed
  }
  if trimmed.has_prefix("?") || trimmed.has_prefix("#") {
    // Query or fragment reference: keep the base path.
    return origin + path + trimmed
  }
  if trimmed.has_prefix("/") {
    return origin + remove_dot_segments(trimmed)
  }
  // Keep everything up to and including the last `/` of the base path.
  let mut directory_end = 1
  for i = 0; i < path.length(); i = i + 1 {
    if path.get_char(i).unwrap() == '/' {
      directory_end = i + 1
    }
  }
  origin + remove_dot_segments(path[:directory_end].to_owned() + trimmed)
}

///|
/// Remove `.` and `..` segments (RFC 3986 §5.2.4) so a relative reference
/// cannot produce a path the server would read differently.
fn remove_dot_segments(path : String) -> String {
  let out : Array[String] = []
  for segment in path.split("/") {
    let text = segment.to_owned()
    if text == "." {
      continue
    } else if text == ".." {
      if out.length() > 0 {
        let _ = out.pop()
      }
    } else {
      out.push(text)
    }
  }
  out.join("/")
}

///|
fn expected_hash(sums : String, asset : String) -> String? {
  for line in sums.split("\n") {
    let trimmed = line.trim().to_owned()
    if trimmed.has_suffix(asset) {
      let parts = trimmed.split(" ").to_array()
      if parts.length() > 0 {
        return Some(parts[0].to_owned())
      }
    }
  }
  None
}

///|
/// The explicit release URL for a version, derived from the configured base. A
/// base ending in `/latest/download` becomes `/download/v<version>`, so the
/// checksum and asset come from the same release as VERSION.
fn release_base_for(configured : String, version : @domain.SemVer) -> String {
  let suffix = "/latest/download"
  if configured.has_suffix(suffix) {
    configured[:configured.length() - suffix.length()].to_owned() +
    "/download/v" +
    version.to_string()
  } else {
    configured
  }
}

///|
pub async fn self_update(check_only : Bool) -> Unit raise @protocol.AppError {
  let configured = @env.get_env_var("GILIR_RELEASE_BASE").unwrap_or(
    DEFAULT_RELEASE_BASE,
  )
  // Pin every artifact to one release. `latest/download` resolves independently
  // per request, so VERSION, SHA256SUMS and the asset could come from different
  // releases if one is published mid-update.
  let (_, remote_text) = fetch(configured + "/VERSION")
  let remote = match @domain.SemVer::parse(remote_text) {
    Some(value) => value
    None => raise @protocol.Internal("release VERSION is not valid semver")
  }
  let current = match @domain.SemVer::parse(cli_version()) {
    Some(value) => value
    None => @domain.SemVer::{ major: 0, minor: 0, patch: 0, prerelease: "", }
  }
  if !remote.is_newer(current) {
    println("gilir \{current.to_string()} is up to date")
    return
  }
  println(
    "gilir \{remote.to_string()} is available (current \{current.to_string()})",
  )
  if check_only {
    return
  }
  let asset = platform_asset()
  // After VERSION is known, address the explicit tag so the remaining
  // downloads cannot drift to a newer release than the one being installed.
  let base = release_base_for(configured, remote)
  let (_, sums) = fetch(base + "/SHA256SUMS")
  let expected = match expected_hash(sums, asset) {
    Some(value) => value
    None => raise @protocol.Internal("SHA256SUMS has no entry for \{asset}")
  }
  let bytes = fetch_bytes(base + "/" + asset)
  let actual = hex(@crypto.sha256(bytes))
  if actual != expected {
    raise @protocol.Internal("checksum mismatch for \{asset}")
  }
  let exe = current_executable()
  let staging_dir = parent_dir(exe)
  let temp = staging_dir +
    "/.gilir-update-" +
    store_time() +
    "-" +
    random_suffix()
  // Everything that creates the staging file runs in a cancellation scope: a
  // Ctrl-C removes a half-written download instead of leaving it beside the
  // installed binary forever.
  with_staging(temp, async fn() raise @protocol.AppError {
    // Create the staging file exclusively next to the target so the final
    // rename stays on one filesystem and cannot clobber a concurrent update.
    let file = @fs.open(
      temp,
      mode=@fs.Mode::WriteOnly,
      create_mode=@fs.CreateMode::CreateNew,
      permission=0o700,
    ) catch {
      _ =>
        raise @protocol.Internal("cannot create a staging file next to \{exe}")
    }
    let written = try {
      file.write(bytes)
      file.sync()
      file.close()
      true
    } catch {
      _ => {
        file.close()
        false
      }
    }
    if !written {
      raise @protocol.Internal("cannot write the downloaded binary")
    }
    @fs.chmod(temp, 0o755) catch {
      _ =>
        raise @protocol.Internal("cannot make the downloaded binary executable")
    }
    let (code, stdout, _) = @process.collect_output(temp, ["--version"]) catch {
      _ => raise @protocol.Internal("downloaded binary failed to start")
    }
    if code != 0 {
      raise @protocol.Internal(
        "downloaded binary failed its --version smoke test",
      )
    }
    // The asset must be the release VERSION claims, not a stale or mismatched
    // build that happens to start.
    let reported = (stdout.text() catch { _ => "" }).trim().to_owned()
    let expected = "gilir " + remote.to_string()
    if reported != expected {
      raise @protocol.Internal(
        "downloaded binary reports \{reported}, expected \{expected}",
      )
    }
    try {
      @fs.rename(temp, exe, replace=true)
      @fs.chmod(exe, 0o755)
    } catch {
      _ => raise @protocol.Internal("cannot replace \{exe}")
    }
  })
  println("updated gilir to \{remote.to_string()}")
}

///|
fn cli_version() -> String {
  @version.VERSION
}

///|
fn store_time() -> String {
  @async.now().to_string()
}

///|
/// The path of the running executable. `argv[0]` may be a bare name found on
/// PATH, which would make the rename target unresolvable.
async fn current_executable() -> String raise @protocol.AppError {
  match @env.args() {
    [first, ..] => {
      let path = first.to_string()
      if path.contains_char('/') {
        absolute(path)
      } else {
        // Resolve a bare name through PATH before replacing it.
        match @env.get_env_var("PATH") {
          Some(value) => {
            for dir in value.split(":") {
              let candidate = dir.to_owned() + "/" + path
              let found = file_exists(candidate) catch { _ => false }
              if found {
                return absolute(candidate)
              }
            }
            raise @protocol.Internal("cannot resolve \{path} on PATH")
          }
          None =>
            raise @protocol.Internal("cannot determine the current executable")
        }
      }
    }
    [] => raise @protocol.Internal("cannot determine the current executable")
  }
}

///|
async fn file_exists(path : String) -> Bool {
  let file = @fs.open(
    path,
    mode=@fs.Mode::ReadOnly,
    create_mode=@fs.CreateMode::OpenExisting,
  ) catch {
    _ => return false
  }
  file.close()
  true
}

///|
fn absolute(path : String) -> String {
  if path.has_prefix("/") {
    path
  } else {
    match @env.current_dir() {
      Some(dir) => dir + "/" + path
      None => path
    }
  }
}

///|
fn parent_dir(path : String) -> String {
  let mut slash = -1
  for i = 0; i < path.length(); i = i + 1 {
    if path.get_char(i).unwrap() == '/' {
      slash = i
    }
  }
  if slash <= 0 {
    "."
  } else {
    path[:slash].to_owned()
  }
}

///|
fn random_suffix() -> String {
  match @env.rand(8) {
    Some(bytes) => {
      let out = StringBuilder()
      for byte in bytes {
        out.write_char(
          "0123456789abcdef".get_char(byte.to_int() & 0xF).unwrap(),
        )
      }
      out.to_string()
    }
    None => @async.now().to_string()
  }
}

///|
/// Run a staging step and guarantee the staging file is gone on every path
/// except a successful rename. A `defer` runs on cancellation too (unlike a
/// `catch`), so a Ctrl-C during the download removes the half-written file
/// instead of leaving it beside the installed binary. The removal itself is
/// shielded from cancellation so it can finish while the command unwinds.
async fn with_staging(
  temp : String,
  body : async () -> Unit raise @protocol.AppError,
) -> Unit raise @protocol.AppError {
  let mut renamed = false
  defer (
    if !renamed {
      @async.protect_from_cancel(async fn() {
        @fs.remove(temp, allow_missing=true) catch {
          _ => ()
        }
      }) catch {
        _ => ()
      }
    }
  )
  body()
  renamed = true
}
