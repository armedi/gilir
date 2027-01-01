///|
/// The command table: one entry per CLI command, mirroring main's
/// `commandSpecs`.
///
/// A spec knows its usage line, summary and help text, which positionals and
/// flags it accepts, how to turn parsed arguments into the wire payload, and
/// how to render its result for a human. Nothing here talks to the service; it
/// is pure description plus validation and builders.

///|
pub(all) suberror Usage {
  /// A usage error: reported on stderr with exit 2, before any command runs.
  UsageError(String)
}

///|
pub(all) enum CommandKind {
  /// Sent to the service over the command API.
  Execute
  /// `gilir version`: the binary's version.
  Version
  /// `gilir self-update`: local update, listed with the other local commands.
  SelfUpdate
}

///|
/// Runtime context a human renderer may need. `flags` keeps whether scope flags
/// such as `--repo` were passed, and `now` makes relative ages deterministic in
/// tests.
pub(all) struct HumanContext {
  flags : Map[String, String]
  now : () -> Int64
}

///|
/// One command. `build` turns validated positionals and flags into the wire
/// args; `human` renders a non-JSON result when the generic dump would bury
/// the important sections.
pub(all) struct Spec {
  path : String
  kind : CommandKind
  wire : String
  usage : String
  summary : String
  /// Rules and behavior the usage line cannot show, printed on the command's own
  /// help page.
  notes : String
  positionals : Array[String]
  /// Positionals accepted after the required ones. Every command defaults to
  /// none, so positional counts stay strict unless a command opts in.
  optional : Int
  flags : Array[String]
  /// Presence-only flags such as `--check`; they take no value.
  bool_flags : Array[String]
  required : Array[String]
  /// Reject the global `--json` flag, for a command whose result is not a
  /// value (the foreground server, for example).
  no_json : Bool
  /// Suppress the result on stdout: the foreground server exits 0 silently.
  silent : Bool
  build : ((Array[String], Map[String, String]) -> @json.Json raise Usage)?
  human : ((@json.Json, HumanContext) -> String)?
}

///|
fn spec(
  path : String,
  kind? : CommandKind = Execute,
  wire? : String = "",
  usage? : String = "",
  summary? : String = "",
  notes? : String = "",
  positionals? : Array[String] = [],
  optional? : Int = 0,
  flags? : Array[String] = [],
  bool_flags? : Array[String] = [],
  required? : Array[String] = [],
  no_json? : Bool = false,
  silent? : Bool = false,
  build? : ((Array[String], Map[String, String]) -> @json.Json raise Usage)? = None,
  human? : ((@json.Json, HumanContext) -> String)? = None,
) -> Spec {
  {
    path,
    kind,
    wire,
    usage,
    summary,
    notes,
    positionals,
    optional,
    flags,
    bool_flags,
    required,
    no_json,
    silent,
    build,
    human,
  }
}

