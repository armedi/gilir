///|
fn list_row_json(
  id : String,
  status : String,
  priority : String,
  title : String,
  project : String,
  repo : String,
  status_since : Int64,
  updated_at : Int64,
  detail~ : String = "",
  blocked_by~ : Array[String] = [],
) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["id"] = @json.Json::string(id)
  fields["project_id"] = @json.Json::number(1.0)
  fields["project"] = @json.Json::string(project)
  fields["repo_id"] = @json.Json::number(1.0)
  fields["repo"] = @json.Json::string(repo)
  fields["title"] = @json.Json::string(title)
  fields["status"] = @json.Json::string(status)
  if detail.length() > 0 {
    fields["status_detail"] = @json.Json::string(detail)
  }
  fields["priority"] = @json.Json::string(priority)
  if blocked_by.length() > 0 {
    let blockers : Array[@json.Json] = []
    for id in blocked_by {
      blockers.push(@json.Json::string(id))
    }
    fields["blocked_by"] = @json.Json::array(blockers)
  }
  fields["status_since"] = @json.Json::number(status_since.to_double())
  fields["updated_at"] = @json.Json::number(updated_at.to_double())
  @json.Json::object(fields)
}

///|
fn list_envelope(
  tasks~ : Array[@json.Json],
  hidden~ : Array[(String, Int)] = [],
  total~ : Int = 0,
  truncated~ : Int = 0,
  group_totals~ : Array[(String, Int)] = [],
) -> @json.Json {
  let fields : Map[String, @json.Json] = Map([])
  fields["tasks"] = @json.Json::array(tasks)
  fields["total"] = @json.Json::number(total.to_double())
  let hidden_fields : Map[String, @json.Json] = Map([])
  for entry in hidden {
    if entry.1 > 0 {
      hidden_fields[entry.0] = @json.Json::number(entry.1.to_double())
    }
  }
  fields["hidden"] = @json.Json::object(hidden_fields)
  fields["truncated"] = @json.Json::number(truncated.to_double())
  if truncated > 0 {
    let totals : Map[String, @json.Json] = Map([])
    for entry in group_totals {
      if entry.1 > 0 {
        totals[entry.0] = @json.Json::number(entry.1.to_double())
      }
    }
    fields["group_totals"] = @json.Json::object(totals)
  }
  @json.Json::object(fields)
}

///|
async fn list_run(
  payload : @json.Json,
  argv : Array[String],
  now_ms : Int64,
) -> Outcome {
  run(
    argv,
    default_actor="",
    execute=fn(_command, _actor, _args) { payload },
    now=fn() { now_ms },
  )
}

///|
async test "list renders urgency groups with compact aligned rows" {
  let now = 1_000_000_000L
  let payload = list_envelope(
    tasks=[
      list_row_json(
        "GILIR-42",
        "waiting.input",
        "high",
        "Fix ledger rounding",
        "payments",
        "payments",
        now - 5L * 60_000L,
        now - 5L * 60_000L,
        detail="Approve\n migration?",
        blocked_by=["GILIR-12", "GILIR-46"],
      ),
      list_row_json(
        "GILIR-7",
        "todo.changes_requested",
        "medium",
        "Ship notes",
        "payments",
        "ledger",
        now - 2L * 3_600_000L,
        now - 2L * 3_600_000L,
      ),
      list_row_json(
        "GILIR-10",
        "in-review",
        "low",
        "Add tests",
        "ledger",
        "api",
        now - 3L * 86_400_000L,
        now - 3L * 86_400_000L,
      ),
      list_row_json(
        "GILIR-3",
        "blocked.manual",
        "urgent",
        "Blocked",
        "api",
        "api",
        now - 10L * 86_400_000L,
        now - 10L * 86_400_000L,
        detail="Wait",
      ),
    ],
    total=4,
  )
  let outcome = list_run(payload, ["list"], now)
  assert_eq(outcome.code, 0)
  assert_eq(outcome.stderr, "")
  let expected = "Waiting (1)\n" +
    "  GILIR-42  high    [payments]         waiting.input           Fix ledger rounding — \"Approve migration?\" (waits: GILIR-12, GILIR-46)  5m\n" +
    "In review (1)\n" +
    "  GILIR-10  low     [ledger/api]       in-review               Add tests  3d\n" +
    "Blocked (1)\n" +
    "  GILIR-3   urgent  [api]              blocked.manual          Blocked — \"Wait\"  1w\n" +
    "Todo (1)\n" +
    "  GILIR-7   medium  [payments/ledger]  todo.changes_requested  Ship notes  2h\n"
  assert_eq(outcome.stdout, expected)
  // --repo drops the repository tag column entirely.
  let without_repo = list_run(payload, ["list", "--repo", "1"], now)
  assert_false(without_repo.stdout.contains("[payments]"))
  assert_true(without_repo.stdout.contains("  GILIR-42  high    waiting.input"))
  // --json emits the exact RPC envelope unchanged.
  let json = list_run(payload, ["list", "--json"], now)
  assert_eq(
    json.stdout,
    json_text(payload),
  )
}

