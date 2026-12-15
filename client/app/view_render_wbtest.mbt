///|
/// The not-found pages and route-driven links, from main's `NotFoundPage` and
/// `TaskPage`/`QueuePage`/`Header`.
fn render(model : Model) -> String {
  main_view(model, no_emit()).render_to_string()
}

///|
/// Move the model to a route without touching the network.
fn at(model : Model, path : String) -> Model {
  update(model, UrlChanged(path), no_emit()).0
}

///|
/// Mark a task missing the way a `not_found` reply does.
fn missing(model : Model, key : String) -> Model {
  model.forget_task(key) |> at("/tasks/\{key}")
}

///|
test "an unknown task shows the not-found page with the id" {
  let html = render(missing(initial(), "GILIR-9"))
  assert_true(html.contains("Task not found"))
  assert_true(html.contains("GILIR-9 does not exist or was deleted."))
  assert_true(html.contains("Back to queue"))
  assert_true(html.contains("mobile-back-bar"))
  assert_true(html.contains("aria-label=\"Task not found\""))
}

///|
test "an unknown address shows the page not found view" {
  let html = render(at(initial(), "/nope"))
  assert_true(html.contains("Page not found"))
  assert_true(html.contains("That address is not part of the Gilir dashboard."))
  assert_true(html.contains("aria-label=\"Page not found\""))
}

///|
test "task rows and the queue CTA are real links" {
  let query = (initial()).filters
  let (model, _) = update(initial(), TasksLoaded(query, [queue_task(1, "todo.queued", "medium", 0L)]), no_emit())
  let html = render(model)
  assert_true(html.contains("href=\"/projects\""))
  assert_true(html.contains("href=\"/tasks/GILIR-1\""))
  assert_true(html.contains("href=\"/tasks/new\""))
}

///|
test "the projects footer link is active and links back to the queue" {
  let html = render(at(initial(), "/projects"))
  assert_true(html.contains("panel-foot-link active"))
  // An active footer points back at the queue.
  assert_true(html.contains("href=\"/\""))
}

///|
test "opening a task while Projects is shown renders the task view" {
  let (model, _) = update(initial(), UrlChanged("/projects"), no_emit())
  let projects_html = render(model)
  assert_true(projects_html.contains("aria-label=\"Projects and repositories\""))
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  let task_html = render(model)
  assert_false(task_html.contains("aria-label=\"Projects and repositories\""))
  assert_true(task_html.contains("Loading task…"))
  // On mobile the center pane becomes the destination once a task is open.
  assert_true(task_html.contains("mobile-center-open"))
}

///|
test "the header CTA follows the repository state" {
  let header_of = fn(model : Model) -> String {
    view_header(model, no_emit()).render_to_string()
  }
  let no_repos = header_of(initial())
  assert_true(no_repos.contains("href=\"/projects/repos/new\""))
  assert_true(no_repos.contains("Add repository"))
  let repo : @domain.Repo = {
    id: 1L,
    path: "/tmp/opencode/repo",
    project_ids: [],
  }
  let (model, _) = update(initial(), ReposLoaded([repo]), no_emit())
  let with_repo = header_of(model)
  assert_true(with_repo.contains("href=\"/tasks/new\""))
  assert_true(with_repo.contains("New task"))
}

///|
test "the new-task Write toggle cannot submit the form" {
  // main mounts the composer only once a repository exists (GILIR-29).
  let repo : @domain.Repo = {
    id: 1L,
    path: "/tmp/opencode/repo",
    project_ids: [],
  }
  let (model, _) = update(initial(), ReposLoaded([repo]), no_emit())
  let (model, _) = update(model, UrlChanged("/tasks/new"), no_emit())
  let html = render(model)
  // Create is the only submit button; the Write toggle is an inert button.
  assert_true(html.contains("type=\"submit\""))
  let write = match html.find("Write") {
    Some(index) => index
    None => fail("expected a Write toggle")
  }
  let before = html[:write]
  let last_button = match before.rev_find("<button") {
    Some(index) => index
    None => fail("expected a button before Write")
  }
  // The opening tag up to its ">" must carry type="button".
  let tag_end = match before[last_button:].find(">") {
    Some(index) => last_button + index
    None => fail("unterminated button tag")
  }
  let button_tag = before[last_button:tag_end]
  assert_true(button_tag.contains("type=\"button\""))
}

// ---------------------------------------------------------------------------
// Task detail actions (GILIR-26) rendered against main's markup. Server-side
// rendering spells a true Boolean property as a bare ` disabled`.

///|
fn button_tag(html : String, label : String) -> String {
  let needle = ">" + label + "</button>"
  match html.find(needle) {
    Some(index) => {
      let before = html[:index].to_owned()
      match before.rev_find("<button") {
        Some(start) => before[start:].to_owned()
        None => ""
      }
    }
    None => ""
  }
}

