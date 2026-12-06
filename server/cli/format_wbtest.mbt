///|
/// Output-format goldens: main's human text dump, its JSON encoder, the show
/// page and the help pages.
///
/// These are byte-for-byte comparisons captured from main's binary, adjusted
/// only for the port's own result shapes (epoch-millisecond timestamps).

///|
test "human text: nil prints ok" {
  inspect(human_text(@json.Json::null()), content="ok\n")
}

///|
test "human text: a string is printed as-is with one newline" {
  inspect(human_text(str("hello")), content="hello\n")
  inspect(human_text(str("hello\n")), content="hello\n")
  inspect(human_text(str("")), content="\n")
  inspect(human_text(str("a\nb\n")), content="a\nb\n")
}

///|
test "human text: scalars keep their key's line" {
  inspect(
    human_text(obj([("id", @json.Json::number(4.0)), ("name", str("new"))])),
    content="id: 4\nname: new\n",
  )
  inspect(
    human_text(obj([("ok", @json.Json::boolean(true))])),
    content="ok: true\n",
  )
  inspect(
    human_text(obj([("empty", str(""))])),
    content="empty: \n",
  )
}

///|
test "human text: keys sort by code point, not shortlex" {
  inspect(
    human_text(
      obj([
        ("z", @json.Json::number(1.0)),
        ("a", @json.Json::number(2.0)),
        ("B", @json.Json::number(3.0)),
        ("ab", @json.Json::number(4.0)),
      ]),
    ),
    content="B: 3\na: 2\nab: 4\nz: 1\n",
  )
}

///|
test "human text: a list of objects aligns under the item text" {
  inspect(
    human_text(
      @json.Json::array([
        obj([("id", @json.Json::number(1.0)), ("name", str("a"))]),
        obj([("id", @json.Json::number(2.0)), ("name", str("b"))]),
      ]),
    ),
    content="- id: 1\n  name: a\n- id: 2\n  name: b\n",
  )
}

///|
test "human text: empty containers are block values" {
  inspect(
    human_text(obj([("empty_object", @json.Json::object(Map([])))])),
    content="empty_object:\n  {}\n",
  )
  inspect(
    human_text(obj([("empty_array", @json.Json::array([]))])),
    content="empty_array:\n  []\n",
  )
  inspect(
    human_text(@json.Json::array([@json.Json::object(Map([]))])),
    content="- {}\n",
  )
}

///|
test "human text: a nested map starts on the next line" {
  inspect(
    human_text(
      obj([
        ("a", obj([("y", @json.Json::boolean(true)), ("z", @json.Json::null())])),
      ]),
    ),
    content="a:\n  y: true\n  z: null\n",
  )
  inspect(
    human_text(obj([("deep", @json.Json::array([
      obj([("inner", @json.Json::array([
        @json.Json::number(1.0),
        obj([("x", str("y"))]),
      ]))]),
    ]))])),
    content="deep:\n  - inner:\n      - 1\n      - x: y\n",
  )
}

///|
test "human text: a multiline string indents each line and keeps blank lines" {
  inspect(
    human_text(obj([("multiline", str("one\ntwo\n"))])),
    content="multiline:\n  one\n  two\n  \n",
  )
  inspect(
    human_text(obj([("list", @json.Json::array([str("one\ntwo"), str("three")]))])),
    content="list:\n  - one\n    two\n  - three\n",
  )
}

///|
test "human text: numbers print exactly" {
  inspect(
    human_text(obj([
      ("int", @json.Json::number(1764390000000.0)),
      ("float", @json.Json::number(1.5)),
      ("negative", @json.Json::number(-3.0)),
      ("exact", @json.Json::number(9007199254740993.0, repr="9007199254740993")),
    ])),
    content="exact: 9007199254740993\nfloat: 1.5\nint: 1764390000000\nnegative: -3\n",
  )
}

///|
test "json text: two-space indent, escaped HTML characters, one newline" {
  inspect(
    json_text(obj([("id", @json.Json::number(3.0)), ("name", str("payments"))])),
    content="{\n  \"id\": 3,\n  \"name\": \"payments\"\n}\n",
  )
  inspect(
    json_text(obj([("name", str("a<b>c&d"))])),
    content="{\n  \"name\": \"a\\u003cb\\u003ec\\u0026d\"\n}\n",
  )
  inspect(json_text(@json.Json::object(Map([]))), content="{}\n")
  inspect(json_text(@json.Json::array([])), content="[]\n")
  inspect(json_text(@json.Json::null()), content="null\n")
}

