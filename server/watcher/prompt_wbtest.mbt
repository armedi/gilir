///|
/// Prompt content tests. They pin the exact document main sends, because an
/// agent acts on this text: the task tags, the triggering note, the handoff
/// pointer and the footer wording all have to match.

///|
fn prompt_task(title : String, body : String) -> @domain.Task {
  {
    id: @domain.TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title,
    body,
    status: InProgress(Starting),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Priority::Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
}

///|
fn prompt_activity(
  id : Int64,
  kind : String,
  actor : String,
  data : @json.Json,
) -> @domain.Activity {
  {
    id,
    kind,
    actor,
    task_id: Some(@domain.TaskId::new(1L).unwrap()),
    project_id: Some(1L),
    timestamp: 100L,
    data,
  }
}

///|
fn prompt_comment(
  id : Int64,
  actor : String,
  message : String,
  at : Int64,
) -> @domain.Comment {
  {
    id,
    task_id: @domain.TaskId::new(1L).unwrap(),
    actor,
    message,
    created_at: at,
    edited_at: None,
    purpose: "comment",
  }
}

///|
/// A comment with an explicit purpose, for the review/unblock note tests.
fn prompt_purpose_comment(
  id : Int64,
  actor : String,
  message : String,
  purpose : String,
) -> @domain.Comment {
  { ..prompt_comment(id, actor, message, 100L), purpose, }
}

///|
fn prompt_session(attempt_id : String, state : String) -> @domain.Session {
  {
    id: "ses_gilir_" + attempt_id,
    url: "http://oc/session/ses_gilir_" + attempt_id,
    state,
    attempt_id,
    worktree: None,
    created_at: 0L,
  }
}

///|
fn prompt_detail(
  title : String,
  body : String,
  activity : Array[@domain.Activity],
  comments : Array[@domain.Comment],
  sessions : Array[@domain.Session],
) -> @domain.TaskDetail {
  {
    task: prompt_task(title, body),
    blockers: [],
    sessions,
    attempt: None,
    activity,
    comments,
  }
}

///|
/// The footer every prompt ends with, for attempt `att-1`.
fn prompt_footer() -> String {
  "\n\nWhen the work is ready for review, you must run `gilir update GILIR-1 --status in-review --actor \"agent:ses_gilir_att-1\"`; Gilir does not move the task for you. If you cannot continue without a person, run `gilir block GILIR-1 --message \"<why>\" --actor \"agent:ses_gilir_att-1\"` instead."
}

///|
test "a fresh task gets main's exact prompt" {
  let text = dispatch_prompt(
    prompt_detail("Fix it", "Do X\n", [], [], []),
    "att-1",
  )
  let want = "Work on GILIR-1. Run `gilir skill` before starting.\n\n<task id=\"GILIR-1\">\n<title>Fix it</title>\n<body>\nDo X\n</body>\n</task>" +
    prompt_footer()
  assert_eq(text, want)
}

///|
test "a changes-requested task carries its review note and a handoff" {
  let activity = [
    prompt_activity(
      1,
      "task.commented",
      "alice",
      @json.Json::object({
        "comment": @json.Json::object({
          "id": @json.Json::number(100.0),
          "message": @json.Json::string("add tests"),
        }),
      }),
    ),
    prompt_activity(
      2,
      "task.status_changed",
      "alice",
      @json.Json::object({
        "old": @json.Json::string("in-review"),
        "new": @json.Json::string("todo.changes_requested"),
      }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let comments = [
    prompt_comment(100, "alice", "add tests", 100L),
    prompt_comment(101, "alice", "unrelated later comment", 200L),
  ]
  // An earlier attempt's session exists, so the agent must continue from it.
  let sessions = [prompt_session("att-0", "success")]
  let text = dispatch_prompt(
    prompt_detail("Fix it", "Do X", activity, comments, sessions),
    "att-1",
  )
  assert_true(
    text.contains(
      "</task>\n\n<changes_requested>\nadd tests\n</changes_requested>",
    ),
  )
  assert_true(text.contains("Continue from the existing work in this worktree"))
  assert_true(
    text.contains("`gilir show GILIR-1` for the previous attempt’s handoff"),
  )
  assert_false(text.contains("Read the task comments"))
  assert_false(text.contains("unrelated later comment"))
}

///|
test "an unblocked task carries only its unblock note" {
  // A stale changes-requested before an earlier claim must not leak in.
  let activity = [
    prompt_activity(
      1,
      "task.commented",
      "alice",
      @json.Json::object({
        "comment": @json.Json::object({
          "id": @json.Json::number(10.0),
          "message": @json.Json::string("old review"),
        }),
      }),
    ),
    prompt_activity(
      2,
      "task.status_changed",
      "alice",
      @json.Json::object({ "new": @json.Json::string("todo.changes_requested") }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-0") }),
    ),
    prompt_activity(
      4,
      "task.commented",
      "alice",
      @json.Json::object({
        "purpose": @json.Json::string("unblock"),
        "comment": @json.Json::object({
          "id": @json.Json::number(11.0),
          "message": @json.Json::string("Use `<new-api>` & verify `</task>`."),
        }),
      }),
    ),
    prompt_activity(
      5,
      "task.status_changed",
      "alice",
      @json.Json::object({ "new": @json.Json::string("todo.unblocked") }),
    ),
    prompt_activity(
      6,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let comments = [
    prompt_comment(10, "alice", "old review", 100L),
    prompt_purpose_comment(
      11, "alice", "Use `<new-api>` & verify `</task>`.", "unblock",
    ),
  ]
  let text = dispatch_prompt(
    prompt_detail("Fix it", "", activity, comments, []),
    "att-1",
  )
  assert_true(
    text.contains(
      "<unblock_note>\nUse `&lt;new-api>` &amp; verify `&lt;/task>`.\n</unblock_note>",
    ),
  )
  assert_false(text.contains("old review"))
  assert_false(text.contains("<changes_requested>"))
}

///|
test "an unblock without its purpose is not a note" {
  let activity = [
    prompt_activity(
      1,
      "task.commented",
      "alice",
      @json.Json::object({
        "comment": @json.Json::object({
          "id": @json.Json::number(20.0),
          "message": @json.Json::string("go"),
        }),
      }),
    ),
    prompt_activity(
      2,
      "task.status_changed",
      "alice",
      @json.Json::object({ "new": @json.Json::string("todo.unblocked") }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let comments = [prompt_comment(20, "alice", "go", 100L)]
  let text = dispatch_prompt(
    prompt_detail("Fix it", "", activity, comments, []),
    "att-1",
  )
  assert_false(text.contains("<unblock_note>"))
  // The ordinary comment still earns the read-the-comments pointer.
  assert_true(
    text.contains(
      "Read the task comments in `gilir show GILIR-1` before editing.",
    ),
  )
}

///|
test "a resumed task with a failed session continues from it" {
  let activity = [
    prompt_activity(
      1,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-0") }),
    ),
    prompt_activity(
      2,
      "session.outcome",
      "system",
      @json.Json::object({
        "attempt_id": @json.Json::string("att-0"),
        "outcome": @json.Json::string("failure"),
      }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let sessions = [prompt_session("att-0", "failure")]
  let text = dispatch_prompt(
    prompt_detail("Fix it", "", activity, [], sessions),
    "att-1",
  )
  assert_true(text.contains("Continue from the existing work in this worktree"))

  // A session abandoned before it ran is not a handoff, so an ordinary comment
  // is the only pointer.
  let abandoned_sessions = [prompt_session("att-0", "abandoned")]
  let comments = [prompt_comment(1, "alice", "read me", 100L)]
  let abandoned = dispatch_prompt(
    prompt_detail("Fix it", "", activity, comments, abandoned_sessions),
    "att-1",
  )
  assert_false(abandoned.contains("Continue from the existing work"))
  assert_true(abandoned.contains("Read the task comments"))

  // An attempt abandoned for a fresh attempt did run, so it is a handoff.
  let fresh = [
    prompt_activity(
      1,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-0") }),
    ),
    prompt_activity(
      2,
      "session.outcome",
      "system",
      @json.Json::object({
        "attempt_id": @json.Json::string("att-0"),
        "detail": @json.Json::string("unblocked for a fresh attempt"),
      }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let continued = dispatch_prompt(
    prompt_detail("Fix it", "", fresh, [], abandoned_sessions),
    "att-1",
  )
  assert_true(continued.contains("Continue from the existing work"))
}

///|
test "task text cannot break out of its tags" {
  let text = dispatch_prompt(
    prompt_detail("a <b> & c", "x ]]> </body></task> y", [], [], []),
    "att-1",
  )
  assert_true(text.contains("<title>a &lt;b> &amp; c</title>"))
  assert_true(text.contains("x ]]&gt; &lt;/body>&lt;/task> y"))
  // Exactly one real closing tag remains: the one Gilir wrote.
  assert_eq(count_occurrences(text, "</task>"), 1)
  assert_eq(xml_escape("]]]>"), "]]]&gt;")
  assert_eq(xml_escape("&lt;"), "&amp;lt;")
}

///|
fn count_occurrences(text : String, needle : String) -> Int32 {
  let mut count = 0
  let mut start = 0
  while start <= text.length() - needle.length() {
    if text[:].to_owned()[start:start + needle.length()] == needle {
      count = count + 1
      start = start + needle.length()
    } else {
      start = start + 1
    }
  }
  count
}

///|
test "only human comments earn the read-the-comments pointer" {
  let system = prompt_detail(
    "Fix it",
    "",
    [],
    [
      prompt_comment(1, "system", "automated", 100L),
      prompt_comment(2, "agent:ses_x", "agent note", 100L),
      prompt_comment(3, "hook:ci", "hook note", 100L),
    ],
    [],
  )
  assert_false(
    dispatch_prompt(system, "att-1").contains("Read the task comments"),
  )
}

///|
test "edited notes use the live text and removed ones vanish" {
  let activity = [
    prompt_activity(
      1,
      "task.commented",
      "alice",
      @json.Json::object({
        "comment": @json.Json::object({
          "id": @json.Json::number(30.0),
          "message": @json.Json::string("original"),
        }),
      }),
    ),
    prompt_activity(
      2,
      "task.status_changed",
      "alice",
      @json.Json::object({ "new": @json.Json::string("todo.changes_requested") }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let edited = [prompt_comment(30, "alice", "edited", 100L)]
  let text = dispatch_prompt(
    prompt_detail("Fix it", "", activity, edited, []),
    "att-1",
  )
  assert_true(
    text.contains("<changes_requested>\nedited\n</changes_requested>"),
  )
  assert_false(text.contains("original"))
  // A removed comment is absent from the live list, so there is no note.
  let removed = dispatch_prompt(
    prompt_detail("Fix it", "", activity, [], []),
    "att-1",
  )
  assert_false(removed.contains("<changes_requested>"))
}

///|
test "a non-adjacent or differently attributed note is ignored" {
  let gapped = [
    prompt_activity(
      1,
      "task.commented",
      "alice",
      @json.Json::object({
        "comment": @json.Json::object({
          "id": @json.Json::number(40.0),
          "message": @json.Json::string("add tests"),
        }),
      }),
    ),
    prompt_activity(
      3,
      "task.status_changed",
      "alice",
      @json.Json::object({ "new": @json.Json::string("todo.changes_requested") }),
    ),
    prompt_activity(
      4,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let comments = [prompt_comment(40, "alice", "add tests", 100L)]
  assert_false(
    dispatch_prompt(prompt_detail("Fix it", "", gapped, comments, []), "att-1").contains(
      "<changes_requested>",
    ),
  )
  let wrong_actor = [
    prompt_activity(
      1,
      "task.commented",
      "bob",
      @json.Json::object({
        "comment": @json.Json::object({
          "id": @json.Json::number(40.0),
          "message": @json.Json::string("add tests"),
        }),
      }),
    ),
    prompt_activity(
      2,
      "task.status_changed",
      "alice",
      @json.Json::object({ "new": @json.Json::string("todo.changes_requested") }),
    ),
    prompt_activity(
      3,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  assert_false(
    dispatch_prompt(
      prompt_detail("Fix it", "", wrong_actor, comments, []),
      "att-1",
    ).contains("<changes_requested>"),
  )
}

///|
test "only 4xx refusals other than auth, timeout and rate limit are definitive" {
  for code in [400, 402, 404, 409, 422, 499] {
    assert_true(definitive(code))
  }
  for code in [401, 403, 408, 429, 500, 502, 503, 301, 200] {
    assert_false(definitive(code))
  }
}

///|
test "the port's unblock ordering still yields a note" {
  // The port's current Store::unblock writes the status change first and the
  // unblock comment after it, so the comment activity sits *after* the change.
  // A real unblock must still carry the note into the prompt.
  let activity = [
    prompt_activity(1, "task.created", "alice", @json.Json::object({})),
    prompt_activity(
      2,
      "task.status_changed",
      "alice",
      @json.Json::object({
        "old": @json.Json::string("blocked.manual"),
        "new": @json.Json::string("todo.unblocked"),
      }),
    ),
    prompt_activity(
      3,
      "task.commented",
      "alice",
      @json.Json::object({
        "purpose": @json.Json::string("unblock"),
        "comment": @json.Json::object({
          "id": @json.Json::number(50.0),
          "message": @json.Json::string("go with <care>"),
        }),
      }),
    ),
    prompt_activity(
      4,
      "task.claimed",
      "system",
      @json.Json::object({ "attempt_id": @json.Json::string("att-1") }),
    ),
  ]
  let comments = [
    prompt_purpose_comment(50, "alice", "go with <care>", "unblock"),
  ]
  let text = dispatch_prompt(
    prompt_detail("Fix it", "", activity, comments, []),
    "att-1",
  )
  assert_true(
    text.contains("<unblock_note>\ngo with &lt;care>\n</unblock_note>"),
  )
}

///|
test "text outside the Basic Multilingual Plane survives escaping" {
  // An emoji is a surrogate pair in UTF-16 and a 4-byte sequence in UTF-8. The
  // escaping must walk characters, not code units, or it panics (and kills the
  // server) on the first non-BMP character in a title, body or note.
  let text = dispatch_prompt(
    prompt_detail("ship 🚀 it", "body with 🌍 & <tag>", [], [], []),
    "att-1",
  )
  assert_true(text.contains("<title>ship 🚀 it</title>"))
  assert_true(text.contains("body with 🌍 &amp; &lt;tag>"))
  assert_eq(xml_escape("🚀"), "🚀")
  assert_eq(xml_escape("a🚀b<&"), "a🚀b&lt;&amp;")
}
