///|
/// Command-line surface. Mutating commands speak the same typed JSON RPC as
/// the web client, so the CLI needs no database access of its own.
pub const VERSION : String = @version.VERSION

///|
pub struct Options {
  actor : String
  json : Bool
  help : Bool
  version : Bool
  positionals : Array[String]
  flags : Map[String, String]
  bool_flags : Map[String, Bool]
}

///|
/// The actor for CLI requests: `GILIR_ACTOR` when it names someone, otherwise
/// `user`. The service rejects a blank actor, so an empty variable must not be
/// forwarded as-is.
fn default_actor() -> String {
  match @env.get_env_var("GILIR_ACTOR") {
    Some(value) if @store.trim_unicode_space(value).length() > 0 => value
    _ => "user"
  }
}

///|
fn parse_options(args : Array[String]) -> Options {
  let positionals : Array[String] = []
  let flags : Map[String, String] = Map([])
  let bool_flags : Map[String, Bool] = Map([])
  let mut actor = default_actor()
  let mut json = false
  let mut help = false
  let mut version = false
  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    if arg == "--" {
      i = i + 1
      while i < args.length() {
        positionals.push(args[i])
        i = i + 1
      }
      break
    } else if arg == "--actor" && i + 1 < args.length() {
      actor = args[i + 1]
      i = i + 2
    } else if arg.has_prefix("--actor=") {
      actor = arg[8:].to_owned()
      i = i + 1
    } else if arg == "--json" {
      json = true
      i = i + 1
    } else if arg == "--help" || arg == "-h" {
      help = true
      i = i + 1
    } else if arg == "--version" || arg == "-v" {
      version = true
      i = i + 1
    } else if arg.has_prefix("--") {
      let name = arg[2:].to_owned()
      match name.split_once("=") {
        Some((key, value)) => {
          flags[key.to_owned()] = value.to_owned()
          i = i + 1
        }
        None =>
          if i + 1 < args.length() && !args[i + 1].has_prefix("--") {
            flags[name] = args[i + 1]
            i = i + 2
          } else {
            bool_flags[name] = true
            i = i + 1
          }
      }
    } else {
      positionals.push(arg)
      i = i + 1
    }
  }
  { actor, json, help, version, positionals, flags, bool_flags, }
}

///|
fn flag(options : Options, name : String) -> String? {
  options.flags.get(name)
}

///|
fn has_flag(options : Options, name : String) -> Bool {
  options.bool_flags.get(name).unwrap_or(false) ||
  options.flags.get(name) != None
}

///|
/// `approve` always approves and `changes`/`request-changes` always request
/// changes. `review` approves only on an explicit `--approve`: a bare
/// `--message` requests changes, as the usage line reads, because approving
/// moves the task to done and must never be the silent default.
fn review_approves(
  command : String,
  options : Options,
) -> Bool raise @protocol.AppError {
  match command {
    "approve" => true
    "changes" | "request-changes" => false
    _ => {
      let approve = has_flag(options, "approve")
      let changes = has_flag(options, "changes")
      if approve && changes {
        raise @protocol.Invalid("review takes --approve or --changes, not both")
      }
      let has_message = flag(options, "message") != None ||
        options.positionals.length() > 2
      if !approve && !changes && !has_message {
        raise @protocol.Invalid(
          "review needs --approve, or --message <markdown> to request changes",
        )
      }
      approve
    }
  }
}

///|
fn require_positional(
  options : Options,
  index : Int32,
  name : String,
) -> String raise @protocol.AppError {
  if index >= options.positionals.length() {
    raise @protocol.Invalid("\{name} is required")
  }
  options.positionals[index]
}

///|
fn require_flag(
  options : Options,
  name : String,
) -> String raise @protocol.AppError {
  match flag(options, name) {
    Some(value) => value
    None => raise @protocol.Invalid("--\{name} is required")
  }
}