///|
/// Every command, in the order main lists them. The order decides the sections
/// of the general help and the rows of each group help.
pub fn command_specs() -> Array[Spec] {
  [
    spec(
      "project list",
      wire="project.list",
      usage="gilir project list",
      summary="List projects.",
      build=Some(fn(_positionals, _flags) { @json.Json::object(Map([])) }),
    ),
    spec(
      "project create",
      wire="project.create",
      usage="gilir project create <name>",
      summary="Create a project.",
      positionals=["<name>"],
      build=Some(fn(positionals, _flags) {
        @json.Json::object({
          "name": @json.Json::string(positionals[0]),
        })
      }),
    ),
    spec(
      "project rename",
      wire="project.rename",
      usage="gilir project rename <id> <name>",
      summary="Rename a project.",
      positionals=["<id>", "<name>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": id_json(parse_id("project id", positionals[0])),
          "name": @json.Json::string(positionals[1]),
        })
      }),
    ),
    spec(
      "project remove",
      wire="project.remove",
      usage="gilir project remove <id>",
      summary="Remove a project.",
      positionals=["<id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": id_json(parse_id("project id", positionals[0])),
        })
      }),
    ),
    spec(
      "repo list",
      wire="repo.list",
      usage="gilir repo list [--project <id>]",
      summary="List repositories, optionally restricted to one project.",
      flags=["project"],
      build=Some(fn(_positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([])
        add_id_flag(args, flags, "project", "project_id", "project id")
        @json.Json::object(args)
      }),
    ),
    spec(
      "repo add",
      wire="repo.add",
      usage="gilir repo add <path> [--project <id>]",
      summary="Add a repository, creating a project from its basename when --project is omitted.",
      notes=(
        #|The path resolves on the service host, not on yours.
      ),
      positionals=["<path>"],
      flags=["project"],
      build=Some(fn(positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([
          ("path", @json.Json::string(positionals[0])),
        ])
        add_id_flag(args, flags, "project", "project_id", "project id")
        @json.Json::object(args)
      }),
    ),
    spec(
      "repo link",
      wire="repo.link",
      usage="gilir repo link <repo-id> <project-id>",
      summary="Link a repository to another project.",
      positionals=["<repo-id>", "<project-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "repo_id": id_json(parse_id("repo id", positionals[0])),
          "project_id": id_json(parse_id("project id", positionals[1])),
        })
      }),
    ),
    spec(
      "repo unlink",
      wire="repo.unlink",
      usage="gilir repo unlink <repo-id> <project-id>",
      summary="Unlink a repository from a project.",
      positionals=["<repo-id>", "<project-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "repo_id": id_json(parse_id("repo id", positionals[0])),
          "project_id": id_json(parse_id("project id", positionals[1])),
        })
      }),
    ),
    spec(
      "repo remove",
      wire="repo.remove",
      usage="gilir repo remove <id>",
      summary="Remove a repository.",
      positionals=["<id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": id_json(parse_id("repo id", positionals[0])),
        })
      }),
    ),
    spec(
      "repo settings",
      wire="repo.settings",
      usage="gilir repo settings <id> [--setup <command>] [--clear-setup] [--cpu <cores>] [--clear-cpu] [--memory <gb>] [--clear-memory] [--disk <gb>] [--clear-disk] [--env <path>=<local-file>] [--remove-env <path>]",
      summary="Show or change a repository's working settings: setup command, minimum resources and env files.",
      notes=(
        #|Settings belong to the repository, not to a project, so every project
        #|linked to it sees the same values. With no options the current settings
        #|are printed, including env file contents; --json is the machine-readable
        #|form.
        #|
        #|--setup stores a command for a fresh checkout. Gilir never runs it. --cpu,
        #|--memory and --disk are optional minimums in cores and GB (positive
        #|numbers); Gilir only stores them and knows nothing about providers or VM
        #|sizes. --clear-* removes one value. Omitted fields stay unchanged.
        #|
        #|Env files are whole files named by a path relative to the repository root,
        #|such as .env or apps/api/.env. Absolute paths and paths that leave the
        #|repository are rejected. --env <path>=<local-file> reads the local file on
        #|this machine and sets that path's whole content, replacing any earlier
        #|content; --remove-env removes one path. One --env and one --remove-env may
        #|be given per invocation. Gilir never copies or writes the files itself.
        #|
        #|Contents are returned only by this settings read. They never appear in
        #|repo list, task output, events, activity or hook payloads; a change event
        #|names only the changed fields and env paths. Updates print an
        #|acknowledgement, not the settings.
      ),
      positionals=["<id>"],
      flags=["setup", "cpu", "memory", "disk", "env", "remove-env"],
      bool_flags=["clear-setup", "clear-cpu", "clear-memory", "clear-disk"],
      build=Some(fn(positionals, flags) raise Usage {
        build_repo_settings_args(positionals, flags)
      }),
    ),
    spec(
      "list",
      wire="task.list",
      usage="gilir list [--project <id>] [--repo <id>] [--status <s1,s2>] [--priority <priority>] [--search <query>] [--limit <n>] [--all | --ready]",
      summary="List tasks, most urgent first. --ready lists the ones that can be claimed now.",
      notes=(
        #|Without --all, --status, --search or --ready, backlog and done are left out.
        #|--status takes comma-separated states. --search matches every
        #|whitespace-separated term, case-insensitively, across title, body and status
        #|detail in all states.
        #|
        #|--ready is in the order to take tasks: urgent, high, medium, low, then oldest
        #|first. It cannot be combined with --all or --status.
        #|
        #|Rows are summaries, capped at 30 whatever the scope; --limit 0 removes the
        #|cap. `gilir show <task-id>` has the body, comments, sessions and activity.
      ),
      flags=["project", "repo", "status", "priority", "search", "limit"],
      bool_flags=["all", "ready"],
      build=Some(fn(_positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([])
        add_id_flag(args, flags, "project", "project_id", "project id")
        add_id_flag(args, flags, "repo", "repo_id", "repo id")
        match flags.get("status") {
          Some(value) => {
            let statuses : Array[@json.Json] = []
            for part in value.split(",") {
              let trimmed = go_trim_space(part.to_owned())
              if trimmed.length() == 0 {
                raise UsageError("invalid status value \"\"")
              }
              statuses.push(@json.Json::string(trimmed))
            }
            args["statuses"] = @json.Json::array(statuses)
          }
          None => ()
        }
        add_string_flag(args, flags, "priority", "priority")
        match flags.get("search") {
          Some(value) => {
            let trimmed = go_trim_space(value)
            if trimmed.length() == 0 {
              raise UsageError("flag --search requires a non-empty value")
            }
            args["search"] = @json.Json::string(trimmed)
          }
          None => ()
        }
        match flags.get("limit") {
          Some(value) => {
            let limit = parse_non_negative_int("limit", value)
            args["limit"] = @json.Json::number(limit.to_double())
          }
          None => ()
        }
        if flags.get("all").unwrap_or("") == "true" {
          args["include_all"] = @json.Json::boolean(true)
        }
        if flags.get("ready").unwrap_or("") == "true" {
          if args.contains("include_all") || args.contains("statuses") {
            raise UsageError("--ready cannot be combined with --all or --status")
          }
          args["ready"] = @json.Json::boolean(true)
        }
        @json.Json::object(args)
      }),
      human=Some(fn(value, context) {
        render_task_list(value, context.flags, context.now)
      }),
    ),
    spec(
      "create",
      wire="task.create",
      usage="gilir create <title> --repo <id> [--project <id>] [--body <markdown>] [--status <status>] [--priority <priority>]",
      summary="Create a task.",
      notes=(
        #|A task starts in backlog; --status todo queues it. A repository in several
        #|projects needs --project; otherwise the project is inferred.
        #|
        #|The body is the whole brief: whoever claims the task sees only what is
        #|written there.
      ),
      positionals=["<title>"],
      flags=["project", "repo", "body", "status", "priority"],
      required=["repo"],
      build=Some(fn(positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([
          ("repo_id", id_json(parse_id("repo id", require_flag(flags, "repo")))),
          ("title", @json.Json::string(positionals[0])),
        ])
        add_id_flag(args, flags, "project", "project_id", "project id")
        add_string_flag(args, flags, "body", "body")
        add_string_flag(args, flags, "status", "status")
        add_string_flag(args, flags, "priority", "priority")
        @json.Json::object(args)
      }),
    ),
    spec(
      "show",
      wire="task.show",
      usage="gilir show <task-id>",
      summary="Show a task by its GILIR- prefixed ID.",
      positionals=["<task-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": @json.Json::string(parse_task_id(positionals[0])),
        })
      }),
      human=Some(fn(value, _context) { render_task_detail(value) }),
    ),
    spec(
      "delete",
      wire="task.delete",
      usage="gilir delete <task-id>",
      summary="Delete a task, its comments and its session records.",
      notes=(
        #|Refused while another task depends on it. The activity history survives.
      ),
      positionals=["<task-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": @json.Json::string(parse_task_id(positionals[0])),
        })
      }),
    ),
    spec(
      "update",
      wire="task.update",
      usage="gilir update <task-id> [--title <title>] [--body <markdown>] [--repo <id>] [--status <status>] [--priority <priority>] [--message <markdown>]",
      summary="Update task fields. Moving to blocked, or from in-review to todo, requires --message.",
      notes=(
        #|--status sets any state directly, except where a step has a rule of its own:
        #|
        #|- To blocked: only from todo, in-progress or in-review, and --message says
        #|  why. It becomes status_detail until the task leaves blocked.
        #|- From in-review to todo: --message says what to change.
        #|
        #|Both messages are also recorded as comments.
        #|
        #|The repository cannot change once a worktree is recorded on the task.
      ),
      positionals=["<task-id>"],
      flags=["title", "body", "repo", "status", "priority", "message"],
      build=Some(fn(positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([
          ("id", @json.Json::string(parse_task_id(positionals[0]))),
        ])
        add_string_flag(args, flags, "title", "title")
        add_string_flag(args, flags, "body", "body")
        add_id_flag(args, flags, "repo", "repo_id", "repo id")
        add_string_flag(args, flags, "status", "status")
        add_string_flag(args, flags, "priority", "priority")
        add_string_flag(args, flags, "message", "message")
        @json.Json::object(args)
      }),
    ),
    spec(
      "claim",
      wire="task.claim",
      usage="gilir claim <task-id> [--session <id>] [--worktree <path>] [--url <url>]",
      summary="Atomically move a ready todo task to in-progress and print its full brief. Fails if it is already claimed or a blocker is not done.",
      notes=(
        #|Of two callers exactly one wins. A conflict means the task was taken, moved,
        #|or still has a blocker that is not done: pick another one.
        #|
        #|The brief has the body, comments, blockers, repository path, recorded worktree
        #|and earlier sessions. When there are earlier sessions or comments, the task has
        #|been tried or reviewed before: read them before editing.
        #|
        #|--session, --worktree and --url are records for whoever looks at the task
        #|later. Claiming creates neither a session nor a worktree.
      ),
      positionals=["<task-id>"],
      flags=["session", "worktree", "url"],
      build=Some(fn(positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([
          ("id", @json.Json::string(parse_task_id(positionals[0]))),
        ])
        add_string_flag(args, flags, "session", "session_id")
        add_string_flag(args, flags, "worktree", "worktree")
        add_string_flag(args, flags, "url", "url")
        @json.Json::object(args)
      }),
      human=Some(fn(value, _context) { render_task_detail(value) }),
    ),
    spec(
      "session add",
      wire="task.session.add",
      usage="gilir session add <task-id> <session-id> [--worktree <path>] [--url <url>]",
      summary="Record an agent session on a task without changing its status.",
      notes=(
        #|Use it when a further session takes over a claimed task.
      ),
      positionals=["<task-id>", "<session-id>"],
      flags=["worktree", "url"],
      build=Some(fn(positionals, flags) raise Usage {
        let args : Map[String, @json.Json] = Map([
          ("id", @json.Json::string(parse_task_id(positionals[0]))),
          ("session_id", @json.Json::string(positionals[1])),
        ])
        add_string_flag(args, flags, "worktree", "worktree")
        add_string_flag(args, flags, "url", "url")
        @json.Json::object(args)
      }),
    ),
    spec(
      "block",
      wire="task.block",
      usage="gilir block <task-id> --message <markdown>",
      summary="Block a todo, in-progress or in-review task with a required message saying why.",
      notes=(
        #|Block a task you cannot continue without a person, and say exactly what you
        #|need. The message is also recorded as a comment.
      ),
      positionals=["<task-id>"],
      flags=["message"],
      required=["message"],
      build=Some(fn(positionals, flags) raise Usage {
        build_block(positionals, flags, false)
      }),
    ),
    spec(
      "unblock",
      wire="task.unblock",
      usage="gilir unblock <task-id> [--message <markdown>]",
      summary="Return a blocked task to todo, optionally with a message.",
      notes=(
        #|The task has to be claimed again. The message is recorded as a comment.
      ),
      positionals=["<task-id>"],
      flags=["message"],
      build=Some(fn(positionals, flags) raise Usage {
        build_block(positionals, flags, true)
      }),
    ),
    spec(
      "depend",
      wire="task.depend",
      usage="gilir depend <task-id> <blocker-task-id>",
      summary="Record that a task is blocked by another task.",
      notes=(
        #|The first task waits until the second is done; work in review may still change,
        #|so it does not count. Both must be in one project, and a cycle is refused.
      ),
      positionals=["<task-id>", "<blocker-task-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        build_dependency(positionals, true)
      }),
    ),
    spec(
      "undepend",
      wire="task.depend",
      usage="gilir undepend <task-id> <blocker-task-id>",
      summary="Remove a task dependency.",
      positionals=["<task-id>", "<blocker-task-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        build_dependency(positionals, false)
      }),
    ),
    spec(
      "comment",
      wire="task.comment",
      usage="gilir comment <task-id> <markdown>",
      summary="Add a comment to a task.",
      positionals=["<task-id>", "<markdown>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": @json.Json::string(parse_task_id(positionals[0])),
          "message": @json.Json::string(positionals[1]),
        })
      }),
    ),
    spec(
      "edit-comment",
      wire="task.comment.edit",
      usage="gilir edit-comment <task-id> <comment-id> <markdown>",
      summary="Edit one of your task comments.",
      notes=(
        #|Only the actor that wrote a comment can edit it.
      ),
      positionals=["<task-id>", "<comment-id>", "<markdown>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": @json.Json::string(parse_task_id(positionals[0])),
          "comment_id": id_json(parse_id("comment id", positionals[1])),
          "message": @json.Json::string(positionals[2]),
        })
      }),
    ),
    spec(
      "remove-comment",
      wire="task.comment.remove",
      usage="gilir remove-comment <task-id> <comment-id>",
      summary="Remove one of your task comments.",
      notes=(
        #|Only the actor that wrote a comment can remove it.
      ),
      positionals=["<task-id>", "<comment-id>"],
      build=Some(fn(positionals, _flags) raise Usage {
        @json.Json::object({
          "id": @json.Json::string(parse_task_id(positionals[0])),
          "comment_id": id_json(parse_id("comment id", positionals[1])),
        })
      }),
    ),
    spec(
      "approve",
      wire="task.review",
      usage="gilir approve <task-id> [--message <markdown>]",
      summary="Approve a task, optionally with a message.",
      notes=(
        #|Moves the task from in-review to done, which clears it as a blocker. Do not
        #|approve your own work unless your instructions say so.
      ),
      positionals=["<task-id>"],
      flags=["message"],
      build=Some(fn(positionals, flags) raise Usage {
        build_review(positionals, flags, true)
      }),
    ),
    spec(
      "request-changes",
      wire="task.review",
      usage="gilir request-changes <task-id> --message <markdown>",
      summary="Request changes on a task with a required message.",
      notes=(
        #|Moves the task from in-review to todo and records the message as a comment.
      ),
      positionals=["<task-id>"],
      flags=["message"],
      required=["message"],
      build=Some(fn(positionals, flags) raise Usage {
        build_review(positionals, flags, false)
      }),
    ),
    spec(
      "serve",
      wire="serve",
      usage="gilir serve [--host <host>] [--port <port>] [--db <path>]",
      summary="Run the service in the foreground.",
      flags=["host", "port", "db"],
      no_json=true,
      silent=true,
      build=Some(fn(_positionals, flags) raise Usage { build_serve_args(flags) }),
    ),
    spec(
      "service start",
      wire="service.start",
      usage="gilir service start [--host <host>] [--port <port>] [--db <path>]",
      summary="Start the managed background service.",
      flags=["host", "port", "db"],
      build=Some(fn(_positionals, flags) raise Usage { build_serve_args(flags) }),
    ),
    spec(
      "service stop",
      wire="service.stop",
      usage="gilir service stop",
      summary="Stop the managed background service.",
      build=Some(fn(_positionals, _flags) { @json.Json::object(Map([])) }),
    ),
    spec(
      "service restart",
      wire="service.restart",
      usage="gilir service restart [--host <host>] [--port <port>] [--db <path>]",
      summary="Restart the managed background service.",
      flags=["host", "port", "db"],
      build=Some(fn(_positionals, flags) raise Usage { build_serve_args(flags) }),
    ),
    spec(
      "service reload",
      wire="service.reload",
      usage="gilir service reload",
      summary="Reload hook configuration in the running managed service.",
      build=Some(fn(_positionals, _flags) { @json.Json::object(Map([])) }),
    ),
    spec(
      "service status",
      wire="service.status",
      usage="gilir service status",
      summary="Show managed background service status.",
      build=Some(fn(_positionals, _flags) { @json.Json::object(Map([])) }),
    ),
    spec(
      "self-update",
      kind=SelfUpdate,
      wire="self.update",
      usage="gilir self-update [<version>] [--check]",
      summary="Update a standalone install.sh binary from GitHub Releases (macOS and Linux).",
      notes=(
        #|It replaces the binary under the running service. Agents: when a task needs a
        #|newer release, tell the human instead of running this.
      ),
      optional=1,
      bool_flags=["check"],
      build=Some(fn(positionals, flags) raise Usage {
        build_self_update(positionals, flags)
      }),
      human=Some(fn(value, _context) { render_self_update(value) }),
    ),
    spec(
      "version",
      kind=Version,
      usage="gilir version",
      summary="Print the gilir version. `gilir -v` and `gilir --version` are aliases.",
    ),
  ]
}

