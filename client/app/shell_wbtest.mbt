///|
/// The header and shell behave like main's: service state, occupancy, busy
/// guards, notices, banners, panels and the mobile layer. Each test drives the
/// pure `update` and reads the rendered HTML, so it asserts observable output.
fn shell_render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
fn service(
  paused : Bool,
  max : Int32?,
  occupied : Int32?,
  error : String,
) -> ServiceView {
  {
    paused,
    max_concurrency: max,
    occupied,
    watcher_error: error,
    started_at: None,
  }
}

///|
/// Count non-overlapping occurrences of `needle` in `text`.
fn occurrences(text : String, needle : String) -> Int32 {
  let mut count = 0
  let mut rest = text
  while true {
    match rest.find(needle) {
      Some(at) => {
        count = count + 1
        let next = at + needle.length()
        if next >= rest.length() {
          break
        }
        rest = rest[next:].to_owned()
      }
      None => break
    }
  }
  count
}

///|
fn shell_loaded(model : Model, view : ServiceView) -> Model {
  update(model, ServiceLoaded(Some(view)), no_emit()).0
}

///|
fn apply(model : Model, msg : Msg) -> Model {
  update(model, msg, no_emit()).0
}

///|
fn shell_at(model : Model, path : String) -> Model {
  apply(model, UrlChanged(path))
}

///|
/// Find the start tag carrying `needle`.
fn shell_tag(html : String, needle : String) -> String {
  let at = match html.find(needle) {
    Some(value) => value
    None => return ""
  }
  let mut start = at
  while start > 0 {
    if html.get_char(start - 1).unwrap() == '<' {
      break
    }
    start = start - 1
  }
  let end = match html[start:].find(">") {
    Some(value) => value
    None => return html[start:].to_owned()
  }
  html[start:start + end + 1].to_owned()
}

// ---------------------------------------------------------------------------
// Service state
// ---------------------------------------------------------------------------

///|
/// With no status yet the strip is `unknown` and every count is `-`, which is
/// how main renders before `service.status` answers and while the watcher is
/// unreachable.
test "an unknown service shows the unknown state and dashes" {
  let html = shell_render(initial())
  let strip = shell_tag(html, "service-strip")
  assert_true(strip.contains("class=\"service-strip unknown\""))
  assert_true(html.contains(">Unknown<"))
  assert_true(html.contains(">-/-<"))
  assert_true(html.contains("- of - dispatch slots in use"))
  assert_false(html.contains("service-slots"))
  // Both steppers and pause are disabled with no status.
  assert_true(shell_tag(html, "Decrease max concurrency").contains(" disabled"))
  assert_true(shell_tag(html, "Increase max concurrency").contains(" disabled"))
  assert_true(shell_tag(html, "service-toggle-btn").contains(" disabled"))
}

///|
/// A running service with an unknown occupancy shows `-/N`, keeps the slot dots
/// and reports `- of N` to assistive tech.
test "unknown occupancy shows a dash and the sr-only slot text" {
  let html = shell_render(
    shell_loaded(initial(), service(false, Some(3), None, "")),
  )
  assert_true(
    shell_tag(html, "service-strip").contains("class=\"service-strip running\""),
  )
  assert_true(html.contains(">Running<"))
  assert_true(html.contains(">-/3<"))
  assert_true(html.contains("- of 3 dispatch slots in use"))
  assert_eq(occurrences(html, "class=\"service-slot\""), 3)
  assert_eq(occurrences(html, "service-slot\""), 3)
  assert_false(html.contains("service-slot busy"))
}

///|
/// The filled dots clamp to the max, and a paused service turns amber.
test "occupied slots fill up to the max and pause changes the state" {
  let html = shell_render(
    shell_loaded(initial(), service(false, Some(3), Some(5), "")),
  )
  assert_true(html.contains(">5/3<"))
  assert_eq(occurrences(html, "service-slot busy"), 3)
  let paused = shell_render(
    shell_loaded(initial(), service(true, Some(2), Some(1), "")),
  )
  assert_true(
    shell_tag(paused, "service-strip").contains(
      "class=\"service-strip paused\"",
    ),
  )
  assert_true(paused.contains(">Paused<"))
  assert_true(paused.contains(">Resume<"))
}

