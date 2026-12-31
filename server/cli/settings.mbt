///|
/// CLI helpers for repository settings. `build_repo_settings_args` is pure and
/// validates flags; `prepare_repo_settings_payload` runs in `run` because
/// reading a local env file is asynchronous. The local source filename never
/// reaches the wire payload.

///|
pub fn repo_settings_mutates(flags : Map[String, String]) -> Bool {
  flags.contains("setup") ||
  flags.contains("clear-setup") ||
  flags.contains("cpu") ||
  flags.contains("clear-cpu") ||
  flags.contains("memory") ||
  flags.contains("clear-memory") ||
  flags.contains("disk") ||
  flags.contains("clear-disk") ||
  flags.contains("env") ||
  flags.contains("remove-env")
}

///|
fn parse_setting_number(name : String, raw : String) -> Double raise Usage {
  let text = go_trim_space(raw)
  let value = @string.parse_double(text) catch {
    _ =>
      raise UsageError(
        "invalid \{name} \{go_quote(raw)}: must be a positive number",
      )
  }
  if !@domain.valid_minimum(value) {
    raise UsageError(
      "invalid \{name} \{go_quote(raw)}: must be a positive number",
    )
  }
  value
}

///|
fn add_setting_number(
  args : Map[String, @json.Json],
  flags : Map[String, String],
  flag : String,
  key : String,
) -> Unit raise Usage {
  let clear_flag = "clear-" + flag
  let has_value = flags.contains(flag)
  let has_clear = flags.contains(clear_flag)
  if has_value && has_clear {
    raise UsageError(
      "--\{flag} and --\{clear_flag} cannot be combined",
    )
  }
  if has_clear {
    args[key] = @json.null
  } else {
    match flags.get(flag) {
      Some(raw) => args[key] = @json.Json::number(parse_setting_number(flag, raw))
      None => ()
    }
  }
}

///|
pub fn build_repo_settings_args(
  positionals : Array[String],
  flags : Map[String, String],
) -> @json.Json raise Usage {
  let id = parse_id("repo id", positionals[0])
  let args : Map[String, @json.Json] = Map([
    ("repo_id", id_json(id)),
  ])
  if !repo_settings_mutates(flags) {
    return @json.Json::object(args)
  }
  let has_setup = flags.contains("setup")
  let has_clear_setup = flags.contains("clear-setup")
  if has_setup && has_clear_setup {
    raise UsageError("--setup and --clear-setup cannot be combined")
  }
  if has_clear_setup {
    args["setup"] = @json.null
  } else {
    match flags.get("setup") {
      Some(value) => args["setup"] = @json.Json::string(value)
      None => ()
    }
  }
  add_setting_number(args, flags, "cpu", "cpu")
  add_setting_number(args, flags, "memory", "memory")
  add_setting_number(args, flags, "disk", "disk")
  let mut env_path : String? = None
  match flags.get("env") {
    Some(encoded) => {
      let (raw_path, local_file) = match encoded.split_once("=") {
        Some(parts) => parts
        None => raise UsageError("--env requires <path>=<local-file>")
      }
      let local_file = local_file.to_owned()
      if raw_path.length() == 0 || local_file.length() == 0 {
        raise UsageError("--env requires <path>=<local-file>")
      }
      let path = match @domain.normalize_env_path(raw_path.to_owned()) {
        Some(path) => path
        None =>
          raise UsageError(
            "invalid env file path \{go_quote(raw_path.to_owned())}: must be relative to the repository root and stay inside it",
          )
      }
      env_path = Some(path)
      args["env_file_source"] = @json.Json::object({
        "path": @json.Json::string(path),
        "file": @json.Json::string(local_file),
      })
    }
    None => ()
  }
  match flags.get("remove-env") {
    Some(raw) => {
      let path = match @domain.normalize_env_path(raw) {
        Some(path) => path
        None =>
          raise UsageError(
            "invalid env file path \{go_quote(raw)}: must be relative to the repository root and stay inside it",
          )
      }
      if env_path == Some(path) {
        raise UsageError("--env and --remove-env cannot name the same path")
      }
      args["remove_env_files"] = @json.Json::array([
        @json.Json::string(path),
      ])
    }
    None => ()
  }
  @json.Json::object(args)
}

///|
/// Read the local file named by `--env`, if any, and turn the marker into a
/// normal env file upsert on the wire. File failures happen before any RPC.
pub async fn prepare_repo_settings_payload(
  payload : @json.Json,
) -> @json.Json raise {
  let fields = match payload {
    @json.Json::Object(fields) => fields
    _ => return payload
  }
  let source = match fields.get("env_file_source") {
    None => return payload
    Some(@json.Json::Object(source)) => source
    Some(_) =>
      raise @protocol.Internal("invalid env file source in command payload")
  }
  let path = match source.get("path") {
    Some(@json.Json::String(value)) => value
    _ => raise @protocol.Internal("invalid env file source path")
  }
  let source_file = match source.get("file") {
    Some(@json.Json::String(value)) => value
    _ => raise @protocol.Internal("invalid env file source file")
  }
  let data = @fs.read_file(source_file) catch {
    _ =>
      raise @protocol.Internal("cannot read env file \{go_quote(source_file)}")
  }
  let text = data.text() catch {
    _ =>
      raise @protocol.Internal(
        "env file \{go_quote(source_file)} is not valid UTF-8",
      )
  }
  let next : Map[String, @json.Json] = Map([])
  for key, value in fields {
    if key != "env_file_source" {
      next[key] = value
    }
  }
  next["env_files"] = @json.Json::array([
    @json.Json::object({
      "path": @json.Json::string(path),
      "content": @json.Json::string(text),
    }),
  ])
  @json.Json::object(next)
}