///|
fn id_arg(value : String, label : String) -> Int64 raise @protocol.AppError {
  let parsed = @string.parse_int(value) catch {
    _ => raise @protocol.Invalid("\{label} must be a positive integer")
  }
  let id = parsed.to_int64()
  if id <= 0L {
    raise @protocol.Invalid("\{label} must be a positive integer")
  }
  id
}

///|
fn base_url() -> String {
  @env.get_env_var("GILIR_URL").unwrap_or("http://127.0.0.1:44547")
}

///|
async fn rpc(
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  rpc_at(base_url(), actor, command, args)
}

///|
async fn rpc_at(
  base : String,
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  let request = @json.Json::object({
    "id": @json.Json::string(@store.Store::now().to_string()),
    "command": @json.Json::string(command),
    "actor": @json.Json::string(actor),
    "args": args,
  })
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  let (_, body) = @http.post(
    base + "/api/v1/rpc",
    request.stringify(),
    headers~,
  ) catch {
    _ => raise @protocol.Internal("cannot reach Gilir at \{base}")
  }
  let text = body.text() catch { _ => "{}" }
  let value = @json.parse(text) catch {
    _ => raise @protocol.Internal("Gilir returned invalid JSON")
  }
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => raise @protocol.Internal("Gilir returned an unexpected response")
  }
  let ok = match fields.get("ok") {
    Some(@json.Json::True) => true
    _ => false
  }
  if ok {
    fields
    .get("result")
    .unwrap_or(@json.Json::object({ "ok": @json.Json::boolean(true) }))
  } else {
    let error = fields.get("error").unwrap_or(@json.null)
    let code = match error {
      @json.Json::Object(fields) =>
        match fields.get("code") {
          Some(@json.Json::String(value)) => value
          _ => "internal_error"
        }
      _ => "internal_error"
    }
    let message = match error {
      @json.Json::Object(fields) =>
        match fields.get("message") {
          Some(@json.Json::String(value)) => value
          _ => "command failed"
        }
      _ => "command failed"
    }
    match code {
      "not_found" => raise @protocol.NotFound(message)
      "invalid" => raise @protocol.Invalid(message)
      "conflict" => raise @protocol.Conflict(message)
      _ => raise @protocol.Internal(message)
    }
  }
}

///|
fn print_result(options : Options, value : @json.Json) -> Unit {
  if options.json {
    println(value.stringify())
  } else {
    println(value.stringify(indent=2))
  }
}

///|
fn object(entries : Array[(String, @json.Json)]) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  for entry in entries {
    fields[entry.0] = entry.1
  }
  @json.Json::object(fields)
}

///|
fn str(value : String) -> @json.Json {
  @json.Json::string(value)
}

///|
fn num(value : Int64) -> @json.Json {
  @json.Json::number(value.to_double())
}

