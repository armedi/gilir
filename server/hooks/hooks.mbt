///|
/// Audit-event hooks: command executables and HTTP(S) webhooks. Each hook has
/// a durable cursor over the activity feed, delivers from its own worker and
/// retries a failed delivery with exponential backoff.

///|
/// One hook from the service's hooks file. `name` is the hook's stable
/// identity: it keys the persisted cursor and the `hook:<name>` actor events
/// written by the hook itself carry, so renaming a hook starts a new cursor.
#derive(Eq)
pub struct HookConfig {
  name : String
  events : Array[String]
  destination : HookDestination
}

///|
#derive(Eq)
pub(all) enum HookDestination {
  Command(Array[String])
  Webhook(String)
}

///|
/// Load and validate a hooks file. Every rule is checked here, before the
/// service opens its database or takes its lock: an invalid configuration is
/// a startup failure, not something a running service discovers later.
pub async fn load_configs(
  path : String,
) -> Array[HookConfig] raise @protocol.AppError {
  let text = @fs.read_file(path).text() catch {
    @os_error.OSError(_, context~) => raise @protocol.Invalid(context)
    _ => raise @protocol.Invalid("hooks file \{path}: cannot read the file")
  }
  parse_configs(path, text)
}

///|
/// Load and validate every `*.json` drop-in hook file from `dir`, in sorted
/// order. Each file holds a single hook object; non-`.json` files and
/// subdirectories are ignored, and a missing directory yields no hooks.
pub async fn load_dir_configs(
  dir : String,
) -> Array[HookConfig] raise @protocol.AppError {
  let present = @fs.exists(dir) catch {
    @os_error.OSError(_, context~) => raise @protocol.Invalid(context)
    _ => raise @protocol.Invalid("hooks directory \{dir}: cannot inspect directory")
  }
  if !present {
    return []
  }
  let dir_kind = @fs.kind(dir, follow_symlink=true) catch {
    @os_error.OSError(_, context~) => raise @protocol.Invalid(context)
    _ => raise @protocol.Invalid("hooks directory \{dir}: cannot inspect directory")
  }
  if dir_kind != @fs.FileKind::Directory {
    raise @protocol.Invalid("hooks directory \{dir}: not a directory")
  }
  let entries = @fs.readdir(dir, include_hidden=false, sort=true) catch {
    @os_error.OSError(_, context~) => raise @protocol.Invalid(context)
    _ => raise @protocol.Invalid("hooks directory \{dir}: cannot read directory")
  }
  let configs : Array[HookConfig] = []
  for entry in entries {
    if !entry.has_suffix(".json") {
      continue
    }
    let path = dir + "/" + entry
    let entry_kind = @fs.kind(path, follow_symlink=true) catch {
      @os_error.OSError(_, context~) => raise @protocol.Invalid(context)
      _ => raise @protocol.Invalid("hooks file \{path}: cannot inspect file")
    }
    if entry_kind == @fs.FileKind::Directory {
      continue
    }
    let text = @fs.read_file(path).text() catch {
      @os_error.OSError(_, context~) => raise @protocol.Invalid(context)
      _ => raise @protocol.Invalid("hooks file \{path}: cannot read the file")
    }
    let config = parse_single_config(path, text)
    for previous in configs {
      if previous.name == config.name {
        raise @protocol.Invalid(
          "hooks directory \{dir}: duplicate name \"\{config.name}\" in \{path}",
        )
      }
    }
    configs.push(config)
  }
  configs
}

///|
fn parse_hook(
  path : String,
  index : Int,
  entry : @json.Json,
) -> HookConfig raise @protocol.AppError {
  let fields = match entry {
    @json.Json::Object(fields) => fields
    _ =>
      raise @protocol.Invalid(
        "hooks file \{path}: hook \{index}: entries must be objects",
      )
  }
  for key, _ in fields {
    if !is_known_field(key) {
      raise @protocol.Invalid(
        "hooks file \{path}: json: unknown field \"\{key}\"",
      )
    }
  }
  let name = match field(fields, "name") {
    None => ""
    Some(@json.Json::Null) => ""
    Some(@json.Json::String(value)) => value
    Some(_) =>
      raise @protocol.Invalid(
        "hooks file \{path}: hook \{index}: \"name\" must be a string",
      )
  }
  let events : Array[String] = []
  match field(fields, "events") {
    None | Some(@json.Json::Null) => ()
    Some(@json.Json::Array(values)) =>
      for value in values {
        match value {
          @json.Json::String(event) => events.push(event)
          _ =>
            raise @protocol.Invalid(
              "hooks file \{path}: hook \{index}: \"events\" must be an array of strings",
            )
        }
      }
    Some(_) =>
      raise @protocol.Invalid(
        "hooks file \{path}: hook \{index}: \"events\" must be an array of strings",
      )
  }
  let command : Array[String]? = match field(fields, "command") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::Array(values)) => {
      let argv : Array[String] = []
      for value in values {
        match value {
          @json.Json::String(part) => argv.push(part)
          _ =>
            raise @protocol.Invalid(
              "hooks file \{path}: hook \{index}: \"command\" must be an argv array",
            )
        }
      }
      Some(argv)
    }
    Some(_) =>
      raise @protocol.Invalid(
        "hooks file \{path}: hook \{index}: \"command\" must be an argv array",
      )
  }
  let url : String? = match field(fields, "url") {
    None | Some(@json.Json::Null) => None
    Some(@json.Json::String(value)) =>
      if value.length() == 0 {
        None
      } else {
        Some(value)
      }
    Some(_) =>
      raise @protocol.Invalid(
        "hooks file \{path}: hook \{index}: \"url\" must be a string",
      )
  }
  validate_hook(path, index, name, events, command, url)
}