///|
fn detail_model(
  status : @domain.TaskStatus,
  comments~ : Array[@domain.Comment] = [],
  activity~ : Array[@domain.Activity] = [],
  sessions~ : Array[@domain.Session] = [],
  status_detail~ : String = "",
  comment~ : String = "",
) -> Model {
  let task = action_task(1, status)
  let model = loaded(
    opened(1),
    action_detail(task, comments~, activity~, sessions~, status_detail~),
  )
  if comment.length() > 0 {
    update(model, CommentChanged(comment), no_emit()).0
  } else {
    model
  }
}

///|
test "only the comment button submits the composer form" {
  let html = render(detail_model(@domain.InReview))
  assert_true(html.contains("class=\"composer-form\""))
  assert_true(button_tag(html, "Comment").contains("type=\"submit\""))
  assert_true(button_tag(html, "Request changes").contains("type=\"button\""))
  assert_true(button_tag(html, "Approve").contains("type=\"button\""))
  assert_false(button_tag(html, "Approve").contains("type=\"submit\""))
  let blockable = render(detail_model(@domain.Todo(@domain.Queued)))
  assert_true(button_tag(blockable, "Block").contains("type=\"button\""))
}

///|
test "composer buttons wait for text and render main's labels" {
  let empty = render(detail_model(@domain.InReview))
  assert_true(button_tag(empty, "Comment").contains(" disabled"))
  assert_true(button_tag(empty, "Request changes").contains(" disabled"))
  assert_true(
    button_tag(render(detail_model(@domain.Todo(@domain.Queued))), "Block").contains(
      " disabled",
    ),
  )
  // Approve never needs a message.
  assert_false(button_tag(empty, "Approve").contains(" disabled"))
  assert_true(empty.contains("Add a comment to request changes"))
  let typed = render(detail_model(@domain.InReview, comment="looks good"))
  assert_false(button_tag(typed, "Comment").contains(" disabled"))
  assert_false(button_tag(typed, "Request changes").contains(" disabled"))
  let typed_block = render(
    detail_model(@domain.Todo(@domain.Queued), comment="because"),
  )
  assert_false(button_tag(typed_block, "Block").contains(" disabled"))
  assert_true(typed.contains("Markdown supported · ⌘↵ to comment"))
  let blockable = render(detail_model(@domain.Todo(@domain.Queued)))
  assert_true(blockable.contains("Explain why it is blocked"))
}

///|
test "a timeout on input cannot be unblocked from the composer" {
  let html = render(
    detail_model(@domain.Blocked(@domain.Timeout(@domain.Input))),
  )
  assert_true(button_tag(html, "Unblock &amp; re-queue").contains(" disabled"))
  let manual = render(detail_model(@domain.Blocked(@domain.Manual)))
  assert_false(
    button_tag(manual, "Unblock &amp; re-queue").contains(" disabled"),
  )
}

///|
test "the timed-out idle and failed states offer their moves" {
  let idle = render(
    detail_model(@domain.Blocked(@domain.Timeout(@domain.Idle))),
  )
  assert_true(idle.contains("Move to in-review"))
  let failed = render(detail_model(@domain.Failed))
  assert_true(button_tag(failed, "Retry").contains("type=\"button\""))
  assert_false(failed.contains("Move to in-review"))
}

///|
test "the composer carries its sr-only label, aria and inline error" {
  let html = render(detail_model(@domain.InReview))
  assert_true(html.contains("for=\"task-comment-input\""))
  assert_true(html.contains(">Review comment</label>"))
  assert_true(html.contains("id=\"task-comment-input\""))
  assert_true(html.contains("data-comment-input"))
  assert_true(html.contains("aria-label=\"Review and comment\""))
  assert_true(html.contains("aria-label=\"Task stream\""))
  assert_true(html.contains("aria-label=\"Task body\""))
  assert_true(html.contains("id=\"stream-activity-heading\""))
  let (model, _) = update(
    detail_model(@domain.InReview),
    CommentRequested,
    no_emit(),
  )
  let html = render(model)
  assert_true(html.contains(">Enter a comment.</p>"))
  assert_true(html.contains("id=\"task-comment-error\""))
  assert_true(html.contains("role=\"alert\""))
}

///|
test "the blocked banner shows the block reason" {
  let html = render(
    detail_model(
      @domain.Blocked(@domain.Manual),
      status_detail="waiting on the ledger migration",
    ),
  )
  assert_true(html.contains(">Blocked</span>"))
  assert_true(html.contains("composer-status-detail"))
  assert_true(html.contains("waiting on the ledger migration"))
  assert_true(
    html.contains("This task is not dispatched until it is unblocked."),
  )
}

