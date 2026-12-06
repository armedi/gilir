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
  let task : @domain.Task = {
    id: @domain.TaskId::new(1).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "First",
    body: "",
    status: @domain.Todo(@domain.Queued),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let (model, _) = update(initial(), TasksLoaded([task]), no_emit())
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
  assert_true(projects_html.contains("Manage projects and their linked repositories"))
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  let task_html = render(model)
  assert_false(task_html.contains("Manage projects and their linked repositories"))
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
  let (model, _) = update(initial(), UrlChanged("/tasks/new"), no_emit())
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
    action_detail(
      task,
      comments~,
      activity~,
      sessions~,
      status_detail~,
    ),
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
  assert_true(button_tag(render(detail_model(@domain.Todo(@domain.Queued))), "Block").contains(" disabled"))
  // Approve never needs a message.
  assert_false(button_tag(empty, "Approve").contains(" disabled"))
  assert_true(empty.contains("Add a comment to request changes"))
  let typed = render(detail_model(@domain.InReview, comment="looks good"))
  assert_false(button_tag(typed, "Comment").contains(" disabled"))
  assert_false(button_tag(typed, "Request changes").contains(" disabled"))
  let typed_block = render(detail_model(@domain.Todo(@domain.Queued), comment="because"))
  assert_false(button_tag(typed_block, "Block").contains(" disabled"))
  assert_true(typed.contains("Markdown supported · ⌘↵ to comment"))
  let blockable = render(detail_model(@domain.Todo(@domain.Queued)))
  assert_true(blockable.contains("Explain why it is blocked"))
}

///|
test "a timeout on input cannot be unblocked from the composer" {
  let html = render(detail_model(@domain.Blocked(@domain.Timeout(@domain.Input))))
  assert_true(button_tag(html, "Unblock &amp; re-queue").contains(" disabled"))
  let manual = render(detail_model(@domain.Blocked(@domain.Manual)))
  assert_false(button_tag(manual, "Unblock &amp; re-queue").contains(" disabled"))
}

///|
test "the timed-out idle and failed states offer their moves" {
  let idle = render(detail_model(@domain.Blocked(@domain.Timeout(@domain.Idle))))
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
  let (model, _) = update(detail_model(@domain.InReview), CommentRequested, no_emit())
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
  assert_true(html.contains("This task is not dispatched until it is unblocked."))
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
  let hostile : @domain.Session = { ..session, url: "javascript:alert(1)" }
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
  let (confirming, _) = update(detail_model(@domain.Todo(@domain.Queued)), DeleteStarted, no_emit())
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
  let (editing, _) = update(detail_model(@domain.Todo(@domain.Queued)), TitleEditStarted, no_emit())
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
  let comments = [action_comment(1, "mine"), action_comment(2, "theirs", actor="agent:x")]
  let detail = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments=comments,
    activity=[
      action_activity(3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"mine\"}}"),
      action_activity(4, "task.commented", "{\"comment\":{\"id\":2,\"message\":\"theirs\"}}", actor="agent:x"),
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
  let edited : @domain.Comment = { ..comments[0], edited_at: Some(9L) }
  let detail = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments=[edited],
    activity=[action_activity(3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"mine\"}}")],
  )
  assert_true(render(loaded(opened(1), detail)).contains("· edited"))
  // A removed comment disappears.
  let gone = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments=[],
    activity=[action_activity(3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"mine\"}}")],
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
      activity=[action_activity(3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"original\"}}")],
    ),
  )
  let (editing, _) = update(model, CommentEditStarted(1L, "original"), no_emit())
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
fn feed(activity : Array[@domain.Activity], sessions~ : Array[@domain.Session] = []) -> String {
  render(
    loaded(
      opened(1),
      action_detail(action_task(1, @domain.Todo(@domain.Queued)), activity~, sessions~),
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
      1,
      "task.created",
      "{\"status\":\"todo.queued\",\"priority\":\"high\"}",
    ),
  ])
  assert_true(created.contains("Todo, High priority"))
  let updated = feed_html([
    action_activity(
      2,
      "task.updated",
      "{\"old\":{\"title\":\"a\",\"priority\":\"low\"},\"new\":{\"priority\":\"high\",\"repo_id\":3}}",
    ),
  ])
  assert_true(updated.contains("Changed priority, repo id"))
}

