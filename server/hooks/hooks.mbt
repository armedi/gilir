///|
/// Audit-event hooks: command executables and HTTP(S) webhooks. Each hook has
/// a durable cursor over the activity feed, delivers from its own worker and
/// retries a failed delivery with exponential backoff.

///|
/// One hook from the service's hooks file. `name` is the hook's stable
/// identity: it keys the persisted cursor and the `hook:<name>` actor events
/// written by the hook itself carry, so renaming a hook starts a new cursor.
pub struct HookConfig {
  name : String
  events : Array[String]
  destination : HookDestination
}

///|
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
    _ => raise @protocol.Invalid("hooks file \{path}: cannot read the file")
  }
  parse_configs(path, text)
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
      raise @protocol.Invalid("hooks file \{path}: unknown field \"\{key}\"")
    }
  }
  let name = match fields.get("name") {
    None => ""
    Some(@json.Json::Null) => ""
    Some(@json.Json::String(value)) => value
    Some(_) =>
      raise @protocol.Invalid(
        "hooks file \{path}: hook \{index}: \"name\" must be a string",
      )
  }
  let events : Array[String] = []
  match fields.get("events") {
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
  let command : Array[String]? = match fields.get("command") {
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
  let url : String? = match fields.get("url") {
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
  key == "name" || key == "events" || key == "command" || key == "url"
}

///|
fn is_ascii_alphanumeric(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') ||
  (ch >= 'A' && ch <= 'Z') ||
  (ch >= '0' && ch <= '9')
}

///|
/// A hook name is its cursor key: keep it to the letters, digits and the three
/// separators a stable identifier can use.
fn valid_hook_name(name : String) -> Bool {
  let length = name.length()
  if length < 1 || length > 64 {
    return false
  }
  if !is_ascii_alphanumeric(name.get_char(0).unwrap()) {
    return false
  }
  for i = 1; i < length; i = i + 1 {
    let ch = name.get_char(i).unwrap()
    if !(is_ascii_alphanumeric(ch) || ch == '.' || ch == '_' || ch == '-') {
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
    let mut actual = text.get_char(i).unwrap().to_int()
    if actual >= 'A'.to_int() && actual <= 'Z'.to_int() {
      actual = actual + 32
    }
    if actual != lower.get_char(i).unwrap().to_int() {
      return false
    }
  }
  true
}

///|
fn is_hex_digit(ch : Char) -> Bool {
  (ch >= '0' && ch <= '9') ||
  (ch >= 'a' && ch <= 'f') ||
  (ch >= 'A' && ch <= 'F')
}

///|
fn index_of_char(text : StringView, needle : Char) -> Int? {
  for i = 0; i < text.length(); i = i + 1 {
    if text.get_char(i).unwrap() == needle {
      return Some(i)
    }
  }
  None
}

///|
fn last_index_of_char(text : StringView, needle : Char) -> Int? {
  let mut found : Int? = None
  for i = 0; i < text.length(); i = i + 1 {
    if text.get_char(i).unwrap() == needle {
      found = Some(i)
    }
  }
  found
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
  let length = url.length()
  let mut i = 0
  while i < length {
    let ch = url.get_char(i).unwrap()
    if ch.to_int() < 0x20 || ch.to_int() == 0x7f {
      raise malformed
    }
    if ch == '%' {
      if i + 2 >= length ||
        !is_hex_digit(url.get_char(i + 1).unwrap()) ||
        !is_hex_digit(url.get_char(i + 2).unwrap()) {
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
    let ch = rest.get_char(j).unwrap()
    if ch == '/' || ch == '?' || ch == '#' {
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
        let ch = value.get_char(j).unwrap()
        if ch < '0' || ch > '9' {
          raise malformed
        }
      }
    None => ()
  }
  if host.length() == 0 {
    raise @protocol.Invalid(prefix + "url must include a host")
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
    let ch = text.get_char(i).unwrap()
    if in_string {
      if escaped {
        escaped = false
      } else if ch == '\\' {
        escaped = true
      } else if ch == '"' {
        in_string = false
      }
    } else if ch == '"' {
      in_string = true
    } else if ch == '[' || ch == '{' {
      depth = depth + 1
    } else if ch == ']' || ch == '}' {
      depth = depth - 1
      if depth == 0 {
        return Some(i + 1)
      }
    }
  }
  None
}

///|
/// Parse and validate a hooks file from text. Exposed for tests that exercise
/// the rules without touching the filesystem.
fn parse_configs(
  path : String,
  text : String,
) -> Array[HookConfig] raise @protocol.AppError {
  let trimmed = text.trim()
  if trimmed.length() == 0 || trimmed.get_char(0).unwrap() != '[' {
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