///|
/// A watcher error flips the strip to `warning` and raises the amber banner with
/// main's title and Retry button.
test "a watcher error shows the warning state and the amber banner" {
  let html = shell_render(
    shell_loaded(
      initial(),
      service(false, Some(2), Some(1), "cannot read OpenCode sessions"),
    ),
  )
  assert_true(
    shell_tag(html, "service-strip").contains("class=\"service-strip warning\""),
  )
  assert_true(html.contains(">Warning<"))
  assert_true(
    shell_tag(html, "watcher-banner").contains("class=\"watcher-banner\""),
  )
  assert_true(shell_tag(html, "watcher-banner").contains("role=\"alert\""))
  assert_true(
    html.contains(
      "<strong>OpenCode warning.</strong> cannot read OpenCode sessions",
    ),
  )
  assert_true(html.contains(">Retry<"))
}

///|
/// Slot dots only render for 1..8 slots, so a wild concurrency cannot draw an
/// absurd number of markers.
test "slot dots only render for one to eight slots" {
  for limit in [0, 9, 12] {
    let html = shell_render(
      shell_loaded(initial(), service(false, Some(limit), Some(2), "")),
    )
    assert_false(html.contains("service-slots"))
  }
  let eight = shell_render(
    shell_loaded(initial(), service(false, Some(8), Some(8), "")),
  )
  assert_eq(occurrences(eight, "service-slot busy"), 8)
}

///|
/// The steppers carry main's labels and tooltips and disable at the edges.
test "the steppers disable decrease at one and both while busy" {
  let one = shell_render(
    shell_loaded(initial(), service(false, Some(1), Some(0), "")),
  )
  let decrease = shell_tag(one, "Decrease max concurrency")
  assert_true(decrease.contains("aria-label=\"Decrease max concurrency\""))
  assert_true(decrease.contains("title=\"Decrease max concurrency\""))
  assert_true(decrease.contains(" disabled"))
  assert_false(shell_tag(one, "Increase max concurrency").contains(" disabled"))

  let two = shell_render(
    shell_loaded(initial(), service(false, Some(2), Some(0), "")),
  )
  assert_false(shell_tag(two, "Decrease max concurrency").contains(" disabled"))

  let busy = apply(
    shell_loaded(initial(), service(false, Some(2), Some(0), "")),
    ConcurrencyStepped(1),
  )
  assert_true(busy.concurrency_busy)
  let busy_html = shell_render(busy)
  assert_true(
    shell_tag(busy_html, "Decrease max concurrency").contains(" disabled"),
  )
  assert_true(
    shell_tag(busy_html, "Increase max concurrency").contains(" disabled"),
  )
}

///|
/// Pause disables while the write is in flight, renders `…`, and a second click
/// is ignored until it resolves. A failure becomes a notice, as main does.
test "pause is busy-guarded and reports a notice" {
  let started = apply(
    shell_loaded(initial(), service(false, Some(1), Some(0), "")),
    PauseToggled,
  )
  assert_true(started.pause_busy)
  let busy_html = shell_render(started)
  assert_true(shell_tag(busy_html, "service-toggle-btn").contains(" disabled"))
  assert_true(busy_html.contains(">…<"))
  // A second click does nothing while busy.
  let again = apply(started, PauseToggled)
  assert_true(again.pause_busy)
  // Success acknowledges the new state, clears busy and shows "Queue paused".
  let done = apply(started, ServiceUpdated(PauseTo(true), Some(true), None))
  assert_false(done.pause_busy)
  assert_eq(done.notice, "Queue paused")
  assert_true(shell_render(done).contains(">Queue paused<"))
  // The acknowledged state turns the strip to Paused/Resume before a refresh.
  assert_true(shell_tag(shell_render(done), "service-strip").contains("paused"))
  // A failure becomes the notice text and leaves the state alone.
  let failed = apply(started, ServiceUpdateFailed(PauseTo(true), ""))
  assert_false(failed.pause_busy)
  assert_eq(failed.notice, "Something went wrong.")
}