///|
test "json text: line separators are escaped" {
  inspect(
    json_text(str("x\u{2028}y\u{2029}z")),
    content="\"x\\u2028y\\u2029z\"\n",
  )
}

///|
test "go_quote matches the escapes main prints in an error" {
  inspect(go_quote("nope"), content="\"nope\"")
  inspect(go_quote("a\"b"), content="\"a\\\"b\"")
  inspect(go_quote("a\\b"), content="\"a\\\\b\"")
  inspect(go_quote("a\nb"), content="\"a\\nb\"")
  inspect(go_quote("a\tb"), content="\"a\\tb\"")
  inspect(go_quote("\u{1}"), content="\"\\x01\"")
}

///|
test "go_trim_space strips Go's whitespace set" {
  inspect(go_trim_space("  x  "), content="x")
  inspect(go_trim_space("\t\n\r x \r\n\t"), content="x")
  inspect(go_trim_space("\u{a0}x\u{a0}"), content="x")
  inspect(go_trim_space("\u{3000}x\u{3000}"), content="x")
  inspect(go_trim_space("   "), content="")
  inspect(go_trim_space(""), content="")
}

///|
test "status labels and detail headings" {
  let cases : Array[(String, String)] = [
    ("backlog", "Backlog"),
    ("todo.queued", "Todo"),
    ("todo.changes_requested", "Todo (changes requested)"),
    ("todo.unblocked", "Todo (unblocked)"),
    ("in-progress.starting", "In progress (starting)"),
    ("in-progress.running", "In progress (running)"),
    ("in-progress.settling", "In progress (settling)"),
    ("waiting.input", "Waiting (needs input)"),
    ("waiting.idle", "Waiting (idle)"),
    ("blocked.manual", "Blocked"),
    ("blocked.timeout_input", "Blocked (timed out · input)"),
    ("blocked.timeout_idle", "Blocked (timed out · idle)"),
    ("failed", "Failed"),
    ("in-review", "In review"),
    ("done", "Done"),
  ]
  for entry in cases {
    assert_eq(status_label(entry.0), entry.1)
  }
  assert_eq(status_detail_heading("waiting.input"), "Waiting for")
  assert_eq(status_detail_heading("blocked.manual"), "Blocked because")
  assert_eq(status_detail_heading("failed"), "Failure")
  assert_eq(status_detail_heading("in-review"), "Status detail")
}

///|
test "issue labels, times and session states" {
  inspect(issue_label("in-progress"), content="In progress")
  inspect(issue_label("task.claimed"), content="Task claimed")
  inspect(issue_label("high"), content="High")
  inspect(issue_label(""), content="")
  inspect(issue_time(0L), content="")
  // 2026-11-29T08:00:00Z
  inspect(issue_time(1795939200000L), content="29 Nov 2026 08:00 UTC · ")
  inspect(session_state("success"), content="Succeeded")
  inspect(session_state("failure"), content="Failed")
  inspect(session_state("interrupted"), content="Interrupted")
  inspect(session_state("linked"), content="Linked")
}

///|
fn show_task(status : String, detail : String) -> @json.Json {
  obj([
    (
      "task",
      obj([
        ("id", str("GILIR-9")),
        ("title", str("T")),
        ("body", str("")),
        ("status", str(status)),
        ("status_detail", str(detail)),
        ("priority", str("high")),
        ("created_at", @json.Json::number(1795928400000.0)),
        ("updated_at", @json.Json::number(1795946400000.0)),
      ]),
    ),
    ("blockers", @json.Json::array([])),
    ("sessions", @json.Json::array([])),
    ("activity", @json.Json::array([])),
  ])
}