///|
/// The lookup table keyed by command path.
fn command_by_path() -> Map[String, Spec] {
  let commands : Map[String, Spec] = Map([])
  for spec in command_specs() {
    commands[spec.path] = spec
  }
  commands
}

///|
/// Command groups: a group name plus a sub-command name is one command path.
pub fn group_names() -> Array[String] {
  ["project", "repo", "session", "service"]
}

///|
/// Aliases that only take effect in the command position (the first
/// positional), so a value such as `gilir comment GILIR-1 -v` still reaches the
/// command as written.
fn command_aliases() -> Map[String, String] {
  Map([("-v", "version")])
}

///|
/// Resolve a leading alias. Any other token, including one after `--`, comes
/// back unchanged.
pub fn canonical_command_name(token : String) -> String {
  match command_aliases().get(token) {
    Some(command) => command
    None => token
  }
}

///|
/// Every value flag any command accepts, for the parser's unknown-flag check.
pub fn known_flags() -> Map[String, Bool] {
  let flags : Map[String, Bool] = Map([])
  for spec in command_specs() {
    for flag in spec.flags {
      flags[flag] = true
    }
  }
  flags
}

///|
/// Every presence-only flag any command accepts.
pub fn known_bool_flags() -> Map[String, Bool] {
  let flags : Map[String, Bool] = Map([])
  for spec in command_specs() {
    for flag in spec.bool_flags {
      flags[flag] = true
    }
  }
  flags
}

