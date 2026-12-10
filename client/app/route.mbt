///|
/// The dashboard's route table and URL parsing, ported from main's
/// `web/src/router.js` and `web/src/shell.js`.
///
/// The URL is the source of truth for which page is shown: a route is parsed
/// from `location.pathname` on load, after every push/replace, and on every
/// Back/Forward (`popstate`). Rabbita has no router, so the History API calls
/// live in `ffi.mbt` and the parse rules live here so they can be tested.
///
/// Keep these rules in sync with the server's page-path check (`is_page_path`
/// in `server/httpd/static.mbt`), which decides which direct loads answer with
/// the entry point.
#derive(Eq, @debug.Debug)
pub(all) enum Route {
  /// `/`
  Queue
  /// `/tasks/new`
  NewTask
  /// `/tasks/:taskId`, carrying the canonical id (`GILIR-<digits>`).
  TaskPage(String)
  /// `/projects`
  Projects
  /// `/projects/repos/new`
  AddRepo
  /// Any other address (main's `*404`).
  NotFound
}

///|
/// Canonicalise a task-id path segment, mirroring main's
/// `isTaskId`/`canonicalTaskId`: a case-insensitive `GILIR-` prefix followed by
/// a positive decimal without leading zeros that fits in an int64. Surrounding
/// space is rejected (main's route filter does not trim either). The canonical
/// spelling is upper case.
pub fn canonical_task_id(segment : String) -> String? {
  let length = segment.length()
  guard length > 6 else { return None }
  for i = 0; i < 6; i = i + 1 {
    let expected = PREFIX_CHARS.get_char(i).unwrap()
    guard segment.get_char(i) is Some(ch) && ascii_lower_char(ch) == expected else {
      return None
    }
  }
  let digits = segment[6:].to_owned()
  guard digits.length() > 0 && digits.length() <= 19 else { return None }
  for i = 0; i < digits.length(); i = i + 1 {
    guard digits.get_char(i) is Some(ch) && ch >= '0' && ch <= '9' else {
      return None
    }
  }
  // Reject leading zeros so GILIR-01 and GILIR-1 cannot alias two rows, and
  // reject zero itself: the sequence starts at 1.
  if digits == "0" {
    return None
  }
  if digits.length() > 1 && digits.get_char(0).unwrap() == '0' {
    return None
  }
  // A 19-digit suffix must still fit in an int64.
  if digits.length() == 19 && digits > MAX_INT64_DIGITS {
    return None
  }
  Some("GILIR-" + digits)
}

///|
pub fn is_task_id(segment : String) -> Bool {
  canonical_task_id(segment) is Some(_)
}

///|
/// The in-app href for a canonical task id. Canonical ids contain only
/// `[A-Z0-9-]`, so `encodeURIComponent` would be the identity.
pub fn task_path(id : String) -> String {
  "/tasks/" + id
}

///|
/// The URL of a route. `NotFound` has no address of its own; it is only ever
/// produced by parsing, never pushed.
pub fn Route::path(self : Route) -> String {
  match self {
    Queue => "/"
    NewTask => "/tasks/new"
    TaskPage(id) => task_path(id)
    Projects => "/projects"
    AddRepo => "/projects/repos/new"
    NotFound => "/"
  }
}

///|
/// Parse a pathname into a route.
pub fn parse_route(path : String) -> Route {
  // `location.pathname` carries no query or fragment, but a hand-built input
  // might; cut them so the same parser works on both.
  let cut = first_of(path, ['?', '#'])
  let path = match cut {
    Some(index) => path[:index].to_owned()
    None => path
  }
  let path = if path.length() == 0 { "/" } else { path }
  // A doubled slash is never a page; main's matcher rejects empty interior
  // segments.
  if path.contains("//") {
    return NotFound
  }
  let mut trimmed = path
  while trimmed.length() > 1 && trimmed.has_suffix("/") {
    trimmed = trimmed[:trimmed.length() - 1].to_owned()
  }
  let lower = ascii_lower(trimmed)
  match lower {
    "/" => Queue
    "/tasks/new" => NewTask
    "/projects" => Projects
    "/projects/repos/new" => AddRepo
    _ => {
      guard lower.has_prefix("/tasks/") else { return NotFound }
      let segment = trimmed[7:].to_owned()
      // The id is one segment; a deeper path is not a task page.
      if segment.contains("/") {
        return NotFound
      }
      // Solid's router percent-decodes a dynamic segment before matching, so
      // `/tasks/GILIR%2D1` opens GILIR-1. Mirror that: decode, then canonicalise.
      let decoded = match percent_decode(segment) {
        Some(value) => value
        None => return NotFound
      }
      match canonical_task_id(decoded) {
        Some(id) => TaskPage(id)
        None => NotFound
      }
    }
  }
}

///|
/// Percent-decode a path segment. Returns `None` for a malformed escape, which
/// the browser would have rejected too. Only the task segment is decoded: our
/// own links never carry escapes (canonical ids are `[A-Z0-9-]`), and the
/// server's page-path check (GILIR-5) compares the raw path, so decoding here
/// only widens what a direct load can reach — never a path the server refuses.
fn percent_decode(text : String) -> String? {
  if !text.contains("%") {
    return Some(text)
  }
  let bytes : Array[Byte] = []
  let mut i = 0
  while i < text.length() {
    let ch = match text.get_char(i) {
      Some(ch) => ch
      None => return None
    }
    if ch == '%' {
      if i + 2 >= text.length() {
        return None
      }
      let high = match hex_value(text.get_char(i + 1).unwrap()) {
        Some(value) => value
        None => return None
      }
      let low = match hex_value(text.get_char(i + 2).unwrap()) {
        Some(value) => value
        None => return None
      }
      bytes.push(((high * 16) + low).to_byte())
      i = i + 3
    } else if ch.to_int() < 128 {
      bytes.push(ch.to_int().to_byte())
      i = i + 1
    } else {
      // A non-ASCII char cannot come from a decoded path segment; leave the raw
      // bytes so canonical_task_id still rejects it.
      return None
    }
  }
  let decoded : String = @utf8.decode(Bytes::from_array(bytes)[:]) catch {
    _ => return None
  }
  Some(decoded)
}

///|
fn hex_value(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(ch.to_int() - 'a'.to_int() + 10)
  } else if ch >= 'A' && ch <= 'F' {
    Some(ch.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
/// The path to navigate to for `path`, or `None` when it resolves to the route
/// already shown. Repeating the current route must not stack a duplicate
/// history entry.
pub fn nav_target(current : Route, path : String) -> String? {
  if parse_route(path) == current {
    None
  } else {
    Some(path)
  }
}

///|
const PREFIX_CHARS : String = "gilir-"

///|
const MAX_INT64_DIGITS : String = "9223372036854775807"

///|
fn ascii_lower_char(ch : Char) -> Char {
  if ch >= 'A' && ch <= 'Z' {
    (ch.to_int() + 32).unsafe_to_char()
  } else {
    ch
  }
}

///|
fn ascii_lower(text : String) -> String {
  let buffer = StringBuilder()
  for i = 0; i < text.length(); i = i + 1 {
    match text.get_char(i) {
      Some(ch) => buffer.write_char(ascii_lower_char(ch))
      None => ()
    }
  }
  buffer.to_string()
}

///|
fn first_of(text : String, needles : Array[Char]) -> Int32? {
  for i = 0; i < text.length(); i = i + 1 {
    match text.get_char(i) {
      Some(ch) =>
        for needle in needles {
          if ch == needle {
            return Some(i)
          }
        }
      None => ()
    }
  }
  None
}
