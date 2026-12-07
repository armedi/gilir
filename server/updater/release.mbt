///|
/// The release origin and the release metadata around it: which host
/// `self-update` talks to, how it resolves the latest release, the strict
/// SHA256SUMS reader and the streamed, capped download.
///
/// The port's own release layout is the contract: `GILIR_RELEASE_BASE` points
/// at the *latest download* directory, which serves a `VERSION` artifact plus
/// `SHA256SUMS` and the platform assets. A pinned release is the same base
/// with `/latest/download` rewritten to `/download/v<version>`.

///|
/// The release origin as configured, plus the two facts that decide which
/// URLs may leave the machine: whether it is the canonical GitHub origin (which
/// must always be HTTPS, redirects included) and whether plain HTTP was
/// explicitly allowed for a mirror or a test server.
pub(all) struct Origin {
  base : String
  https_only : Bool
  allow_http : Bool
}

///|
pub const DEFAULT_RELEASE_ORIGIN : String =
  "https://github.com/armedi/gilir/releases/latest/download"

///|
/// GitHub Release assets redirect to object storage once, so a few hops are
/// normal. Main draws the line at ten; more is a misconfigured or hostile
/// endpoint.
pub const MAX_REDIRECTS : Int32 = 10

///|
pub const METADATA_TIMEOUT_MS : Int = 30_000

///|
pub const DOWNLOAD_TIMEOUT_MS : Int = 300_000

///|
pub const SMOKE_TIMEOUT_MS : Int = 15_000

///|
/// SHA256SUMS is a handful of lines; a megabyte is already generous.
pub const MAX_CHECKSUM_BYTES : Int = 1 << 20

///|
/// Release binaries are tens of megabytes. Reading one byte past this cap is
/// what detects an oversized body instead of silently truncating it.
pub const MAX_ASSET_BYTES : Int64 = 128L << 20

