///|
/// The eligibility gate and the update itself: whether this binary may replace
/// itself, where the real file lives, and the ordered steps a real update
/// takes.

///|
/// Every runtime fact the gate reads. Tests build it directly so no case
/// depends on the machine running the test.
pub(all) struct InstallEnv {
  os : String
  arch : String
  /// What `gilir --version` reports: the stamp, or `dev`.
  display : String
  /// The release stamp, empty for a local build.
  stamped : String
  /// The npm launcher set its marker for this process.
  npm_marker : Bool
  /// The path `argv[0]` resolved to, which is the file an update replaces.
  executable : String
  /// The npm cache root, for the old cache-layout recognition.
  cache_root : String
}

///|
/// The outcome of the gate: whether this binary may replace itself, where the
/// real file lives, and the asset the release publishes.
pub(all) struct InstallState {
  can_self_update : Bool
  hint : String
  path : String
  asset : String
  /// The ordered release version this build is, when it names one.
  current : @domain.SemVer?
  /// Whether this build names a release at all. A local or pseudo-version
  /// build cannot be ordered against a release, so `--check` reports its hint
  /// instead of an answer.
  is_release : Bool
}

///|
/// The platforms the release workflow publishes. A platform outside this table
/// has no asset to download, so the gate refuses it before any request.
pub fn release_platforms() -> Array[(String, String)] {
  [("linux", "x64"), ("linux", "arm64"), ("macos", "arm64")]
}

///|
/// The release asset name for a platform, or `None` when none is published.
pub fn release_asset(os : String, arch : String) -> String? {
  for platform in release_platforms() {
    if platform.0 == os && platform.1 == arch {
      return Some("gilir-" + os + "-" + arch)
    }
  }
  None
}

///|
/// Map an OS reported by `uname -s` (or a Go-style `GOOS`) to the release name.
/// `darwin` is the kernel's name and `macos` is the release's; both normalize to
/// the release name so the asset table is the single source of truth.
pub fn normalize_os(value : String) -> String {
  let lower = ascii_lower(value.trim().to_owned())
  match lower {
    "darwin" | "macos" => "macos"
    "linux" => "linux"
    "windows" => "windows"
    _ =>
      if lower.contains("mingw") ||
        lower.contains("msys") ||
        lower.contains("cygwin") {
        // A Windows shell reports a toolchain name, not the kernel name.
        "windows"
      } else {
        lower
      }
  }
}

///|
/// Map an architecture reported by `uname -m` (or a Go-style `GOARCH`) to the
/// release name. Anything else is returned unchanged so the refusal can name it.
pub fn normalize_arch(value : String) -> String {
  let lower = ascii_lower(value.trim().to_owned())
  match lower {
    "x86_64" | "amd64" => "x64"
    "arm64" | "aarch64" => "arm64"
    _ => lower
  }
}

///|
/// The version of a build that names a release. A stamped pseudo-version, or
/// one whose build metadata marks a dirty tree, is still a local build; other
/// metadata such as `+vendor` still names a release. An unparsable stamp is
/// never a release, and never a synthetic `0.0.0`.
pub fn release_version(stamped : String) -> @domain.SemVer? {
  if stamped.length() == 0 {
    return None
  }
  let trimmed = if stamped.has_prefix("v") {
    stamped[1:].to_owned()
  } else {
    stamped
  }
  match @domain.SemVer::parse(trimmed) {
    Some(version) =>
      if version.is_dirty() || version.is_pseudo() {
        None
      } else {
        Some(version)
      }
    None => None
  }
}

///|
/// Recognize npm's cache layout `<cacheRoot>/gilir/<version>/<sha256>/<binary>`,
/// which older launchers use without setting the marker environment variable.
pub async fn is_npm_managed_path(
  executable : String,
  cache_root : String,
) -> Bool {
  if executable.length() == 0 || cache_root.length() == 0 {
    return false
  }
  let cache_dir = @fs.realpath(cache_root + "/gilir") catch {
    _ => return false
  }
  let resolved = @fs.realpath(executable) catch { _ => return false }
  let prefix = if cache_dir.has_suffix("/") {
    cache_dir
  } else {
    cache_dir + "/"
  }
  if !resolved.has_prefix(prefix) {
    return false
  }
  let relative = resolved[prefix.length():].to_owned()
  let parts = relative.split("/").to_array()
  parts.length() == 3 && is_lower_hex(parts[1].to_owned(), 64)
}

