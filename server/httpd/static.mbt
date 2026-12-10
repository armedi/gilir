///|
/// The static web bundle. main `embedweb` builds serve the compiled dashboard
/// from an embedded tree; every other build (and `GILIR_WEB_DIR`) serves a
/// directory on disk. Both are one provider so the request handler does not
/// care where a file came from.

///|
pub struct Web {
  priv source : WebSource
}

///|
priv enum WebSource {
  Embedded(Map[String, Bytes])
  Disk(String)
}

///|
/// The files the release binary embeds. They mirror the dashboard bundle's
/// entry point and the two generated assets.
pub fn Web::embedded() -> Web {
  let files : Map[String, Bytes] = Map([])
  files["index.html"] = @utf8.encode(@embedded.index_html())
  files["assets/styles.css"] = @utf8.encode(@embedded.styles_css())
  files["assets/app.js"] = @utf8.encode(@embedded.app_js())
  files["assets/favicon.svg"] = @utf8.encode(@embedded.favicon_svg())
  // The vendored WOFF2 faces are binary, so they go into the bundle as bytes
  // and are served with their own content type and the static CSP.
  for path in @embedded.font_paths() {
    // The bundle is keyed by `static_name`, which drops the leading slash.
    let name = if path.has_prefix("/") {
      path[1:].to_owned()
    } else {
      path
    }
    match @embedded.font(path) {
      Some(body) => files[name] = body
      None => ()
    }
  }
  { source: Embedded(files) }
}

///|
/// A bundle built from an in-memory file map, for tests.
pub fn Web::from_files(files : Map[String, Bytes]) -> Web {
  { source: Embedded(files) }
}

///|
/// Open a bundle directory. A directory without a regular `index.html` is not a
/// usable web interface, so it resolves to `None` exactly as main's `openWeb`
/// does.
pub async fn Web::open_dir(dir : String) -> Web? {
  let root = @fs.realpath(dir) catch { _ => return None }
  let kind = @fs.kind(root) catch { _ => return None }
  guard kind is @fs.FileKind::Directory else { return None }
  let web : Web = { source: Disk(root) }
  let index = web.lookup("index.html") catch { _ => return None }
  match index {
    Some(file) =>
      if file.size >= 0L {
        Some(web)
      } else {
        None
      }
    None => None
  }
}

///|
/// Resolve the web bundle main's `serve` would mount:
///
/// - `GILIR_WEB_DIR` set: serve that directory (or nothing when it has no
///   `index.html`).
/// - no embedded bundle: try `web/dist`.
/// - otherwise: the embedded bundle.
///
/// The returned note matches main's startup line.
pub async fn resolve_web(
  embedded : Web?,
  web_dir : String?,
) -> (Web?, String) {
  let requested = match web_dir {
    Some(value) if value.trim().length() > 0 => Some(value)
    _ => None
  }
  match (requested, embedded) {
    (Some(dir), _) => {
      match Web::open_dir(dir) {
        Some(web) => (Some(web), "web UI from \{dir}")
        None => (None, "no web UI (\{dir}/index.html not found)")
      }
    }
    (None, Some(web)) => (Some(web), "embedded web UI")
    (None, None) => {
      let dir = "web/dist"
      match Web::open_dir(dir) {
        Some(web) => (Some(web), "web UI from \{dir}")
        None => (None, "no web UI (\{dir}/index.html not found)")
      }
    }
  }
}

///|
/// A resolved regular file: its size, its modification time in Unix seconds
/// when the source has one (the embedded bundle has none, like Go's `embed`),
/// and where to read its bytes.
priv struct StaticFile {
  size : Int64
  mtime : Int64?
  content : FileContent
}

///|
priv enum FileContent {
  Memory(Bytes)
  OnDisk(String)
}