///|
/// Stepping below one is a no-op; stepping from one to two is allowed; a pause
/// request with no status does nothing.
test "concurrency stepping guards both edges" {
  let one = shell_loaded(initial(), service(false, Some(1), Some(0), ""))
  let down = apply(one, ConcurrencyStepped(-1))
  assert_false(down.concurrency_busy)
  let up = apply(one, ConcurrencyStepped(1))
  assert_true(up.concurrency_busy)
  let no_status = apply(initial(), PauseToggled)
  assert_false(no_status.pause_busy)
}

///|
/// A service decode keeps the null/absent distinction: a non-object, a null
/// occupancy or a missing max become `None`, while a string watcher error is kept.
test "service decoding keeps unknown distinct from zero" {
  assert_true(decode_service(@json.Json::null()) is None)
  assert_true(decode_service(@json.Json::string("x")) is None)
  let nulls = decode_service(
    @json.Json::object({
      "paused": @json.Json::boolean(false),
      "max_concurrency": @json.Json::number(2.0),
      "occupied": @json.Json::null(),
      "watcher_error": @json.Json::string(""),
    }),
  ).unwrap()
  assert_eq(nulls.max_concurrency, Some(2))
  assert_true(nulls.occupied is None)
  let missing = decode_service(
    @json.Json::object({
      "paused": @json.Json::boolean(true),
      "occupied": @json.Json::number(1.0),
    }),
  ).unwrap()
  assert_true(missing.max_concurrency is None)
  assert_eq(missing.occupied, Some(1))
  assert_eq(missing.watcher_error, "")
}

// ---------------------------------------------------------------------------
// Notices
// ---------------------------------------------------------------------------

///|
/// A notice renders in the header with main's live region and dot, and only the
/// current sequence expires it.
test "notices render and expire only when current" {
  let shown = apply(initial(), Notify("Queue paused"))
  assert_eq(shown.notice, "Queue paused")
  let html = shell_render(shown)
  let notice = shell_tag(html, "header-notice")
  assert_true(notice.contains("role=\"status\""))
  assert_true(notice.contains("aria-live=\"polite\""))
  assert_true(html.contains("header-notice-dot"))
  assert_true(html.contains(">Queue paused<"))

  // A stale expiry leaves the latest notice alone.
  let second = apply(shown, Notify("Task created"))
  assert_eq(second.notice_seq, shown.notice_seq + 1)
  let stale = apply(second, NoticeExpired(shown.notice_seq))
  assert_eq(stale.notice, "Task created")
  let cleared = apply(second, NoticeExpired(second.notice_seq))
  assert_eq(cleared.notice, "")
  // An empty notice is ignored.
  assert_eq(apply(initial(), Notify("")).notice, "")
}

///|
/// The global error string no longer renders in the header; it stays on the
/// surfaces that own it. The new-task form owns a composer-local error
/// (`composer.error`), which is where a create failure lands, so the form shows
/// `boom` while the header does not.
test "action errors do not render as a header notice" {
  let failed = apply(initial(), Failed("boom"))
  assert_false(shell_render(failed).contains("boom"))
  // The composer's own error is what the form renders (GILIR-29); a global
  // failure writes the header's `error` only. The form only mounts once a
  // repository exists, as main's `NewTaskPage` does.
  let with_repo = apply(
    initial(),
    ReposLoaded([{ id: 1L, path: "/srv/alpha", project_ids: [] }]),
  )
  let form_failed = apply(with_repo, CreateFailed("boom"))
  assert_true(
    new_task_pane(form_failed, no_emit()).render_to_string().contains("boom"),
  )
}