///|
test "dependency events show their blocker" {
  // The server records `dependency.added`/`dependency.removed`. main's title
  // map only knows the older `task.dependency_*` spelling, so these humanize
  // to "Dependency added"/"Dependency removed" on main too.
  let added = feed_html([action_activity(3, "dependency.added", "{\"depends_on\":\"GILIR-2\"}")])
  assert_true(added.contains(">GILIR-2<"))
  assert_true(added.contains(">Dependency added</span>"))
  let removed = feed_html([action_activity(4, "dependency.removed", "{\"depends_on_id\":\"GILIR-5\"}")])
  assert_true(removed.contains(">GILIR-5<"))
  assert_true(removed.contains(">Dependency removed</span>"))
  // The older spelling keeps its dedicated titles.
  let legacy = feed_html([action_activity(5, "task.dependency_added", "{\"blocker_id\":\"GILIR-7\"}")])
  assert_true(legacy.contains(">Added blocker</span>"))
  assert_true(legacy.contains(">GILIR-7<"))
}

///|
test "an in-progress to in-progress move is hidden" {
  let bookkeeping = feed([
    action_activity(
      1,
      "task.status_changed",
      "{\"old\":\"in-progress.starting\",\"new\":\"in-progress.running\",\"reason\":\"reserve\"}",
    ),
  ])
  assert_false(bookkeeping.contains("Status"))
  assert_true(bookkeeping.contains("No activity recorded yet."))
  let real = feed([
    action_activity(2, "task.status_changed", "{\"old\":\"todo.queued\",\"new\":\"in-progress.running\"}"),
  ])
  assert_true(real.contains("Todo"))
  assert_true(real.contains("In progress"))
  assert_true(real.contains("→"))
}

///|
test "event rows show the actor and the time" {
  let html = feed_html([action_activity(1, "task.claimed", "{\"attempt_id\":\"a1\"}", actor="agent:x")])
  assert_true(html.contains(">agent:x · <time"))
  let blank = feed_html([action_activity(2, "task.claimed", "{\"attempt_id\":\"a2\"}", actor="  ")])
  assert_true(blank.contains(">system · <time"))
}

///|
test "long ids and outcomes are shortened and lowercased" {
  let long = "ses_0123456789abcdefghij"
  let linked = feed_html([
    action_activity(
      1,
      "session.linked",
      "{\"session_id\":\"" + long + "\",\"url\":\"http://127.0.0.1:4096/session/x\"}",
    ),
  ])
  // 22 characters fit; this one is longer and is cut to 18 plus an ellipsis.
  assert_true(linked.contains("ses_0123456789abcd…"))
  assert_false(linked.contains(">" + long + " ↗"))
  // A capitalised outcome still picks the success tone.
  let success = feed_html([action_activity(2, "session.outcome", "{\"outcome\":\"Succeeded\"}")])
  assert_true(success.contains("tone-accent"))
  let failure = feed_html([action_activity(3, "session.outcome", "{\"outcome\":\"FAILED\"}")])
  assert_true(failure.contains("tone-danger"))
}

///|
test "unknown event kinds are humanized and underscore-normalized" {
  let html = feed_html([action_activity(1, "task.deleted", "{\"task_id\":\"GILIR-1\"}")])
  assert_true(html.contains(">Task deleted</span>"))
  let snapshot = feed_html([action_activity(2, "task.dependency_added", "{\"depends_on\":\"GILIR-2\"}")])
  assert_true(snapshot.contains(">Added blocker</span>"))
  // An unknown type still falls back to a humanized label.
  let queue = feed_html([action_activity(3, "queue.updated", "{\"paused\":true}")])
  assert_true(queue.contains(">Queue updated</span>"))
}

///|
test "a bare-string payload renders as its own paragraph" {
  let html = feed_html([action_activity(1, "task.updated", "\"raw payload text\"")])
  assert_true(html.contains("activity-plain"))
  assert_true(html.contains("raw payload text"))
}
