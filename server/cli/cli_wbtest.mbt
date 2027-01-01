///|
/// The CLI contract tests: main's `cli_test.go`, `show_test.go` and
/// `selfupdate_test.go` scenarios as observable port behaviour.
///
/// Each test drives `run` with a recording executor, so it checks the same
/// things a script sees: the command and actor sent, the args, and the exact
/// stdout, stderr and exit code.

///|
/// One recorded command.
struct Call {
  command : String
  actor : String
  args : @json.Json
}

///|
/// An executor that records its calls and returns canned results per command.
struct Recorder {
  calls : Array[Call]
  results : Map[String, @json.Json]
  mut error : Error?
}

///|
fn recorder(results? : Array[(String, @json.Json)] = []) -> Recorder {
  let map : Map[String, @json.Json] = Map([])
  for entry in results {
    map[entry.0] = entry.1
  }
  { calls: [], results: map, error: None }
}

///|
fn Recorder::execute(
  self : Recorder,
  command : String,
  actor : String,
  args : @json.Json,
) -> @json.Json raise {
  self.calls.push({ command, actor, args })
  match self.error {
    Some(error) => raise error
    None => ()
  }
  self.results.get(command).unwrap_or(@json.Json::null())
}

///|
/// Run argv with an empty default actor, exactly as the executable does when
/// `GILIR_ACTOR` is unset.
async fn run_cli(executor : Recorder, argv : Array[String]) -> Outcome {
  run(
    argv,
    default_actor="",
    execute=fn(command, actor, args) raise {
      executor.execute(command, actor, args)
    },
  )
}