///|
/// Completed actions show main's notice strings.
test "actions report their notice" {
  assert_eq(
    apply(initial(), ActionSucceeded("Task approved")).notice,
    "Task approved",
  )
  assert_eq(apply(initial(), Created(Some("GILIR-1"))).notice, "Task created")
  // BodySaved only applies for the loaded task and matching generation.
  let opened = at(initial(), "/tasks/GILIR-1")
  let detail : @domain.TaskDetail = {
    task: {
      id: @domain.TaskId::new(1).unwrap(),
      project_id: 1L,
      repo_id: 1L,
      title: "t",
      body: "old",
      status: @domain.Todo(@domain.Queued),
      status_detail: "",
      status_since: 0L,
      priority: @domain.Medium,
      worktree: None,
      created_at: 0L,
      updated_at: 0L,
    },
    blockers: [],
    sessions: [],
    attempt: None,
    activity: [],
    comments: [],
  }
  let shown = apply(opened, DetailLoaded(opened.detail_seq, detail))
  let generation = shown.body_editor.generation
  let body = apply(
    shown,
    BodySaved(generation, @domain.TaskId::new(1).unwrap(), "x", {
      id: @domain.TaskId::new(1).unwrap(),
      project_id: 1L,
      repo_id: 1L,
      title: "t",
      body: "x",
      status: @domain.Todo(@domain.Queued),
      status_detail: "",
      status_since: 0L,
      priority: @domain.Medium,
      worktree: None,
      created_at: 0L,
      updated_at: 1L,
    }),
  )
  assert_eq(body.notice, "Body updated")
}

// ---------------------------------------------------------------------------
// Banners
// ---------------------------------------------------------------------------

///|
/// The warning banner takes the highest-precedence failure: live updates, then a
/// watcher error, then a failed queue-status read.
test "the warning banner orders live, watcher and status failures" {
  let all = {
    ..shell_loaded(
      initial(),
      service(false, Some(1), Some(0), "cannot read OpenCode sessions"),
    ),
    live_error: Some("Cannot reach the Gilir API."),
    service_error: Some("status down"),
  }
  let live_html = shell_render(all)
  assert_true(live_html.contains("<strong>Live updates unavailable.</strong>"))
  assert_false(live_html.contains("OpenCode warning."))

  let watcher = { ..all, live_error: None, }
  let watcher_html = shell_render(watcher)
  assert_true(watcher_html.contains("<strong>OpenCode warning.</strong>"))
  assert_false(watcher_html.contains("Queue status unavailable."))

  let status = { ..watcher, service: None, }
  assert_true(
    shell_render(status).contains("<strong>Queue status unavailable.</strong>"),
  )
}

///|
/// The project and repo lists own their refresh banners; a successful load
/// clears them. A task failure never becomes a header or detail error.
test "list refresh failures show their own banners" {
  let projects = apply(
    initial(),
    ProjectsFailed({ code: "timeout", message: "timeout", status: 0 }),
  )
  let html = shell_render(projects)
  // The banner is a warning-alert div; the span follows it.
  assert_true(html.contains("class=\"banner warning\""))
  assert_true(html.contains("<div role=\"alert\" class=\"banner warning\">"))
  assert_true(html.contains("Project list refresh failed. timeout"))
  assert_eq(apply(projects, ProjectsLoaded([])).projects_error, None)

  let repos = apply(
    initial(),
    ReposFailed({ code: "network_error", message: "nope", status: 0 }),
  )
  assert_true(
    shell_render(repos).contains("Repository list refresh failed. nope"),
  )
  assert_eq(apply(repos, ReposLoaded([])).repos_error, None)

  let tasks = apply(initial(), TasksFailed(initial().filters, "slow"))
  assert_eq(tasks.tasks_error, Some("slow"))
  assert_eq(tasks.error, "")
}

///|
/// A live-update failure surfaces the network error and a recovery clears it.
test "live status drives the live-update error" {
  let down = apply(initial(), LiveFailed("Cannot reach the Gilir API."))
  assert_eq(down.live_error, Some("Cannot reach the Gilir API."))
  let up = apply(down, LiveOpened)
  assert_eq(up.live_error, None)
}