///|
fn validate_hook(
  path : String,
  index : Int,
  name : String,
  events : Array[String],
  command : Array[String]?,
  url : String?,
) -> HookConfig raise @protocol.AppError {
  let where_ = "hooks file \{path}: hook \{index}: "
  if !valid_hook_name(name) {
    raise @protocol.Invalid(
      where_ +
      "invalid name \"\{name}\": use 1-64 letters, digits, '.', '_' or '-', starting with a letter or digit",
    )
  }
  for event in events {
    if event.length() == 0 {
      raise @protocol.Invalid(where_ + "hook \"\{name}\": empty event type")
    }
  }
  let has_command = command is Some(_)
  let has_url = url is Some(_)
  if has_command == has_url {
    raise @protocol.Invalid(
      where_ + "hook \"\{name}\": exactly one of command or url is required",
    )
  }
  let destination = match (command, url) {
    (Some(argv), _) => {
      if argv.length() == 0 || argv[0].length() == 0 {
        raise @protocol.Invalid(
          where_ + "hook \"\{name}\": command must be a non-empty argv array",
        )
      }
      Command(argv)
    }
    (None, Some(value)) => {
      validate_hook_url(where_ + "hook \"\{name}\": ", value)
      Webhook(value)
    }
    _ =>
      raise @protocol.Invalid(
        where_ + "hook \"\{name}\": exactly one of command or url is required",
      )
  }
  { name, events, destination }
}

///|
fn is_known_field(key : String) -> Bool {
  equals_ignore_ascii_case(key, "name") ||
  equals_ignore_ascii_case(key, "events") ||
  equals_ignore_ascii_case(key, "command") ||
  equals_ignore_ascii_case(key, "url")
}

///|
/// Look a field up the way Go's decoder does: key matching ignores ASCII case.
fn field(fields : Map[String, @json.Json], wanted : String) -> @json.Json? {
  for key, value in fields {
    if equals_ignore_ascii_case(key, wanted) {
      return Some(value)
    }
  }
  None
}

///|
/// Every scan below is over ASCII delimiters, so it works on UTF-16 code units
/// and never splits a surrogate pair: `get_char` returns `None` for the two
/// halves of a non-BMP character and an index-based scan must not unwrap that.
fn code_unit(text : StringView, index : Int) -> Int32 {
  text.code_unit_at(index).to_int()
}

///|
fn is_ascii_alphanumeric(unit : Int32) -> Bool {
  (unit >= 'a'.to_int() && unit <= 'z'.to_int()) ||
  (unit >= 'A'.to_int() && unit <= 'Z'.to_int()) ||
  (unit >= '0'.to_int() && unit <= '9'.to_int())
}

///|
/// A hook name is its cursor key: keep it to the letters, digits and the three
/// separators a stable identifier can use.
fn valid_hook_name(name : String) -> Bool {
  let length = name.length()
  if length < 1 || length > 64 {
    return false
  }
  if !is_ascii_alphanumeric(code_unit(name, 0)) {
    return false
  }
  for i = 1; i < length; i = i + 1 {
    let unit = code_unit(name, i)
    if !(is_ascii_alphanumeric(unit) ||
      unit == '.'.to_int() ||
      unit == '_'.to_int() ||
      unit == '-'.to_int()) {
      return false
    }
  }
  true
}

///|
fn equals_ignore_ascii_case(text : StringView, lower : StringView) -> Bool {
  if text.length() != lower.length() {
    return false
  }
  for i = 0; i < text.length(); i = i + 1 {
    let mut actual = code_unit(text, i)
    if actual >= 'A'.to_int() && actual <= 'Z'.to_int() {
      actual = actual + 32
    }
    if actual != code_unit(lower, i) {
      return false
    }
  }
  true
}