///|
test "only an http session offers the OpenCode link" {
  let session : @domain.Session = {
    id: "s1",
    url: "http://127.0.0.1:4096/session/s1",
    state: "running",
    attempt_id: "a1",
    worktree: None,
    created_at: 0L,
  }
  let waiting = render(
    detail_model(@domain.Waiting(@domain.Idle), sessions=[session]),
  )
  assert_true(waiting.contains("Open in OpenCode ↗"))
  assert_true(waiting.contains("href=\"http://127.0.0.1:4096/session/s1\""))
  let hostile : @domain.Session = { ..session, url: "javascript:alert(1)", }
  let hostile_render = render(
    detail_model(@domain.Waiting(@domain.Idle), sessions=[hostile]),
  )
  assert_false(hostile_render.contains("Open in OpenCode ↗"))
}

///|
test "delete shows main's confirmation and close icon" {
  let html = render(detail_model(@domain.Todo(@domain.Queued)))
  assert_true(html.contains("aria-label=\"Delete task GILIR-1\""))
  assert_false(html.contains("Delete task GILIR-1?"))
  // The close button draws main's X path instead of a glyph.
  assert_true(html.contains("<svg"))
  assert_true(html.contains("M4 4L12 12M12 4L4 12"))
  assert_true(html.contains("aria-label=\"Close task\""))
  let (confirming, _) = update(
    detail_model(@domain.Todo(@domain.Queued)),
    DeleteStarted,
    no_emit(),
  )
  let html = render(confirming)
  assert_true(html.contains("task-delete-confirm"))
  assert_true(html.contains(">Delete task GILIR-1?</span>"))
  assert_true(html.contains("aria-label=\"Confirm deletion of task GILIR-1\""))
  assert_true(html.contains(">Confirm delete</button>"))
}

///|
test "the title becomes a click-to-edit control" {
  let html = render(detail_model(@domain.Todo(@domain.Queued)))
  assert_true(html.contains("inline-title-trigger"))
  assert_true(html.contains("title=\"Click to edit title\""))
  assert_true(html.contains(">Work</button>"))
  let (editing, _) = update(
    detail_model(@domain.Todo(@domain.Queued)),
    TitleEditStarted,
    no_emit(),
  )
  let html = render(editing)
  assert_true(html.contains("inline-title-textbox"))
  assert_true(html.contains("contenteditable=\"plaintext-only\""))
  assert_true(html.contains("role=\"textbox\""))
  assert_true(html.contains("aria-label=\"Task title\""))
  assert_true(html.contains("aria-multiline=\"false\""))
  assert_true(html.contains("data-placeholder=\"Untitled task\""))
}

///|
test "only the dashboard actor's own comments can be edited" {
  let comments = [
    action_comment(1, "mine"),
    action_comment(2, "theirs", actor="agent:x"),
  ]
  let detail = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments~,
    activity=[
      action_activity(
        3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"mine\"}}",
      ),
      action_activity(
        4,
        "task.commented",
        "{\"comment\":{\"id\":2,\"message\":\"theirs\"}}",
        actor="agent:x",
      ),
    ],
  )
  let model = loaded(opened(1), detail)
  let html = render(model)
  assert_true(html.contains("aria-label=\"Edit comment\""))
  assert_true(html.contains("aria-label=\"Remove comment\""))
  assert_true(html.contains("<p>mine</p>"))
  assert_true(html.contains("<p>theirs</p>"))
  // Exactly one row offers the controls.
  let needle = "aria-label=\"Edit comment\""
  let first = html.find(needle).unwrap()
  let tail = html[first + needle.length():].to_owned()
  assert_false(tail.contains(needle))
  // The edited marker comes from the live comment row.
  let edited : @domain.Comment = { ..comments[0], edited_at: Some(9L), }
  let detail = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments=[edited],
    activity=[
      action_activity(
        3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"mine\"}}",
      ),
    ],
  )
  assert_true(render(loaded(opened(1), detail)).contains("· edited"))
  // A removed comment disappears.
  let gone = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments=[],
    activity=[
      action_activity(
        3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"mine\"}}",
      ),
    ],
  )
  assert_false(render(loaded(opened(1), gone)).contains("<p>mine</p>"))
}