///|
/// Follow symlinks to the file that would be replaced and confirm it is a
/// regular file in a writable directory. A binary reached through a package
/// manager's symlink is resolved here, so the link survives and the real file
/// is what gets replaced.
pub async fn resolve_install_path(
  executable : String,
  dir_writable : async (String) -> Bool,
) -> String raise @protocol.AppError {
  if executable.length() == 0 {
    raise @protocol.Internal("cannot locate the running gilir executable")
  }
  let resolved = @fs.realpath(executable) catch {
    _ => raise @protocol.Internal("resolve \{executable}: no such file")
  }
  let kind = @fs.kind(resolved, follow_symlink=true) catch {
    _ => raise @protocol.Internal("stat \{resolved}: cannot read it")
  }
  if kind != @fs.FileKind::Regular {
    raise @protocol.Internal("\{resolved} is not a regular file")
  }
  let dir = parent_dir(resolved)
  let writable = dir_writable(dir) catch { _ => false }
  if !writable {
    raise @protocol.Internal(
      "cannot write to \{dir}; reinstall with install.sh --dir using a writable directory",
    )
  }
  resolved
}

///|
/// Decide whether `env` may self-update, in main's order: platform, build kind,
/// npm, then the filesystem. Every check is local, so the gate runs before any
/// network access and a refusal costs nothing.
pub async fn classify_install(
  env : InstallEnv,
  dir_writable : async (String) -> Bool,
) -> InstallState {
  let refusal = fn(hint : String, is_release : Bool) {
    { can_self_update: false, hint, path: "", asset: "", current: None, is_release, }
  }
  let os = normalize_os(env.os)
  let arch = normalize_arch(env.arch)
  if os != "macos" && os != "linux" {
    if os == "windows" {
      return refusal(
        "self-update is not available on Windows; download the latest release from " +
        DEFAULT_RELEASE_ORIGIN +
        ".",
        false,
      )
    }
    return refusal(
      "self-update is not supported on \{os}; download the latest release from " +
      DEFAULT_RELEASE_ORIGIN +
      ".",
      false,
    )
  }
  let asset = match release_asset(os, arch) {
    Some(asset) => asset
    None => {
      return refusal(
        "self-update has no prebuilt binary for \{os}/\{arch}; download the latest release from " +
        DEFAULT_RELEASE_ORIGIN +
        ".",
        false,
      )
    }
  }
  let current = release_version(env.stamped)
  if current is None {
    return refusal(
      "self-update only applies to release binaries installed with install.sh; this binary reports \"" +
      env.display +
      "\". Reinstall with install.sh.",
      false,
    )
  }
  let npm_managed = env.npm_marker ||
    is_npm_managed_path(env.executable, env.cache_root)
  if npm_managed {
    return refusal(
      "this gilir is managed by npm; update it with \"npm install -g @armedi/gilir@latest\".",
      false,
    )
  }
  let path = resolve_install_path(env.executable, dir_writable) catch {
    error =>
      return refusal(
        "self-update cannot replace this binary: " +
        error_message(error),
        true,
      )
  }
  {
    can_self_update: true,
    hint: "",
    path,
    asset,
    current,
    is_release: true,
  }
}

///|
/// The result of `gilir self-update`, shaped like main's `SelfUpdateResult`:
/// what this binary is, what it could become, and what it did. `hint` and
/// `path` are omitted when empty, and `service_running` only appears after an
/// update, because only then can a running service hold the old binary.
pub(all) struct SelfUpdateResult {
  mut current : String
  mut target : String
  mut update_available : Bool
  mut updated : Bool
  mut can_self_update : Bool
  mut hint : String
  mut path : String
  mut service_running : Bool
}

///|
pub fn SelfUpdateResult::new(current : String, can_self_update : Bool, hint : String) -> Self {
  {
    current,
    target: "",
    update_available: false,
    updated: false,
    can_self_update,
    hint,
    path: "",
    service_running: false,
  }
}

