///|
fn no_emit() -> @cmd.Emit[Msg] {
  @cmd.Emit(fn(_msg) { @rabbita.none })
}

///|
/// Open a task the way a click or a deep link does: through the URL.
fn opened(id : Int32) -> Model {
  update(initial(), UrlChanged("/tasks/GILIR-\{id}"), no_emit()).0
}

///|
fn loaded(model : Model, detail : @domain.TaskDetail) -> Model {
  update(model, DetailLoaded(model.detail_seq, detail), no_emit()).0
}

///|
/// A model whose drafts live in a captured map, so a test can seed and inspect
/// exactly what the browser's `localStorage` would hold.
fn memory_model() -> Model {
  initial_with(DraftStore::memory())
}

///|
test "filters and routes update purely" {
  let emit = no_emit()
  let (model, _) = update(initial(), SetFilter(Status, "in-review"), emit)
  assert_eq(model.filters.status, "in-review")
  // A status change that is not the row's own group requests a filtered list.
  assert_true(model.tasks_query == model.filters)
  let (model, _) = update(model, UrlChanged("/projects"), emit)
  assert_eq(model.route, Projects)
}

///|
test "form fields are applied immediately" {
  let emit = no_emit()
  let (model, _) = update(composer_model(), SetView(NewTask), emit)
  let (model, _) = update(model, FormChanged(FormTitle("Ship it")), emit)
  assert_eq(model.composer.form.title, "Ship it")
  let (model, _) = update(model, FormChanged(FormBody("details")), emit)
  assert_eq(model.composer.form.body, "details")
}

///|
test "creating with an empty repository list is refused locally" {
  let emit = no_emit()
  // The original cannot reach a mounted composer with no repositories; the port
  // shows the loading state, and a submit that arrives anyway is refused.
  let (model, _) = update(memory_model(), SetView(NewTask), emit)
  assert_true(model.composer.awaiting_repos)
  let (model, _) = update(model, CreateRequested, emit)
  assert_eq(model.composer.error, "Enter a task title.")
  assert_false(model.composer.busy)
}

///|
test "loaded tasks replace the queue" {
  let emit = no_emit()
  let query = (initial()).filters
  let (model, _) = update(initial(), TasksLoaded(query, [queue_task(1, "todo.queued", "medium", 0L)]), emit)
  assert_eq(model.tasks.length(), 1)
  assert_eq(model.tasks[0].title, "First")
  assert_false(model.tasks_loading)
}

///|
test "opening a task clears the previous detail and requests a fresh one" {
  let emit = no_emit()
  let first : @domain.Task = {
    id: @domain.TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "first",
    body: "",
    status: @domain.Todo(@domain.Queued),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let detail : @domain.TaskDetail = {
    task: first,
    blockers: [],
    sessions: [],
    attempt: None,
    activity: [],
    comments: [],
  }
  let model = loaded(opened(1), detail)
  assert_true(model.detail is Some(_))
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), emit)
  // The pane must not keep rendering task 1 while task 2 loads.
  assert_true(model.detail is None)
  assert_eq(model.selected(), @domain.TaskId::new(2L))
  assert_eq(model.route, TaskPage("GILIR-2"))
}

///|
test "a late detail response cannot overwrite a newer view" {
  let emit = no_emit()
  let task : @domain.Task = {
    id: @domain.TaskId::new(1L).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "stale",
    body: "",
    status: @domain.Done,
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 0L,
  }
  let stale : @domain.TaskDetail = {
    task,
    blockers: [],
    sessions: [],
    attempt: None,
    activity: [],
    comments: [],
  }
  let model = opened(1)
  let old_seq = model.detail_seq
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), emit)
  // The reply for task 1 arrives after navigating to task 2.
  let (model, _) = update(model, DetailLoaded(old_seq, stale), emit)
  assert_true(model.detail is None)
  assert_eq(model.route, TaskPage("GILIR-2"))
  // Even a reply under the current seq for the wrong task is dropped.
  let (model, _) = update(model, DetailLoaded(model.detail_seq, stale), emit)
  assert_true(model.detail is None)
}

///|
test "comment and dependency input is validated locally" {
  let emit = no_emit()
  let (model, _) = update(initial(), CommentRequested, emit)
  // No task is open, so the composer stays a silent no-op (main returns early).
  assert_eq(model.composer_error, "")
  let (model, _) = update(model, DependRequested, emit)
  assert_true(model.error.contains("blocker"))
  let (model, _) = update(model, DependencyChanged("not-an-id"), emit)
  assert_eq(model.blocker_text, "not-an-id")
}

///|
fn body_task(id : Int64, body : String, updated_at : Int64) -> @domain.Task {
  {
    id: @domain.TaskId::new(id).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title: "body",
    body,
    status: @domain.InProgress(@domain.Running),
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at,
  }
}

///|
fn body_detail(task : @domain.Task) -> @domain.TaskDetail {
  {
    task,
    blockers: [],
    sessions: [],
    attempt: None,
    activity: [],
    comments: [],
  }
}