///|
/// Resolve the command from the positionals, plus the positionals left for it.
/// A group with no sub-command and an unknown path are both usage errors.
pub fn resolve_command(
  positionals : Array[String],
) -> (Spec, Array[String]) raise Usage {
  if positionals.length() == 0 {
    raise UsageError("missing command")
  }
  let first = canonical_command_name(positionals[0])
  let groups = group_names()
  let commands = command_by_path()
  if groups.contains(first) {
    if positionals.length() < 2 {
      raise UsageError("missing \{first} command")
    }
    let path = first + " " + positionals[1]
    match commands.get(path) {
      Some(spec) => (spec, positionals[2:].to_owned())
      None => raise UsageError("unknown command \{go_quote(path)}")
    }
  } else {
    match commands.get(first) {
      Some(spec) => (spec, positionals[1:].to_owned())
      None => raise UsageError("unknown command \{go_quote(first)}")
    }
  }
}

///|
/// Validate one command's positionals and flags, in main's order: the JSON
/// ban, then positional count, then flag acceptance, then required flags.
pub fn Spec::validate(
  self : Spec,
  positionals : Array[String],
  args : Arguments,
) -> Unit raise Usage {
  if self.no_json && args.json {
    raise UsageError("\{self.path}: flag --json is not valid")
  }
  if positionals.length() < self.positionals.length() {
    raise UsageError(
      "\{self.path}: missing \{self.positionals[positionals.length()]}",
    )
  }
  let max = self.positionals.length() + self.optional
  if positionals.length() > max {
    raise UsageError(
      "\{self.path}: unexpected argument \{go_quote(positionals[max])}",
    )
  }
  for flag in args.flag_order {
    if !self.flags.contains(flag) && !self.bool_flags.contains(flag) {
      raise UsageError("\{self.path}: flag --\{flag} is not valid")
    }
  }
  for flag in self.required {
    if !args.flags.contains(flag) {
      raise UsageError("\{self.path}: missing required flag --\{flag}")
    }
  }
}