///|
test "an open comment editor renders its draft and controls" {
  let model = loaded(
    opened(1),
    action_detail(
      action_task(1, @domain.Todo(@domain.Queued)),
      comments=[action_comment(1, "original")],
      activity=[
        action_activity(
          3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"original\"}}",
        ),
      ],
    ),
  )
  let (editing, _) = update(
    model,
    CommentEditStarted(1L, "original"),
    no_emit(),
  )
  let html = render(editing)
  assert_true(html.contains("activity-comment-edit"))
  assert_true(html.contains("for=\"comment-edit-1\""))
  assert_true(html.contains("Markdown supported · ⌘↵ to save"))
  assert_false(html.contains("<p>original</p>"))
  let (removing, _) = update(model, CommentRemoveStarted(1L), no_emit())
  let html = render(removing)
  assert_true(html.contains("role=\"group\""))
  assert_true(html.contains("aria-label=\"Confirm comment removal\""))
  assert_true(html.contains(">Remove this comment?</span>"))
  assert_true(html.contains(">Confirm remove</button>"))
}

// ---------------------------------------------------------------------------
// Activity feed parity with main's `ActivityFeed` (U15/U18/D21/D26).

///|
/// The rendered feed for one task carrying `activity`.
fn feed(
  activity : Array[@domain.Activity],
  sessions~ : Array[@domain.Session] = [],
) -> String {
  render(
    loaded(
      opened(1),
      action_detail(
        action_task(1, @domain.Todo(@domain.Queued)),
        activity~,
        sessions~,
      ),
    ),
  )
}

///|
/// The part of the rendered page that holds the activity list, so a summary is
/// only searched for where the feed is.
fn feed_html(activity : Array[@domain.Activity]) -> String {
  let html = feed(activity)
  match html.find("stream-activity-heading") {
    Some(index) => html[index:].to_owned()
    None => ""
  }
}

///|
test "the activity feed is an ordered list with an empty state" {
  let empty = feed([])
  assert_true(empty.contains("No activity recorded yet."))
  assert_false(empty.contains("class=\"activity-list\""))
  let one = feed([action_activity(1, "task.claimed", "{\"attempt_id\":\"a1\"}")])
  assert_true(one.contains("<ol class=\"activity-list\""))
  assert_false(one.contains("<ul class=\"activity-list\""))
}

///|
test "created and updated tasks carry main's summaries" {
  let created = feed_html([
    action_activity(
      1, "task.created", "{\"status\":\"todo.queued\",\"priority\":\"high\"}",
    ),
  ])
  assert_true(created.contains("Todo, High priority"))
  let updated = feed_html([
    action_activity(
      2, "task.updated", "{\"old\":{\"title\":\"a\",\"priority\":\"low\"},\"new\":{\"priority\":\"high\",\"repo_id\":3}}",
    ),
  ])
  assert_true(updated.contains("Changed priority, repo id"))
}

///|
test "dependency events show their blocker" {
  // The server records `dependency.added`/`dependency.removed`. main's title
  // map only knows the older `task.dependency_*` spelling, so these humanize
  // to "Dependency added"/"Dependency removed" on main too.
  let added = feed_html([
    action_activity(3, "dependency.added", "{\"depends_on\":\"GILIR-2\"}"),
  ])
  assert_true(added.contains(">GILIR-2<"))
  assert_true(added.contains(">Dependency added</span>"))
  let removed = feed_html([
    action_activity(4, "dependency.removed", "{\"depends_on_id\":\"GILIR-5\"}"),
  ])
  assert_true(removed.contains(">GILIR-5<"))
  assert_true(removed.contains(">Dependency removed</span>"))
  // The older spelling keeps its dedicated titles.
  let legacy = feed_html([
    action_activity(5, "task.dependency_added", "{\"blocker_id\":\"GILIR-7\"}"),
  ])
  assert_true(legacy.contains(">Added blocker</span>"))
  assert_true(legacy.contains(">GILIR-7<"))
}

///|
test "an in-progress to in-progress move is hidden" {
  let bookkeeping = feed_html([
    action_activity(
      1, "task.status_changed", "{\"old\":\"in-progress.starting\",\"new\":\"in-progress.running\",\"reason\":\"reserve\"}",
    ),
  ])
  assert_false(bookkeeping.contains("activity-event-label"))
  assert_true(bookkeeping.contains("No activity recorded yet."))
  let real = feed_html([
    action_activity(
      2, "task.status_changed", "{\"old\":\"todo.queued\",\"new\":\"in-progress.running\"}",
    ),
  ])
  assert_true(real.contains("Todo"))
  assert_true(real.contains("In progress"))
  assert_true(real.contains("→"))
}

///|
test "event rows show the actor and the time" {
  let html = feed_html([
    action_activity(
      1,
      "task.claimed",
      "{\"attempt_id\":\"a1\"}",
      actor="agent:x",
    ),
  ])
  assert_true(html.contains("title=\"agent:x\""))
  assert_true(html.contains(">agent · x</span> · <time"))
  let blank = feed_html([
    action_activity(2, "task.claimed", "{\"attempt_id\":\"a2\"}", actor="  "),
  ])
  assert_true(blank.contains(">system</span> · <time"))
}