///|
pub fn SelfUpdateResult::to_json(self : SelfUpdateResult) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["current"] = @json.Json::string(self.current)
  fields["target"] = @json.Json::string(self.target)
  fields["update_available"] = @json.Json::boolean(self.update_available)
  fields["updated"] = @json.Json::boolean(self.updated)
  fields["can_self_update"] = @json.Json::boolean(self.can_self_update)
  if self.hint.length() > 0 {
    fields["hint"] = @json.Json::string(self.hint)
  }
  if self.path.length() > 0 {
    fields["path"] = @json.Json::string(self.path)
  }
  if self.service_running {
    fields["service_running"] = @json.Json::boolean(true)
  }
  @json.Json::object(fields)
}

///|
/// The seams a real update uses. Tests replace them so no case depends on the
/// machine, the network, or a real service.
pub(all) struct Deps {
  env : InstallEnv
  origin : Origin
  /// A test seam for the asset name; unset in production.
  asset_override : String?
  /// The directory for the per-binary update lock.
  lock_dir : String
  smoke_test : async (String) -> String raise
  dir_writable : async (String) -> Bool
  probe_service : async () -> Bool
}

///|
/// Run `gilir self-update`: `--check` is read-only and permissive, while a real
/// update enforces the eligibility gate before any network access and reports a
/// refusal as a `Refused` error so the result shape survives.
pub async fn self_update(
  check_only : Bool,
  requested : String?,
  deps : Deps,
) -> @json.Json raise {
  let target = match requested {
    Some(value) => {
      let stripped = if value.has_prefix("v") {
        value[1:].to_owned()
      } else {
        value
      }
      // Defense in depth: the CLI validates the target before it reaches the
      // executor, and the executor validates it again because it builds URLs
      // from it.
      if @domain.SemVer::parse(stripped) is None {
        raise @protocol.Invalid("invalid version \"\{stripped}\"")
      }
      Some(stripped)
    }
    None => None
  }
  let state = classify_install(deps.env, deps.dir_writable)
  let result = SelfUpdateResult::new(
    deps.env.display, state.can_self_update, state.hint,
  )
  if check_only {
    return run_check(deps, state, result)
  }
  if !state.can_self_update {
    // No target is chosen: resolving the latest release would need the
    // network, and the gate runs before any request. The hint says why.
    result.target = match target {
      Some(value) => value
      None => ""
    }
    raise @protocol.Refused(result=result.to_json(), message=state.hint)
  }
  let resolved = match target {
    Some(value) => value
    None => resolve_latest(deps.origin)
  }
  result.target = resolved
  let current_release = match state.current {
    Some(version) => version
    None => {
      // The gate accepted this build, so it names a release; a missing parse
      // here would be a bug, not a downgrade. Keep it a refusal rather than
      // guess an order.
      result.can_self_update = false
      result.hint = "this build does not name a release version"
      raise @protocol.Refused(result=result.to_json(), message=result.hint)
    }
  }
  if @domain.SemVer::parse(resolved) == None {
    raise @protocol.Internal("release VERSION is not valid semver")
  }
  let resolved_version = @domain.SemVer::parse(resolved).unwrap()
  if resolved_version.compare(current_release) == 0 {
    // Same precedence, so there is nothing to do. Comparing precedence rather
    // than strings treats a rebuild that only changes build metadata as the
    // same release.
    return result.to_json()
  }
  result.update_available = resolved_version.is_newer(current_release)
  if target is None && !result.update_available {
    // The latest release is not newer than this binary: never downgrade
    // implicitly, for example when a local build runs ahead of Releases.
    return result.to_json()
  }
  // Serialize updates of this binary. Without it two overlapping runs can each
  // decide from their own startup version and the slower one silently
  // reinstalls an older release.
  let lock = acquire_update_lock(deps.lock_dir, state.path) catch {
    error =>
      match error {
        @protocol.Conflict(_) =>
          raise @protocol.Internal("another gilir self-update is already running")
        _ => raise @protocol.Internal("lock self-update: \{error_message(error)}")
      }
  }
  defer lock.close()
  // Re-read the installed version under the lock. If another run replaced the
  // binary while this one was choosing a target, the decision must be made
  // against what is on disk now, not against this process's startup version.
  let installed = installed_version(deps, state.path) catch { _ => None }
  match installed {
    Some(on_disk) => {
      result.current = on_disk.to_string()
      if target is None && !resolved_version.is_newer(on_disk) {
        return result.to_json()
      }
      if resolved_version.compare(on_disk) == 0 {
        return result.to_json()
      }
    }
    None => ()
  }
  let base = release_base_for(deps.origin.base, resolved) catch {
    error => raise @protocol.Internal(error_message(error))
  }
  let asset = match deps.asset_override {
    Some(value) => value
    None => state.asset
  }
  let checksum = fetch_checksum(deps.origin, base, resolved, asset)
  let staged = stage_binary(
    deps.origin, base, asset, state.path, checksum, MAX_ASSET_BYTES,
    DOWNLOAD_TIMEOUT_MS,
  )
  defer @async.protect_from_cancel(async fn() { cleanup_staging(staged.dir) })
  let reported = (deps.smoke_test)(staged.path) catch {
    error =>
      raise @protocol.Internal(
        "the downloaded \{asset} binary does not run on this system: " +
        error_message(error),
      )
  }
  let want = "gilir " + resolved
  if reported != want {
    raise @protocol.Internal(
      "the downloaded \{asset} binary reports \"\{reported}\", want \"\{want}\"",
    )
  }
  @fs.rename(staged.path, state.path, replace=true) catch {
    _ => raise @protocol.Internal("replace \{state.path}: cannot rename over it")
  }
  @fs.chmod(state.path, 0o755) catch { _ => () }
  result.updated = true
  result.path = state.path
  result.service_running = (deps.probe_service)() catch { _ => false }
  result.to_json()
}