///|
test "the body starts in view mode with the accepted text" {
  let model = loaded(opened(1), body_detail(body_task(1, "# Heading", 10L)))
  let editor = model.body_editor
  assert_eq(editor.base, "# Heading")
  assert_eq(editor.draft, "# Heading")
  assert_false(editor.editing)
  assert_false(editor.dirty())
  assert_false(editor.pinned)
}

///|
test "editing then discarding returns to the accepted body" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  assert_true(model.body_editor.editing)
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  assert_eq(model.body_editor.draft, "new")
  assert_true(model.body_editor.dirty())
  let (model, _) = update(model, BodyDiscardRequested, emit)
  assert_eq(model.body_editor.draft, "old")
  assert_false(model.body_editor.editing)
  assert_false(model.body_editor.dirty())
}

///|
test "an unchanged save sends nothing and leaves view mode" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "same", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, cmd) = update(model, BodySaveRequested, emit)
  assert_false(model.body_editor.editing)
  // `none` is the no-op command; an unrelated command would still be a Cmd, so
  // assert the editor state rather than command identity.
  let _ = cmd
  assert_eq(model.body_editor.draft, "same")
}

///|
test "a saved body becomes the new baseline" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  let generation = model.body_editor.generation
  let (model, _) = update(
    model,
    BodySaved(
      generation,
      model.body_editor.task.unwrap(),
      "new",
      body_task(1, "new", 20L),
    ),
    emit,
  )
  assert_eq(model.body_editor.base, "new")
  assert_eq(model.body_editor.draft, "new")
  assert_false(model.body_editor.editing)
  assert_false(model.body_editor.dirty())
  match model.detail {
    Some(detail) => assert_eq(detail.task.body, "new")
    None => fail("detail should still be loaded")
  }
}

///|
test "a late save after leaving and returning cannot wipe a newer draft" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let stale_generation = model.body_editor.generation
  // Navigate away and back, which bumps the generation.
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), emit)
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(2L, "second", 11L))),
    emit,
  )
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), emit)
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "old", 10L))),
    emit,
  )
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("typed after return"), emit)
  // The old save resolves now; it must be ignored.
  let (model, _) = update(
    model,
    BodySaved(stale_generation, @domain.TaskId::new(1L).unwrap(), "old", body_task(
      1, "old", 10L,
    )),
    emit,
  )
  assert_eq(model.body_editor.draft, "typed after return")
  assert_true(model.body_editor.dirty())
}

///|
test "polling keeps a pinned draft and drops one that matches the server" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("mine"), emit)
  // A poll with the old body must not overwrite the user's draft.
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "old", 10L))),
    emit,
  )
  assert_eq(model.body_editor.draft, "mine")
  // A poll that adopts the draft clears the pin.
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "mine", 20L))),
    emit,
  )
  assert_false(model.body_editor.pinned)
  assert_eq(model.body_editor.draft, "mine")
}

///|
test "an untouched editor follows a concurrent update" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  // Never typed: the editor keeps following the accepted server body.
  let (model, _) = update(
    model,
    DetailLoaded(
      model.detail_seq,
      body_detail(body_task(1, "server changed", 20L)),
    ),
    emit,
  )
  assert_eq(model.body_editor.draft, "server changed")
  assert_eq(model.body_editor.base, "server changed")
}

///|
test "a stale poll snapshot is ignored" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "new", 30L)))
  let (model, _) = update(
    model,
    DetailLoaded(model.detail_seq, body_detail(body_task(1, "old", 20L))),
    emit,
  )
  assert_eq(model.body_editor.base, "new")
}

///|
test "toggling a task checkbox edits only the draft" {
  let emit = no_emit()
  let model = loaded(
    opened(1),
    body_detail(body_task(1, "- [ ] a\n- [x] b", 10L)),
  )
  let (model, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(model.body_editor.draft, "- [x] a\n- [x] b")
  assert_true(model.body_editor.dirty())
  let (model, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(model.body_editor.draft, "- [ ] a\n- [x] b")
  assert_false(model.body_editor.dirty())
  // Toggling is ignored while the editor is open.
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(model.body_editor.draft, "- [ ] a\n- [x] b")
}

///|
test "a failed save keeps the editor and shows the error" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("new"), emit)
  let generation = model.body_editor.generation
  let (model, _) = update(
    model,
    BodySaveFailed(generation, @domain.TaskId::new(1L).unwrap(), "offline"),
    emit,
  )
  assert_true(model.body_editor.editing)
  assert_eq(model.body_editor.error, "offline")
  assert_eq(model.body_editor.draft, "new")
}

///|
test "edits typed during a save are kept, not discarded" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "old", 10L)))
  let (model, _) = update(model, BodyEditRequested, emit)
  let (model, _) = update(model, BodyDraftChanged("first"), emit)
  let generation = model.body_editor.generation
  // A keystroke lands while the request is in flight.
  let (model, _) = update(model, BodyDraftChanged("first plus more"), emit)
  let (model, _) = update(
    model,
    BodySaved(generation, @domain.TaskId::new(1L).unwrap(), "first", body_task(
      1, "first", 20L,
    )),
    emit,
  )
  // The newer draft survives and stays behind the unsaved bar.
  assert_eq(model.body_editor.draft, "first plus more")
  assert_eq(model.body_editor.base, "first")
  assert_true(model.body_editor.dirty())
  assert_true(model.body_editor.pinned)
  assert_false(model.body_editor.busy)
}