///|
fn require_flag(flags : Map[String, String], name : String) -> String raise Usage {
  match flags.get(name) {
    Some(value) => value
    None => raise UsageError("--\{name} is required")
  }
}

///|
/// A dependency command: `present` records whether to add or remove the edge.
fn build_dependency(
  positionals : Array[String],
  present : Bool,
) -> @json.Json raise Usage {
  @json.Json::object({
    "id": @json.Json::string(parse_task_id(positionals[0])),
    "blocker_id": @json.Json::string(parse_task_id(positionals[1])),
    "present": @json.Json::boolean(present),
  })
}

///|
/// An approve or request-changes command. A blank message is omitted, so the
/// server sees the same key main sends; request-changes requires one.
fn build_review(
  positionals : Array[String],
  flags : Map[String, String],
  approve : Bool,
) -> @json.Json raise Usage {
  let id = parse_task_id(positionals[0])
  let message = go_trim_space(flags.get("message").unwrap_or(""))
  if !approve && message.length() == 0 {
    raise UsageError("a message is required when requesting changes")
  }
  let args : Map[String, @json.Json] = Map([
    ("id", @json.Json::string(id)),
    ("approve", @json.Json::boolean(approve)),
  ])
  if message.length() > 0 {
    args["message"] = @json.Json::string(message)
  }
  @json.Json::object(args)
}