///|
test "long agent session actors are shortened with full id in title" {
  let full = "agent:ses_gilir_ca6e21646e3f832f9b766efab5eb6086"
  let event_html = feed_html([
    action_activity(1, "task.claimed", "{\"attempt_id\":\"a1\"}", actor=full),
  ])
  assert_true(event_html.contains("title=\"" + full + "\""))
  assert_true(event_html.contains(">agent · ca6e21</span>"))
  assert_false(event_html.contains(">" + full + "<"))
  let detail = action_detail(
    action_task(1, @domain.TaskStatus::InProgress(@domain.Running)),
    comments=[action_comment(1, "hi", actor=full)],
    activity=[
      action_activity(
        2,
        "task.commented",
        "{\"comment\":{\"id\":1,\"message\":\"hi\"}}",
        actor=full,
      ),
    ],
  )
  let comment_html = render(loaded(opened(1), detail))
  assert_true(comment_html.contains("title=\"" + full + "\""))
  assert_true(comment_html.contains(">agent · ca6e21</span>"))
}

///|
test "status detail renders as a separate markdown block below the header" {
  let html = feed_html([
    action_activity(
      1,
      "task.status_changed",
      "{\"old\":\"in-progress.running\",\"new\":\"blocked.manual\",\"reason\":\"blocked\",\"detail\":\"**Done** (`abc123`)\"}",
      actor="agent:ses_gilir_ca6e21646e3f832f9b766efab5eb6086",
    ),
  ])
  assert_true(html.contains("class=\"activity-event-head\""))
  assert_true(html.contains("class=\"activity-status-detail\""))
  assert_true(html.contains("<strong>Done</strong>"))
  assert_true(html.contains("<code>abc123</code>"))
}

///|
test "long ids and outcomes are shortened and lowercased" {
  let long = "ses_0123456789abcdefghij"
  let linked = feed_html([
    action_activity(
      1,
      "session.linked",
      "{\"session_id\":\"" +
      long +
      "\",\"url\":\"http://127.0.0.1:4096/session/x\"}",
    ),
  ])
  // 22 characters fit; this one is longer and is cut to 18 plus an ellipsis.
  assert_true(linked.contains("ses_0123456789abcd…"))
  assert_false(linked.contains(">" + long + " ↗"))
  // A capitalised outcome still picks the success tone.
  let success = feed_html([
    action_activity(2, "session.outcome", "{\"outcome\":\"Succeeded\"}"),
  ])
  assert_true(success.contains("tone-accent"))
  let failure = feed_html([
    action_activity(3, "session.outcome", "{\"outcome\":\"FAILED\"}"),
  ])
  assert_true(failure.contains("tone-danger"))
}

///|
test "unknown event kinds are humanized and underscore-normalized" {
  let html = feed_html([
    action_activity(1, "task.deleted", "{\"task_id\":\"GILIR-1\"}"),
  ])
  assert_true(html.contains(">Task deleted</span>"))
  let snapshot = feed_html([
    action_activity(2, "task.dependency_added", "{\"depends_on\":\"GILIR-2\"}"),
  ])
  assert_true(snapshot.contains(">Added blocker</span>"))
  // An unknown type still falls back to a humanized label.
  let queue = feed_html([
    action_activity(3, "queue.updated", "{\"paused\":true}"),
  ])
  assert_true(queue.contains(">Queue updated</span>"))
}

///|
test "a bare-string payload renders as its own paragraph" {
  let html = feed_html([
    action_activity(1, "task.updated", "\"raw payload text\""),
  ])
  assert_true(html.contains("activity-plain"))
  assert_true(html.contains("raw payload text"))
}

// ---------------------------------------------------------------------------
// Task inspector (main's `TaskInspectorPanel`, D5/U21).

///|
fn inspector_detail_model(
  status : @domain.TaskStatus,
  sessions~ : Array[@domain.Session] = [],
  blockers~ : Array[@domain.TaskId] = [],
  blocker_tasks~ : Array[@domain.Task] = [],
) -> Model {
  let task = action_task(1, status)
  let detail : @domain.TaskDetail = {
    ..action_detail(task, sessions~),
    blockers,
  }
  let model = loaded(opened(1), detail)
  {
    ..model,
    blocker_tasks,
    blocker_loaded_for: Some(1L),
    blocker_loading: false,
  }
}

///|
/// Only the inspector rail, so a summary is not mistaken for a property label.
fn inspector_html(model : Model) -> String {
  let html = render(model)
  match html.find("aria-label=\"Task inspector\"") {
    Some(index) => html[index:].to_owned()
    None => ""
  }
}