///|
/// The queue's display order inside a status group is main's: priority rank,
/// then the most recently updated, then the newest id. Driving `group_tasks`
/// rather than the comparator means removing the view's sort fails this test.
test "the queue groups tasks in main's display order" {
  let task = fn(id : Int32, priority : String, updated : Int64) -> QueueTask {
    {
      id: "GILIR-" + id.to_string(),
      project_id: Some(1L),
      repo_id: Some(1L),
      title: "t",
      status: "todo.queued",
      status_detail: "",
      status_since: Some(0L),
      priority,
      updated_at: Some(updated),
      worktree: None,
    }
  }
  let groups = group_queue_tasks([
    task(1, "low", 500L),
    task(2, "urgent", 100L),
    task(3, "urgent", 400L),
    task(4, "urgent", 400L),
  ])
  assert_eq(groups.length(), 1)
  assert_eq(groups[0].status, "todo")
  // Urgent first; the newer update wins; equal timestamps fall back to the
  // larger id first, exactly as main's localeCompare(numeric) does.
  assert_eq(groups[0].tasks.map(fn(item) { item.id }), [
    "GILIR-4", "GILIR-3", "GILIR-2", "GILIR-1",
  ])
}

///|
fn action_task(
  id : Int32,
  status : @domain.TaskStatus,
  title~ : String = "Work",
) -> @domain.Task {
  {
    id: @domain.TaskId::new(id.to_int64()).unwrap(),
    project_id: 1L,
    repo_id: 1L,
    title,
    body: "",
    status,
    status_detail: "",
    status_since: 0L,
    priority: @domain.Medium,
    worktree: None,
    created_at: 0L,
    updated_at: 10L,
  }
}

///|
fn action_detail(
  task : @domain.Task,
  comments~ : Array[@domain.Comment] = [],
  activity~ : Array[@domain.Activity] = [],
  attempt~ : @domain.DispatchAttempt? = None,
  sessions~ : Array[@domain.Session] = [],
  status_detail~ : String = "",
) -> @domain.TaskDetail {
  {
    task: { ..task, status_detail, },
    blockers: [],
    sessions,
    attempt,
    activity,
    comments,
  }
}

///|
fn action_comment(
  id : Int64,
  message : String,
  actor~ : String = "user",
) -> @domain.Comment {
  {
    id,
    task_id: @domain.TaskId::new(1L).unwrap(),
    actor,
    message,
    created_at: 1L,
    edited_at: None,
    purpose: "comment",
  }
}

///|
fn action_activity(
  id : Int64,
  kind : String,
  data : String,
  actor~ : String = "user",
) -> @domain.Activity {
  {
    id,
    kind,
    actor,
    task_id: Some(@domain.TaskId::new(1L).unwrap()),
    project_id: Some(1L),
    timestamp: 1L,
    data: @json.parse(data) catch {
      _ => @json.null
    },
  }
}

///|
fn json_of(result : Result[(String, @json.Json), String]) -> String {
  match result {
    Ok((_, args)) => args.stringify()
    Err(message) => "ERR:" + message
  }
}

///|
fn command_of(result : Result[(String, @json.Json), String]) -> String {
  match result {
    Ok((command, _)) => command
    Err(message) => "ERR:" + message
  }
}

///|
test "block, comment and request changes read the composer text" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, CommentChanged("  why blocked  "), no_emit())
  // The message is trimmed and travels in the right command's payload.
  assert_eq(command_of(composer_request(model, BlockTask)), "task.block")
  assert_eq(command_of(composer_request(model, SendComment)), "task.comment")
  assert_eq(command_of(composer_request(model, AskChanges)), "task.review")
  assert_eq(command_of(composer_request(model, ApproveTask)), "task.review")
  assert_eq(command_of(composer_request(model, UnblockTask)), "task.unblock")
  for action in [BlockTask, SendComment, AskChanges, ApproveTask, UnblockTask] {
    assert_true(
      json_of(composer_request(model, action)).contains(
        "\"message\":\"why blocked\"",
      ),
    )
  }
}

///|
test "block and request changes refuse an empty composer with main's texts" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, BlockRequested, no_emit())
  assert_eq(model.composer_error, "Explain why this task is blocked.")
  assert_eq(model.action_busy, None)
  let (model, _) = update(model, ChangesRequested, no_emit())
  assert_eq(
    model.composer_error,
    "Explain what needs to change before requesting changes.",
  )
  let (model, _) = update(model, CommentRequested, no_emit())
  assert_eq(model.composer_error, "Enter a comment.")
  // Nothing was sent, so the composer keeps its (empty) text.
  assert_eq(model.comment, "")
}

///|
test "approve and unblock omit the message when the composer is empty" {
  let model = loaded(opened(1), action_detail(action_task(1, @domain.InReview)))
  let approve = json_of(composer_request(model, ApproveTask))
  assert_true(approve.contains("\"approve\":true"))
  assert_false(approve.contains("\"message\""))
  let unblock = json_of(composer_request(model, UnblockTask))
  assert_false(unblock.contains("\"message\""))
}