///|
/// A block (whose message is required) or an unblock (whose message is
/// optional). A blank message is omitted from both.
fn build_block(
  positionals : Array[String],
  flags : Map[String, String],
  optional : Bool,
) -> @json.Json raise Usage {
  let id = parse_task_id(positionals[0])
  let message = go_trim_space(flags.get("message").unwrap_or(""))
  if !optional && message.length() == 0 {
    raise UsageError("a message is required when blocking a task")
  }
  let args : Map[String, @json.Json] = Map([("id", @json.Json::string(id))])
  if message.length() > 0 {
    args["message"] = @json.Json::string(message)
  }
  @json.Json::object(args)
}

///|
fn add_string_flag(
  args : Map[String, @json.Json],
  flags : Map[String, String],
  flag : String,
  key : String,
) -> Unit {
  match flags.get(flag) {
    Some(value) => args[key] = @json.Json::string(value)
    None => ()
  }
}

///|
fn add_id_flag(
  args : Map[String, @json.Json],
  flags : Map[String, String],
  flag : String,
  key : String,
  kind : String,
) -> Unit raise Usage {
  match flags.get(flag) {
    Some(value) => args[key] = id_json(parse_id(kind, value))
    None => ()
  }
}

///|
fn build_serve_args(flags : Map[String, String]) -> @json.Json raise Usage {
  let args : Map[String, @json.Json] = Map([])
  add_host_flag(args, flags)
  add_port_flag(args, flags)
  add_db_flag(args, flags)
  @json.Json::object(args)
}

