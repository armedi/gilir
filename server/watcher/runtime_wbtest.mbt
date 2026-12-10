///|
/// The watcher's change detection: main's `Snapshot.Revision`/`Changed`, ported
/// as a pure tracker. A tick that observes the same occupancy and health as the
/// previous one must publish nothing, and any real change must advance the
/// revision exactly once.
test "an identical observation publishes nothing" {
  let tracker = RuntimeTracker::new()
  let first = tracker.observe(Some(0), "")
  assert_true(first is Some(_))
  match first {
    Some(status) => {
      assert_eq(status.occupied, Some(0))
      assert_eq(status.error, "")
      assert_eq(status.revision, 1L)
    }
    None => fail("the first observation is a change")
  }
  // The same occupancy and health is not a change, however many ticks pass.
  for _ in 0..<5 {
    assert_eq(tracker.observe(Some(0), ""), None)
  }
  assert_eq(tracker.latest().revision, 1L)
}

///|
test "occupancy and health each advance the revision once" {
  let tracker = RuntimeTracker::new()
  let _ = tracker.observe(Some(0), "")
  let busy = tracker.observe(Some(1), "")
  assert_eq(busy.unwrap().revision, 2L)
  assert_eq(busy.unwrap().occupied, Some(1))
  // A different count is a change; repeating it is not.
  assert_eq(tracker.observe(Some(1), ""), None)
  let freed = tracker.observe(Some(0), "")
  assert_eq(freed.unwrap().revision, 3L)
}

///|
test "an outage and its recovery are changes, unknowable count included" {
  let tracker = RuntimeTracker::new()
  let _ = tracker.observe(Some(2), "")
  // OpenCode became unreadable: the count is unknown, not zero.
  let down = tracker.observe(None, "cannot read OpenCode sessions")
  assert_eq(down.unwrap().occupied, None)
  assert_eq(down.unwrap().error, "cannot read OpenCode sessions")
  assert_eq(down.unwrap().revision, 2L)
  // A still-unreadable tick restates the same outage: no change.
  assert_eq(tracker.observe(None, "cannot read OpenCode sessions"), None)
  // Recovery to a known count is a change, even when the count is the same
  // number as before the outage: unknown -> known is the change.
  let up = tracker.observe(Some(2), "")
  assert_eq(up.unwrap().revision, 3L)
  assert_eq(up.unwrap().error, "")
}

///|
test "the initial snapshot reports unknown health" {
  let tracker = RuntimeTracker::new()
  let initial = tracker.latest()
  assert_eq(initial.occupied, None)
  assert_eq(initial.error, @protocol.NOT_YET_POLLED)
  assert_eq(initial.revision, 0L)
  // The first tick is a change from "not yet polled" even when it finds nothing
  // running, so a listener learns the watcher is alive.
  let first = tracker.observe(Some(0), "")
  assert_eq(first.unwrap().revision, 1L)
}