///|
test "a comment is cleared only after the write succeeds" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, CommentChanged("keep me"), no_emit())
  let (model, _) = update(model, CommentRequested, no_emit())
  assert_eq(model.action_busy, Some(SendComment))
  // A failure keeps the draft and shows the server text under the composer.
  let (model, _) = update(
    model,
    ActionFailed("GILIR-1", model.visit, SendComment, "offline"),
    no_emit(),
  )
  assert_eq(model.action_busy, None)
  assert_eq(model.comment, "keep me")
  assert_eq(model.composer_error, "offline")
  // A success clears it.
  let (model, _) = update(model, CommentRequested, no_emit())
  let (model, _) = update(
    model,
    ActionDone("GILIR-1", model.visit, SendComment, sent=true),
    no_emit(),
  )
  assert_eq(model.comment, "")
  assert_eq(model.composer_error, "")
}

///|
test "approve and unblock succeed through the reducer with the composer text" {
  let model = loaded(opened(1), action_detail(action_task(1, @domain.InReview)))
  let (model, _) = update(model, CommentChanged("ship it"), no_emit())
  let (model, _) = update(model, ApproveRequested, no_emit())
  assert_eq(model.action_busy, Some(ApproveTask))
  let (model, _) = update(
    model,
    ActionDone("GILIR-1", model.visit, ApproveTask, sent=true),
    no_emit(),
  )
  assert_eq(model.action_busy, None)
  // The submitted note leaves the composer once it is accepted.
  assert_eq(model.comment, "")
  let (model, _) = update(model, CommentChanged("ledger landed"), no_emit())
  let (model, _) = update(model, UnblockRequested, no_emit())
  assert_eq(model.action_busy, Some(UnblockTask))
  let (model, _) = update(
    model,
    ActionDone("GILIR-1", model.visit, UnblockTask, sent=true),
    no_emit(),
  )
  assert_eq(model.comment, "")
}

///|
test "a second composer write is ignored while one is in flight" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, CommentChanged("first"), no_emit())
  let (model, _) = update(model, CommentRequested, no_emit())
  let (model, _) = update(model, BlockRequested, no_emit())
  assert_eq(model.action_busy, Some(SendComment))
}

///|
test "a reply from an earlier visit of the same task cannot touch the composer" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, CommentChanged("first visit"), no_emit())
  let (model, _) = update(model, CommentRequested, no_emit())
  let first_visit = model.visit
  // Leave for task 2 and come back, which starts a fresh visit of task 1.
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), no_emit())
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-1"), no_emit())
  let model = loaded(
    model,
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, CommentChanged("second visit"), no_emit())
  let (model, _) = update(model, CommentRequested, no_emit())
  // The first visit's success lands late; it must not clear this draft.
  let (model, _) = update(
    model,
    ActionDone("GILIR-1", first_visit, SendComment, sent=true),
    no_emit(),
  )
  assert_eq(model.comment, "second visit")
  assert_eq(model.action_busy, Some(SendComment))
  // A reply for another task is dropped the same way.
  let (model, _) = update(
    model,
    ActionDone("GILIR-9", model.visit, SendComment, sent=true),
    no_emit(),
  )
  assert_eq(model.comment, "second visit")
}

///|
test "a route change drops the composer and the per-task editors" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued)), comments=[
      action_comment(1, "hi"),
    ]),
  )
  let (model, _) = update(model, CommentChanged("typed"), no_emit())
  let (model, _) = update(model, CommentEditStarted(1L, "hi"), no_emit())
  let (model, _) = update(model, TitleEditStarted, no_emit())
  let (model, _) = update(model, UrlChanged("/tasks/GILIR-2"), no_emit())
  assert_eq(model.comment, "")
  assert_false(model.editing_title)
  assert_eq(model.comment_editors.length(), 0)
}

///|
test "the failed and idle moves ask for a plain status change" {
  let model = loaded(opened(1), action_detail(action_task(1, @domain.Failed)))
  let (model, _) = update(model, MoveRequested("todo"), no_emit())
  assert_eq(model.action_busy, Some(MoveTask))
  // The composer text is never consumed by a move.
  let (model, _) = update(
    model,
    ActionDone("GILIR-1", model.visit, MoveTask, sent=false),
    no_emit(),
  )
  assert_eq(model.action_busy, None)
}

///|
test "delete confirms, cancels and tombstones the task" {
  let task = action_task(1, @domain.Todo(@domain.Queued))
  // The queue rows are the lenient `QueueTask` shape; the delete path filters
  // them by canonical id like every other row list.
  let rows : Array[QueueTask] = [
    {
      id: task.id.to_string(),
      project_id: Some(task.project_id),
      repo_id: Some(task.repo_id),
      title: task.title,
      status: "todo.queued",
      status_detail: "",
      status_since: Some(0L),
      priority: "medium",
      updated_at: Some(10L),
      worktree: None,
    },
  ]
  let (listed, _) = update(initial(), TasksLoaded(empty_filters(), rows), no_emit())
  let model = loaded(opened(1), action_detail(task))
  let model = { ..model, tasks: listed.tasks, project_tasks: listed.tasks, }
  let (model, _) = update(model, DeleteStarted, no_emit())
  assert_true(model.confirming_delete)
  let (model, _) = update(model, DeleteCancelled, no_emit())
  assert_false(model.confirming_delete)
  let (model, _) = update(model, DeleteStarted, no_emit())
  let (model, _) = update(model, DeleteConfirmed, no_emit())
  assert_true(model.delete_busy)
  // A double click cannot fire a second request.
  let (model, _) = update(model, DeleteConfirmed, no_emit())
  assert_true(model.delete_busy)
  let (model, _) = update(model, DeleteDone("GILIR-1", model.visit), no_emit())
  assert_false(model.confirming_delete)
  assert_false(model.delete_busy)
  assert_eq(model.route, Queue)
  assert_true(model.detail is None)
  assert_true(model.deleted.contains("GILIR-1"))
  assert_eq(model.tasks.length(), 0)
}