///|
fn add_host_flag(
  args : Map[String, @json.Json],
  flags : Map[String, String],
) -> Unit raise Usage {
  match flags.get("host") {
    None => ()
    Some(value) => {
      let host = normalize_host(value)
      if !valid_host_value(host) {
        raise UsageError(
          "invalid host \{go_quote(value)}: must be an IP address or localhost",
        )
      }
      args["host"] = @json.Json::string(host)
    }
  }
}

///|
/// Trim a host and drop one pair of surrounding brackets, so `[::1]` and `::1`
/// name the same address.
pub fn normalize_host(value : String) -> String {
  let host = go_trim_space(value)
  if host.has_prefix("[") && host.has_suffix("]") {
    host[1:host.length() - 1].to_owned()
  } else {
    host
  }
}

///|
/// A host may be `localhost` in any case or an IP literal.
pub fn valid_host_value(host : String) -> Bool {
  if host.to_lower() == "localhost" {
    return true
  }
  parse_ip(host)
}

///|
/// A pure IP-literal validator: dotted-quad IPv4 or IPv6 with `::`
/// compression and an optional IPv4 tail. Zones (`%eth0`) are rejected, since
/// a listen address cannot carry one.
pub fn parse_ip(text : String) -> Bool {
  if text.length() == 0 {
    return false
  }
  if text.contains_char(':') {
    parse_ipv6(text)
  } else {
    parse_ipv4(text)
  }
}

///|
fn parse_ipv4(text : String) -> Bool {
  let parts = text.split(".").to_array()
  if parts.length() != 4 {
    return false
  }
  for part in parts {
    let digits = part.to_owned()
    if digits.length() == 0 || digits.length() > 3 {
      return false
    }
    if digits.length() > 1 && digits[0] == '0' {
      return false
    }
    let mut value = 0
    for ch in digits {
      if ch < '0' || ch > '9' {
        return false
      }
      value = value * 10 + (ch.to_int() - '0'.to_int())
    }
    if value > 255 {
      return false
    }
  }
  true
}

///|
fn parse_ipv6(text : String) -> Bool {
  if text.contains_char('%') {
    return false
  }
  // At most one `::` may appear.
  let (head, tail) = match text.split_once("::") {
    Some((head, tail)) => (head.to_owned(), tail.to_owned())
    None => (text, "")
  }
  if tail.contains("::") {
    return false
  }
  let has_compression = text.contains("::")
  let head_groups = if head.length() == 0 {
    []
  } else {
    head.split(":").to_array()
  }
  let tail_groups = if tail.length() == 0 {
    []
  } else {
    tail.split(":").to_array()
  }
  // An IPv4 tail stands for the last two groups, and only at the very end of
  // the address. With `::` after it, it is not at the end, so
  // `1.2.3.4::` is rejected, as is an IPv4 part anywhere but the last group.
  let ipv4_in_head = !has_compression &&
    head_groups.length() > 0 &&
    head_groups[head_groups.length() - 1].contains(".")
  let ipv4_in_tail = tail_groups.length() > 0 &&
    tail_groups[tail_groups.length() - 1].contains(".")
  let mut groups = 0
  for i, group in head_groups {
    let last = i == head_groups.length() - 1
    if group.contains(".") {
      if !last || !ipv4_in_head || !parse_ipv4(group.to_owned()) {
        return false
      }
      groups = groups + 2
    } else if !valid_hex_group(group) {
      return false
    } else {
      groups = groups + 1
    }
  }
  for i, group in tail_groups {
    let last = i == tail_groups.length() - 1
    if group.contains(".") {
      if !last || !ipv4_in_tail || !parse_ipv4(group.to_owned()) {
        return false
      }
      groups = groups + 2
    } else if !valid_hex_group(group) {
      return false
    } else {
      groups = groups + 1
    }
  }
  if has_compression {
    // `::` stands for at least one zero group, so the literal must hold seven
    // at most; `::` alone is the unspecified address and is valid.
    groups <= 7
  } else {
    groups == 8
  }
}

///|
fn valid_hex_group(group : StringView) -> Bool {
  if group.length() == 0 || group.length() > 4 {
    return false
  }
  for ch in group {
    let hex = (ch >= '0' && ch <= '9') ||
      (ch >= 'a' && ch <= 'f') ||
      (ch >= 'A' && ch <= 'F')
    if !hex {
      return false
    }
  }
  true
}

///|
fn add_port_flag(
  args : Map[String, @json.Json],
  flags : Map[String, String],
) -> Unit raise Usage {
  match flags.get("port") {
    None => ()
    Some(value) => {
      let port = parse_port(value)
      args["port"] = @json.Json::number(port.to_double())
    }
  }
}