///|
test "show: every status family header" {
  // A non-empty detail always renders under its heading, whatever the parent
  // state; only the heading changes.
  let cases : Array[(String, String, String)] = [
    ("backlog", "Status detail", "Backlog"),
    ("todo.queued", "Status detail", "Todo"),
    ("todo.changes_requested", "Status detail", "Todo (changes requested)"),
    ("todo.unblocked", "Status detail", "Todo (unblocked)"),
    ("in-progress.starting", "Status detail", "In progress (starting)"),
    ("in-progress.running", "Status detail", "In progress (running)"),
    ("in-progress.settling", "Status detail", "In progress (settling)"),
    ("waiting.input", "Waiting for", "Waiting (needs input)"),
    ("waiting.idle", "Waiting for", "Waiting (idle)"),
    ("blocked.manual", "Blocked because", "Blocked"),
    ("blocked.timeout_input", "Blocked because", "Blocked (timed out · input)"),
    ("blocked.timeout_idle", "Blocked because", "Blocked (timed out · idle)"),
    ("failed", "Failure", "Failed"),
    ("in-review", "Status detail", "In review"),
    ("done", "Status detail", "Done"),
  ]
  for entry in cases {
    let payload = show_task(entry.0, "Waiting on X")
    let expected = "GILIR-9 · " +
      entry.2 +
      " · High priority\nT\n\n" +
      entry.1 +
      "\n  Waiting on X\n"
    assert_eq(render_task_detail(payload), expected)
  }
  // With no detail, no heading is printed at all.
  assert_eq(
    render_task_detail(show_task("blocked.manual", "")),
    "GILIR-9 · Blocked · High priority\nT\n",
  )
}

///|
test "show: a payload without a task id falls back to the generic dump" {
  let payload = obj([("task", obj([("title", str("x"))]))])
  assert_eq(render_task_detail(payload), human_text(payload))
  assert_eq(render_task_detail(@json.Json::number(1.0)), "1\n")
}

///|
test "show: sections render in main's order with skipped activity" {
  let payload = obj([
    (
      "task",
      obj([
        ("id", str("GILIR-2")),
        ("title", str("Ship")),
        ("body", str("## Requirements\n\n- Run checks")),
        ("status", str("blocked.timeout_input")),
        ("status_detail", str("Waiting on question: Which DB?")),
        ("priority", str("high")),
        ("worktree", str("/work/gilir-2")),
        ("created_at", @json.Json::number(1795928400000.0)),
        ("updated_at", @json.Json::number(1795946400000.0)),
      ]),
    ),
    ("blockers", @json.Json::array([str("GILIR-1")])),
    (
      "sessions",
      @json.Json::array([
        obj([
          ("id", str("ses_gilir_1")),
          ("state", str("linked")),
          ("attempt_id", str("abc")),
          ("worktree", str("/work/gilir-1")),
          ("url", str("http://127.0.0.1:4096/session/x")),
          ("created_at", @json.Json::number(1795939200000.0)),
        ]),
      ]),
    ),
    (
      "attempt",
      obj([("id", str("abc")), ("created_at", @json.Json::number(1795939200000.0))]),
    ),
    (
      "activity",
      @json.Json::array([
        obj([
          ("id", @json.Json::number(1.0)),
          ("type", str("task.created")),
          ("actor", str("user")),
          ("timestamp", @json.Json::number(1795928400000.0)),
          ("data", @json.Json::object(Map([]))),
        ]),
        obj([
          ("id", @json.Json::number(2.0)),
          ("type", str("task.claimed")),
          ("actor", str("scheduler")),
          ("timestamp", @json.Json::number(1795932000000.0)),
          ("data", @json.Json::object(Map([]))),
        ]),
        obj([
          ("id", @json.Json::number(3.0)),
          ("type", str("task.status_changed")),
          ("actor", str("scheduler")),
          ("timestamp", @json.Json::number(1795939200000.0)),
          ("data", obj([
            ("old", str("in-progress.starting")),
            ("new", str("in-progress.running")),
            ("reason", str("prompt_accepted")),
          ])),
        ]),
        obj([
          ("id", @json.Json::number(4.0)),
          ("type", str("task.status_changed")),
          ("actor", str("agent:ses_1")),
          ("timestamp", @json.Json::number(1795950000000.0)),
          ("data", obj([
            ("old", str("in-progress.running")),
            ("new", str("in-review")),
            ("reason", str("mark_in_review")),
          ])),
        ]),
        obj([
          ("id", @json.Json::number(5.0)),
          ("type", str("session.outcome")),
          ("actor", str("scheduler")),
          ("timestamp", @json.Json::number(1795950000000.0)),
          ("data", obj([("outcome", str("success"))])),
        ]),
        obj([
          ("id", @json.Json::number(6.0)),
          ("type", str("task.commented")),
          ("actor", str("agent:ses_1")),
          ("timestamp", @json.Json::number(1795951200000.0)),
          ("data", obj([("message", str("Progress\n\n- Ready for review"))])),
        ]),
        obj([
          ("id", @json.Json::number(7.0)),
          ("type", str("dependency.added")),
          ("actor", str("user")),
          ("timestamp", @json.Json::number(1795953600000.0)),
          ("data", obj([("depends_on_id", str("GILIR-1"))])),
        ]),
        obj([
          ("id", @json.Json::number(8.0)),
          ("type", str("something.else")),
          ("actor", str("user")),
          ("timestamp", @json.Json::number(1795956000000.0)),
          ("data", @json.Json::object(Map([]))),
        ]),
      ]),
    ),
  ])
  let expected = "GILIR-2 · Blocked (timed out · input) · High priority\n" +
    "Ship\n" +
    "\n" +
    "## Requirements\n" +
    "\n" +
    "- Run checks\n" +
    "\n" +
    "Blocked because\n" +
    "  Waiting on question: Which DB?\n" +
    "\n" +
    "Blockers\n" +
    "  GILIR-1\n" +
    "\n" +
    "Worktree\n" +
    "  /work/gilir-2\n" +
    "\n" +
    "Current attempt\n" +
    "  29 Nov 2026 08:00 UTC · abc\n" +
    "\n" +
    "Sessions\n" +
    "  29 Nov 2026 08:00 UTC · Linked · ses_gilir_1\n" +
    "    Worktree: /work/gilir-1\n" +
    "    http://127.0.0.1:4096/session/x\n" +
    "\n" +
    "Activity\n" +
    "  29 Nov 2026 05:00 UTC · Created task · user\n" +
    "  29 Nov 2026 11:00 UTC · Moved to In review · agent:ses_1\n" +
    "  29 Nov 2026 11:00 UTC · Session: Succeeded · scheduler\n" +
    "  29 Nov 2026 11:20 UTC · Comment #6 · agent:ses_1\n" +
    "\n" +
    "Progress\n" +
    "\n" +
    "- Ready for review\n" +
    "\n" +
    "  29 Nov 2026 12:00 UTC · Added blocker GILIR-1 · user\n" +
    "  29 Nov 2026 12:40 UTC · Something else · user\n"
  assert_eq(render_task_detail(payload), expected)
}