///|
fn is_hex_digit(unit : Int32) -> Bool {
  (unit >= '0'.to_int() && unit <= '9'.to_int()) ||
  (unit >= 'a'.to_int() && unit <= 'f'.to_int()) ||
  (unit >= 'A'.to_int() && unit <= 'F'.to_int())
}

///|
fn index_of_char(text : StringView, needle : Char) -> Int? {
  let wanted = needle.to_int()
  for i = 0; i < text.length(); i = i + 1 {
    if code_unit(text, i) == wanted {
      return Some(i)
    }
  }
  None
}

///|
fn last_index_of_char(text : StringView, needle : Char) -> Int? {
  let wanted = needle.to_int()
  let mut found : Int? = None
  for i = 0; i < text.length(); i = i + 1 {
    if code_unit(text, i) == wanted {
      found = Some(i)
    }
  }
  found
}

///|
/// Rewrite a validated webhook URL into the form the HTTP client accepts. The
/// parser matches the scheme case-sensitively and treats everything up to the
/// first `/` as the host, so an uppercase scheme, a query-only target and a
/// fragment are normalized here the way Go's client handles them.
fn request_url(url : String) -> String {
  let colon = index_of_char(url, ':')
  let lowered = match colon {
    Some(at) => ascii_lower(url[:at]) + url[at:].to_owned()
    None => url
  }
  let text = lowered
  let rest_start = match colon {
    Some(at) =>
      if text[at + 1:].has_prefix("//") {
        at + 3
      } else {
        at + 1
      }
    None => 0
  }
  // The authority ends at the first `/`, `?` or `#`; the client treats
  // everything before that as the host.
  let mut authority_end = text.length()
  for i = rest_start; i < text.length(); i = i + 1 {
    let unit = code_unit(text, i)
    if unit == '/'.to_int() || unit == '?'.to_int() || unit == '#'.to_int() {
      authority_end = i
      break
    }
  }
  let mut path = text[authority_end:]
  match index_of_char(path, '#') {
    Some(position) => path = path[:position].to_owned()
    None => ()
  }
  let path = if path.length() == 0 {
    "/"
  } else if code_unit(path, 0) != '/'.to_int() {
    "/" + path.to_owned()
  } else {
    path.to_owned()
  }
  text[:authority_end].to_owned() + path
}

///|
fn ascii_lower(text : StringView) -> String {
  let out = StringBuilder()
  for i = 0; i < text.length(); i = i + 1 {
    let unit = code_unit(text, i)
    if unit >= 'A'.to_int() && unit <= 'Z'.to_int() {
      out.write_char((unit + 32).unsafe_to_char())
    } else {
      out.write_char(unit.unsafe_to_char())
    }
  }
  out.to_string()
}

///|
/// Validate a webhook URL. Errors never include the URL or parser details: the
/// URL may carry a token, and a hook failure is reported on stderr.
fn validate_hook_url(
  prefix : String,
  url : String,
) -> Unit raise @protocol.AppError {
  let malformed = @protocol.Invalid(prefix + "url is not a valid URL")
  // Syntax errors come first, exactly like `url.Parse`: invalid escapes,
  // control characters and non-numeric ports are rejected before the scheme.
  // Go validates escapes in the path and host but defers the query to
  // `Query()`, so `?sig=%zz` is accepted; control characters are always bad.
  let length = url.length()
  let mut query_start = length
  match index_of_char(url, '?') {
    Some(at) => query_start = at
    None => ()
  }
  let mut i = 0
  while i < length {
    let unit = code_unit(url, i)
    if unit < 0x20 || unit == 0x7f {
      raise malformed
    }
    if i < query_start && unit == '%'.to_int() {
      if i + 2 >= length ||
        !is_hex_digit(code_unit(url, i + 1)) ||
        !is_hex_digit(code_unit(url, i + 2)) {
        raise malformed
      }
      i = i + 3
    } else {
      i = i + 1
    }
  }
  let colon = index_of_char(url, ':')
  let scheme = match colon {
    Some(at) => url[:at]
    None => ""
  }
  if !(equals_ignore_ascii_case(scheme, "http") ||
    equals_ignore_ascii_case(scheme, "https")) {
    raise @protocol.Invalid(prefix + "url scheme must be http or https")
  }
  let rest = match colon {
    Some(at) =>
      if url[at + 1:].has_prefix("//") {
        url[at + 3:]
      } else {
        ""
      }
    None => ""
  }
  let mut authority_end = rest.length()
  for j = 0; j < rest.length(); j = j + 1 {
    let unit = code_unit(rest, j)
    if unit == '/'.to_int() || unit == '?'.to_int() || unit == '#'.to_int() {
      authority_end = j
      break
    }
  }
  let authority = rest[:authority_end]
  let at = last_index_of_char(authority, '@')
  let hostport = match at {
    Some(position) => authority[position + 1:]
    None => authority
  }
  let mut host = ""
  let mut port : String? = None
  if hostport.has_prefix("[") {
    match index_of_char(hostport, ']') {
      Some(close) => {
        host = hostport[1:close].to_owned()
        let after = hostport[close + 1:]
        if after.length() == 0 {
          ()
        } else if after.has_prefix(":") {
          port = Some(after[1:].to_owned())
        } else {
          raise malformed
        }
      }
      None => raise malformed
    }
  } else {
    match last_index_of_char(hostport, ':') {
      Some(position) => {
        host = hostport[:position].to_owned()
        port = Some(hostport[position + 1:].to_owned())
      }
      None => host = hostport.to_owned()
    }
  }
  match port {
    Some(value) =>
      for j = 0; j < value.length(); j = j + 1 {
        let unit = code_unit(value, j)
        if unit < '0'.to_int() || unit > '9'.to_int() {
          raise malformed
        }
      }
    None => ()
  }
  if host.length() == 0 {
    raise @protocol.Invalid(prefix + "url must include a host")
  }
  for j = 0; j < host.length(); j = j + 1 {
    let unit = code_unit(host, j)
    if unit == ' '.to_int() ||
      unit == '|'.to_int() ||
      unit == '^'.to_int() ||
      unit == '`'.to_int() ||
      unit == '{'.to_int() ||
      unit == '}'.to_int() ||
      unit == '\\'.to_int() {
      raise malformed
    }
  }
  match port {
    Some(value) =>
      if value.length() == 0 {
        raise @protocol.Invalid(prefix + "url port must not be empty")
      }
    None => ()
  }
  match at {
    Some(_) => raise @protocol.Invalid(prefix + "url must not contain credentials")
    None => ()
  }
}