///|
/// Look up one regular file in the bundle. A path that resolves outside the
/// root, or to anything that is not a regular file, is absent.
async fn Web::lookup(self : Web, name : String) -> StaticFile? {
  match self.source {
    Embedded(files) =>
      match files.get(name) {
        Some(bytes) => Some({ size: bytes.length().to_int64(), mtime: None, content: Memory(bytes) })
        None => None
      }
    Disk(root) => {
      let candidate = root + "/" + name
      // Confine to the root: a symlink inside the bundle must not escape it,
      // which is the guarantee main gets from `os.Root`.
      let real = @fs.realpath(candidate) catch { _ => return None }
      if real != root && !real.has_prefix(root + "/") {
        return None
      }
      let kind = @fs.kind(real) catch { _ => return None }
      guard kind is @fs.FileKind::Regular else { return None }
      let size = @fs.file_size(real) catch { _ => return None }
      let (mtime_sec, _) = @fs.mtime(real) catch { _ => return None }
      Some({
        size,
        mtime: Some(mtime_sec),
        content: OnDisk(real),
      })
    }
  }
}

///|
/// Read `length` bytes starting at `start`. Disk reads seek, so a Range request
/// never reads the whole file.
async fn StaticFile::read(
  self : StaticFile,
  start : Int64,
  length : Int64,
) -> Bytes raise {
  if length <= 0L {
    return empty_bytes()
  }
  match self.content {
    Memory(bytes) => bytes.exact_view(start=start.to_int(), end=(start + length).to_int()).to_owned()
    OnDisk(path) => {
      let file = @fs.open(path, mode=@fs.Mode::ReadOnly)
      defer file.close()
      file.read_exactly_at(length.to_int(), position=start)
    }
  }
}

///|
/// Map a request path to the bundle file name it names, or `None` when the
/// path cannot name a file at all. This is main's `staticName`: a leading slash
/// is required, and the rest must be a clean relative path with no empty, `.`
/// or `..` element, no backslash, and no NUL.
pub fn static_name(url_path : String) -> String? {
  if url_path == "" || url_path == "/" {
    return Some("index.html")
  }
  if !url_path.has_prefix("/") {
    return None
  }
  let name = url_path[1:].to_owned()
  if name.length() == 0 {
    return None
  }
  for element in name.split("/") {
    if element == "" || element == "." || element == ".." {
      return None
    }
  }
  for i = 0; i < name.length(); i = i + 1 {
    let ch = name.get_char(i).unwrap()
    if ch == '\\' || ch == '\u{0}' {
      return None
    }
  }
  Some(name)
}

///|
/// Whether a path is a client-side page destination rather than a bundle file.
/// Only the shapes the dashboard's router owns are recognized, so a request for
/// a missing asset still 404s instead of answering with the entry point. Fixed
/// segments are matched case-insensitively, a trailing slash is accepted, and a
/// doubled slash never becomes a page.
pub fn is_page_path(url_path : String) -> Bool {
  if url_path.contains("//") {
    return false
  }
  let mut path = url_path
  while path.length() > 1 && path.has_suffix("/") {
    path = path[:path.length() - 1].to_owned()
  }
  let lower = ascii_lower(path)
  match lower {
    "/" | "/tasks/new" | "/projects" | "/projects/repos/new" => return true
    _ => ()
  }
  guard lower.has_prefix("/tasks/") else { return false }
  let id = path[7:].to_owned()
  // The client rejects surrounding space, so the literal segment must match
  // the trimmed id, and only a canonical positive integer is a page.
  if id != id.trim().to_owned() {
    return false
  }
  match @domain.parse_task_seq(id) {
    Some(_) => true
    None => false
  }
}

///|
fn ascii_lower(text : String) -> String {
  let buffer = StringBuilder()
  for i = 0; i < text.length(); i = i + 1 {
    let ch = text.get_char(i).unwrap()
    if ch >= 'A' && ch <= 'Z' {
      buffer.write_char((ch.to_int() + 32).unsafe_to_char())
    } else {
      buffer.write_char(ch)
    }
  }
  buffer.to_string()
}

///|
/// Resolve a request path to the bundle file that answers it: the file itself
/// when it is a regular file, otherwise `index.html` for a page path, otherwise
/// nothing. `index.html` is checked on every request, so a bundle that loses it
/// stops answering page loads.
async fn Web::resolve_static(
  self : Web,
  path : String,
) -> (String, StaticFile)? {
  match static_name(path) {
    Some(name) =>
      match self.lookup(name) {
        Some(file) => return Some((name, file))
        None => ()
      }
    None => ()
  }
  if is_page_path(path) {
    match self.lookup("index.html") {
      Some(file) => Some(("index.html", file))
      None => None
    }
  } else {
    None
  }
}