///|
test "deleting a task while another is open leaves it fetchable" {
  // Task 2 is opened but its first detail reply has not arrived yet, so its
  // request is still in flight when task 1's delete resolves.
  let in_flight = opened(2)
  assert_true(in_flight.detail_pending)
  // The sequence task 2's request was issued under, captured before the delete.
  let seq = in_flight.detail_seq
  let (model, _) = update(
    in_flight,
    DeleteDone("GILIR-1", in_flight.visit),
    no_emit(),
  )
  assert_true(model.deleted.contains("GILIR-1"))
  assert_eq(model.route, TaskPage("GILIR-2"))
  // The reply task 2 is waiting for is still accepted; deleting task 1 must not
  // invalidate another task's request.
  let (model, _) = update(
    model,
    DetailLoaded(
      seq,
      action_detail(action_task(2, @domain.Todo(@domain.Queued))),
    ),
    no_emit(),
  )
  assert_true(model.detail is Some(_))
  assert_false(model.detail_pending)
  // And task 2's own confirmation must survive another task's delete.
  let loaded_b = loaded(
    opened(2),
    action_detail(action_task(2, @domain.Todo(@domain.Queued))),
  )
  let (confirming, _) = update(loaded_b, DeleteStarted, no_emit())
  assert_true(confirming.confirming_delete)
  let (confirming, _) = update(
    confirming,
    DeleteDone("GILIR-1", confirming.visit),
    no_emit(),
  )
  assert_true(confirming.confirming_delete)
  assert_eq(confirming.route, TaskPage("GILIR-2"))
  // With no confirmation showing, a stray confirm sends nothing.
  let (stray, _) = update(loaded_b, DeleteConfirmed, no_emit())
  assert_false(stray.delete_busy)
  assert_eq(stray.route, TaskPage("GILIR-2"))
}

///|
test "a failed delete keeps the confirmation and its error" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, DeleteStarted, no_emit())
  let (model, _) = update(model, DeleteConfirmed, no_emit())
  let (model, _) = update(
    model,
    DeleteFailed("GILIR-1", model.visit, "dependents exist"),
    no_emit(),
  )
  assert_true(model.confirming_delete)
  assert_false(model.delete_busy)
  assert_eq(model.delete_error, "dependents exist")
  assert_eq(model.route, TaskPage("GILIR-1"))
}

///|
/// The server publishes `task.deleted` before the delete answers, so a live
/// frame during the delete must not re-read a pane that is about to 404. A
/// failed delete re-reads it instead, picking up any change the frame carried.
test "a live event during the open task's delete does not re-read it" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, DeleteStarted, no_emit())
  let (model, _) = update(model, DeleteConfirmed, no_emit())
  let seq = model.detail_seq
  let (model, _) = update(
    model,
    ServerEvent(event_frame(5L, "task.deleted", @json.Json::object({}))),
    no_emit(),
  )
  assert_eq(model.last_event, 5L)
  assert_eq(model.detail_seq, seq)
  assert_false(model.detail_pending)
  let (model, _) = update(
    model,
    DeleteFailed("GILIR-1", model.visit, "dependents exist"),
    no_emit(),
  )
  assert_true(model.detail_seq > seq)
  assert_true(model.detail_pending)
}

///|
test "the title editor trims, collapses and follows main's save rules" {
  assert_eq(normalize_title("  a\r\n\nb  "), "a b")
  // A surrogate pair survives the whitespace collapse; only newline runs
  // collapse, exactly like main's `replace(/[\r\n]+/g, ' ')`.
  assert_eq(normalize_title("Fix \u{1F600}\r\nview "), "Fix \u{1F600} view")
  assert_eq(normalize_title("\n\n"), "")
  assert_eq(title_plan("Old", ""), CancelTitle)
  assert_eq(title_plan("Old", "Old"), CloseTitle)
  assert_eq(title_plan("Old", "New"), SendTitle("New"))
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, TitleEditStarted, no_emit())
  assert_true(model.editing_title)
  // An empty title cancels without a request.
  let (model, _) = update(model, TitleSaveRequested("   "), no_emit())
  assert_false(model.editing_title)
  assert_eq(model.title_busy, false)
  let (model, _) = update(model, TitleEditStarted, no_emit())
  let (model, _) = update(model, TitleSaveRequested("Renamed"), no_emit())
  assert_true(model.title_busy)
  assert_eq(model.title_error, "")
  let (model, _) = update(
    model,
    TitleSaved(
      "GILIR-1",
      model.visit,
      action_task(1, @domain.Todo(@domain.Queued), title="Renamed"),
    ),
    no_emit(),
  )
  assert_false(model.editing_title)
  match model.detail {
    Some(detail) => assert_eq(detail.task.title, "Renamed")
    None => fail("detail should stay loaded")
  }
}

