///|
/// The CLI entry point.
///
/// `run` is pure with respect to I/O: it parses argv, resolves and validates
/// one command, calls the injected executor, and returns the exact bytes main
/// would write to stdout and stderr plus the exit code. The executable writes
/// those bytes and exits; tests check them without spawning a process.
///
/// Exit codes follow main: 2 for a usage error (before any command runs), 1 for
/// a failed command, and 0 otherwise. Under `--json` a failure is a JSON
/// envelope on stderr, except a refusal, which also keeps its result on stdout.

///|
/// One command's complete observable outcome.
pub(all) struct Outcome {
  code : Int
  stdout : String
  stderr : String
}


///|
/// Run one argv. `default_actor` is the trimmed `GILIR_ACTOR` (or empty when
/// unset); `execute` sends a command to the service and returns its result.
pub async fn run(
  argv : Array[String],
  default_actor~ : String,
  execute~ : async (String, String, @json.Json) -> @json.Json raise,
  now~ : () -> Int64 = @store.Store::now,
) -> Outcome {
  let (args, parse_error) = parse_arguments(
    argv, known_flags(), known_bool_flags(),
  )
  match parse_error {
    Some(message) => return failed(args.json, message, 2)
    None => ()
  }

  // --version is a global flag, but it names the local `version` command. A
  // leading token keeps the later help and validation checks on the same path
  // as `gilir version`.
  let mut positionals = args.positionals
  let mut before_separator = args.before_separator
  if args.version {
    let with_version = ["version"]
    for positional in positionals {
      with_version.push(positional)
    }
    positionals = with_version
    before_separator = before_separator + 1
  }

  // `-h` is `--help`, but only before the command or right after a command or
  // group name, so a value such as `gilir comment GILIR-1 -h` still reaches the
  // command as written. After `--` it is always a value.
  let mut help = args.help
  match short_help_index(positionals, before_separator) {
    Some(index) => {
      help = true
      let without = positionals[:index].to_owned()
      for positional in positionals[index + 1:] {
        without.push(positional)
      }
      positionals = without
    }
    None => ()
  }

  if help {
    let text = help_for(positionals)
    if args.json {
      return {
        code: 0,
        stdout: json_text(@json.Json::object({
          "help": @json.Json::string(text),
        })),
        stderr: "",
      }
    }
    return { code: 0, stdout: text_block(text), stderr: "" }
  }

  let (spec, rest) = try {
    resolve_command(positionals)
  } catch {
    UsageError(message) => return failed(args.json, message, 2)
  }
  try {
    spec.validate(rest, args)
  } catch {
    UsageError(message) => return failed(args.json, message, 2)
  }

  match spec.kind {
    Version => {
      if args.json {
        return {
          code: 0,
          stdout: json_text(@json.Json::object({
            "version": @json.Json::string(display_version()),
          })),
          stderr: "",
        }
      }
      return {
        code: 0,
        stdout: text_block("gilir " + display_version()),
        stderr: "",
      }
    }
    Execute | SelfUpdate => ()
  }

  // An unusable default (unset or whitespace) falls back to "user". The HTTP
  // API rejects a blank actor on every command, including reads, so a
  // whitespace GILIR_ACTOR must not turn a working read into a failure.
  let mut actor = go_trim_space(default_actor)
  if actor.length() == 0 {
    actor = "user"
  }
  if args.actor_set {
    actor = args.actor
  }

  let payload = try {
    match spec.build {
      Some(build) => build(rest, args.flags)
      None => @json.Json::object(Map([]))
    }
  } catch {
    UsageError(message) => return failed(args.json, spec.path + ": " + message, 2)
  }

  let mut wire = spec.wire
  let payload = if spec.path == "repo settings" {
    try {
      let prepared = prepare_repo_settings_payload(payload)
      if repo_settings_mutates(args.flags) {
        wire = "repo.settings.update"
      }
      prepared
    } catch {
      UsageError(message) => return failed(
        args.json,
        spec.path + ": " + message,
        2,
      )
      error => return failed(args.json, app_error_message(error), 1)
    }
  } else {
    payload
  }

  let result : @json.Json? = try {
    Some(execute(wire, actor, payload))
  } catch {
    @protocol.Refused(result~, message~) => {
      // A refusal still carries a result: JSON callers get that shape on
      // stdout and the reason on stderr, so neither stream repeats the other.
      if !spec.silent && args.json {
        return {
          code: 1,
          stdout: json_text(result),
          stderr: error_envelope(message),
        }
      }
      return failed(args.json, message, 1)
    }
    error => return failed(args.json, app_error_message(error), 1)
  }

  if spec.silent {
    return { code: 0, stdout: "", stderr: "" }
  }
  let value = result.unwrap_or(@json.Json::null())
  if args.json {
    return { code: 0, stdout: json_text(value), stderr: "" }
  }
  let context : HumanContext = { flags: args.flags, now, }
  let rendered = match spec.human {
    Some(human) => human(value, context)
    None => human_text(value)
  }
  { code: 0, stdout: rendered, stderr: "" }
}

///|
/// The message of a raised error. The protocol's own errors carry their
/// message; anything else is reported as a command failure so a bug still
/// prints one line instead of a stack trace.
fn app_error_message(error : Error) -> String {
  match error {
    @protocol.NotFound(message)
    | @protocol.Invalid(message)
    | @protocol.Conflict(message)
    | @protocol.Internal(message) => message
    _ => "command failed: " + error.to_string()
  }
}

///|
/// A failure outcome: the JSON envelope under `--json`, `gilir: <message>`
/// otherwise, always on stderr.
fn failed(json : Bool, message : String, code : Int) -> Outcome {
  let stderr = if json {
    error_envelope(message)
  } else {
    "gilir: " + message + "\n"
  }
  { code, stdout: "", stderr }
}

///|
/// The `{"error": …}` envelope main writes to stderr under `--json`.
fn error_envelope(message : String) -> String {
  json_text(@json.Json::object({ "error": @json.Json::string(message) }))
}
