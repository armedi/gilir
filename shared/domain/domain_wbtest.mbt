///|
test "the six status names roundtrip and nothing else parses" {
  assert_eq(all_statuses().map(fn(status) { status.to_string() }), [
    "backlog", "todo", "in-progress", "blocked", "in-review", "done",
  ])
  for status in all_statuses() {
    assert_eq(TaskStatus::parse(status.to_string()), Some(status))
  }
  for
    text in [
      "", "Todo", " todo", "todo.queued", "waiting", "failed", "blocked.manual",
    ] {
    assert_eq(TaskStatus::parse(text), None)
  }
}

///|
test "task ids normalize and reject malformed values" {
  assert_eq(TaskId::parse("gilir-42"), TaskId::new(42L))
  assert_eq(TaskId::parse(" GILIR-7 "), TaskId::new(7L))
  assert_eq(TaskId::parse("GILIR-0"), None)
  assert_eq(TaskId::parse("GILIR-007"), None)
  assert_eq(TaskId::parse("42"), None)
  // 64-bit sequence space: ids beyond Int32 and up to Int64::max parse, render
  // and compare as numbers instead of degrading to another identifier.
  let big = TaskId::parse("GILIR-2147483648").unwrap()
  assert_eq(big.value, 2147483648L)
  let max = TaskId::parse("GILIR-9223372036854775807").unwrap()
  assert_eq(max.value, 9223372036854775807L)
  assert_eq(max.to_string(), "GILIR-9223372036854775807")
  // Over-long digit runs, overflow and sign prefixes are not task ids.
  assert_eq(TaskId::parse("GILIR-9223372036854775808"), None)
  assert_eq(TaskId::parse("GILIR-12345678901234567890"), None)
  assert_eq(TaskId::parse("GILIR-+2"), None)
  assert_eq(TaskId::parse("GILIR- 2"), None)
  assert_true(big.compare(max) < 0)
  assert_true(max.compare(big) > 0)
}

///|
test "semver compares releases and prereleases" {
  let one = SemVer::parse("1.2.3").unwrap()
  let two = SemVer::parse("2.0.0").unwrap()
  let rc = SemVer::parse("2.0.0-rc.1").unwrap()
  assert_true(one.compare(two) < 0)
  assert_true(two.is_newer(one))
  assert_true(rc.compare(two) < 0)
  assert_false(one.is_newer(one))
}

///|
test "dependency dag rejects self edges and cycles" {
  let a = TaskId::new(1L).unwrap()
  let b = TaskId::new(2L).unwrap()
  let c = TaskId::new(3L).unwrap()
  let edges = match add_dependency([], a, b) {
    Ok(edges) => edges
    Err(_) => fail("expected first edge")
  }
  let edges = match add_dependency(edges, b, c) {
    Ok(edges) => edges
    Err(_) => fail("expected second edge")
  }
  assert_eq(add_dependency(edges, a, a), Err(SelfDependency))
  assert_eq(add_dependency(edges, c, a), Err(Cycle))
}

///|
test "hook cursors advance monotonically" {
  let cursor : HookCursor = { last_id: 5L, }
  assert_false(cursor.can_deliver(5L))
  assert_true(cursor.can_deliver(6L))
  assert_eq(cursor.advance(4L), cursor)
  assert_eq(cursor.advance(9L), { last_id: 9L, })
  assert_eq(cursor.next_after([2L, 7L, 3L]), 7L)
}

///|
test "origin validation allows CLI and loopback browsers" {
  assert_true(origin_allowed(None))
  assert_true(origin_allowed(Some("http://127.0.0.1:44547")))
  assert_true(origin_allowed(Some("http://localhost:3000")))
  assert_false(origin_allowed(Some("https://evil.example")))
  assert_false(origin_allowed(Some("null")))
  // Prefix lookalikes must not pass.
  assert_false(origin_allowed(Some("http://localhost.evil.example")))
  assert_false(origin_allowed(Some("http://127.0.0.1.attacker.test")))
  assert_false(origin_allowed(Some("http://[::1].evil")))
  assert_false(origin_allowed(Some("http://localhost:")))
  assert_false(origin_allowed(Some("http://localhost:12x")))
  assert_false(origin_allowed(Some("file://localhost")))
  assert_true(origin_allowed(Some("http://[::1]:44547")))
  assert_false(origin_allowed(Some("http://[::1]44547")))
  assert_false(origin_allowed(Some("http://[::1]:")))
  assert_false(origin_allowed(Some("http://localhost:0")))
  assert_false(origin_allowed(Some("http://localhost:70000")))
  assert_false(origin_allowed(Some("http://localhost:123456")))
  assert_true(origin_allowed(Some("http://localhost:44547")))
}

///|
test "time formatting is stable" {
  assert_eq(format_time(0L), "1970-01-01T00:00:00Z")
  assert_eq(format_time(1704067200000L), "2024-01-01T00:00:00Z")
}