///|
async test "list renders headings with group totals and footers" {
  let now = 1_000_000_000L
  let tasks = [
    list_row_json(
      "GILIR-1",
      "waiting.input",
      "high",
      "Waiting",
      "p",
      "r",
      now - 60_000L,
      now,
    ),
    list_row_json(
      "GILIR-2",
      "todo.queued",
      "medium",
      "Queued",
      "p",
      "r",
      now - 1000L,
      now,
    ),
  ]
  let truncated = list_envelope(
    tasks=tasks,
    total=45,
    truncated=43,
    hidden=[("backlog", 14), ("done", 182)],
    group_totals=[("waiting", 1), ("todo", 44)],
  )
  let outcome = list_run(truncated, ["list"], now)
  assert_true(outcome.stdout.contains("Waiting (1)\n"))
  assert_true(outcome.stdout.contains("Todo (1 of 44)\n"))
  assert_true(
    outcome.stdout.has_suffix(
      "Showing 2 of 45 active · Hidden: 14 backlog, 182 done (use --limit 0, --status <state>, or --all)\n",
    ),
  )
  let no_hidden = list_envelope(
    tasks=tasks,
    total=45,
    truncated=43,
    group_totals=[("waiting", 1), ("todo", 44)],
  )
  let plain = list_run(no_hidden, ["list"], now)
  assert_true(
    plain.stdout.has_suffix("Showing 2 of 45 (use --limit 0)\n"),
  )
  // Hidden tasks without truncation still show a footer.
  let hidden_only = list_envelope(
    tasks=tasks,
    total=2,
    hidden=[("backlog", 3)],
  )
  let foot = list_run(hidden_only, ["list"], now)
  assert_true(
    foot.stdout.has_suffix(
      "Hidden: 3 backlog (use --status <state> or --all)\n",
    ),
  )
}

///|
async test "list empty states keep the hidden footer" {
  let hidden = list_envelope(
    tasks=[],
    total=0,
    hidden=[("backlog", 14), ("done", 182)],
  )
  let outcome = list_run(hidden, ["list"], 1000L)
  assert_eq(
    outcome.stdout,
    "No active tasks.\nHidden: 14 backlog, 182 done (use --status <state> or --all)\n",
  )
  let empty = list_envelope(tasks=[], total=0)
  let none = list_run(empty, ["list"], 1000L)
  assert_eq(none.stdout, "No tasks.\n")
}

///|
test "list display width counts wide characters and ignores combining marks" {
  assert_eq(list_display_width("界"), 2)
  assert_eq(list_display_width("[p/界]"), 6)
  assert_eq(list_display_width("e\u{0301}"), 1)
  assert_eq(list_pad_right("[界]", 5), "[界] ")
}

///|
async test "list keeps multiline titles on one line" {
  let payload = list_envelope(
    tasks=[
      list_row_json(
        "GILIR-1",
        "todo.queued",
        "medium",
        "First\nline\tsecond",
        "p",
        "r",
        1000L,
        1000L,
      ),
    ],
    total=1,
  )
  let outcome = list_run(payload, ["list"], 2000L)
  assert_true(outcome.stdout.contains("First line second"))
  assert_false(outcome.stdout.contains("First\nline"))
}

///|
async test "list truncates detail to 80 characters and ages compactly" {
  let now = 1_000_000_000L
  let detail = "word ".repeat(30).trim().to_owned()
  let rows : Array[@json.Json] = []
  let ages : Array[(Int64, String)] = [
    (0L, "0m"),
    (30_000L, "0m"),
    (60_000L, "1m"),
    (59L * 60_000L, "59m"),
    (60L * 60_000L, "1h"),
    (23L * 3_600_000L, "23h"),
    (24L * 3_600_000L, "1d"),
    (6L * 86_400_000L, "6d"),
    (7L * 86_400_000L, "1w"),
  ]
  for i = 0; i < ages.length(); i = i + 1 {
    let reference = if ages[i].0 == 0L { now + 100L } else { now - ages[i].0 }
    rows.push(
      list_row_json(
        "GILIR-" + (i + 1).to_string(),
        "todo.queued",
        "medium",
        "T" + i.to_string(),
        "p",
        "r",
        reference,
        reference,
        detail=if i == 0 { detail } else { "" },
      ),
    )
  }
  let payload = list_envelope(tasks=rows, total=rows.length())
  let outcome = list_run(payload, ["list"], now)
  // The first row's detail is collapsed and truncated to 80 characters
  // including the ellipsis.
  let clipped = @domain.truncate_with_ellipsis(
    @domain.collapse_whitespace(detail),
    80,
  )
  assert_eq(clipped.iter().count(), 80)
  assert_true(outcome.stdout.contains(" — \"" + clipped + "\""))
  for i = 0; i < ages.length(); i = i + 1 {
    if i == 0 {
      assert_true(outcome.stdout.contains("\"  0m\n"))
    } else {
      assert_true(
        outcome.stdout.contains("  T" + i.to_string() + "  " + ages[i].1 + "\n"),
        msg="missing age \{ages[i].1}",
      )
    }
  }
}