///|
fn ascii_lower(text : String) -> String {
  let out = StringBuilder()
  // Characters, not code units: a surrogate's second unit has no character of
  // its own, so indexing by `length()` would panic on non-BMP input.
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
fn trim_trailing_slashes(value : String) -> String {
  let mut end = value.length()
  while end > 0 && value.get_char(end - 1) == Some('/') {
    end = end - 1
  }
  value[:end].to_owned()
}

///|
/// Recognize the canonical GitHub origin in any spelling: either scheme, any
/// host-name case, a trailing slash or an explicit default port. Main treats
/// such a spelling as the default rather than a mirror, because asking GitHub
/// over HTTP is never intended and a mirror spelling must not skip the
/// redirect downgrade check.
pub fn is_default_origin(value : String) -> Bool {
  let trimmed = trim_trailing_slashes(value)
  let lower = ascii_lower(trimmed)
  let rest = if lower.has_prefix("https://") {
    trimmed[8:].to_owned()
  } else if lower.has_prefix("http://") {
    trimmed[7:].to_owned()
  } else {
    return false
  }
  // Drop a default port spelled out explicitly.
  let rest = match rest.split_once("/") {
    Some((host, path)) => {
      let mut host = host.to_owned()
      if host.has_suffix(":443") {
        host = host[:host.length() - 4].to_owned()
      } else if host.has_suffix(":80") {
        host = host[:host.length() - 3].to_owned()
      }
      host + "/" + path.to_owned()
    }
    None => rest
  }
  ascii_lower(rest) == "github.com/armedi/gilir/releases/latest/download"
}

///|
/// Build the origin from the environment. Unset, empty or any spelling of the
/// canonical GitHub origin becomes the HTTPS default; a mirror is used as
/// written and may only speak plain HTTP with `GILIR_RELEASE_ALLOW_HTTP=1`.
pub fn origin_from(
  base_env : String?,
  allow_http_env : String?,
) -> Origin {
  let configured = match base_env {
    Some(value) => trim_trailing_slashes(value.trim().to_owned())
    None => ""
  }
  if configured.length() == 0 || is_default_origin(configured) {
    // ALLOW_HTTP never opens the canonical origin: a spelling of GitHub's own
    // releases URL is https-only in every hop.
    return { base: DEFAULT_RELEASE_ORIGIN, https_only: true, allow_http: false, }
  }
  let allow_http = match allow_http_env {
    Some(value) => value.trim() == "1"
    None => false
  }
  { base: configured, https_only: false, allow_http, }
}

///|
/// Check one hop of a request. The default origin must be HTTPS on every hop;
/// a mirror needs the explicit opt-in before it may use plain HTTP, so a typo
/// in a mirror URL cannot silently downgrade a download.
fn ensure_scheme_allowed(origin : Origin, url : String) -> Unit raise @protocol.AppError {
  let lower = ascii_lower(url)
  if lower.has_prefix("https://") {
    return
  }
  if origin.https_only {
    raise @protocol.Internal(
      "refusing to follow non-HTTPS redirect to \{url}",
    )
  }
  if origin.allow_http && lower.has_prefix("http://") {
    return
  }
  raise @protocol.Internal("release URL must use https: \{url}")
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
/// One opened response: the URL that finally answered (after redirects) and the
/// streaming client that still owns the connection. The caller reads the body
/// through `client` and closes it.
pub struct Fetched {
  url : String
  code : Int32
  client : @http.Client
}

///|
/// Open a release URL, following at most `MAX_REDIRECTS` redirects. Every hop
/// passes the scheme check, so a downgrade cannot hide behind a redirect. The
/// response body is streamed, never buffered here: the caller bounds it.
///
/// Connecting and waiting for the response headers is bounded per hop, the way
/// main's `ResponseHeaderTimeout` is: a server that accepts a connection and
/// then never answers cannot hang the command. The body read has its own,
/// longer bound at the call site.
async fn open(
  origin : Origin,
  url : String,
) -> Fetched raise @protocol.AppError {
  let mut target = url
  let mut hops = 0
  while hops <= MAX_REDIRECTS {
    ensure_scheme_allowed(origin, target)
    let (response, client) = @async.with_timeout(
      METADATA_TIMEOUT_MS,
      error=@protocol.Internal("cannot reach \{target}"),
      async fn() {
        @http.get_stream(target) catch {
          _ => raise @protocol.Internal("cannot reach \{target}")
        }
      },
    ) catch {
      error => raise @protocol.Internal(error_message(error))
    }
    if response.code >= 300 && response.code < 400 {
      let location = match
        response.headers.get(@http.CaseInsensitiveString("location")) {
        Some(value) => value
        None => {
          client.close()
          raise @protocol.Internal("redirect without Location from \{target}")
        }
      }
      client.close()
      target = resolve_location(target, location)
      hops = hops + 1
      continue
    }
    return { url: target, code: response.code, client, }
  }
  raise @protocol.Internal("stopped after \{MAX_REDIRECTS} redirects")
}

///|
/// Read a response body up to `limit` bytes, failing one byte past it. Reading
/// the extra byte is what tells an oversized body from one that exactly fits.
async fn read_capped(
  client : @http.Client,
  limit : Int64,
) -> Bytes raise @protocol.AppError {
  let chunks : Array[Bytes] = []
  let mut total : Int64 = 0
  while true {
    let chunk = client.read_some(max_len=65536) catch {
      _ => raise @protocol.Internal("download failed")
    }
    match chunk {
      Some(data) => {
        total = total + data.length().to_int64()
        if total > limit {
          raise @protocol.Internal(
            "release asset is larger than \{limit} bytes",
          )
        }
        chunks.push(data)
      }
      None => break
    }
  }
  let mut out = b""
  for chunk in chunks {
    out = out + chunk
  }
  out
}

///|
/// Read a body without treating its size as an error, up to a generous hard
/// bound. Used where a size mismatch has its own message and must come from the
/// parser rather than from this layer; the bound still stops an infinite body.
async fn read_until_closed(
  client : @http.Client,
  hard_bound : Int64,
) -> Bytes raise @protocol.AppError {
  let chunks : Array[Bytes] = []
  let mut total : Int64 = 0
  while true {
    let chunk = client.read_some(max_len=65536) catch {
      _ => raise @protocol.Internal("download failed")
    }
    match chunk {
      Some(data) => {
        total = total + data.length().to_int64()
        if total > hard_bound {
          raise @protocol.Internal("download failed: body is too large")
        }
        chunks.push(data)
      }
      None => break
    }
  }
  let mut out = b""
  for chunk in chunks {
    out = out + chunk
  }
  out
}

///|
/// Read a whole small text body, with the caller's own error messages.
async fn fetch_text(
  origin : Origin,
  url : String,
  failure : String,
) -> String raise @protocol.AppError {
  let fetched = open(origin, url)
  defer fetched.client.close()
  if fetched.code < 200 || fetched.code >= 300 {
    raise @protocol.Internal(
      "\{failure}: \{fetched.url} returned HTTP \{fetched.code}",
    )
  }
  let bytes = @async.with_timeout(METADATA_TIMEOUT_MS, async fn() {
    read_capped(fetched.client, MAX_CHECKSUM_BYTES.to_int64())
  }) catch {
    _ => raise @protocol.Internal("\{failure}: download failed")
  }
  @utf8.decode_lossy(bytes[:])
}

///|
/// Resolve the latest release's version from the configured base. The port
/// layout serves a `VERSION` artifact next to the assets, so no GitHub API call
/// and no tag-URL parsing is needed, and a mirror works the same way.
async fn resolve_latest(origin : Origin) -> String raise @protocol.AppError {
  let text = fetch_text(
    origin, origin.base + "/VERSION", "query the latest release",
  ) catch {
    // Keep the precise reason (a transport error, or the HTTP status the
    // server returned) instead of replacing it with a generic one.
    error => raise @protocol.Internal(error_message(error))
  }
  // The artifact is written with a trailing newline; the version is the first
  // line. A body that is not a version is a broken release, not a version.
  let lines = text.split("\n").to_array()
  let line = if lines.length() > 0 { lines[0].to_owned() } else { "" }
  let version = trim_carriage_return(line)
  if version.length() == 0 {
    raise @protocol.Internal(
      "could not determine the latest release from \{origin.base}/VERSION",
    )
  }
  if @domain.SemVer::parse(version) is None {
    raise @protocol.Internal(
      "could not determine the latest release from \{origin.base}/VERSION",
    )
  }
  version
}

///|
fn trim_carriage_return(value : String) -> String {
  if value.has_suffix("\r") {
    value[:value.length() - 1].to_owned()
  } else {
    value
  }
}

///|
/// The explicit release URL for a version. The latest base carries
/// `/latest/download`, which is rewritten to `/download/v<version>` so every
/// artifact comes from the tag being installed; a base that does not end that
/// way cannot address a pinned release, and saying so beats installing whatever
/// it happens to serve.
fn release_base_for(
  configured : String,
  version : String,
) -> String raise @protocol.AppError {
  let suffix = "/latest/download"
  if configured.has_suffix(suffix) {
    configured[:configured.length() - suffix.length()].to_owned() +
    "/download/v" +
    version
  } else if configured.has_suffix("/download/v" + version) {
    configured
  } else {
    raise @protocol.Invalid(
      "GILIR_RELEASE_BASE \{configured} cannot address release v\{version}; it must end in /latest/download",
    )
  }
}

///|
/// Strip one leading `*` (the sha256sum binary marker) and any leading `./`.
fn checksum_name(field : String) -> String {
  if field.has_prefix("*") {
    field[1:].to_owned()
  } else {
    field
  }
}

///|
/// Read `<sha256>  <file>` lines, the sha256sum format SHA256SUMS uses. Exactly
/// two whitespace-separated fields; the binary marker (`*file`) is accepted;
/// CRLF is tolerated; the first line naming `asset` wins; the digest must be
/// 64 hexadecimal characters, compared in lowercase.
pub fn parse_sha256sums(
  data : Bytes,
  asset : String,
) -> String raise @protocol.AppError {
  if data.length() > MAX_CHECKSUM_BYTES {
    raise @protocol.Internal("SHA256SUMS is larger than expected")
  }
  let text = @utf8.decode_lossy(data[:])
  for raw in text.split("\n") {
    let line = trim_carriage_return(raw.to_owned())
    let fields = split_whitespace(line)
    if fields.length() != 2 {
      continue
    }
    if checksum_name(fields[1]) != asset {
      continue
    }
    let checksum = ascii_lower(fields[0])
    if !is_lower_hex(checksum, 64) {
      raise @protocol.Internal(
        "SHA256SUMS has an invalid checksum for \{asset}",
      )
    }
    return checksum
  }
  raise @protocol.Internal("SHA256SUMS has no checksum for \{asset}")
}

///|
/// Split on runs of spaces and tabs, the way `strings.Fields` does, so a
/// tab-separated SHA256SUMS reads the same as a space-separated one.
fn split_whitespace(line : String) -> Array[String] {
  let fields : Array[String] = []
  let current = StringBuilder()
  for ch in line {
    if ch == ' ' || ch == '\t' {
      if current.to_string().length() > 0 {
        fields.push(current.to_string())
        current.reset()
      }
    } else {
      current.write_char(ch)
    }
  }
  if current.to_string().length() > 0 {
    fields.push(current.to_string())
  }
  fields
}

///|
fn is_lower_hex(value : String, length : Int) -> Bool {
  if value.length() != length {
    return false
  }
  for ch in value {
    if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')) {
      return false
    }
  }
  true
}

///|
/// Fetch SHA256SUMS for one release. A missing file and a broken server are
/// different problems, so they get different messages.
async fn fetch_checksum(
  origin : Origin,
  base : String,
  version : String,
  asset : String,
) -> String raise @protocol.AppError {
  let url = base + "/SHA256SUMS"
  let fetched = open(origin, url)
  defer fetched.client.close()
  if fetched.code == 404 {
    raise @protocol.Internal(
      "release v\{version} has no SHA256SUMS; self-update needs one to verify \{asset}",
    )
  }
  if fetched.code < 200 || fetched.code >= 300 {
    raise @protocol.Internal(
      "download SHA256SUMS for v\{version}: HTTP \{fetched.code}",
    )
  }
  // Read without failing at the cap, so the parser owns the size decision and
  // keeps its distinct "larger than expected" message for any oversized file,
  // exactly as main's `io.LimitReader` does. A body far past the cap only
  // wastes one extra MiB of reading, not a wrong message.
  let bytes = @async.with_timeout(METADATA_TIMEOUT_MS, async fn() {
    read_until_closed(fetched.client, MAX_CHECKSUM_BYTES.to_int64() * 2L)
  }) catch {
    error =>
      raise @protocol.Internal(
        "download SHA256SUMS for v\{version}: \{error_message(error)}",
      )
  }
  let checksum = parse_sha256sums(bytes, asset) catch {
    error =>
      raise @protocol.Internal(
        "release v\{version}: \{error_message(error)}",
      )
  }
  checksum
}

///|
/// A staged download: the private directory beside the target and the file held
/// in it. Renaming out of that directory into the target is atomic.
pub struct Staged {
  dir : String
  path : String
}

///|
/// Download one release asset into a private directory beside the target,
/// streaming it to disk while hashing, and verifying the SHA-256 on the way.
/// The caller removes `dir` on every path.
async fn stage_binary(
  origin : Origin,
  base : String,
  asset : String,
  target_path : String,
  want : String,
  cap : Int64,
  timeout_ms : Int,
) -> Staged raise @protocol.AppError {
  let url = base + "/" + asset
  let fetched = open(origin, url)
  defer fetched.client.close()
  if fetched.code < 200 || fetched.code >= 300 {
    raise @protocol.Internal("download \{url}: HTTP \{fetched.code}")
  }
  let dir = create_staging_dir(parent_dir(target_path))
  let staged = dir + "/" + asset
  let file = @fs.open(
    staged,
    mode=@fs.Mode::WriteOnly,
    create_mode=@fs.CreateMode::CreateNew,
    permission=0o755,
  ) catch {
    _ => {
      @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
      raise @protocol.Internal("create staged binary beside \{target_path}")
    }
  }
  let hasher = @crypto.SHA256::new()
  let mut total : Int64 = 0
  // A cancellation is re-raised after cleanup rather than swallowed: the
  // difference between "the body was too big" and "this process was asked to
  // stop" must survive, and `protect_from_cancel` keeps the cleanup able to
  // run. `timed_out` distinguishes the download timeout from those cases.
  let mut timed_out = false
  let timeout_message = "timed out after \{timeout_ms / 1000}s"
  let copied = @async.with_timeout(
    timeout_ms,
    error=@protocol.Internal(timeout_message),
    async fn() {
      let mut more = true
      let mut ok = true
      while more && ok {
        let chunk = fetched.client.read_some(max_len=65536) catch {
          _ => {
            ok = false
            None
          }
        }
        match chunk {
          Some(data) => {
            total = total + data.length().to_int64()
            if total > cap {
              ok = false
            } else {
              file.write(data)
              hasher.update(data)
            }
          }
          None => more = false
        }
      }
      ok
    },
  ) catch {
    error => {
      timed_out = error_message(error).contains("timed out")
      false
    }
  }
  let sync_ok = try {
    file.sync()
    true
  } catch {
    _ => false
  }
  file.close()
  if !copied {
    @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
    if total > cap {
      raise @protocol.Internal(
        "download \{asset}: release asset is larger than \{cap} bytes",
      )
    }
    if timed_out {
      raise @protocol.Internal("download \{asset}: \{timeout_message}")
    }
    raise @protocol.Internal("download \{asset}: download failed")
  }
  if !sync_ok {
    @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
    raise @protocol.Internal("write staged binary: cannot flush \{staged}")
  }
  @fs.chmod(staged, 0o755) catch {
    _ => {
      @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
      raise @protocol.Internal("set permissions on \{staged}")
    }
  }
  let actual = hex(hasher.finalize())
  if actual != want {
    @fs.rmdir(dir, recursive=true, allow_missing=true) catch { _ => () }
    raise @protocol.Internal(
      "checksum mismatch for \{asset}: expected \{want}, got \{actual}",
    )
  }
  { dir, path: staged, }
}

///|
async fn create_staging_dir(parent : String) -> String raise @protocol.AppError {
  let mut attempt = 0
  while attempt < 8 {
    let candidate = parent + "/.gilir-self-update-" + random_suffix()
    let created = try {
      @fs.mkdir(candidate, permission=0o700)
      true
    } catch {
      _ => false
    }
    if created {
      return candidate
    }
    attempt = attempt + 1
  }
  raise @protocol.Internal("create staging directory beside \{parent}")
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
/// The version a binary at `path` reports, run under a hard timeout with its
/// output bounded so a staged binary that hangs, floods its output or leaves a
/// child holding the pipe open cannot hang or bloat the update.
///
/// A freshly written executable can transiently fail with `ETXTBSY` ("Text file
/// busy") when another process forked while the write end was still open; Go's
/// `os/exec` retries that and so must this, because the staged binary is written
/// immediately before it is run.
pub async fn run_version(
  path : String,
  timeout_ms : Int,
) -> String raise @protocol.AppError {
  let mut attempt = 0
  let mut last = ""
  let mut done = false
  while attempt < 6 && !done {
    // The attempt reports its failure as `Err`, but any escape (a panic in a
    // helper) is folded into the same message rather than propagating.
    let outcome : Result[String, String] = try {
      run_version_once(path, timeout_ms)
    } catch {
      error => Err(error_message(error))
    }
    match outcome {
      Ok(version) => return version
      Err(message) => {
        last = message
        if !message.contains("Text file busy") {
          done = true
        } else {
          attempt = attempt + 1
          @async.sleep(20)
        }
      }
    }
  }
  raise @protocol.Internal(last)
}

///|
/// One attempt at reading `path --version`. A failure is returned as a message
/// so the caller can decide whether it is worth retrying.
async fn run_version_once(
  path : String,
  timeout_ms : Int,
) -> Result[String, String] {
  let (reader, writer) = @process.read_from_process() catch {
    _ => return Err("cannot capture output")
  }
  let sink = @process.redirect_to_file(
    "/dev/null",
    create_mode=@fs.CreateMode::OpenOrCreate,
    permission=0o600,
  ) catch {
    _ => {
      reader.close()
      return Err("cannot discard output")
    }
  }
  let devnull = @process.redirect_from_file("/dev/null") catch {
    _ => {
      reader.close()
      sink.close()
      return Err("cannot open /dev/null")
    }
  }
  // A dedicated timeout error lets the catch below tell "the child never
  // exited" apart from a real failure (ENOEXEC, EACCES, a non-zero exit), so a
  // wrong-architecture asset reports why instead of claiming a timeout.
  let captured = @async.with_timeout(timeout_ms, error=@protocol.Internal(
    "timed out after \{timeout_ms / 1000}s",
  ), async fn() {
    @async.with_task_group(async fn(group) {
      let process = @process.spawn(
        group,
        path,
        ["--version"],
        stdin=devnull,
        stdout=writer,
        stderr=sink,
        cancel_handler=@process.hard_cancel(),
      )
      // Keep reading after the cap so the child never blocks on a full pipe;
      // only the first `SMOKE_OUTPUT_CAP` bytes are kept.
      let chunks : Array[Bytes] = []
      let mut kept : Int = 0
      while true {
        let chunk = reader.read_some(max_len=4096) catch { _ => None }
        match chunk {
          Some(data) => {
            if kept < SMOKE_OUTPUT_CAP {
              chunks.push(data)
              kept = kept + data.length()
            }
          }
          None => break
        }
      }
      let code = process.wait()
      (code, chunks)
    })
  }) catch {
    error => {
      reader.close()
      sink.close()
      return Err(error_message(error))
    }
  }
  reader.close()
  sink.close()
  let (code, chunks) = captured
  if code != 0 {
    return Err("exit status \{code}")
  }
  let out = StringBuilder()
  let mut budget = SMOKE_OUTPUT_CAP
  for chunk in chunks {
    let take = if chunk.length() < budget {
      chunk.length()
    } else {
      budget
    }
    out.write_string(@utf8.decode_lossy(chunk[:take]))
    budget = budget - take
    if budget <= 0 {
      break
    }
  }
  Ok(out.to_string().trim().to_owned())
}

///|
pub const SMOKE_OUTPUT_CAP : Int = 4096