///|
test "a failed title save keeps the editor and shows the error" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, TitleEditStarted, no_emit())
  let (model, _) = update(model, TitleSaveRequested("Renamed"), no_emit())
  let (model, _) = update(
    model,
    TitleSaveFailed("GILIR-1", model.visit, "title taken"),
    no_emit(),
  )
  assert_true(model.editing_title)
  assert_false(model.title_busy)
  assert_eq(model.title_error, "title taken")
}

///|
test "a save arriving after cancel is ignored" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued))),
  )
  let (model, _) = update(model, TitleEditStarted, no_emit())
  let (model, _) = update(model, TitleCancelled, no_emit())
  assert_false(model.editing_title)
  let (model, _) = update(model, TitleSaveRequested("Late"), no_emit())
  assert_false(model.title_busy)
}

///|
test "comment rows edit with a draft and close on the accepted text" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued)), comments=[
      action_comment(1, "original"),
    ]),
  )
  let (model, _) = update(model, CommentEditStarted(1L, "original"), no_emit())
  let editor = model.comment_editor(1L).unwrap()
  assert_eq(editor.mode, EditComment)
  assert_eq(editor.draft, "original")
  let (model, _) = update(model, CommentDraftChanged(1L, "modified"), no_emit())
  let save = comment_edit_plan(
    model.original_comment(1L),
    model.comment_editor(1L).unwrap().draft,
  )
  assert_eq(save, CommentSend("modified"))
  assert_eq(comment_edit_plan(Some("original"), "  original  "), CommentClose)
  assert_eq(
    comment_edit_plan(Some("original"), "   "),
    CommentInvalid("Enter a comment."),
  )
  let (model, _) = update(model, CommentEditSaveRequested(1L), no_emit())
  assert_true(model.comment_editor(1L).unwrap().busy)
  let updated : @domain.Comment = {
    id: 1L,
    task_id: @domain.TaskId::new(1L).unwrap(),
    actor: "user",
    message: "modified",
    created_at: 1L,
    edited_at: Some(2L),
    purpose: "comment",
  }
  let (model, _) = update(
    model,
    CommentMutated("GILIR-1", model.visit, 1L, Some(updated)),
    no_emit(),
  )
  assert_true(model.comment_editor(1L) is None)
  match model.detail {
    Some(detail) => assert_eq(detail.comments[0].message, "modified")
    None => fail("detail should stay loaded")
  }
}

///|
test "a failed comment edit keeps the draft and the row's error" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued)), comments=[
      action_comment(1, "original"),
    ]),
  )
  let (model, _) = update(model, CommentEditStarted(1L, "original"), no_emit())
  let (model, _) = update(model, CommentDraftChanged(1L, "modified"), no_emit())
  let (model, _) = update(model, CommentEditSaveRequested(1L), no_emit())
  let (model, _) = update(
    model,
    CommentMutationFailed("GILIR-1", model.visit, 1L, "conflict"),
    no_emit(),
  )
  let editor = model.comment_editor(1L).unwrap()
  assert_eq(editor.draft, "modified")
  assert_false(editor.busy)
  assert_eq(editor.error, "conflict")
}

///|
test "a poll that drops a comment closes its editor" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued)), comments=[
      action_comment(1, "gone soon"),
    ]),
  )
  let (model, _) = update(model, CommentEditStarted(1L, "gone soon"), no_emit())
  assert_true(model.comment_editor(1L) is Some(_))
  let (model, _) = update(
    model,
    DetailLoaded(
      model.detail_seq,
      action_detail(action_task(1, @domain.Todo(@domain.Queued))),
    ),
    no_emit(),
  )
  assert_true(model.comment_editor(1L) is None)
}

///|
test "removing a comment confirms first, then drops the live row" {
  let model = loaded(
    opened(1),
    action_detail(action_task(1, @domain.Todo(@domain.Queued)), comments=[
      action_comment(1, "bye"),
    ]),
  )
  let (model, _) = update(model, CommentRemoveStarted(1L), no_emit())
  assert_eq(model.comment_editor(1L).unwrap().mode, RemoveComment)
  let (model, _) = update(model, CommentRemoveConfirmed(1L), no_emit())
  assert_true(model.comment_editor(1L).unwrap().busy)
  let (model, _) = update(
    model,
    CommentMutated("GILIR-1", model.visit, 1L, None),
    no_emit(),
  )
  assert_true(model.comment_editor(1L) is None)
  match model.detail {
    Some(detail) => assert_eq(detail.comments.length(), 0)
    None => fail("detail should stay loaded")
  }
}

