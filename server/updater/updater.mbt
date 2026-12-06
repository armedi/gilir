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
  // Characters, not code units: a surrogate's second unit has no character
  // of its own, so indexing by `length()` would panic on non-BMP input.
  for ch in text {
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
      // Cut at the first `?` or `#`. The offset slices `raw_path`, so it
      // must be a code-unit offset, which `find` reports.
      let path_end = match (raw_path.find("?"), raw_path.find("#")) {
        (Some(query), Some(fragment)) =>
          if query < fragment {
            query
          } else {
            fragment
          }
        (Some(end), None) | (None, Some(end)) => end
        (None, None) => raw_path.length()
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
  let directory_end = match path.rev_find("/") {
    Some(slash) => slash + 1
    None => 1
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

/// Run the self-update command and return its result shape, following main's
/// `SelfUpdateResult`: what this binary is, what it could become, and what it
/// did. A build that cannot replace itself still returns a result and raises
/// `Refused` with the hint, so a caller can show the outcome and fail.
pub async fn self_update(
  check_only : Bool,
) -> @json.Json raise {
  let state = classify_install()
  run_self_update(state, check_only)
}

///|
/// The half of `self-update` that acts on a classification. It is separate
/// from `self_update` for the same reason main splits `classifyInstall` from
/// `runSelfUpdate`: the eligibility decision is a pure function of the build,
/// and every branch below is reachable from a given `InstallState` without
/// depending on what this particular binary happens to be.
pub async fn run_self_update(
  state : InstallState,
  check_only : Bool,
) -> @json.Json raise {
  let current_display = @version.VERSION
  let args : Map[String, @json.Json] = Map([
    ("current", @json.Json::string(current_display)),
    ("target", @json.Json::string("")),
    ("update_available", @json.Json::boolean(false)),
    ("updated", @json.Json::boolean(false)),
    ("can_self_update", @json.Json::boolean(state.can_self_update)),
  ])
  if !state.can_self_update {
    args["hint"] = @json.Json::string(state.hint)
  }
  let configured = @env.get_env_var("GILIR_RELEASE_BASE").unwrap_or(
    DEFAULT_RELEASE_BASE,
  )
  let mut result = @json.Json::object(args)
  if check_only {
    // `--check` is read-only: it resolves the latest release and reports
    // whether this build could take it, without downloading anything.
    let remote = latest_release(configured)
    // A local build has no place in the release ordering, so `--check` never
    // guesses: the hint explains why, and the answer stays false.
    let available = state.is_release && remote.is_newer(state.current)
    result = with_fields(result, [
      ("target", @json.Json::string(remote.to_string())),
      ("update_available", @json.Json::boolean(available)),
    ])
    if !state.is_release && state.hint.length() == 0 {
      result = with_fields(result, [
        (
          "hint",
          @json.Json::string(
            "this build reports \"" +
            current_display +
            "\", which is not a release version; --check cannot tell whether " +
            remote.to_string() +
            " is newer. Reinstall with install.sh.",
          ),
        ),
      ])
    }
    return result
  }
  // A build that cannot replace itself stops before any network access. It
  // still has a result to show — what it is and why it cannot update — so it
  // raises a refusal: JSON callers keep the documented result shape on stdout
  // while the command exits non-zero, and a human sees the hint on stderr.
  if !state.can_self_update {
    raise @protocol.Refused(result~, message=state.hint)
  }
  let remote = latest_release(configured)
  result = with_fields(result, [
    ("target", @json.Json::string(remote.to_string())),
    ("update_available", @json.Json::boolean(remote.is_newer(state.current))),
  ])
  if !remote.is_newer(state.current) {
    return result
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
  // Create the staging file exclusively next to the target so the final
  // rename stays on one filesystem and cannot clobber a concurrent update.
  let file = @fs.open(
    temp,
    mode=@fs.Mode::WriteOnly,
    create_mode=@fs.CreateMode::CreateNew,
    permission=0o700,
  ) catch {
    _ => raise @protocol.Internal("cannot create a staging file next to \{exe}")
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
    @fs.remove(temp, allow_missing=true) catch {
      _ => ()
    }
    raise @protocol.Internal("cannot write the downloaded binary")
  }
  @fs.chmod(temp, 0o755) catch {
    _ =>
      raise @protocol.Internal("cannot make the downloaded binary executable")
  }
  let (code, stdout, _) = @process.collect_output(temp, ["--version"]) catch {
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
  // The asset must be the release VERSION claims, not a stale or mismatched
  // build that happens to start.
  let reported = (stdout.text() catch { _ => "" }).trim().to_owned()
  let expected_display = "gilir " + remote.to_string()
  if reported != expected_display {
    @fs.remove(temp, allow_missing=true) catch {
      _ => ()
    }
    raise @protocol.Internal(
      "downloaded binary reports \{reported}, expected \{expected_display}",
    )
  }
  try {
    @fs.rename(temp, exe, replace=true)
    @fs.chmod(exe, 0o755)
  } catch {
    _ => {
      @fs.remove(temp, allow_missing=true) catch {
        _ => ()
      }
      raise @protocol.Internal("cannot replace \{exe}")
    }
  }
  updated_result(result, exe, service_running())
}

///|
/// The result of a completed update. The new binary is on disk, but a running
/// service still executes the old one until it restarts, so the result says so
/// and the human output can remind the user. Like main's `omitempty`
/// `service_running`, the field is present only when it is true.
fn updated_result(
  result : @json.Json,
  path : String,
  service_running : Bool,
) -> @json.Json {
  let fields = [
    ("updated", @json.Json::boolean(true)),
    ("path", @json.Json::string(path)),
  ]
  if service_running {
    fields.push(("service_running", @json.Json::boolean(true)))
  }
  with_fields(result, fields)
}

///|
/// Overlay fields on a JSON object, keeping the order the map already has.
fn with_fields(
  value : @json.Json,
  entries : Array[(String, @json.Json)],
) -> @json.Json {
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => Map([])
  }
  for entry in entries {
    fields[entry.0] = entry.1
  }
  @json.Json::object(fields)
}

///|
/// Whether this install can replace itself, and why not when it cannot.
/// Mirrors main's `classifyInstall`.
pub(all) struct InstallState {
  can_self_update : Bool
  hint : String
  current : @domain.SemVer
  /// Whether this build names a release at all. A local or pseudo-version
  /// build cannot be ordered against a release, so `--check` reports its hint
  /// instead of an answer.
  is_release : Bool
}

///|
/// A release binary is a stamped version installed as a regular file with a
/// writeable directory, on a supported platform. Anything else reports a hint
/// instead of attempting a download it cannot finish.
fn classify_install() -> InstallState {
  classify_install_for(@version.VERSION)
}

///|
/// Classify an arbitrary reported version. `self-update` passes this build's
/// `VERSION`; taking the display string as an argument keeps the decision
/// testable, since the binary's own version is a compile-time constant.
pub fn classify_install_for(display : String) -> InstallState {
  let fallback = @domain.SemVer::{
    major: 0UL,
    minor: 0UL,
    patch: 0UL,
    prerelease: [],
    build: "",
  }
  let current = match @domain.SemVer::parse(display) {
    Some(value) => value
    None => fallback
  }
  // A version with a prerelease suffix or a build marker is a local build, not
  // a release install.sh placed.
  if current.prerelease.length() > 0 || current.is_dirty() {
    return {
      can_self_update: false,
      hint: "self-update only applies to release binaries installed with install.sh; this binary reports \"" +
        display +
        "\". Reinstall with install.sh, or run \"npm install -g @armedi/gilir@latest\".",
      current,
      is_release: false,
    }
  }
  {
    can_self_update: true,
    hint: "",
    current,
    is_release: true,
  }
}

///|
/// Parse a release version read from the VERSION artifact. The asset is a text
/// file written with a trailing newline, which is not part of the version;
/// `SemVer::parse` itself accepts no surrounding whitespace. The local build
/// stamp is a compiled constant and parses as-is.
fn release_version(body : String) -> @domain.SemVer? {
  @domain.SemVer::parse(body.trim().to_owned())
}

///|
/// Resolve the latest release's version from the configured base.
async fn latest_release(
  configured : String,
) -> @domain.SemVer raise @protocol.AppError {
  let (_, remote_text) = fetch(configured + "/VERSION")
  match release_version(remote_text) {
    Some(value) => value
    None => raise @protocol.Internal("release VERSION is not valid semver")
  }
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
  // The offset slices `path`, so it must be a code-unit offset: `rev_find`
  // reports one, where a character loop would panic on a non-BMP install path.
  match path.rev_find("/") {
    Some(slash) if slash > 0 => path[:slash].to_owned()
    _ => "."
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
/// Whether a managed service is running the binary that was just replaced.
/// It reads the same singleton record `service status` uses, so the reminder
/// is about this install's service, not an arbitrary `GILIR_URL`.
async fn service_running() -> Bool {
  let dir = match @env.get_env_var("XDG_DATA_HOME") {
    Some(value) if value.length() > 0 => value
    _ =>
      match @env.get_env_var("HOME") {
        Some(home) if home.length() > 0 => home + "/.local/share"
        _ => return false
      }
  }
  let path = dir + "/gilir/service.json"
  let text = @fs.read_file(path).text() catch { _ => return false }
  let value = @json.parse(text) catch { _ => return false }
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => return false
  }
  // A stale record with a dead pid must not trigger the reminder.
  match fields.get("pid") {
    Some(@json.Json::Number(pid, ..)) => @sys.signal_process(pid.to_int(), 0)
    _ => false
  }
}