///|
fn obj(entries : Array[(String, @json.Json)]) -> @json.Json {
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
fn id(value : Int64) -> @json.Json {
  id_json(value)
}

///|
/// A canonical rendering of a JSON value for comparison: keys sorted, but
/// values keep their JSON type, so `"1"` and `1` do not compare equal. The
/// human formatter is deliberately not used here — it renders both as `1`,
/// which would hide a payload-type regression.
fn sort_json(value : @json.Json) -> String {
  match value {
    @json.Json::Object(fields) => {
      let keys = fields.keys().to_array()
      keys.sort()
      let parts : Array[String] = []
      for key in keys {
        parts.push(@json.Json::string(key).stringify() + ":" + sort_json(fields[key]))
      }
      "{" + parts.join(",") + "}"
    }
    @json.Json::Array(items) => {
      let parts : Array[String] = []
      for item in items {
        parts.push(sort_json(item))
      }
      "[" + parts.join(",") + "]"
    }
    _ => value.stringify()
  }
}

///|
/// Assert one successful call: exit 0, no stderr, exactly one call.
fn assert_call(
  executor : Recorder,
  command : String,
  actor : String,
  args : @json.Json,
) -> Unit raise {
  assert_eq(executor.calls.length(), 1)
  let call = executor.calls[0]
  assert_eq(call.command, command)
  assert_eq(call.actor, actor)
  assert_eq(sort_json(call.args), sort_json(args))
}

///|
async test "flag placement and actor precedence" {
  let cases : Array[(Array[String], String, String, @json.Json, String)] = [
    (
      ["--actor", "agent:before", "--json", "show", "GILIR-7"],
      "agent:before",
      "task.show",
      obj([("id", str("GILIR-7"))]),
      "null\n",
    ),
    (
      ["show", "GILIR-7", "--json", "--actor=agent:after"],
      "agent:after",
      "task.show",
      obj([("id", str("GILIR-7"))]),
      "null\n",
    ),
    (
      ["show", "GILIR-7"],
      "user",
      "task.show",
      obj([("id", str("GILIR-7"))]),
      "ok\n",
    ),
    (
      ["comment", "GILIR-7", "--", "--json"],
      "user",
      "task.comment",
      obj([("id", str("GILIR-7")), ("message", str("--json"))]),
      "ok\n",
    ),
    (
      ["comment", "GILIR-7", "-v"],
      "user",
      "task.comment",
      obj([("id", str("GILIR-7")), ("message", str("-v"))]),
      "ok\n",
    ),
    (
      ["comment", "GILIR-7", "-h"],
      "user",
      "task.comment",
      obj([("id", str("GILIR-7")), ("message", str("-h"))]),
      "ok\n",
    ),
    (
      ["create", "--repo", "1", "--", "-h"],
      "user",
      "task.create",
      obj([("title", str("-h")), ("repo_id", id(1))]),
      "ok\n",
    ),
    (
      ["create", "-v", "--repo", "1"],
      "user",
      "task.create",
      obj([("title", str("-v")), ("repo_id", id(1))]),
      "ok\n",
    ),
    (
      ["edit-comment", "GILIR-7", "9", "new body"],
      "user",
      "task.comment.edit",
      obj([
        ("id", str("GILIR-7")),
        ("comment_id", id(9)),
        ("message", str("new body")),
      ]),
      "ok\n",
    ),
    (
      ["remove-comment", "GILIR-7", "9"],
      "user",
      "task.comment.remove",
      obj([("id", str("GILIR-7")), ("comment_id", id(9))]),
      "ok\n",
    ),
    (
      ["delete", "GILIR-7"],
      "user",
      "task.delete",
      obj([("id", str("GILIR-7"))]),
      "ok\n",
    ),
    (
      ["approve", "GILIR-7"],
      "user",
      "task.review",
      obj([("id", str("GILIR-7")), ("approve", @json.Json::boolean(true))]),
      "ok\n",
    ),
    (
      ["approve", "GILIR-7", "--message", "looks good"],
      "user",
      "task.review",
      obj([
        ("id", str("GILIR-7")),
        ("approve", @json.Json::boolean(true)),
        ("message", str("looks good")),
      ]),
      "ok\n",
    ),
    (
      ["request-changes", "GILIR-7", "--message", "add tests"],
      "user",
      "task.review",
      obj([
        ("id", str("GILIR-7")),
        ("approve", @json.Json::boolean(false)),
        ("message", str("add tests")),
      ]),
      "ok\n",
    ),
    (
      ["block", "GILIR-7", "--message", "Waiting on **ledger**"],
      "user",
      "task.block",
      obj([("id", str("GILIR-7")), ("message", str("Waiting on **ledger**"))]),
      "ok\n",
    ),
    (
      ["unblock", "GILIR-7"],
      "user",
      "task.unblock",
      obj([("id", str("GILIR-7"))]),
      "ok\n",
    ),
    (
      ["unblock", "GILIR-7", "--message", "Migration landed"],
      "user",
      "task.unblock",
      obj([("id", str("GILIR-7")), ("message", str("Migration landed"))]),
      "ok\n",
    ),
    (
      ["serve"],
      "user",
      "serve",
      obj([]),
      "",
    ),
    (
      [
        "serve",
        "--host",
        "0.0.0.0",
        "--port",
        "9000",
        "--db",
        "/tmp/dev.sqlite",
      ],
      "user",
      "serve",
      obj([
        ("host", str("0.0.0.0")),
        ("port", @json.Json::number(9000.0)),
        ("db", str("/tmp/dev.sqlite")),
      ]),
      "",
    ),
    (
      ["service", "start"],
      "user",
      "service.start",
      obj([]),
      "ok\n",
    ),
    (
      ["service", "start", "--host", "0.0.0.0", "--port", "9000"],
      "user",
      "service.start",
      obj([("host", str("0.0.0.0")), ("port", @json.Json::number(9000.0))]),
      "ok\n",
    ),
    (
      ["service", "start", "--host=127.0.0.1", "--port=9000"],
      "user",
      "service.start",
      obj([("host", str("127.0.0.1")), ("port", @json.Json::number(9000.0))]),
      "ok\n",
    ),
    (
      ["service", "start", "--db", "/tmp/dev.sqlite"],
      "user",
      "service.start",
      obj([("db", str("/tmp/dev.sqlite"))]),
      "ok\n",
    ),
    (
      ["service", "restart", "--port", "9000"],
      "user",
      "service.restart",
      obj([("port", @json.Json::number(9000.0))]),
      "ok\n",
    ),
    (
      ["service", "stop"],
      "user",
      "service.stop",
      obj([]),
      "ok\n",
    ),
    (
      ["service", "reload"],
      "user",
      "service.reload",
      obj([]),
      "ok\n",
    ),
    (
      ["service", "status"],
      "user",
      "service.status",
      obj([]),
      "ok\n",
    ),
    (
      ["list", "--ready", "--repo", "2"],
      "user",
      "task.list",
      obj([("repo_id", id(2)), ("ready", @json.Json::boolean(true))]),
      "ok\n",
    ),
    (
      ["claim", "GILIR-7"],
      "user",
      "task.claim",
      obj([("id", str("GILIR-7"))]),
      "ok\n",
    ),
    (
      [
        "claim", "GILIR-7", "--session", "s1", "--worktree", "/wt", "--url", "http://x",
      ],
      "user",
      "task.claim",
      obj([
        ("id", str("GILIR-7")),
        ("session_id", str("s1")),
        ("worktree", str("/wt")),
        ("url", str("http://x")),
      ]),
      "ok\n",
    ),
    (
      ["session", "add", "GILIR-7", "s2", "--worktree", "/wt"],
      "user",
      "task.session.add",
      obj([
        ("id", str("GILIR-7")),
        ("session_id", str("s2")),
        ("worktree", str("/wt")),
      ]),
      "ok\n",
    ),
  ]
  for entry in cases {
    let executor = recorder()
    let outcome = run_cli(executor, entry.0)
    assert_eq(outcome.code, 0)
    assert_eq(outcome.stderr, "")
    assert_call(executor, entry.2, entry.1, entry.3)
    // The expected stream is written out per case: `--json` after `--` is a
    // positional, so the argv text cannot tell whether JSON was requested.
    assert_eq(outcome.stdout, entry.4)
  }
}

///|
async test "an explicit actor overrides the default and a blank default falls back" {
  let executor = recorder()
  let outcome = run(
    ["show", "GILIR-7", "--actor", "agent:explicit"],
    default_actor="agent:environment",
    execute=fn(command, actor, args) raise {
      executor.execute(command, actor, args)
    },
  )
  assert_eq(outcome.code, 0)
  assert_eq(executor.calls[0].actor, "agent:explicit")

  let spaced = recorder()
  let outcome = run(
    ["show", "GILIR-7"],
    default_actor="   ",
    execute=fn(command, actor, args) raise {
      spaced.execute(command, actor, args)
    },
  )
  assert_eq(outcome.code, 0)
  assert_eq(spaced.calls[0].actor, "user")

  let trimmed = recorder()
  let outcome = run(
    ["show", "GILIR-7"],
    default_actor="  agent:env  ",
    execute=fn(command, actor, args) raise {
      trimmed.execute(command, actor, args)
    },
  )
  assert_eq(outcome.code, 0)
  assert_eq(trimmed.calls[0].actor, "agent:env")

  // An explicit actor is used verbatim, as main does.
  let verbatim = recorder()
  let outcome = run_cli(verbatim, ["show", "GILIR-7", "--actor", " x "])
  assert_eq(outcome.code, 0)
  assert_eq(verbatim.calls[0].actor, " x ")
}

///|
async test "repo and task project optionality" {
  let cases : Array[(Array[String], String, @json.Json)] = [
    (["repo", "list"], "repo.list", obj([])),
    (
      ["repo", "list", "--project", "3"],
      "repo.list",
      obj([("project_id", id(3))]),
    ),
    (
      ["repo", "add", "/src/app"],
      "repo.add",
      obj([("path", str("/src/app"))]),
    ),
    (
      ["repo", "link", "2", "3"],
      "repo.link",
      obj([("repo_id", id(2)), ("project_id", id(3))]),
    ),
    (
      ["repo", "unlink", "2", "3"],
      "repo.unlink",
      obj([("repo_id", id(2)), ("project_id", id(3))]),
    ),
    (["list"], "task.list", obj([])),
    (
      [
        "list",
        "--project",
        "3",
        "--repo",
        "2",
        "--status",
        "waiting, blocked ",
        "--priority",
        "high",
        "--search",
        "  ledger  ",
        "--limit",
        "0",
      ],
      "task.list",
      obj([
        ("project_id", id(3)),
        ("repo_id", id(2)),
        ("statuses", @json.Json::array([str("waiting"), str("blocked")])),
        ("priority", str("high")),
        ("search", str("ledger")),
        ("limit", @json.Json::number(0.0)),
      ]),
    ),
    (
      ["list", "--all", "--limit", "5"],
      "task.list",
      obj([
        ("include_all", @json.Json::boolean(true)),
        ("limit", @json.Json::number(5.0)),
      ]),
    ),
    (
      ["create", "Fix rounding", "--repo", "2"],
      "task.create",
      obj([("repo_id", id(2)), ("title", str("Fix rounding"))]),
    ),
    (
      [
        "create",
        "Fix rounding",
        "--repo",
        "2",
        "--project",
        "3",
        "--body",
        "body",
        "--status",
        "todo",
        "--priority",
        "high",
      ],
      "task.create",
      obj([
        ("repo_id", id(2)),
        ("project_id", id(3)),
        ("title", str("Fix rounding")),
        ("body", str("body")),
        ("status", str("todo")),
        ("priority", str("high")),
      ]),
    ),
  ]
  for entry in cases {
    let executor = recorder()
    let outcome = run_cli(executor, entry.0)
    assert_eq(outcome.code, 0)
    assert_eq(outcome.stderr, "")
    assert_call(executor, entry.1, "user", entry.2)
    assert_eq(outcome.stdout, "ok\n")
  }
}

///|
/// Assert one usage error: exit 2, empty stdout, the message on stderr, no
/// command sent.
async fn assert_usage_error(argv : Array[String], want : String) -> Unit {
  let executor = recorder()
  let outcome = run_cli(executor, argv)
  assert_eq(outcome.code, 2)
  assert_eq(outcome.stdout, "")
  assert_true(outcome.stderr.contains(want), msg="stderr=\{outcome.stderr} want=\{want}")
  assert_eq(executor.calls.length(), 0)
}

///|
async test "link and optional id arguments are rejected" {
  assert_usage_error(
    ["repo", "link", "2"],
    "missing <project-id>",
  )
  assert_usage_error(["repo", "link", "nope", "3"], "invalid repo id")
  assert_usage_error(["repo", "link", "2", "nope"], "invalid project id")
  assert_usage_error(["repo", "unlink", "0", "3"], "invalid repo id")
  assert_usage_error(["repo", "unlink", "2", "-1"], "invalid project id")
  assert_usage_error(["repo", "list", "--project", "0"], "invalid project id")
  assert_usage_error(["list", "--project", "nope"], "invalid project id")
  assert_usage_error(
    ["create", "Title", "--repo", "1", "--project", "0"],
    "invalid project id",
  )
  assert_usage_error(
    ["repo", "add", "/src", "--status", "todo"],
    "flag --status is not valid",
  )
  assert_usage_error(
    ["list", "--marking", "error"],
    "unknown flag --marking",
  )
}

///|
async test "required and invalid arguments are rejected" {
  let cases : Array[(Array[String], String)] = [
    (["create", "Title", "--project", "1"], "missing required flag --repo"),
    (["show", "nope"], "invalid task id"),
    (["show", "7"], "invalid task id"),
    (["delete", "nope"], "invalid task id"),
    (["delete", "gilir-"], "invalid task id"),
    (["list", "--project", "1", "--repo", "nope"], "invalid repo id"),
    (["service", "pause"], "unknown command"),
    (["claim"], "missing <task-id>"),
    (["claim", "7"], "invalid task id"),
    (["session"], "missing session command"),
    (["session", "add", "GILIR-1"], "missing <session-id>"),
    (
      ["list", "--ready", "--all"],
      "--ready cannot be combined with --all or --status",
    ),
    (
      ["list", "--status", "todo", "--ready"],
      "--ready cannot be combined with --all or --status",
    ),
    (["service", "start", "--port", "0"], "invalid port"),
    (["service", "start", "--port", "65536"], "invalid port"),
    (["service", "start", "--port", "nope"], "invalid port"),
    (["service", "status", "--port", "9000"], "flag --port is not valid"),
    (["service", "start", "--host", "example.com"], "invalid host"),
    (["service", "restart", "--host", "  "], "invalid host"),
    (["daemon", "status"], "unknown command"),
    (["mark", "GILIR-1", "triage"], "unknown command"),
    (["unmark", "GILIR-1", "triage"], "unknown command"),
    (["serve", "--db", "   "], "flag --db requires a non-empty value"),
    (
      ["service", "start", "--db", "   "],
      "flag --db requires a non-empty value",
    ),
    (
      ["service", "restart", "--db", ""],
      "flag --db requires a non-empty value",
    ),
    (["list", "--db", "/tmp/x.sqlite"], "flag --db is not valid"),
    (["list", "--status", ""], "invalid status value"),
    (["list", "--status", "todo,"], "invalid status value"),
    (["list", "--status", " ,todo"], "invalid status value"),
    (["list", "--search", "   "], "flag --search requires a non-empty value"),
    (["list", "--limit", "-1"], "invalid limit"),
    (["list", "--limit", "1.5"], "invalid limit"),
    (["list", "--limit", "nope"], "invalid limit"),
    (["list", "--all=true"], "flag --all does not take a value"),
    (["service", "stop", "--db", "/tmp/x.sqlite"], "flag --db is not valid"),
    (["service", "status", "--db", "/tmp/x.sqlite"], "flag --db is not valid"),
    (["serve", "--json"], "serve: flag --json is not valid"),
    (["show", "GILIR-1", "--actor", "   "], "non-empty value"),
    (["show", "GILIR-1", "--bogus"], "unknown flag"),
    (["show", "GILIR-1", "--json", "--json"], "duplicate flag --json"),
    (["show", "GILIR-1", "extra"], "unexpected argument"),
    (
      ["request-changes", "GILIR-1"],
      "missing required flag --message",
    ),
    (
      ["request-changes", "GILIR-1", "--message", "   "],
      "a message is required",
    ),
    (["block", "GILIR-1"], "missing required flag --message"),
    (
      ["block", "GILIR-1", "--message", "   "],
      "a message is required when blocking a task",
    ),
    (["block", "1", "--message", "x"], "GILIR-"),
    (
      ["edit-comment", "GILIR-1", "nope", "body"],
      "invalid comment id",
    ),
    (["remove-comment", "GILIR-1"], "missing <comment-id>"),
    (["version", "extra"], "version: unexpected argument \"extra\""),
    (["-v", "extra"], "version: unexpected argument \"extra\""),
    (["--version", "list"], "version: unexpected argument \"list\""),
    (["serve", "--version"], "version: unexpected argument \"serve\""),
    (["version", "--repo", "1"], "version: flag --repo is not valid"),
    (["--version", "--version"], "duplicate flag --version"),
    (["--version=1"], "flag --version does not take a value"),
    (["--", "--version"], "unknown command \"--version\""),
  ]
  for entry in cases {
    assert_usage_error(entry.0, entry.1)
  }
}

///|
async test "a usage error under json is an error envelope" {
  let executor = recorder()
  let outcome = run_cli(executor, ["frobnicate", "--json"])
  assert_eq(outcome.code, 2)
  assert_eq(outcome.stdout, "")
  let envelope = @json.parse(outcome.stderr) catch { _ => panic() }
  let fields = match envelope {
    @json.Json::Object(fields) => fields
    _ => panic()
  }
  let message = match fields.get("error") {
    Some(@json.Json::String(text)) => text
    _ => panic()
  }
  assert_true(message.contains("unknown command"))
  assert_eq(executor.calls.length(), 0)
}

///|
async test "no arguments is a missing command" {
  let executor = recorder()
  let outcome = run_cli(executor, [])
  assert_eq(outcome.code, 2)
  assert_eq(outcome.stdout, "")
  assert_eq(outcome.stderr, "gilir: missing command\n")
}

///|
async test "version has four spellings and a json form" {
  let wants : Array[Array[String]] = [
    ["version"],
    ["-v"],
    ["--version"],
    ["--json", "-v"],
    ["--version", "--json"],
    ["version", "--json"],
  ]
  for argv in wants {
    let executor = recorder()
    let outcome = run_cli(executor, argv)
    assert_eq(outcome.code, 0)
    assert_eq(outcome.stderr, "")
    if outcome.stdout.contains("\"version\"") {
      let payload = @json.parse(outcome.stdout) catch { _ => panic() }
      let version = match payload {
        @json.Json::Object(fields) =>
          match fields.get("version") {
            Some(@json.Json::String(value)) => value
            _ => panic()
          }
        _ => panic()
      }
      assert_eq(version, display_version())
    } else {
      assert_eq(outcome.stdout, "gilir \{display_version()}\n")
    }
    assert_eq(executor.calls.length(), 0)
  }
}

///|
async test "self-update arguments" {
  let cases : Array[(Array[String], @json.Json)] = [
    (["self-update"], obj([("check", @json.Json::boolean(false))])),
    (["self-update", "--check"], obj([("check", @json.Json::boolean(true))])),
    (["--check", "self-update"], obj([("check", @json.Json::boolean(true))])),
    (
      ["self-update", "1.2.3"],
      obj([("check", @json.Json::boolean(false)), ("version", str("1.2.3"))]),
    ),
    (
      ["self-update", "1.2.3-rc.1"],
      obj([
        ("check", @json.Json::boolean(false)),
        ("version", str("1.2.3-rc.1")),
      ]),
    ),
    (
      ["self-update", "v0.3.5"],
      obj([("check", @json.Json::boolean(false)), ("version", str("0.3.5"))]),
    ),
    (
      ["self-update", "--json", "--check"],
      obj([("check", @json.Json::boolean(true))]),
    ),
  ]
  for entry in cases {
    let executor = recorder()
    let outcome = run_cli(executor, entry.0)
    assert_eq(outcome.code, 0)
    assert_eq(outcome.stderr, "")
    assert_call(executor, "self.update", "user", entry.1)
  }

  for entry in [
    (
      ["self-update", "--check", "1.2.3"],
      "--check cannot be combined with a target version",
    ),
    (
      ["self-update", "1.2.3", "--check"],
      "--check cannot be combined with a target version",
    ),
    (["self-update", "--check=true"], "flag --check does not take a value"),
    (["self-update", "--check", "--check"], "duplicate flag --check"),
    (["self-update", "1.2.3", "2.0.0"], "unexpected argument"),
    (["self-update", "v"], "invalid version"),
    (["self-update", "1.2"], "invalid version"),
    (["self-update", "1.2.x"], "invalid version"),
    (["self-update", "1.2.3/../evil"], "invalid version"),
    (["list", "--check"], "flag --check is not valid"),
    (["self-update", "--version"], "version: unexpected argument"),
  ] {
    assert_usage_error(entry.0, entry.1)
  }
}

///|
async test "a self-update refusal keeps its json result" {
  let executor = recorder()
  let refusal = obj([
    ("current", str("0.5.0")),
    ("target", str("")),
    ("can_self_update", @json.Json::boolean(false)),
    ("hint", str("install with install.sh")),
  ])
  executor.error = Some(
    @protocol.Refused(result=refusal, message="install with install.sh"),
  )
  let outcome = run_cli(executor, ["self-update", "--json"])
  assert_eq(outcome.code, 1)
  let payload = @json.parse(outcome.stdout) catch { _ => panic() }
  assert_eq(payload.stringify(), refusal.stringify())
  let envelope = @json.parse(outcome.stderr) catch { _ => panic() }
  assert_true(envelope.stringify().contains("install with install.sh"))

  // A human caller sees the reason on stderr and nothing on stdout.
  let human = recorder()
  human.error = Some(
    @protocol.Refused(result=refusal, message="install with install.sh"),
  )
  let outcome = run_cli(human, ["self-update"])
  assert_eq(outcome.code, 1)
  assert_eq(outcome.stdout, "")
  assert_eq(outcome.stderr, "gilir: install with install.sh\n")
}

///|
async test "a runtime error exits 1 on stderr" {
  let executor = recorder()
  executor.error = Some(@protocol.NotFound("task GILIR-9"))
  let outcome = run_cli(executor, ["show", "GILIR-9"])
  assert_eq(outcome.code, 1)
  assert_eq(outcome.stdout, "")
  assert_eq(outcome.stderr, "gilir: task GILIR-9\n")

  let json = recorder()
  json.error = Some(@protocol.Invalid("bad status"))
  let outcome = run_cli(json, ["update", "GILIR-9", "--status", "bogus", "--json"])
  assert_eq(outcome.code, 1)
  assert_eq(outcome.stdout, "")
  let envelope = @json.parse(outcome.stderr) catch { _ => panic() }
  assert_true(envelope.stringify().contains("bad status"))
}

///|
async test "help dispatches per command and group" {
  let cases : Array[(Array[String], Array[String])] = [
    (
      ["--help"],
      [
        "Usage:",
        "repo list [--project <id>]",
        "repo add <path> [--project <id>]",
        "repo link <repo-id> <project-id>",
        "repo unlink <repo-id> <project-id>",
        "list [--project <id>] [--repo <id>]",
        "[--search <query>] [--limit <n>] [--all | --ready]",
        "claim <task-id> [--session <id>] [--worktree <path>] [--url <url>]",
        "session add <task-id> <session-id> [--worktree <path>] [--url <url>]",
        "create <title> --repo <id> [--project <id>]",
        "delete <task-id>",
        "edit-comment <task-id> <comment-id> <markdown>",
        "remove-comment <task-id> <comment-id>",
        "approve <task-id> [--message <markdown>]",
        "request-changes <task-id> --message <markdown>",
        "serve [--host <host>] [--port <port>] [--db <path>]",
        "service start [--host <host>] [--port <port>] [--db <path>]",
        "service status",
        "Local commands:",
        "version",
        "--version, -v    Print the version",
        "run `gilir <command> --help`",
        "Task states:",
        "--actor \"agent:<session-id>\"",
      ],
    ),
    (["-h"], ["Usage:", "Task states:"]),
    (["-h", "claim"], ["gilir claim <task-id>"]),
    (["claim", "-h"], ["gilir claim <task-id>"]),
    (["service", "-h"], ["gilir service <command> [arguments]"]),
    (["service", "start", "-h"], ["gilir service start [--host <host>]"]),
    (["--version", "-h"], ["gilir version", "are aliases"]),
    (
      ["service", "--help"],
      [
        "start [--host <host>] [--port <port>] [--db <path>]",
        "stop",
        "restart [--host <host>] [--port <port>] [--db <path>]",
        "reload",
        "status",
        "$XDG_DATA_HOME/gilir/hooks/",
        "GILIR_HOOKS",
        "SIGKILL",
      ],
    ),
    (
      ["service", "start", "--help"],
      [
        "gilir service start [--host <host>] [--port <port>] [--db <path>]",
        "--host <host>               HTTP host to bind (default: 127.0.0.1)",
        "--port <port>               HTTP port to bind (default: 44547)",
        "--db <path>                 SQLite database path",
      ],
    ),
    (
      ["serve", "--help"],
      [
        "gilir serve [--host <host>] [--port <port>] [--db <path>]",
        "Run the service in the foreground.",
        "--db <path>                 SQLite database path",
      ],
    ),
    (
      ["repo", "--help"],
      [
        "link <repo-id> <project-id>",
        "unlink <repo-id> <project-id>",
        "add <path> [--project <id>]",
      ],
    ),
    (
      ["repo", "add", "--help"],
      [
        "gilir repo add <path> [--project <id>]",
        "creating a project from its basename when --project is omitted",
      ],
    ),
    (
      ["create", "--help"],
      [
        "gilir create <title> --repo <id> [--project <id>]",
        "--repo <id>                 Repository ID (required)",
        "--project <id>              Project ID",
        "The body is the whole brief",
      ],
    ),
    (
      ["version", "--help"],
      [
        "gilir version",
        "`gilir -v` and `gilir --version` are aliases",
      ],
    ),
    (
      ["--version", "--help"],
      ["gilir version", "are aliases"],
    ),
    (
      ["-v", "--help"],
      ["gilir version", "are aliases"],
    ),
    (
      ["project", "--help"],
      ["gilir project <command> [arguments]", "Manage projects.", "Commands:"],
    ),
  ]
  for entry in cases {
    let executor = recorder()
    let outcome = run_cli(executor, entry.0)
    assert_eq(outcome.code, 0)
    assert_eq(outcome.stderr, "")
    for want in entry.1 {
      assert_true(outcome.stdout.contains(want), msg="help missing \{want}:\n\{outcome.stdout}")
    }
    assert_eq(executor.calls.length(), 0)
  }
}

///|
async test "help under json is a help payload" {
  let executor = recorder()
  let outcome = run_cli(executor, ["--json", "--help"])
  assert_eq(outcome.code, 0)
  assert_eq(outcome.stderr, "")
  let payload = @json.parse(outcome.stdout) catch { _ => panic() }
  let text = match payload {
    @json.Json::Object(fields) =>
      match fields.get("help") {
        Some(@json.Json::String(value)) => value
        _ => panic()
      }
    _ => panic()
  }
  assert_true(text.contains("Usage:"))
  assert_eq(executor.calls.length(), 0)
}

///|
test "every command flag has help metadata" {
  let descriptions = flag_descriptions()
  let placeholders = flag_placeholders()
  let value_flags = known_flags()
  let switches = known_bool_flags()
  for spec in command_specs() {
    for flag in spec.flags {
      assert_true(descriptions.contains(flag), msg="\{spec.path}: flag --\{flag} has no description")
      assert_true(placeholders.contains(flag), msg="\{spec.path}: flag --\{flag} has no placeholder")
      assert_false(switches.contains(flag), msg="\{spec.path}: flag --\{flag} is both")
    }
    for flag in spec.bool_flags {
      assert_true(descriptions.contains(flag), msg="\{spec.path}: switch --\{flag} has no description")
      assert_false(value_flags.contains(flag), msg="\{spec.path}: switch --\{flag} is also a value flag")
    }
    for flag in spec.required {
      assert_true(spec.flags.contains(flag), msg="\{spec.path}: required --\{flag} is not in its flag list")
    }
  }
}

///|
/// A non-BMP character in a task id must be a usage error, not a panic. The
/// old character loop indexed by `length()` (UTF-16 units) and unwrapped a
/// missing low surrogate.
async test "a non-BMP task id is a usage error, not a panic" {
  let executor = recorder()
  let outcome = run_cli(executor, ["show", "GILIR-1😀"])
  assert_eq(outcome.code, 2)
  assert_eq(outcome.stdout, "")
  assert_eq(
    outcome.stderr,
    "gilir: show: invalid task id \"GILIR-1😀\": expected GILIR-<positive integer>\n",
  )
  assert_eq(executor.calls.length(), 0)
}

///|
/// Go trims `--actor` with `strings.TrimSpace`, so a Unicode space is blank
/// too. A blank actor must be rejected before the command runs.
async test "a unicode-space actor is rejected as blank" {
  let executor = recorder()
  let outcome = run_cli(executor, ["show", "GILIR-1", "--actor", "\u{00A0}"])
  assert_eq(outcome.code, 2)
  assert_eq(outcome.stderr, "gilir: flag --actor requires a non-empty value\n")
  assert_eq(executor.calls.length(), 0)

  // A vertical tab and an em space are whitespace to Go as well.
  for blank in ["\u{000B}", "\u{2003}"] {
    let executor = recorder()
    let outcome = run_cli(executor, ["show", "GILIR-1", "--actor", blank])
    assert_eq(outcome.code, 2)
    assert_eq(executor.calls.length(), 0)
  }
}

///|
/// Host validation follows Go's `net.ParseIP`: `::` is the unspecified IPv6
/// address and is valid, an IPv4 part may only end the address, and a zone is
/// refused because a listen address cannot carry one.
test "host literals follow net.ParseIP" {
  let valid = [
    "::",
    "::1",
    "1::",
    "1::2",
    "::ffff:192.168.0.1",
    "0:0:0:0:0:0:0:0",
    "1:2:3:4:5:6:7::",
    "::1:2:3:4:5:6:7",
    "1::2.3.4.5",
    "1:2:3:4:5:6:1.2.3.4",
    "::1.2.3.4",
    "::ffff:1.2.3.4",
    "127.0.0.1",
    "localhost",
  ]
  for host in valid {
    assert_true(valid_host_value(host), msg="expected valid: \{host}")
  }
  let invalid = [
    "[::]",
    "1.2.3.4::",
    "1.2.3::4",
    "1:2:3:4:5:6:7:1.2.3.4",
    "::1:2:3:4:5:6:7:8",
    "fe80::1%eth0",
    "256.0.0.1",
    "1.2.3",
    "",
  ]
  for host in invalid {
    assert_false(valid_host_value(host), msg="expected invalid: \{host}")
  }
}

///|
async test "repo settings reads and updates each field through the CLI" {
  let settings = obj([
    ("repo_id", id(7)),
    ("setup", str("make dev")),
    ("cpu", @json.Json::number(2.0)),
    ("memory", @json.Json::number(4.5)),
    ("env_files", @json.Json::array([
      obj([("path", str(".env")), ("content", str("A=1\n"))]),
    ])),
  ])
  let executor = recorder()
  executor.results["repo.settings"] = settings
  let outcome = run_cli(executor, ["repo", "settings", "7", "--json"])
  assert_eq(outcome.code, 0)
  assert_call(executor, "repo.settings", "user", obj([("repo_id", id(7))]))
  assert_true(outcome.stdout.contains("\"setup\": \"make dev\""))
  assert_true(outcome.stdout.contains("A=1"))

  let executor = recorder()
  let outcome = run_cli(
    executor,
    [
      "repo", "settings", "7", "--setup", "make dev", "--cpu", "2",
      "--memory", "4.5", "--disk", "20",
    ],
  )
  assert_eq(outcome.code, 0)
  assert_call(
    executor,
    "repo.settings.update",
    "user",
    obj([
      ("repo_id", id(7)),
      ("setup", str("make dev")),
      ("cpu", @json.Json::number(2.0)),
      ("memory", @json.Json::number(4.5)),
      ("disk", @json.Json::number(20.0)),
    ]),
  )

  let executor = recorder()
  let outcome = run_cli(
    executor,
    [
      "repo", "settings", "7", "--clear-setup", "--clear-cpu",
      "--clear-memory", "--clear-disk",
    ],
  )
  assert_eq(outcome.code, 0)
  assert_call(
    executor,
    "repo.settings.update",
    "user",
    obj([
      ("repo_id", id(7)),
      ("setup", @json.null),
      ("cpu", @json.null),
      ("memory", @json.null),
      ("disk", @json.null),
    ]),
  )
}

///|
async test "repo settings adds an env file from a local file and removes paths" {
  let dir = @fs.tmpdir(prefix="gilir-cli-settings-")
  defer @fs.rmdir(dir, recursive=true)
  let local_file = dir + "/local.env"
  @fs.write_file(local_file, "API_KEY=one\nTWO=two\n")

  let executor = recorder()
  let outcome = run_cli(
    executor,
    ["repo", "settings", "7", "--env", "./apps/../.env=" + local_file],
  )
  assert_eq(outcome.code, 0)
  assert_call(
    executor,
    "repo.settings.update",
    "user",
    obj([
      ("repo_id", id(7)),
      ("env_files", @json.Json::array([
        obj([("path", str(".env")), ("content", str("API_KEY=one\nTWO=two\n"))]),
      ])),
    ]),
  )
  // The local source filename stays on the client; only content reaches the wire.
  assert_false(executor.calls[0].args.stringify().contains(local_file))

  let executor = recorder()
  let outcome = run_cli(
    executor,
    ["repo", "settings", "7", "--remove-env", "apps/api/.env"],
  )
  assert_eq(outcome.code, 0)
  assert_call(
    executor,
    "repo.settings.update",
    "user",
    obj([
      ("repo_id", id(7)),
      ("remove_env_files", @json.Json::array([
        @json.Json::string("apps/api/.env"),
      ])),
    ]),
  )

  // Bad flag shapes and unsafe paths are usage errors before any RPC.
  for args in [
    ["repo", "settings", "7", "--env", ".env"],
    ["repo", "settings", "7", "--env", "/etc/passwd=" + local_file],
    ["repo", "settings", "7", "--env", "../outside=" + local_file],
    ["repo", "settings", "7", "--env", "C:/env=" + local_file],
    ["repo", "settings", "7", "--remove-env", "../outside"],
    ["repo", "settings", "7", "--remove-env", "/etc/passwd"],
    ["repo", "settings", "7", "--setup", "x", "--clear-setup"],
    ["repo", "settings", "7", "--cpu", "0"],
    ["repo", "settings", "7", "--cpu", "abc"],
    ["repo", "settings", "7", "--memory", "-1"],
    ["repo", "settings", "7", "--disk", "inf"],
    ["repo", "settings", "7", "--env", ".env=" + local_file, "--remove-env", ".env"],
  ] {
    let executor = recorder()
    let outcome = run_cli(executor, args)
    assert_eq(outcome.code, 2)
    assert_eq(outcome.stdout, "")
    assert_eq(executor.calls.length(), 0)
  }

  // A missing local file fails before RPC with exit 1.
  let executor = recorder()
  let outcome = run_cli(
    executor,
    ["repo", "settings", "7", "--env", ".env=" + dir + "/missing"],
  )
  assert_eq(outcome.code, 1)
  assert_true(outcome.stderr.contains("cannot read env file"))
  assert_eq(executor.calls.length(), 0)
}

///|
async test "repo settings help documents the minimum and privacy rules" {
  let executor = recorder()
  let outcome = run_cli(executor, ["repo", "settings", "--help"])
  assert_eq(outcome.code, 0)
  assert_eq(outcome.stderr, "")
  for want in [
    "gilir repo settings <id>",
    "--setup <command>",
    "--clear-cpu",
    "--env <path=file>",
    "--remove-env <path>",
    "ores and GB",
    "relative to the repository root",
    "never runs it",
    "never appear in",
    "repo list, task output, events, activity or hook payloads",
  ] {
    assert_true(
      outcome.stdout.contains(want),
      msg="repo settings help missing \{want}:\n\{outcome.stdout}",
    )
  }
  assert_eq(executor.calls.length(), 0)
}