///|
test "the inspector renders properties, sessions and blockers" {
  let html = inspector_html(
    inspector_detail_model(@domain.Todo(@domain.Queued)),
  )
  assert_true(html.contains("aria-label=\"Task inspector\""))
  assert_true(html.contains(">Properties</h3>"))
  assert_true(html.contains(">Status</label>"))
  assert_true(html.contains(">Priority</label>"))
  assert_true(html.contains(">Repository</label>"))
  assert_true(html.contains(">OpenCode sessions</h3>"))
  assert_true(html.contains(">Blockers</h3>"))
  assert_true(html.contains("← Back to task"))
  assert_true(html.contains("No blockers."))
  assert_true(html.contains("No sessions recorded yet."))
  // The status select carries main's eight parent choices, with the current
  // one selected and disabled.
  assert_true(
    html.contains("<option value=\"todo\" disabled selected>Todo</option>"),
  )
  assert_true(html.contains("<option value=\"in-review\">In review</option>"))
}

///|
test "session rows show their state, worktree and link" {
  let session : @domain.Session = {
    id: "ses_1",
    url: "http://127.0.0.1:4096/session/ses_1",
    state: "running",
    attempt_id: "a1",
    worktree: Some("/tmp/wt/one"),
    created_at: 10L,
  }
  let html = inspector_html(
    inspector_detail_model(@domain.Waiting(@domain.Idle), sessions=[session]),
  )
  assert_true(html.contains("ses_1"))
  assert_true(html.contains("/tmp/wt/one"))
  assert_true(html.contains("semantic-status-in-progress"))
  assert_true(html.contains(">Running<"))
  assert_true(html.contains("Open session ↗"))
  assert_true(html.contains("href=\"http://127.0.0.1:4096/session/ses_1\""))
  // A hostile URL is not linked.
  let hostile : @domain.Session = { ..session, url: "javascript:alert(1)", }
  let hostile_html = inspector_html(
    inspector_detail_model(@domain.Waiting(@domain.Idle), sessions=[hostile]),
  )
  assert_false(hostile_html.contains("Open session ↗"))
}

///|
test "blockers list their titles and the add picker offers other tasks" {
  let task2 = { ..action_task(2, @domain.Todo(@domain.Queued)), title: "Beta", }
  let task3 = {
    ..action_task(3, @domain.Todo(@domain.Queued)),
    title: "Alpha",
  }
  let html = inspector_html(
    inspector_detail_model(
      @domain.Blocked(@domain.Manual),
      blockers=[@domain.TaskId::new(2L).unwrap()],
      blocker_tasks=[task2, task3],
    ),
  )
  assert_true(html.contains("aria-label=\"Remove blocker Beta\""))
  assert_true(html.contains(">Beta</span>"))
  // The picker offers the non-blocker task, under "Add blocker…".
  assert_true(html.contains("Add blocker…"))
  assert_true(html.contains("GILIR-3 · Alpha"))
  assert_false(html.contains("GILIR-2 · Beta"))
  assert_true(html.contains(">Add</button>"))
}

///|
test "the inspector only appears on a task page" {
  let queue = render(initial())
  assert_false(queue.contains("aria-label=\"Task inspector\""))
  let projects = render(at(initial(), "/projects"))
  assert_false(projects.contains("aria-label=\"Task inspector\""))
}

///|
test "changing a property sends one task.update field" {
  let model = inspector_detail_model(@domain.Todo(@domain.Queued))
  let (next, _) = update(model, PropertyChanged("priority", "high"), no_emit())
  assert_true(next.prop_busy)
  let (failed, _) = update(next, PropertyFailed(@domain.TaskId::new(1L).unwrap(), "nope"), no_emit())
  assert_false(failed.prop_busy)
  assert_eq(failed.prop_error, "nope")
  let (saved, _) = update(model, PropertySaved(@domain.TaskId::new(1L).unwrap(), None, Some(@domain.High), None), no_emit())
  match saved.detail {
    Some(detail) => assert_eq(detail.task.priority, @domain.High)
    None => fail("expected a detail")
  }
}

