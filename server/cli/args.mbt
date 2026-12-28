///|
/// Strict command-line argument parsing, mirroring main's `parseArguments`.
///
/// Every rejected shape has one message: an unknown flag, a duplicate flag, a
/// value on a boolean flag, a missing value, or a blank actor. A value may not
/// begin with `--`, and `--` ends flag parsing so a caller can pass a value
/// that would otherwise be read as a flag. The first fault wins, because main
/// reports the first error it saw rather than the last.

///|
pub(all) struct Arguments {
  positionals : Array[String]
  /// How many leading positionals came before `--`. The rest are literal values.
  before_separator : Int32
  json : Bool
  help : Bool
  version : Bool
  actor : String
  actor_set : Bool
  /// Value flags keyed without their leading `--`. A boolean flag is stored as
  /// "true", so a command build reads one map for both kinds.
  flags : Map[String, String]
  /// Flags in the order they appeared, so per-command validation can report
  /// the first flag that command does not accept.
  flag_order : Array[String]
}

///|
/// Parse one argv. The returned `String?` is the first fault: when it is Some,
/// the arguments are only useful for their `json` flag, which decides whether
/// the failure is written as a JSON envelope.
pub fn parse_arguments(
  args : Array[String],
  known_flags : Map[String, Bool],
  known_bool_flags : Map[String, Bool],
) -> (Arguments, String?) {
  let positionals : Array[String] = []
  let mut before_separator : Int32? = None
  let flags : Map[String, String] = Map([])
  let flag_order : Array[String] = []
  let seen : Map[String, Bool] = Map([])
  let mut json = false
  let mut help = false
  let mut version = false
  let mut actor = ""
  let mut actor_set = false
  let mut first_error : String? = None
  let fail = fn(message : String) {
    if first_error is None {
      first_error = Some(message)
    }
  }
  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    if arg == "--" {
      before_separator = Some(positionals.length())
      let mut rest = i + 1
      while rest < args.length() {
        positionals.push(args[rest])
        rest = rest + 1
      }
      break
    }
    if !arg.has_prefix("--") {
      positionals.push(arg)
      i = i + 1
      continue
    }
    let (name, inline, has_inline) = match arg.split_once("=") {
      Some((name, value)) => (name.to_owned(), value.to_owned(), true)
      None => (arg, "", false)
    }
    match name {
      "--json" => {
        json = true
        if has_inline {
          fail("flag --json does not take a value")
          i = i + 1
          continue
        }
        if seen.get(name).unwrap_or(false) {
          fail("duplicate flag --json")
          i = i + 1
          continue
        }
        seen[name] = true
      }
      "--help" => {
        help = true
        if has_inline {
          fail("flag --help does not take a value")
          i = i + 1
          continue
        }
        if seen.get(name).unwrap_or(false) {
          fail("duplicate flag --help")
          i = i + 1
          continue
        }
        seen[name] = true
      }
      "--version" => {
        // --version only marks the request; the caller turns it into a leading
        // `version` command token. It is a flag wherever it appears before --.
        version = true
        if has_inline {
          fail("flag --version does not take a value")
          i = i + 1
          continue
        }
        if seen.get(name).unwrap_or(false) {
          fail("duplicate flag --version")
          i = i + 1
          continue
        }
        seen[name] = true
      }
      "--actor" => {
        if seen.get(name).unwrap_or(false) {
          fail("duplicate flag --actor")
          i = i + 1
          continue
        }
        seen[name] = true
        let (value, ok, next) = take_value(args, i, inline, has_inline)
        i = next
        if !ok {
          fail("flag --actor requires a value")
          continue
        }
        // Go trims with `strings.TrimSpace`, which covers Unicode spaces too;
        // an explicitly blank `--actor` must be rejected, not sent on.
        if go_trim_space(value).length() == 0 {
          fail("flag --actor requires a non-empty value")
          continue
        }
        actor = value
        actor_set = true
      }
      _ => {
        let flag = name[2:].to_owned()
        if !known_flags.get(flag).unwrap_or(false) &&
          !known_bool_flags.get(flag).unwrap_or(false) {
          fail("unknown flag \{name}")
          i = i + 1
          continue
        }
        if seen.get(name).unwrap_or(false) {
          fail("duplicate flag \{name}")
          i = i + 1
          continue
        }
        seen[name] = true
        if known_bool_flags.get(flag).unwrap_or(false) {
          if has_inline {
            fail("flag \{name} does not take a value")
            i = i + 1
            continue
          }
          flags[flag] = "true"
          flag_order.push(flag)
          i = i + 1
          continue
        }
        let (value, ok, next) = take_value(args, i, inline, has_inline)
        i = next
        if !ok {
          fail("flag \{name} requires a value")
          continue
        }
        flags[flag] = value
        flag_order.push(flag)
      }
    }
    i = i + 1
  }
  let arguments : Arguments = {
    positionals,
    before_separator: before_separator.unwrap_or(positionals.length()),
    json,
    help,
    version,
    actor,
    actor_set,
    flags,
    flag_order,
  }
  (arguments, first_error)
}

///|
/// Read a value flag's value. An inline `--flag=value` always counts, even
/// empty; otherwise the next token is the value unless it is `--` or looks
/// like another flag. Returns the value, whether one was found, and the index
/// of the last consumed token.
fn take_value(
  args : Array[String],
  index : Int32,
  inline : String,
  has_inline : Bool,
) -> (String, Bool, Int32) {
  if has_inline {
    return (inline, true, index)
  }
  if index + 1 >= args.length() {
    return ("", false, index)
  }
  let next = args[index + 1]
  if next == "--" || next.has_prefix("--") {
    return ("", false, index)
  }
  (next, true, index + 1)
}