///|
async fn execute(options : Options) -> Unit raise @protocol.AppError {
  let command = options.positionals[0]
  match command {
    "project" => {
      let sub = require_positional(options, 1, "project command")
      match sub {
        "list" =>
          print_result(options, rpc(options.actor, "project.list", object([])))
        "create" => {
          let name = require_positional(options, 2, "name")
          print_result(
            options,
            rpc(options.actor, "project.create", object([("name", str(name))])),
          )
        }
        "rename" => {
          let id = id_arg(require_positional(options, 2, "id"), "project id")
          let name = require_positional(options, 3, "name")
          print_result(
            options,
            rpc(
              options.actor,
              "project.rename",
              object([("id", num(id)), ("name", str(name))]),
            ),
          )
        }
        "remove" => {
          let id = id_arg(require_positional(options, 2, "id"), "project id")
          print_result(
            options,
            rpc(options.actor, "project.remove", object([("id", num(id))])),
          )
        }
        _ => raise @protocol.Invalid("unknown project command \{sub}")
      }
    }
    "repo" => {
      let sub = require_positional(options, 1, "repo command")
      match sub {
        "list" => {
          let entries : Array[(String, @json.Json)] = []
          match flag(options, "project") {
            Some(value) =>
              entries.push(("project_id", num(id_arg(value, "project id"))))
            None => ()
          }
          print_result(
            options,
            rpc(options.actor, "repo.list", object(entries)),
          )
        }
        "add" => {
          let path = require_positional(options, 2, "path")
          let entries : Array[(String, @json.Json)] = [("path", str(path))]
          match flag(options, "project") {
            Some(value) =>
              entries.push(("project_id", num(id_arg(value, "project id"))))
            None => ()
          }
          print_result(options, rpc(options.actor, "repo.add", object(entries)))
        }
        "link" | "unlink" => {
          let repo_id = id_arg(
            require_positional(options, 2, "repo-id"),
            "repo id",
          )
          let project_id = id_arg(
            require_positional(options, 3, "project-id"),
            "project id",
          )
          print_result(
            options,
            rpc(
              options.actor,
              "repo." + sub,
              object([
                ("repo_id", num(repo_id)),
                ("project_id", num(project_id)),
              ]),
            ),
          )
        }
        "remove" => {
          let id = id_arg(require_positional(options, 2, "id"), "repo id")
          print_result(
            options,
            rpc(options.actor, "repo.remove", object([("id", num(id))])),
          )
        }
        _ => raise @protocol.Invalid("unknown repo command \{sub}")
      }
    }
    "list" => {
      let entries : Array[(String, @json.Json)] = []
      match flag(options, "project") {
        Some(value) =>
          entries.push(("project_id", num(id_arg(value, "project id"))))
        None => ()
      }
      match flag(options, "repo") {
        Some(value) => entries.push(("repo_id", num(id_arg(value, "repo id"))))
        None => ()
      }
      match flag(options, "status") {
        Some(value) => entries.push(("status", str(value)))
        None => ()
      }
      match flag(options, "priority") {
        Some(value) => entries.push(("priority", str(value)))
        None => ()
      }
      print_result(options, rpc(options.actor, "task.list", object(entries)))
    }
    "create" => {
      let title = require_positional(options, 1, "title")
      let entries : Array[(String, @json.Json)] = [
        ("title", str(title)),
        ("repo_id", num(id_arg(require_flag(options, "repo"), "repo id"))),
      ]
      match flag(options, "project") {
        Some(value) =>
          entries.push(("project_id", num(id_arg(value, "project id"))))
        None => ()
      }
      match flag(options, "body") {
        Some(value) => entries.push(("body", str(value)))
        None => ()
      }
      match flag(options, "status") {
        Some(value) => entries.push(("status", str(value)))
        None => ()
      }
      match flag(options, "priority") {
        Some(value) => entries.push(("priority", str(value)))
        None => ()
      }
      print_result(options, rpc(options.actor, "task.create", object(entries)))
    }
    "show" => {
      let id = require_positional(options, 1, "id")
      print_result(
        options,
        rpc(options.actor, "task.show", object([("id", str(id))])),
      )
    }
    "delete" => {
      let id = require_positional(options, 1, "id")
      print_result(
        options,
        rpc(options.actor, "task.delete", object([("id", str(id))])),
      )
    }
    "update" => {
      let id = require_positional(options, 1, "id")
      let entries : Array[(String, @json.Json)] = [("id", str(id))]
      for name in ["title", "body", "status", "priority", "message"] {
        match flag(options, name) {
          Some(value) => entries.push((name, str(value)))
          None => ()
        }
      }
      match flag(options, "repo") {
        Some(value) => entries.push(("repo_id", num(id_arg(value, "repo id"))))
        None => ()
      }
      print_result(options, rpc(options.actor, "task.update", object(entries)))
    }
    "block" => {
      let id = require_positional(options, 1, "id")
      let message = require_flag(options, "message")
      print_result(
        options,
        rpc(
          options.actor,
          "task.block",
          object([("id", str(id)), ("message", str(message))]),
        ),
      )
    }
    "unblock" => {
      let id = require_positional(options, 1, "id")
      let entries : Array[(String, @json.Json)] = [("id", str(id))]
      match flag(options, "message") {
        Some(value) => entries.push(("message", str(value)))
        None => ()
      }
      print_result(options, rpc(options.actor, "task.unblock", object(entries)))
    }
    "depend" | "undepend" => {
      let id = require_positional(options, 1, "id")
      let blocker = require_positional(options, 2, "blocker id")
      print_result(
        options,
        rpc(
          options.actor,
          "task.depend",
          object([
            ("id", str(id)),
            ("blocker_id", str(blocker)),
            ("present", @json.Json::boolean(command == "depend")),
          ]),
        ),
      )
    }
    "comment" => {
      let id = require_positional(options, 1, "id")
      let message = require_positional(options, 2, "message")
      print_result(
        options,
        rpc(
          options.actor,
          "task.comment",
          object([("id", str(id)), ("message", str(message))]),
        ),
      )
    }
    "comment-edit" => {
      let id = require_positional(options, 1, "id")
      let comment_id = id_arg(
        require_positional(options, 2, "comment id"),
        "comment id",
      )
      let message = require_positional(options, 3, "message")
      print_result(
        options,
        rpc(
          options.actor,
          "task.comment.edit",
          object([
            ("id", str(id)),
            ("comment_id", num(comment_id)),
            ("message", str(message)),
          ]),
        ),
      )
    }
    "comment-remove" => {
      let id = require_positional(options, 1, "id")
      let comment_id = id_arg(
        require_positional(options, 2, "comment id"),
        "comment id",
      )
      print_result(
        options,
        rpc(
          options.actor,
          "task.comment.remove",
          object([("id", str(id)), ("comment_id", num(comment_id))]),
        ),
      )
    }
    // The embedded manual and the historical CLI both spelled this
    // `request-changes`; accept the alias rather than break agents.
    "review" | "approve" | "changes" | "request-changes" => {
      let id = require_positional(options, 1, "id")
      let approve = review_approves(command, options)
      let entries : Array[(String, @json.Json)] = [
        ("id", str(id)),
        ("approve", @json.Json::boolean(approve)),
      ]
      match flag(options, "message") {
        Some(value) => entries.push(("message", str(value)))
        None =>
          match options.positionals.length() {
            n if n > 2 => entries.push(("message", str(options.positionals[2])))
            _ => ()
          }
      }
      print_result(options, rpc(options.actor, "task.review", object(entries)))
    }
    "service" => service_command(options)
    "self-update" => @updater.self_update(has_flag(options, "check"))
    "skill" => print_skill(options.json)
    _ =>
      raise @protocol.Invalid("unknown command \{command}; run `gilir --help`")
  }
}