// ---------------------------------------------------------------------------
// Panels
// ---------------------------------------------------------------------------

///|
/// The left toggle reflects and flips the queue panel; the inspector toggle
/// only exists on a task page and flips the inspector.
test "panel toggles show, hide and reflect their panels" {
  let queue = shell_render(initial())
  let toggle = shell_tag(queue, "Hide queue panel")
  assert_true(toggle.contains("panel-icon-btn desktop-panel-toggle active"))
  assert_true(toggle.contains("aria-pressed=\"true\""))
  assert_true(queue.contains("class=\"queue-panel\""))

  let hidden = shell_render(apply(initial(), ToggleLeftPanel))
  assert_false(hidden.contains("class=\"queue-panel\""))
  assert_false(hidden.contains("aria-label=\"Resize queue panel\""))
  assert_true(
    shell_tag(hidden, "Show queue panel").contains("aria-pressed=\"false\""),
  )

  // No task page, no inspector toggle.
  assert_false(queue.contains("inspector-panel"))
  assert_false(queue.contains("Hide inspector panel"))

  let task = shell_at(initial(), "/tasks/GILIR-1")
  let task_html = shell_render(task)
  assert_true(
    shell_tag(task_html, "Hide inspector panel").contains(
      "aria-pressed=\"true\"",
    ),
  )
  assert_true(task_html.contains("class=\"inspector-panel\""))

  let closed = shell_render(apply(task, ToggleRightPanel))
  assert_false(closed.contains("class=\"inspector-panel\""))
  assert_true(
    shell_tag(closed, "Show inspector panel").contains("aria-pressed=\"false\""),
  )
}

///|
/// The panels render main's default widths and a role=separator resizer on each
/// side; dragging adds the `dragging` class until release.
test "panels render their widths and resizer separators" {
  let queue = shell_render(initial())
  assert_true(
    shell_tag(queue, "class=\"queue-panel\"").contains("style=\"width:312px\""),
  )
  let resizer = shell_tag(queue, "Resize queue panel")
  assert_true(resizer.contains("role=\"separator\""))
  assert_true(resizer.contains("aria-orientation=\"vertical\""))

  let task_html = shell_render(shell_at(initial(), "/tasks/GILIR-1"))
  assert_true(
    shell_tag(task_html, "class=\"inspector-panel\"").contains(
      "style=\"width:300px\"",
    ),
  )
  assert_true(
    shell_tag(task_html, "Resize inspector panel").contains(
      "role=\"separator\"",
    ),
  )

  let dragging = apply(initial(), ResizeStarted(QueueSide, 10.0))
  assert_true(dragging.dragging == Some(QueueSide))
  assert_true(
    shell_tag(shell_render(dragging), "Resize queue panel").contains("dragging"),
  )
  let released = apply(dragging, ResizeEnded(QueueSide, 400))
  assert_eq(released.left_width, 400)
  assert_true(released.dragging is None)
}

///|
/// A released width is clamped to each side's range.
test "released panel widths clamp to their ranges" {
  assert_eq(apply(initial(), ResizeEnded(QueueSide, 999)).left_width, 460)
  assert_eq(apply(initial(), ResizeEnded(QueueSide, 1)).left_width, 250)
  assert_eq(apply(initial(), ResizeEnded(InspectorSide, 999)).right_width, 420)
  assert_eq(apply(initial(), ResizeEnded(InspectorSide, 1)).right_width, 250)
}