///|
/// Index just past the first complete JSON value, so trailing data can be
/// reported as such instead of as a generic parse error.
fn top_level_array_end(text : String) -> Int? {
  let mut depth = 0
  let mut in_string = false
  let mut escaped = false
  for i = 0; i < text.length(); i = i + 1 {
    let unit = code_unit(text, i)
    if in_string {
      if escaped {
        escaped = false
      } else if unit == '\\'.to_int() {
        escaped = true
      } else if unit == '"'.to_int() {
        in_string = false
      }
    } else if unit == '"'.to_int() {
      in_string = true
    } else if unit == '['.to_int() || unit == '{'.to_int() {
      depth = depth + 1
    } else if unit == ']'.to_int() || unit == '}'.to_int() {
      depth = depth - 1
      if depth == 0 {
        return Some(i + 1)
      }
    }
  }
  None
}

///|
/// Parse and validate a single drop-in hook file (one JSON object). Exposed
/// for tests that exercise the rules without touching the filesystem.
fn parse_single_config(
  path : String,
  text : String,
) -> HookConfig raise @protocol.AppError {
  let trimmed = text.trim()
  if trimmed.length() == 0 || code_unit(trimmed, 0) != '{'.to_int() {
    raise @protocol.Invalid("hooks file \{path}: must be a JSON object")
  }
  match top_level_array_end(text) {
    Some(end) =>
      if text[end:].trim().length() > 0 {
        raise @protocol.Invalid(
          "hooks file \{path}: unexpected data after JSON object",
        )
      }
    None => ()
  }
  let value = @json.parse(text) catch {
    _ => raise @protocol.Invalid("hooks file \{path}: invalid JSON")
  }
  parse_hook(path, 0, value)
}

///|
/// Parse and validate a hooks file from text. Exposed for tests that exercise
/// the rules without touching the filesystem.
fn parse_configs(
  path : String,
  text : String,
) -> Array[HookConfig] raise @protocol.AppError {
  let trimmed = text.trim()
  if trimmed.length() == 0 || code_unit(trimmed, 0) != '['.to_int() {
    raise @protocol.Invalid("hooks file \{path}: must be a JSON array")
  }
  match top_level_array_end(text) {
    Some(end) =>
      if text[end:].trim().length() > 0 {
        raise @protocol.Invalid(
          "hooks file \{path}: unexpected data after JSON array",
        )
      }
    None => ()
  }
  let value = @json.parse(text) catch {
    _ => raise @protocol.Invalid("hooks file \{path}: invalid JSON")
  }
  let entries = match value {
    @json.Json::Array(items) => items
    _ => raise @protocol.Invalid("hooks file \{path}: must be a JSON array")
  }
  let configs : Array[HookConfig] = []
  for index, entry in entries {
    let config = parse_hook(path, index, entry)
    for previous in configs {
      if previous.name == config.name {
        raise @protocol.Invalid(
          "hooks file \{path}: hook \{index}: duplicate name \"\{config.name}\"",
        )
      }
    }
    configs.push(config)
  }
  configs
}