///|
/// The managed service is the singleton recorded under the data directory, so
/// `service` controls talk to that instance. `GILIR_URL` still wins when set,
/// which keeps a development server usable from the same CLI.
/// The managed instance's URL from the recorded service, if one is alive. The
/// queue belongs to that singleton, so `GILIR_URL` must not redirect
/// `service pause`/`concurrency` at an unrelated foreground server.
async fn managed_service_url() -> String? noraise {
  let record = read_service_record() catch { _ => return None }
  match record {
    Some(record) => if is_service(record) { Some(record.url) } else { None }
    None => None
  }
}

///|
async fn service_rpc(
  actor : String,
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  match managed_service_url() {
    Some(url) => rpc_at(url, actor, command, args)
    None =>
      raise @protocol.Conflict(
        "the managed service is not running; start it with `gilir service start`",
      )
  }
}

///|
async fn service_command(options : Options) -> Unit raise @protocol.AppError {
  let sub = require_positional(options, 1, "service command")
  match sub {
    "status" =>
      // Report a stopped service locally: there is no server to query once the
      // managed instance is gone, and that is a normal state, not an error.
      match @env.get_env_var("GILIR_URL") {
        Some(value) if value.trim().length() > 0 =>
          print_result(
            options,
            service_rpc(options.actor, "service.status", object([])),
          )
        _ => {
          let running = match read_service_record() {
            Some(record) => is_service(record)
            None => false
          }
          if running {
            print_result(
              options,
              service_rpc(options.actor, "service.status", object([])),
            )
          } else {
            print_result(
              options,
              object([
                ("running", @json.Json::boolean(false)),
                ("paused", @json.Json::boolean(false)),
                ("max_concurrency", num(1L)),
              ]),
            )
          }
        }
      }
    "pause" =>
      print_result(
        options,
        service_rpc(
          options.actor,
          "service.update",
          object([("paused", @json.Json::boolean(true))]),
        ),
      )
    "resume" =>
      print_result(
        options,
        service_rpc(
          options.actor,
          "service.update",
          object([("paused", @json.Json::boolean(false))]),
        ),
      )
    "concurrency" => {
      let value = require_positional(options, 2, "max concurrency")
      print_result(
        options,
        service_rpc(
          options.actor,
          "service.update",
          object([("max_concurrency", num(id_arg(value, "max concurrency")))]),
        ),
      )
    }
    "start" | "stop" | "restart" => lifecycle(options, sub)
    _ => raise @protocol.Invalid("unknown service command \{sub}")
  }
}