///|
test "actors are trimmed and kept verbatim, however long" {
  assert_eq(normalize_actor("  alice  "), Some("alice"))
  assert_eq(normalize_actor(""), None)
  assert_eq(normalize_actor("   "), None)
  let long = "a".repeat(200)
  assert_eq(normalize_actor(long), Some(long))
}

///|
test "task sequence parsing matches main's taskid rules" {
  assert_eq(parse_task_seq("GILIR-42"), Some(42L))
  assert_eq(parse_task_seq("gilir-7"), Some(7L))
  assert_eq(parse_task_seq("  GILIR-8  "), Some(8L))
  assert_eq(parse_task_seq("GILIR-0"), None)
  assert_eq(parse_task_seq("GILIR-01"), None)
  assert_eq(parse_task_seq("GILIR-"), None)
  assert_eq(parse_task_seq("GILIR-42x"), None)
  assert_eq(parse_task_seq("TASK-42"), None)
  assert_eq(parse_task_seq("GILIR-9223372036854775807"), Some(9223372036854775807L))
  assert_eq(parse_task_seq("GILIR-9223372036854775808"), None)
  // Twenty digits cannot fit an int64 even when it starts below the max.
  assert_eq(parse_task_seq("GILIR-00000000000000000001"), None)
}

///|
test "actors and ids survive Unicode input without panicking" {
  // A nonbreaking-space-only actor is blank, as Go's strings.TrimSpace sees it.
  assert_eq(normalize_actor("\u{00A0}"), None)
  assert_eq(normalize_actor("\u{3000}"), None)
  assert_eq(normalize_actor(" \u{00A0} alice \u{00A0} "), Some("alice"))
  // A surrogate pair in a task id is not a digit; it must be rejected, not crash.
  assert_eq(parse_task_seq("GILIR-\u{1F600}"), None)
  assert_eq(TaskId::parse("GILIR-\u{1F600}"), None)
  // A long non-ASCII actor is kept verbatim.
  let actor = "\u{1F600}" + "x".repeat(200)
  assert_eq(normalize_actor(actor), Some(actor))
}

///|
test "task ids parse across the int64 boundary" {
  assert_eq(parse_task_seq("GILIR-9223372036854775807"), Some(9223372036854775807L))
  assert_eq(parse_task_seq("GILIR-9223372036854775808"), None)
}

///|
/// Exact integer JSON: an `Int64` keeps its full spelling above 2^53, and a
/// fractional, exponent or out-of-range number is not an integer.
test "exact integer json preserves large values" {
  let max = 9223372036854775807L
  assert_eq(int64_json(max).stringify(), "9223372036854775807")
  assert_eq(int64_json(9007199254740993L).stringify(), "9007199254740993")
  assert_eq(int64_json(0L).stringify(), "0")
  assert_eq(int64_json(9007199254740992L).stringify(), "9007199254740992")
  assert_eq(int64_json(-5L).stringify(), "-5")
  // Round trip through the parser with the spelling preserved.
  let parsed = @json.parse(
    int64_json(max).stringify(),
    preserve_number_repr=true,
  ) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int64(parsed), Some(max))
  let small = @json.parse("42", preserve_number_repr=true) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int64(small), Some(42L))
}

///|
test "exact integer json rejects non-integers" {
  for text in ["1.5", "1e3", "1.0", "9223372036854775808", "-1.5"] {
    let parsed = @json.parse(text, preserve_number_repr=true) catch {
      _ => fail("bad json")
    }
    assert_eq(exact_int64(parsed), None)
  }
  assert_eq(exact_int64(@json.Json::string("42")), None)
  assert_eq(exact_int64(@json.Json::null()), None)
}

///|
test "exact_int rejects values outside Int32" {
  let big = @json.parse("9223372036854775807", preserve_number_repr=true) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int(big), None)
  let small = @json.parse("3", preserve_number_repr=true) catch {
    _ => fail("bad json")
  }
  assert_eq(exact_int(small), Some(3))
}

///|
test "only done blockers clear a dependency, and missing ones never do" {
  let id = fn(value : Int64) { TaskId::new(value).unwrap() }
  let edges : Array[Dependency] = [
    { task_id: id(1L), depends_on: id(4L), },
    { task_id: id(1L), depends_on: id(3L), },
    { task_id: id(1L), depends_on: id(2L), },
    { task_id: id(5L), depends_on: id(2L), },
    { task_id: id(6L), depends_on: id(9L), },
  ]
  let tasks = [
    list_task(2, Done, Medium, 1L),
    list_task(3, InReview, Medium, 1L),
    list_task(4, Todo, Medium, 1L),
  ]
  let unresolved = unresolved_blockers(tasks, edges)
  assert_eq(unresolved.get(1L), Some([id(3L), id(4L)]))
  assert_eq(unresolved.get(5L), None)
  assert_eq(unresolved.get(6L), Some([id(9L)]))
  assert_true(is_ready(Todo, []))
  assert_false(is_ready(Todo, [id(3L)]))
  assert_false(is_ready(Backlog, []))
}