///|
/// A stored width is used only when it is a number inside the range.
test "stored widths parse like main's readStoredNumber" {
  assert_eq(parse_width("300", 312, LEFT_MIN, LEFT_MAX), 300)
  assert_eq(parse_width(" 300 ", 312, LEFT_MIN, LEFT_MAX), 300)
  assert_eq(parse_width("300.6", 312, LEFT_MIN, LEFT_MAX), 301)
  assert_eq(parse_width("460", 312, LEFT_MIN, LEFT_MAX), 460)
  assert_eq(parse_width("249", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("461", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("abc", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("", 312, LEFT_MIN, LEFT_MAX), 312)
}

// ---------------------------------------------------------------------------
// Mobile
// ---------------------------------------------------------------------------

///|
/// The workbench class follows the route and the inspector overlay, and returning
/// to a task resets the overlay main would have left open.
test "the mobile layer follows the route and resets on navigation" {
  assert_true(
    shell_tag(shell_render(initial()), "workbench").contains(
      "class=\"workbench\"",
    ),
  )

  let task = shell_at(initial(), "/tasks/GILIR-1")
  assert_true(shell_render(task).contains("workbench mobile-center-open"))

  let opened = apply(task, OpenMobileInspector)
  assert_true(shell_render(opened).contains("workbench mobile-inspector-open"))

  let closed = apply(opened, CloseMobileInspector)
  assert_true(shell_render(closed).contains("workbench mobile-center-open"))

  // A -> B -> A does not reopen the overlay.
  let other = at(opened, "/tasks/GILIR-2")
  assert_true(other.mobile_inspector_for is None)
  let back = at(other, "/tasks/GILIR-1")
  assert_true(shell_render(back).contains("workbench mobile-center-open"))

  // The queue is its own layer; the composer, projects and a 404 show the center.
  assert_true(
    shell_tag(shell_render(initial()), "workbench").contains(
      "class=\"workbench\"",
    ),
  )
  for path in ["/tasks/new", "/projects", "/nope"] {
    assert_true(
      shell_render(shell_at(initial(), path)).contains(
        "workbench mobile-center-open",
      ),
    )
  }
}

///|
/// Every phone view has a back bar: the task stream, the inspector, the composer
/// and the management screen.
test "every phone view has its back bar" {
  let task_html = shell_render(shell_at(initial(), "/tasks/GILIR-1"))
  assert_true(task_html.contains("mobile-back-bar"))
  assert_true(task_html.contains(">← Queue<"))
  assert_true(task_html.contains(">Inspector<"))
  assert_true(task_html.contains(">← Back to task<"))

  let composer = shell_render(shell_at(initial(), "/tasks/new"))
  assert_true(composer.contains("mobile-back-bar"))

  let projects = shell_render(shell_at(initial(), "/projects"))
  assert_true(projects.contains(">← Back to queue<"))
}

///|
/// The pause notice names the state the service moved to: pausing says "Queue
/// paused", resuming says "Queue resumed" — not the opposite, as an inverted
/// branch on the old value would.
test "pause and resume notices name the new state" {
  // The control carries the target, so the notice cannot be inverted.
  assert_eq(PauseTo(true).notice(), "Queue paused")
  assert_eq(PauseTo(false).notice(), "Queue resumed")
  assert_eq(ConcurrencyTo(3).notice(), "Max concurrency set to 3")

  // A running queue pauses, so the target the toggle picks is `true`.
  let running = shell_loaded(initial(), service(false, Some(1), Some(0), ""))
  let started = apply(running, PauseToggled)
  assert_true(started.pause_busy)
  let done = apply(started, ServiceUpdated(PauseTo(true), Some(true), None))
  assert_eq(done.notice, "Queue paused")

  // A paused queue resumes, so the target is `false`.
  let paused = shell_loaded(initial(), service(true, Some(1), Some(0), ""))
  let resumed = apply(paused, PauseToggled)
  assert_true(resumed.pause_busy)
  let back = apply(resumed, ServiceUpdated(PauseTo(false), Some(false), None))
  assert_eq(back.notice, "Queue resumed")
}

///|
/// `decode_acknowledged` keeps a missing field unknown so `ServiceUpdated` can
/// merge it without fabricating a value.
test "acknowledged settings decode per field" {
  let (paused, max) = decode_acknowledged(
    @json.Json::object({
      "paused": @json.Json::boolean(true),
      "max_concurrency": @json.Json::number(4.0),
      "updated_at": @json.Json::number(1.0),
    }),
  )
  assert_eq(paused, Some(true))
  assert_eq(max, Some(4))
  let (only_paused, no_max) = decode_acknowledged(
    @json.Json::object({ "paused": @json.Json::boolean(false) }),
  )
  assert_eq(only_paused, Some(false))
  assert_true(no_max is None)
  let (none_paused, none_max) = decode_acknowledged(@json.Json::string("x"))
  assert_true(none_paused is None)
  assert_true(none_max is None)
}

///|
/// A concurrency success adopts the acknowledged max and preserves the paused
/// state, so the meter is right before the status refresh lands.
test "a concurrency success adopts the acknowledged max" {
  let running = shell_loaded(initial(), service(false, Some(2), Some(1), ""))
  let started = apply(running, ConcurrencyStepped(1))
  assert_true(started.concurrency_busy)
  let done = apply(started, ServiceUpdated(ConcurrencyTo(3), None, Some(3)))
  assert_false(done.concurrency_busy)
  assert_eq(done.notice, "Max concurrency set to 3")
  let html = shell_render(done)
  assert_true(html.contains(">1/3<"))
  assert_true(shell_tag(html, "service-strip").contains("running"))
}

///|
/// A failed status refresh with an earlier healthy snapshot still shows the
/// queue-status banner: main falls through to the status error, it does not
/// keep the stale strip with no warning.
test "a failed status refresh warns even with an earlier snapshot" {
  let healthy = shell_loaded(initial(), service(false, Some(2), Some(1), ""))
  let failed = apply(healthy, ServiceFailed("status down"))
  assert_eq(failed.service_error, Some("status down"))
  assert_true(failed.service is Some(_))
  let html = shell_render(failed)
  assert_true(
    html.contains("<strong>Queue status unavailable.</strong> status down"),
  )
  assert_true(html.contains(">Retry<"))
}

///|
/// A phone cannot land on a hidden inspector: if the desktop inspector is
/// collapsed, or the task vanished, the layer falls back to the center instead
/// of hiding every panel.
test "the mobile inspector layer falls back when the panel cannot render" {
  let task = shell_at(initial(), "/tasks/GILIR-1")
  let opened = apply(task, OpenMobileInspector)
  assert_true(shell_render(opened).contains("workbench mobile-inspector-open"))

  // Collapsing the desktop inspector while the overlay is open must not blank
  // the workbench.
  let collapsed = apply(opened, ToggleRightPanel)
  assert_true(shell_render(collapsed).contains("workbench mobile-center-open"))

  // A task that becomes missing drops the overlay too.
  let gone = apply(
    opened,
    DetailFailed(opened.detail_seq, {
      code: "not_found",
      message: "gone",
      status: 404,
    }),
  )
  assert_true(shell_render(gone).contains("workbench mobile-center-open"))
}

///|
/// Stored widths reject non-finite numbers the way main's `Number.isFinite` does.
test "stored widths reject non-finite values" {
  assert_eq(parse_width("NaN", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("Infinity", 312, LEFT_MIN, LEFT_MAX), 312)
  assert_eq(parse_width("inf", 312, LEFT_MIN, LEFT_MAX), 312)
}

///|
/// The Inspector button still reveals the panel after it was collapsed on
/// desktop, and closing via the header toggle drops the mobile overlay so a
/// narrow viewport does not jump back into it.
test "the mobile inspector button reopens a collapsed panel" {
  let task = shell_at(initial(), "/tasks/GILIR-1")
  let collapsed = apply(task, ToggleRightPanel)
  assert_false(collapsed.right_open)
  let opened = apply(collapsed, OpenMobileInspector)
  assert_true(opened.right_open)
  assert_true(shell_render(opened).contains("workbench mobile-inspector-open"))

  // Closing with the header toggle clears the overlay too.
  let closed = apply(opened, ToggleRightPanel)
  assert_false(closed.right_open)
  assert_true(closed.mobile_inspector_for is None)
  assert_true(shell_render(closed).contains("workbench mobile-center-open"))
}