///|
/// A raised error's message. A caught `Error` prints as its constructor name,
/// so an `AppError` has to be taken apart to keep the real reason in a message.
pub fn error_message(error : Error) -> String {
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
/// The read-only half: resolve the latest release and report whether this build
/// could take it, without downloading anything or touching the filesystem. A
/// build that names no release has no place in the ordering, so the answer is
/// false and the hint explains why instead of guessing.
async fn run_check(
  deps : Deps,
  _state : InstallState,
  result : SelfUpdateResult,
) -> @json.Json raise {
  let latest = resolve_latest(deps.origin)
  result.target = latest
  match release_version(deps.env.stamped) {
    Some(current) => {
      let available = match @domain.SemVer::parse(latest) {
        Some(latest) => latest.is_newer(current)
        None => false
      }
      result.update_available = available
    }
    None => {
      result.can_self_update = false
      if result.hint.length() == 0 {
        result.hint = "this build reports \"" +
          result.current +
          "\", which is not a release version; --check cannot tell whether " +
          latest +
          " is newer. Reinstall with install.sh."
      }
    }
  }
  result.to_json()
}

///|
/// The version the binary on disk reports. A binary that does not answer is
/// unknown, not an error: the update simply proceeds from its startup version.
async fn installed_version(
  deps : Deps,
  path : String,
) -> @domain.SemVer? {
  let reported = (deps.smoke_test)(path) catch { _ => return None }
  let version = match reported.split_once(" ") {
    Some(("gilir", version)) => version.to_owned()
    _ => return None
  }
  // Any parseable version is enough to order against the target. Unlike the
  // gate this is not deciding whether the file may be replaced, so a dirty or
  // pseudo build still contributes its precedence here, as main's does.
  let trimmed = version.trim().to_owned()
  let stripped = if trimmed.has_prefix("v") {
    trimmed[1:].to_owned()
  } else {
    trimmed
  }
  @domain.SemVer::parse(stripped)
}

///|
/// Remove a staging directory and everything in it. `rmdir` is `nocancel`, so a
/// cancelled update still cleans up.
async fn cleanup_staging(dir : String) -> Unit {
  @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
}

///|
/// Open the per-binary lock file. The lock lives in the temp directory, so the
/// install directory keeps only the binary, and its name is derived from the
/// target path so two installs do not block each other.
async fn acquire_update_lock(
  lock_dir : String,
  target : String,
) -> @fs.File raise @protocol.AppError {
  let path = self_update_lock_path(lock_dir, target)
  let file = @fs.open(
    path,
    mode=@fs.Mode::ReadWrite,
    create_mode=@fs.CreateMode::OpenOrCreate,
    permission=0o600,
  ) catch {
    _ => raise @protocol.Internal("cannot open lock file \{path}")
  }
  let locked = file.try_lock(@fs.Lock::Exclusive) catch { _ => false }
  if !locked {
    file.close()
    raise @protocol.Conflict("another gilir self-update is already running")
  }
  file
}

///|
/// The lock file for one installed binary: a digest of the target path keeps the
/// name short and unambiguous, and two different installs never share a lock.
pub fn self_update_lock_path(lock_dir : String, target : String) -> String {
  let digest = hex(@crypto.sha256(@utf8.encode(target)))
  let prefix = if lock_dir.has_suffix("/") { lock_dir } else { lock_dir + "/" }
  prefix + "gilir-self-update-" + digest[:16].to_owned() + ".lock"
}

///|
/// The path of the running executable. `argv[0]` may be a bare name found on
/// PATH, which would make the rename target unresolvable. On Linux the kernel
/// answers exactly, so `/proc/self/exe` wins and `argv[0]` is the fallback.
pub async fn executable_path() -> String {
  let proc_self = @fs.realpath("/proc/self/exe") catch { _ => "" }
  if proc_self.length() > 0 {
    return proc_self
  }
  match @env.args() {
    [first, ..] => {
      let path = first.to_string()
      if path.contains_char('/') {
        absolute(path)
      } else {
        match @env.get_env_var("PATH") {
          Some(value) => {
            for dir in value.split(":") {
              let candidate = dir.to_owned() + "/" + path
              let found = @fs.exists(candidate) catch { _ => false }
              if found {
                return absolute(candidate)
              }
            }
            ""
          }
          None => ""
        }
      }
    }
    [] => ""
  }
}

///|
/// The npm cache root, mirroring the launcher so an old wrapper without the
/// environment marker is still recognized by the place it put its binary.
pub fn cache_root() -> String {
  match @env.get_env_var("XDG_CACHE_HOME") {
    Some(value) if value.length() > 0 => value
    _ =>
      match @env.get_env_var("HOME") {
        Some(home) if home.length() > 0 => home + "/.cache"
        _ => ""
      }
  }
}

///|
/// Where the update lock lives: the temp directory, conventions and all.
pub fn lock_directory() -> String {
  match @env.get_env_var("TMPDIR") {
    Some(value) if value.length() > 0 => trim_trailing_slashes(value)
    _ => "/tmp"
  }
}

///|
pub async fn current_install_env() -> InstallEnv {
  let (display, stamped) = @version.build_version()
  {
    os: platform_os(),
    arch: platform_arch(),
    display,
    stamped,
    npm_marker: launched_by_npm(),
    executable: executable_path(),
    cache_root: cache_root(),
  }
}

///|
/// The os reported by the kernel, in the release's own names. `uname` is the
/// only portable answer here; a build cannot know its target OS at compile time
/// in this toolchain, so a failed lookup yields `unknown` and the gate refuses
/// with a message that does not read like a missing word.
pub async fn platform_os() -> String {
  let (code, stdout, _) = @process.collect_output("uname", ["-s"]) catch {
    _ => return "unknown"
  }
  if code != 0 {
    return "unknown"
  }
  let text = (stdout.text() catch { _ => "" }).trim().to_owned()
  if text.length() == 0 {
    return "unknown"
  }
  normalize_os(text)
}

///|
/// The architecture reported by the kernel, in the release's own names.
pub async fn platform_arch() -> String {
  let (code, stdout, _) = @process.collect_output("uname", ["-m"]) catch {
    _ => return "unknown"
  }
  if code != 0 {
    return "unknown"
  }
  let text = (stdout.text() catch { _ => "" }).trim().to_owned()
  if text.length() == 0 {
    return "unknown"
  }
  normalize_arch(text)
}

///|
/// Whether the npm launcher started this process. The marker is read once and
/// removed from the environment, so the managed service and the agents it starts
/// never inherit it and misread their own standalone install.
pub fn launched_by_npm() -> Bool {
  let present = @env.get_env_var("GILIR_NPM_LAUNCHER").unwrap_or("").length() >
    0
  if present {
    @env.unset_env_var("GILIR_NPM_LAUNCHER")
  }
  present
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