///|
test "adding and removing a blocker patches the list" {
  let task2 = { ..action_task(2, @domain.Todo(@domain.Queued)), title: "Beta", }
  let task3 = {
    ..action_task(3, @domain.Todo(@domain.Queued)),
    title: "Gamma",
  }
  let model = inspector_detail_model(
    @domain.Blocked(@domain.Manual),
    blockers=[@domain.TaskId::new(2L).unwrap()],
    blocker_tasks=[task2, task3],
  )
  // GILIR-3 is an available candidate; GILIR-2 is already a blocker.
  let (chosen, _) = update(model, BlockerChoiceChanged("GILIR-3"), no_emit())
  assert_eq(chosen.blocker_choice, "GILIR-3")
  let (adding, _) = update(chosen, BlockerAddRequested, no_emit())
  assert_eq(adding.blocker_busy, "add")
  let (failed, _) = update(adding, BlockerWriteFailed(@domain.TaskId::new(1L).unwrap(), "nope"), no_emit())
  assert_eq(failed.blocker_busy, "")
  assert_eq(failed.blocker_error, "nope")
  // A remove drops the id from the list as soon as the server confirms.
  let (removed, _) = update(model, BlockerWritten(@domain.TaskId::new(1L).unwrap(), Some(@domain.TaskId::new(2L).unwrap())), no_emit())
  match removed.detail {
    Some(detail) => assert_eq(detail.blockers.length(), 0)
    None => fail("expected a detail")
  }
  // A stale selection that the picker no longer offers is refused.
  let (stale, _) = update(
    { ..model, blocker_choice: "GILIR-2", },
    BlockerAddRequested,
    no_emit(),
  )
  assert_eq(stale.blocker_busy, "")
  assert_eq(stale.blocker_error, "Choose a task to add as a blocker.")
}

///|
test "an empty blocker choice is refused locally" {
  let model = inspector_detail_model(@domain.Blocked(@domain.Manual))
  let (next, _) = update(model, BlockerAddRequested, no_emit())
  assert_eq(next.blocker_error, "Choose a task to add as a blocker.")
  assert_eq(next.blocker_busy, "")
}

///|
test "the status select offers main's allowed moves" {
  // From todo.queued a person can queue (no-op), move to backlog, review or
  // done, but not jump to in-progress/waiting/blocked/failed.
  let todo = inspector_html(
    inspector_detail_model(@domain.Todo(@domain.Queued)),
  )
  assert_true(todo.contains("<option value=\"backlog\">Backlog</option>"))
  assert_true(todo.contains("<option value=\"in-review\">In review</option>"))
  assert_true(todo.contains("<option value=\"done\">Done</option>"))
  assert_false(todo.contains("<option value=\"in-progress\""))
  assert_false(todo.contains("<option value=\"failed\""))
  // in-progress.running reviews and finishes. main always lists todo, backlog,
  // in-review and done, so todo is present but disabled.
  let running = inspector_html(
    inspector_detail_model(@domain.InProgress(@domain.Running)),
  )
  assert_true(
    running.contains("<option value=\"in-review\">In review</option>"),
  )
  assert_true(running.contains("<option value=\"done\">Done</option>"))
  assert_true(running.contains("<option value=\"todo\" disabled>Todo</option>"))
  // blocked.timeout_idle can be reviewed and done.
  let timed_out = inspector_html(
    inspector_detail_model(@domain.Blocked(@domain.Timeout(@domain.Idle))),
  )
  assert_true(
    timed_out.contains("<option value=\"in-review\">In review</option>"),
  )
  // A failed task can be re-queued.
  let failed = inspector_html(inspector_detail_model(@domain.Failed))
  assert_true(failed.contains("<option value=\"todo\">Todo</option>"))
  // in-review cannot re-queue without a message, so todo is listed but disabled.
  let review = inspector_html(inspector_detail_model(@domain.InReview))
  assert_true(review.contains("<option value=\"todo\" disabled>Todo</option>"))
}

///|
test "the phone layer switches between the task and its inspector" {
  let model = inspector_detail_model(@domain.Todo(@domain.Queued))
  let task = render(model)
  assert_true(task.contains(">Inspector</button>"))
  assert_true(task.contains("mobile-center-open"))
  let (opened, _) = update(model, OpenMobileInspector, no_emit())
  let inspector = render(opened)
  assert_true(inspector.contains("mobile-inspector-open"))
  assert_false(inspector.contains("mobile-center-open"))
  // The inspector's back bar returns to the task without leaving the route.
  let (closed, _) = update(opened, CloseMobileInspector, no_emit())
  assert_true(render(closed).contains("mobile-center-open"))
  match closed.route {
    TaskPage(key) => assert_eq(key, "GILIR-1")
    _ => fail("expected the task route to survive")
  }
}

///|
test "a blocker picker reply for another project is ignored" {
  let task2 = { ..action_task(2, @domain.Todo(@domain.Queued)), title: "Beta", }
  // The open task is in project 1.
  let model = inspector_detail_model(@domain.Blocked(@domain.Manual))
  let (stale, _) = update(model, BlockerTasksLoaded(9L, [task2]), no_emit())
  assert_eq(stale.blocker_tasks.length(), 0)
  let (fresh, _) = update(model, BlockerTasksLoaded(1L, [task2]), no_emit())
  assert_eq(fresh.blocker_tasks.length(), 1)
  assert_eq(fresh.blocker_loaded_for, Some(1L))
}