///|
test "show: the worktree section is skipped when a session shows it" {
  let payload = obj([
    (
      "task",
      obj([
        ("id", str("GILIR-9")),
        ("title", str("T")),
        ("body", str("")),
        ("status", str("todo.queued")),
        ("status_detail", str("")),
        ("priority", str("low")),
        ("worktree", str("/w/task")),
        ("created_at", @json.Json::number(0.0)),
        ("updated_at", @json.Json::number(0.0)),
      ]),
    ),
    ("blockers", @json.Json::array([])),
    (
      "sessions",
      @json.Json::array([
        obj([
          ("id", str("s1")),
          ("state", str("active")),
          ("worktree", str("/w/task")),
          ("url", str("")),
          ("created_at", @json.Json::number(0.0)),
        ]),
      ]),
    ),
    ("activity", @json.Json::array([])),
  ])
  let rendered = render_task_detail(payload)
  inspect(rendered, content="GILIR-9 · Todo · Low priority\nT\n\nSessions\n  Active · s1\n    Worktree: /w/task\n")
  assert_false(rendered.contains("\nWorktree\n"))
}

///|
test "self-update result rendering" {
  inspect(
    render_self_update(obj([
      ("current", str("0.5.0")),
      ("target", str("0.6.0")),
      ("updated", @json.Json::boolean(true)),
      ("path", str("/usr/local/bin/gilir")),
      ("can_self_update", @json.Json::boolean(true)),
      ("service_running", @json.Json::boolean(true)),
    ])),
    content="Updated gilir 0.5.0 -> 0.6.0 (/usr/local/bin/gilir)\nThe gilir service is still running the old binary; run \"gilir service restart\" to use the new one.\n",
  )
  inspect(
    render_self_update(obj([
      ("current", str("0.5.0")),
      ("target", str("")),
      ("updated", @json.Json::boolean(false)),
      ("can_self_update", @json.Json::boolean(false)),
      ("hint", str("install with install.sh")),
    ])),
    content="gilir 0.5.0 cannot update itself.\ninstall with install.sh\n",
  )
  inspect(
    render_self_update(obj([
      ("current", str("0.5.0")),
      ("target", str("0.6.0")),
      ("updated", @json.Json::boolean(false)),
      ("update_available", @json.Json::boolean(true)),
      ("can_self_update", @json.Json::boolean(true)),
    ])),
    content="gilir 0.5.0 -> 0.6.0 is available; run \"gilir self-update\" to install it.\n",
  )
  inspect(
    render_self_update(obj([
      ("current", str("0.5.0")),
      ("target", str("0.5.0")),
      ("updated", @json.Json::boolean(false)),
      ("update_available", @json.Json::boolean(false)),
      ("can_self_update", @json.Json::boolean(true)),
    ])),
    content="gilir 0.5.0 is up to date.\n",
  )
}