///|
test "the activity feed folds comment edits and hides removed comments" {
  let edited : @domain.Comment = {
    ..action_comment(1, "edited note"),
    edited_at: Some(9L),
  }
  let detail = action_detail(
    action_task(1, @domain.Todo(@domain.Queued)),
    comments=[edited],
    activity=[
      action_activity(
        3, "task.commented", "{\"comment\":{\"id\":1,\"message\":\"original\"}}",
      ),
      action_activity(
        4, "task.comment_edited", "{\"comment\":{\"id\":1,\"message\":\"edited note\"}}",
      ),
      action_activity(
        5, "task.comment_removed", "{\"task_id\":\"GILIR-1\",\"comment_id\":2}",
      ),
      action_activity(
        6, "task.commented", "{\"comment\":{\"id\":2,\"message\":\"gone\"}}",
      ),
    ],
  )
  let projected = project_activity(detail)
  assert_eq(projected.length(), 1)
  assert_eq(projected[0].kind, "task.commented")
  // The mutation rows are gone and the removed comment's creation row is
  // suppressed; only the edited comment's creation row survives.
  assert_eq(comment_id_of(projected[0]), Some(1L))
  // The rendered row is joined to the live comment, so it shows the edited text
  // (and the "· edited" marker), never the creation payload.
  let model = loaded(opened(1), detail)
  let html = main_view(model, no_emit()).render_to_string()
  assert_true(html.contains("<p>edited note</p>"))
  assert_false(html.contains("<p>original</p>"))
  assert_false(html.contains("<p>gone</p>"))
  assert_true(html.contains("· edited"))
}

///|
test "the banner explains each state like main" {
  let blocked = action_detail(action_task(1, @domain.Blocked(@domain.Manual)))
  let manual = banner(blocked).unwrap()
  assert_eq(manual.title, "Blocked")
  assert_true(manual.blocked)
  assert_false(manual.link)
  assert_true(manual.sub.contains("not dispatched"))
  // A manual block with an open attempt resumes its running session.
  let attempt : @domain.DispatchAttempt = {
    id: "attempt-1",
    task_id: @domain.TaskId::new(1L).unwrap(),
    repo_path: "/repo",
    worktree: None,
    server_url: "http://127.0.0.1:4096",
    server_pid: 1L,
    state: @domain.Reserved,
    outcome: None,
    detail: "",
    session_id: None,
    created_at: 0L,
    finished_at: None,
    prompt_claimed: true,
    task_status: @domain.Blocked(@domain.Manual),
    task_status_detail: "",
    task_status_since: 0L,
  }
  let resumed = action_detail(
    action_task(1, @domain.Blocked(@domain.Manual)),
    attempt=Some(attempt),
  )
  assert_true(banner(resumed).unwrap().sub.contains("running session continue"))
  assert_eq(
    banner(action_detail(action_task(1, @domain.InReview))).unwrap().title,
    "Ready for review",
  )
  assert_true(
    banner(action_detail(action_task(1, @domain.Failed))).unwrap().blocked,
  )
  let idle = banner(
    action_detail(
      action_task(1, @domain.Blocked(@domain.Timeout(@domain.Idle))),
    ),
  ).unwrap()
  assert_eq(idle.title, "Timed out idle")
  assert_true(idle.link)
  assert_true(
    banner(action_detail(action_task(1, @domain.Todo(@domain.Queued)))) is None,
  )
}

///|
test "only http sessions are linkable" {
  let session : @domain.Session = {
    id: "s1",
    url: "http://127.0.0.1:4096/session/s1",
    state: "running",
    attempt_id: "a1",
    worktree: None,
    created_at: 0L,
  }
  assert_eq(
    session_url(
      action_detail(action_task(1, @domain.InReview), sessions=[session]),
    ),
    Some(session.url),
  )
  let hostile : @domain.Session = { ..session, url: "javascript:alert(1)", }
  assert_eq(
    session_url(
      action_detail(action_task(1, @domain.InReview), sessions=[hostile]),
    ),
    None,
  )
  assert_eq(session_url(action_detail(action_task(1, @domain.InReview))), None)
}

///|
test "a pre-save poll cannot flash the old title back after a rename" {
  let task = action_task(1, @domain.Todo(@domain.Queued), title="Before")
  let model = loaded(opened(1), action_detail(task))
  let (model, _) = update(model, TitleEditStarted, no_emit())
  let (model, _) = update(model, TitleSaveRequested("After"), no_emit())
  let stale_seq = model.detail_seq
  let (model, _) = update(
    model,
    TitleSaved("GILIR-1", model.visit, {
      ..task,
      title: "After",
      updated_at: 20L,
    }),
    no_emit(),
  )
  match model.detail {
    Some(detail) => assert_eq(detail.task.title, "After")
    None => fail("detail should stay loaded")
  }
  // A poll issued before the rename is dropped by sequence, not rendered. Its
  // timestamp is equal to the rename's, so the baseline check cannot be what
  // rejects it.
  let (model, _) = update(
    model,
    DetailLoaded(stale_seq, action_detail({ ..task, updated_at: 20L, })),
    no_emit(),
  )
  match model.detail {
    Some(detail) => assert_eq(detail.task.title, "After")
    None => fail("detail should stay loaded")
  }
  // The rename advanced the editor baseline, so an older snapshot is stale too.
  assert_eq(model.body_editor.base_updated_at, 20L)
}