///|
/// A port is a positive integer from 1 to 65535, reported as main words it.
fn parse_port(value : String) -> Int32 raise Usage {
  let message = "invalid port \{go_quote(value)}: must be a number from 1 to 65535"
  if !is_positive_integer(value) {
    raise UsageError(message)
  }
  let port = @string.parse_int(value) catch { _ => raise UsageError(message) }
  if port < 1 || port > 65535 {
    raise UsageError(message)
  }
  port
}

///|
/// Forward an explicit `--db` path from the CLI. A blank value is rejected
/// before it can silently fall back to the default database.
fn add_db_flag(
  args : Map[String, @json.Json],
  flags : Map[String, String],
) -> Unit raise Usage {
  match flags.get("db") {
    None => ()
    Some(value) => {
      let path = go_trim_space(value)
      if path.length() == 0 {
        raise UsageError("flag --db requires a non-empty value")
      }
      args["db"] = @json.Json::string(path)
    }
  }
}

///|
/// Validate a task ID positional and return its canonical spelling, for
/// example "GILIR-42". Bare numbers are rejected so every task reference names
/// the tool that owns it. The message quotes the raw input.
pub fn parse_task_id(value : String) -> String raise Usage {
  match @domain.TaskId::parse(value) {
    Some(id) => id.to_string()
    None =>
      raise UsageError(
        "invalid task id \{go_quote(value)}: expected GILIR-<positive integer>",
      )
  }
}

///|
/// Parse a project, repository or comment ID: positive decimal digits only.
fn parse_id(kind : String, value : String) -> Int64 raise Usage {
  let message = "invalid \{kind} \{go_quote(value)}: must be a positive integer"
  if !is_positive_integer(value) {
    raise UsageError(message)
  }
  let id = @string.parse_int64(value) catch { _ => raise UsageError(message) }
  if id <= 0L {
    raise UsageError(message)
  }
  id
}

///|
/// Parse a non-negative integer argument such as a list limit.
fn parse_non_negative_int(kind : String, value : String) -> Int raise Usage {
  let message = "invalid \{kind} \{go_quote(value)}: must be a non-negative integer"
  if !is_positive_integer(value) {
    raise UsageError(message)
  }
  let number = @string.parse_int(value) catch { _ => raise UsageError(message) }
  if number < 0 {
    raise UsageError(message)
  }
  number
}

///|
/// Positive decimal digits: no sign, no spaces, no radix prefix. The value may
/// still be zero or overflow; the callers check the range.
pub fn is_positive_integer(value : String) -> Bool {
  if value.length() == 0 {
    return false
  }
  for ch in value {
    if ch < '0' || ch > '9' {
      return false
    }
  }
  true
}

///|
/// An int64 as a JSON number with its exact decimal spelling, so an ID beyond
/// the exact-integer range of a Double is not rounded on the wire.
pub fn id_json(value : Int64) -> @json.Json {
  @json.Json::number(value.to_double(), repr=value.to_string())
}

///|
/// The `self-update` command's args: an optional target version and `--check`.
fn build_self_update(
  positionals : Array[String],
  flags : Map[String, String],
) -> @json.Json raise Usage {
  let check = flags.get("check").unwrap_or("") == "true"
  let has_target = positionals.length() > 0
  let args : Map[String, @json.Json] = Map([
    ("check", @json.Json::boolean(check)),
  ])
  if check && has_target {
    raise UsageError("--check cannot be combined with a target version")
  }
  if has_target {
    let raw = positionals[0]
    // Strip one leading "v" before validation so "vv1.2.3" fails instead of
    // becoming a tag that does not exist.
    let target = if raw.has_prefix("v") {
      raw[1:].to_owned()
    } else {
      raw
    }
    validate_version(raw, target)
    args["version"] = @json.Json::string(target)
  }
  @json.Json::object(args)
}

///|
/// Accept a release version: non-empty, printable in the character set
/// install.sh allows, and a valid semantic version once the single leading "v"
/// is gone.
pub fn validate_version(input : String, value : String) -> Unit raise Usage {
  if value.length() == 0 {
    raise UsageError("invalid version \{go_quote(input)}: must not be empty")
  }
  for ch in value {
    let allowed = (ch >= '0' && ch <= '9') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= 'a' && ch <= 'z') ||
      ch == '.' ||
      ch == '+' ||
      ch == '-'
    if !allowed {
      raise UsageError(
        "invalid version \{go_quote(input)}: only letters, digits, '.', '+' and '-' are allowed",
      )
    }
  }
  if @domain.SemVer::parse(value) is None {
    raise UsageError(
      "invalid version \{go_quote(input)}: expected a release such as 0.3.5",
    )
  }
}