/// Go's `%q` escapes everything `unicode.IsPrint` rejects. The cases below are
/// the exact outputs of Go's `%q` for the same input, checked against a Go
/// program that printed them.
test "go_quote matches Go's %q for non-printable Unicode" {
  let cases : Array[(String, String)] = [
    ("a\u{00A0}b", "a\\u00a0b"),
    ("a\u{2028}b", "a\\u2028b"),
    ("a\u{0085}b", "a\\u0085b"),
    ("a\u{FEFF}b", "a\\ufeffb"),
    ("a\u{200B}b", "a\\u200bb"),
    ("\u{007F}", "\\x7f"),
    ("\u{0000}", "\\x00"),
    ("é", "é"),
    ("😀", "😀"),
    ("a\u{00AD}b", "a\\u00adb"),
    ("a\u{3000}b", "a\\u3000b"),
  ]
  for c in cases {
    assert_eq(go_quote(c.0), "\"" + c.1 + "\"")
  }
}

///|
/// Status and activity labels: `-`, `_` and `.` become spaces and the first
/// character is the only one upper-cased. Every label comes from the ASCII
/// status vocabulary.
test "issue_label humanises the status vocabulary" {
  let cases : Array[(String, String)] = [
    ("backlog", "Backlog"),
    ("in-progress", "In progress"),
    ("in-review", "In review"),
    ("todo.changes_requested", "Todo changes requested"),
    ("blocked.timeout_idle", "Blocked timeout idle"),
    ("", ""),
    ("a", "A"),
    ("_x", " x"),
  ]
  for entry in cases {
    assert_eq(issue_label(entry.0), entry.1)
  }
}

///|
/// `go_quote` must decide printability exactly as Go's `unicode.IsPrint` does.
/// These are Go's own answers for boundary code points of every category that
/// matters, so a drift in the table shows up as a quoting change.
test "go_quote printable classes match Go's unicode.IsPrint" {
  let cases : Array[(Int, Bool)] = [
    (0x0000, false), (0x0009, false), (0x001F, false), (0x0020, true),
    (0x007E, true), (0x007F, false), (0x0080, false), (0x009F, false),
    (0x00A0, false), (0x00AD, false), (0x1680, false), (0x2000, false),
    (0x200B, false), (0x200F, false), (0x2028, false), (0x202F, false),
    (0x205F, false), (0x3000, false), (0x0600, false), (0x0605, false),
    (0x061C, false), (0x06DD, false), (0x070F, false), (0x0890, false),
    (0x08E2, false), (0x180E, false), (0x2060, false), (0x206F, false),
    (0xFEFF, false), (0xFFF9, false), (0xFFFB, false), (0xFFFD, true),
    (0x110BD, false), (0x110CD, false), (0x13430, false), (0x1343F, false),
    (0x1BCA0, false), (0x1BCA3, false), (0xE0001, false), (0xE0020, false),
    (0xE007F, false), (0xE000, false), (0xF8FF, false), (0xFDD0, false),
    (0xFDEF, false), (0xFFFE, false), (0xFFFF, false), (0x1D173, false),
    (0x1D17A, false), (0xF0000, false), (0x10FFFF, false), (0x00E9, true),
    (0x4E00, true), (0x1F600, true),
  ]
  for entry in cases {
    let ch = Int::unsafe_to_char(entry.0)
    // A printable character is emitted as itself between the two quotes; an
    // escaped one adds `\u`/`\U` and hex digits. Compare characters, not code
    // units, so a non-BMP emoji counts as one.
    let printed = go_quote(ch.to_string()).to_array().length() == 3
    assert_eq(printed, entry.1, msg="U+\{entry.0.to_string()}")
  }
}