///|
async fn lifecycle(
  options : Options,
  sub : String,
) -> Unit raise @protocol.AppError {
  lifecycle_run(options, sub)
  println("service \{sub}: ok")
}

///|
pub fn help_text() -> String {
  (
    #|gilir tracks projects, repositories, and tasks for coding agents.
    #|Agents: run `gilir skill` first; it prints the workflows and invariants
    #|this help omits.
    #|
    #|Usage:
    #|  gilir [--actor <actor>] [--json] <command> [arguments]
    #|
    #|Projects:
    #|  gilir project list
    #|  gilir project create <name>
    #|  gilir project rename <id> <name>
    #|  gilir project remove <id>
    #|
    #|Repositories:
    #|  gilir repo list [--project <id>]
    #|  gilir repo add <path> [--project <id>]
    #|  gilir repo link <repo-id> <project-id>
    #|  gilir repo unlink <repo-id> <project-id>
    #|  gilir repo remove <id>
    #|
    #|Tasks:
    #|  gilir list [--project <id>] [--repo <id>] [--status <status>] [--priority <priority>]
    #|  gilir create <title> --repo <id> [--project <id>] [--body <markdown>]
    #|  gilir show <id>
    #|  gilir update <id> [--title <title>] [--body <markdown>] [--status <status>] [--priority <priority>]
    #|  gilir delete <id>
    #|  gilir block <id> --message <markdown>
    #|  gilir unblock <id> [--message <markdown>]
    #|  gilir depend <id> <blocker-id>
    #|  gilir undepend <id> <blocker-id>
    #|  gilir comment <id> <message>
    #|  gilir review <id> --approve | --message <markdown>
    #|  gilir approve <id>
    #|  gilir changes <id> <message>
    #|
    #|Server:
    #|  gilir serve [--host <host>] [--port <port>] [--db <path>]
    #|  gilir service start|restart [--host <host>] [--port <port>] [--db <path>]
    #|  gilir service stop|status|pause|resume|concurrency <n>
    #|  gilir self-update [--check]
    #|  gilir skill
    #|
    #|Global options: --actor <actor>, --json, --help, --version
  )
}

///|
pub async fn run(args : Array[String]) -> Unit raise @protocol.AppError {
  if args.length() == 0 {
    println(help_text())
    return
  }
  let options = parse_options(args)
  if options.version {
    println("gilir \{VERSION}")
    return
  }
  if options.help {
    println(help_text())
    return
  }
  if options.positionals.length() == 0 {
    println(help_text())
    return
  }
  if options.positionals[0] == "serve" {
    serve_run(options)
    return
  }
  execute(options)
}