///|
test "a blocker choice the picker no longer offers is cleared" {
  let task2 = { ..action_task(2, @domain.Todo(@domain.Queued)), title: "Beta", }
  let model = inspector_detail_model(@domain.Blocked(@domain.Manual), blocker_tasks=[
    task2,
  ])
  let (chosen, _) = update(model, BlockerChoiceChanged("GILIR-2"), no_emit())
  assert_eq(chosen.blocker_choice, "GILIR-2")
  // The next detail refresh still offers GILIR-2 as a candidate, so it stays.
  let (kept, _) = update(
    chosen,
    DetailLoaded(
      chosen.detail_seq,
      action_detail(action_task(1, @domain.Blocked(@domain.Manual))),
    ),
    no_emit(),
  )
  assert_eq(kept.blocker_choice, "GILIR-2")
  // Once it becomes a blocker itself, the picker drops it and the choice clears.
  let with_blocker : @domain.TaskDetail = {
    ..action_detail(action_task(1, @domain.Blocked(@domain.Manual))),
    blockers: [@domain.TaskId::new(2L).unwrap()],
  }
  let (cleared, _) = update(
    chosen,
    DetailLoaded(chosen.detail_seq, with_blocker),
    no_emit(),
  )
  assert_eq(cleared.blocker_choice, "")
}

///|
test "an inspector reply for a task the pane has left is dropped" {
  let model = inspector_detail_model(@domain.Blocked(@domain.Manual))
  let other = @domain.TaskId::new(9L).unwrap()
  // A succeeded patch for another task must not move this task's selects.
  let (moved, _) = update(
    model,
    PropertySaved(other, None, Some(@domain.Urgent), None),
    no_emit(),
  )
  match moved.detail {
    Some(detail) => assert_eq(detail.task.priority, @domain.Medium)
    None => fail("expected a detail")
  }
  // Nor may it clear the in-flight flag mid-write.
  let busy = { ..model, prop_busy: true, }
  let (still, _) = update(
    busy,
    PropertySaved(other, None, Some(@domain.Urgent), None),
    no_emit(),
  )
  assert_true(still.prop_busy)
  // A blocker reply for another task leaves this task's blockers and busy state.
  let with_blocker = inspector_detail_model(
    @domain.Blocked(@domain.Manual),
    blockers=[@domain.TaskId::new(2L).unwrap()],
  )
  let writing = { ..with_blocker, blocker_busy: "2" }
  let (untouched, _) = update(
    writing,
    BlockerWritten(other, Some(@domain.TaskId::new(2L).unwrap())),
    no_emit(),
  )
  assert_eq(untouched.blocker_busy, "2")
  match untouched.detail {
    Some(detail) => assert_eq(detail.blockers.length(), 1)
    None => fail("expected a detail")
  }
}

///|
test "the event count includes hidden bookkeeping rows" {
  // main counts the folded activity before hiding in-progress moves, so two
  // events stay "2 events" even though one row is filtered out.
  let html = feed_html([
    action_activity(1, "task.claimed", "{\"attempt_id\":\"a1\"}"),
    action_activity(
      2, "task.status_changed", "{\"old\":\"in-progress.starting\",\"new\":\"in-progress.running\"}",
    ),
  ])
  assert_true(html.contains("2 events"))
  // The filtered row is not rendered, but the count still says two.
  let rows = html.split("activity-event-label").count() - 1
  assert_eq(rows, 1)
}

///|
test "an unknown status leaf falls back to its parent label" {
  let html = feed_html([
    action_activity(
      1, "task.status_changed", "{\"old\":\"in-progress.exploding\",\"new\":\"done\"}",
    ),
  ])
  assert_true(html.contains("In progress"))
  assert_false(html.contains("exploding"))
}

///|
test "a blocker with a blank title reads as an unknown task" {
  // The blocker's row is not in the picker list, so its title is unknown.
  let html = inspector_html(
    inspector_detail_model(
      @domain.Blocked(@domain.Manual),
      blockers=[@domain.TaskId::new(7L).unwrap()],
      blocker_tasks=[],
    ),
  )
  assert_true(html.contains(">Unknown task</span>"))
  assert_true(html.contains("aria-label=\"Remove blocker GILIR-7\""))
}

///|
test "the blocker picker shows its load error and retries" {
  let model = inspector_detail_model(@domain.Blocked(@domain.Manual))
  let (failed, _) = update(model, BlockerTasksFailed(1L, "boom"), no_emit())
  assert_eq(failed.blocker_load_error, "boom")
  let html = inspector_html(failed)
  assert_true(html.contains("role=\"alert\""))
  assert_true(html.contains("boom"))
  assert_false(html.contains("No other tasks in this project."))
  // A refresh asks for a reload, which clears the error on the next attempt.
  let (retrying, _) = update(failed, BlockerTasksLoaded(1L, []), no_emit())
  assert_eq(retrying.blocker_load_error, "")
}
