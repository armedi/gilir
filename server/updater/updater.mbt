///|
/// Self-update for GitHub Releases. Downloads the platform asset, verifies it
/// against SHA256SUMS, smoke-tests `--version`, then atomically replaces the
/// running binary.
pub const DEFAULT_RELEASE_BASE : String = "https://github.com/armedi/gilir/releases/latest/download"

///|
fn ascii_lower(text : String) -> String {
  let out = StringBuilder::new()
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
  let out = StringBuilder::new()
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
    Some(value) if value.trim().length() > 0 => value.trim().to_string()
    _ => {
      let (code, stdout, _) = @process.collect_output("uname", ["-sm"]) catch {
        _ => raise @protocol.Internal("cannot determine the platform")
      }
      if code != 0 {
        raise @protocol.Internal("cannot determine the platform")
      }
      let text = ascii_lower(
        (stdout.text() catch { _ => "" }).trim().to_string(),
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
async fn fetch_text(url : String) -> String raise @protocol.AppError {
  let (response, body) = @http.get(url) catch {
    _ => raise @protocol.Internal("cannot reach \{url}")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal("download failed: HTTP \{response.code}")
  }
  body.text() catch {
    _ => raise @protocol.Internal("download failed")
  }
}

///|
async fn fetch_bytes(url : String) -> Bytes raise @protocol.AppError {
  let (response, body) = @http.get(url) catch {
    _ => raise @protocol.Internal("cannot reach \{url}")
  }
  if response.code < 200 || response.code >= 300 {
    raise @protocol.Internal("download failed: HTTP \{response.code}")
  }
  body.binary()
}

///|
fn expected_hash(sums : String, asset : String) -> String? {
  for line in sums.split("\n") {
    let trimmed = line.trim().to_string()
    if trimmed.ends_with(asset) {
      let parts = trimmed.split(" ").to_array()
      if parts.length() > 0 {
        return Some(parts[0].to_string())
      }
    }
  }
  None
}

///|
pub async fn self_update(check_only : Bool) -> Unit raise @protocol.AppError {
  let base = @env.get_env_var("GILIR_RELEASE_BASE").unwrap_or(
    DEFAULT_RELEASE_BASE,
  )
  let remote_text = fetch_text(base + "/VERSION")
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
  let sums = fetch_text(base + "/SHA256SUMS")
  let expected = match expected_hash(sums, asset) {
    Some(value) => value
    None => raise @protocol.Internal("SHA256SUMS has no entry for \{asset}")
  }
  let bytes = fetch_bytes(base + "/" + asset)
  let actual = hex(@crypto.sha256(bytes))
  if actual != expected {
    raise @protocol.Internal("checksum mismatch for \{asset}")
  }
  let temp = @env.get_env_var("TMPDIR").unwrap_or("/tmp") +
    "/gilir-update-" +
    store_time()
  try {
    @fs.write_file(temp, bytes)
    @fs.chmod(temp, 0o755)
  } catch {
    _ => raise @protocol.Internal("cannot write the downloaded binary")
  }
  let (code, _, _) = @process.collect_output(temp, ["--version"]) catch {
    _ => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      raise @protocol.Internal("downloaded binary failed to start")
    }
  }
  if code != 0 {
    @fs.remove(temp, allow_missing=true) catch {
      _ => ()
    }
    raise @protocol.Internal(
      "downloaded binary failed its --version smoke test",
    )
  }
  let exe = match @env.args() {
    [first, ..] => first
    [] => raise @protocol.Internal("cannot determine the current executable")
  }
  try {
    @fs.rename(temp, exe, replace=true)
    @fs.chmod(exe, 0o755)
  } catch {
    _ => raise @protocol.Internal("cannot replace \{exe}")
  }
  println("updated gilir to \{remote.to_string()}")
}

///|
fn cli_version() -> String {
  @env.get_env_var("GILIR_VERSION").unwrap_or("0.5.0")
}

///|
fn store_time() -> String {
  @async.now().to_string()
}