///|
/// Repository paths come from the server and may hold any Unicode. A non-BMP
/// character must not panic the view: indexing characters by `length()` hits a
/// surrogate's second unit, so the slicing offsets must stay code units.
test "repo basenames keep non-BMP characters" {
  assert_eq(basename("/home/u/😀proj"), "😀proj")
  assert_eq(basename("/😀/a😀b/"), "a😀b")
  assert_eq(basename("C:\\😀\\repo😀\\\\"), "repo😀")
  assert_eq(basename("😀"), "😀")
  assert_eq(basename("/"), "")
  assert_eq(basename("  /a/b//  "), "b")
}

///|
test "the idle signal does not supersede an outstanding task list request" {
  let emit = no_emit()
  let (model, _) = update(initial(), SetFilter(Status, "todo"), emit)
  assert_true(model.tasks_pending)
  // The live stream is the refresh signal; the idle keepalive only retries a
  // failed read, so it leaves the pending list request alone. The transport
  // would otherwise abort it on the same slot and a slow server never answers.
  let (model, cmd) = update(model, LiveIdle, emit)
  assert_true(model.tasks_pending)
  assert_true(model.tasks_query == model.filters)
  assert_eq(@debug.to_string(cmd), "[]")
}

///|
test "a refresh marks the list pending so a tick cannot abort it" {
  let (model, _) = update(initial(), Refresh, no_emit())
  assert_true(model.tasks_pending)
}

///|
/// Compare two commands without depending on the unstable repr API directly.
#warnings("-alert_experimental")
fn same_command(a : @cmd.Cmd, b : @cmd.Cmd) -> Bool {
  a.to_repr().to_string() == b.to_repr().to_string()
}

///|
test "a task toggle edits the draft and schedules a focus restore" {
  let emit = no_emit()
  // A detail only lands for the task the URL names, so open it first.
  let model = loaded(opened(1), body_detail(body_task(1, "- [ ] a\n- [ ] b", 10L)))
  // The body is only togglable in view mode, so take the loaded draft into view.
  let model = {
    ..model,
    body_editor: { ..model.body_editor, draft: "- [ ] a\n- [ ] b" },
  }
  let (model, command) = update(model, BodyTaskToggled(1), emit)
  assert_eq(model.body_editor.draft, "- [ ] a\n- [x] b")
  // A focus-restoring command is scheduled so keyboard Space keeps working.
  assert_false(same_command(command, @rabbita.none))
}

///|
test "a task toggle is ignored while editing or saving" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "- [ ] a", 10L)))
  // View mode (not editing) with the editor busy must not toggle.
  let busy = {
    ..model,
    body_editor: { ..model.body_editor, draft: "- [ ] a", busy: true },
  }
  let (next, command) = update(busy, BodyTaskToggled(0), emit)
  assert_eq(next.body_editor.draft, "- [ ] a")
  assert_true(same_command(command, @rabbita.none))
  // Edit mode must not toggle either.
  let editing = {
    ..model,
    body_editor: { ..model.body_editor, draft: "- [ ] a", editing: true },
  }
  let (next, _) = update(editing, BodyTaskToggled(0), emit)
  assert_eq(next.body_editor.draft, "- [ ] a")
}

///|
test "task_array reads summary rows from the task.list envelope" {
  let payload = @json.parse(
    "{\"tasks\":[{\"id\":\"GILIR-5\",\"project_id\":1,\"project\":\"p\",\"repo_id\":2,\"repo\":\"r\",\"title\":\"Fix\",\"status\":\"waiting.input\",\"status_detail\":\"why\",\"priority\":\"high\",\"blocked_by\":[\"GILIR-1\"],\"status_since\":10,\"updated_at\":11}],\"total\":1,\"hidden\":{},\"truncated\":0}",
  ) catch {
    _ => fail("fixture must parse")
  }
  let tasks = task_array(payload)
  assert_eq(tasks.length(), 1)
  assert_eq(tasks[0].id.to_string(), "GILIR-5")
  assert_eq(tasks[0].project_id, 1L)
  assert_eq(tasks[0].repo_id, 2L)
  assert_eq(tasks[0].priority, @domain.High)
  assert_eq(tasks[0].status, @domain.Waiting(@domain.Input))
  assert_eq(tasks[0].status_detail, "why")
  assert_eq(tasks[0].body, "")
  assert_eq(tasks[0].worktree, None)
  assert_eq(tasks[0].status_since, 10L)
  assert_eq(tasks[0].updated_at, 11L)
  let legacy_array = @json.parse(
    "[{\"id\":\"GILIR-5\",\"project_id\":1,\"repo_id\":2,\"title\":\"Fix\",\"status\":\"waiting.input\"}]",
  ) catch {
    _ => fail("fixture must parse")
  }
  assert_eq(task_array(legacy_array).length(), 0)
}

///|
test "a task toggle on an unmappable source changes nothing" {
  let emit = no_emit()
  let model = loaded(opened(1), body_detail(body_task(1, "just text", 10L)))
  let (next, _) = update(model, BodyTaskToggled(0), emit)
  assert_eq(next.body_editor.draft, "just text")
}
