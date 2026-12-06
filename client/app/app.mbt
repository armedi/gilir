///|
/// Gilir dashboard: pure Elm/TEA updates, typed protocol over HTTP, and a
/// Rabbitа view tree that reuses the project's CSS class names.
using @domain {
  type Task,
  type TaskId,
  type TaskStatus,
  type TaskDetail,
  type Project,
  type Repo,
  type Activity,
  type Session,
  type Comment,
  type Priority,
  format_time,
}

///|
using @html {
  type Html,
  div,
  span,
  h1,
  h2,
  h3,
  p,
  button,
  input,
  textarea,
  ul,
  li,
  a,
  header,
  section,
  aside,
  strong,
  text,
  select,
  option,
  label,
  time,
  form,
  footer,
  main_,
}

///|
pub impl Eq for Model with fn equal(_self, _other) {
  false
}

///|

/// Which half of the body composer is visible.
#derive(Eq, @debug.Debug)
pub(all) enum BodyMode {
  Write
  Preview
}

///|
/// The task body editor's state. The draft is the user's own once a keystroke
/// or a checkbox toggle pins it; polling and live updates must then leave it
/// alone until it is saved or discarded.
pub struct BodyEditor {
  task : TaskId?
  base : String
  draft : String
  error : String
  editing : Bool
  busy : Bool
  /// The draft diverges from the accepted body (or a stored draft exists).
  pinned : Bool
  /// The user actually edited the body this session. An untouched editor keeps
  /// following the accepted server body, so merely opening it never rewrites a
  /// CRLF body the textarea normalises.
  touched : Bool
  mode : BodyMode
  /// Bumped whenever the pane loads a task, so a save that resolves after
  /// leaving and returning cannot wipe a newer draft.
  generation : Int32
  /// The accepted body's `updated_at`, used to ignore a stale poll snapshot.
  base_updated_at : Int64
}

///|
pub fn empty_body_editor() -> BodyEditor {
  {
    task: None,
    base: "",
    draft: "",
    error: "",
    editing: false,
    busy: false,
    pinned: false,
    touched: false,
    mode: Write,
    generation: 0,
    base_updated_at: 0L,
  }
}

///|
pub fn BodyEditor::dirty(self : BodyEditor) -> Bool {
  self.draft != self.base
}

///|
pub struct Model {
  tasks : Array[Task]
  projects : Array[Project]
  repos : Array[Repo]
  detail : TaskDetail?
  /// The address shown, parsed from the URL. The URL is the single source of
  /// truth for the page and the selected task.
  route : Route
  /// Bumped on every route change and every detail request; a detail response
  /// applies only when it carries the current value. This is main's
  /// `cancelled`/selected-id guard: a late reply can never overwrite a newer
  /// view.
  detail_seq : Int32
  /// A canonical task id confirmed missing (`not_found`/`invalid`, or
  /// tombstoned), keyed so a different task never flashes "Task not found".
  missing : String?
  /// Whether a detail request is still outstanding. The periodic tick must not
  /// supersede it: a server slower than the tick would otherwise never deliver
  /// a detail reply, because every tick would abort the previous request.
  detail_pending : Bool
  /// Tombstones: canonical ids of tasks deleted this session. Task ids are
  /// never reused, so a tombstoned id short-circuits to "Task not found"
  /// without a request.
  deleted : Array[String]
  filter : TaskStatus?
  title : String
  body : String
  repo_text : String
  message : String
  error : String
  busy : Bool
  paused : Bool
  max_concurrency : Int32
  /// The service process's start time, from the live stream. A different value
  /// on a later frame means the server restarted, which main treats as a reset:
  /// every cursor is stale and all data must be reloaded.
  started_at : Int64
  /// The watcher's last error, from the live stream. main shows it in the
  /// header's warning state and its banner.
  watcher_error : String
  /// The live stream is down. main shows this ahead of a watcher warning, with a
  /// Retry that reconnects immediately instead of waiting out the backoff.
  live_error : String?
  /// A list read failed, keyed by which list so another list's success cannot
  /// clear it while it is still stale. Separate from `error`, which carries
  /// action notices ("select a task first") that are never retried: a notice
  /// must not start the retry timer.
  list_error : (String, String)?
  /// The queue-status read failed. main shows it as the last banner level.
  service_error : String?
  /// The open task's read failed. main shows "Live updates paused."/"Could not
  /// load this task." inside the pane, with a Retry.
  detail_error : String?
  /// The id of the last domain event the stream delivered. An event at or
  /// below it is a duplicate and does not refresh.
  last_event : Int64
  drafts : String
  comment : String
  blocker_text : String
  body_editor : BodyEditor
  /// Dispatch slots currently in use, from `service.status`. `None` while the
  /// watcher cannot read OpenCode, matching the original header which shows `-`.
  occupied : Int32?
}

///|
pub(all) enum Msg {
  Refresh
  TasksLoaded(Array[Task])
  ProjectsLoaded(Array[Project])
  ReposLoaded(Array[Repo])
  /// A service state arrived: from `service.status` or a live `service` frame.
  ServiceLoaded(LiveService)
  /// A list read failed. Carries the list's name so only that list's success
  /// clears the failure.
  ListFailed(String, String)
  /// The `service.status` read failed.
  ServiceFailed(String)
  /// A `service.update` was rejected; revert the optimistic header values.
  ServiceUpdateFailed(String, Bool, Int32)
  DetailLoaded(Int32, TaskDetail)
  DetailFailed(Int32, RpcError)
  /// The URL changed (a push/replace we made, or Back/Forward): apply the route.
  UrlChanged(String)
  /// Request a navigation to a path; the effect pushes it and reports back
  /// through `UrlChanged`.
  Navigate(String)
  SetFilter(TaskStatus?)
  TitleChanged(String)
  BodyChanged(String)
  RepoChanged(String)
  MessageChanged(String)
  CreateRequested
  /// Task creation finished; carries the created id when the reply was usable.
  Created(String?)
  BlockRequested
  UnblockRequested
  ApproveRequested
  ChangesRequested
  PauseRequested(Bool)
  ConcurrencyRequested(Int32)
  Failed(String)
  /// The live stream's connection opened.
  LiveOpened
  /// The live stream failed and will retry on its own backoff.
  LiveFailed(String)
  /// The user asked to reconnect now.
  RetryLiveRequested
  ServerEvent(String)
  /// A `service` frame: watcher state and queue settings, sent on the same
  /// stream so the header never waits for a poll.
  ServiceEvent(String)
  /// The stream's idle keepalive: a chance for a failed read to retry while no
  /// domain event is arriving.
  LiveIdle
  CommentChanged(String)
  CommentRequested
  CommentRemoveRequested(Int64)
  DependencyChanged(String)
  DependRequested
  UndependRequested
  CloseTask
  RetryRequested
  BodyEditRequested
  BodyDraftChanged(String)
  BodyModeChanged(BodyMode)
  BodyTaskToggled(Int32)
  BodyDiscardRequested
  BodySaveRequested
  BodySaved(Int32, TaskId, String, Task)
  BodySaveFailed(Int32, TaskId, String)
}

///|
/// The header's whole service state: queue settings plus watcher health, which
/// main's feed carried in one `webRevision` poll and the port carries on the
/// live stream. `started_at` is the service process's start time, the signal a
/// reconnecting dashboard uses to notice a restart.
#derive(Eq, @debug.Debug)
pub(all) struct LiveService {
  paused : Bool
  max_concurrency : Int32
  occupied : Int32?
  watcher_error : String
  started_at : Int64
}

///|
/// Decode a `service` frame (or a `service.status` result, which carries the
/// same fields). `None` means the payload was not an object, so the header keeps
/// whatever it had rather than flashing a bogus zero.
pub fn decode_live_service(value : @json.Json) -> LiveService? {
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => return None
  }
  let paused = match fields.get("paused") {
    Some(@json.Json::True) => true
    _ => false
  }
  let max_concurrency = match fields.get("max_concurrency") {
    Some(@json.Json::Number(n, ..)) => n.to_int()
    _ => 1
  }
  let occupied = match fields.get("occupied") {
    Some(@json.Json::Number(n, ..)) => Some(n.to_int())
    _ => None
  }
  let watcher_error = match fields.get("watcher_error") {
    Some(@json.Json::String(text)) => text
    _ => ""
  }
  let started_at = match fields.get("started_at") {
    Some(@json.Json::Number(n, ..)) => n.to_int64()
    _ => 0L
  }
  Some({ paused, max_concurrency, occupied, watcher_error, started_at })
}

///|
/// main's warning precedence: a live-update failure first, then the watcher's
/// own error, then a failed queue-status read. `None` means no banner.
pub fn Model::warning(self : Model) -> (String, String)? {
  match self.live_error {
    Some(error) => Some(("Live updates unavailable.", error))
    None =>
      if self.watcher_error.length() > 0 {
        Some(("OpenCode warning.", self.watcher_error))
      } else {
        match self.service_error {
          Some(error) => Some(("Queue status unavailable.", error))
          None => None
        }
      }
  }
}

///|
/// Apply a service snapshot to the model. A changed `started_at` means the
/// server restarted: every cursor is stale, so the event cursor resets and the
/// data reloads (main's `reset` branch when `started_at` changes). A snapshot
/// without a start time (`service.status` does not carry one) keeps the one a
/// `service` frame already established, so a poll cannot erase the restart
/// baseline.
pub fn Model::apply_service(self : Model, view : LiveService) -> Model {
  let restarted = self.started_at != 0L &&
    view.started_at != 0L &&
    view.started_at != self.started_at
  {
    ..self,
    paused: view.paused,
    max_concurrency: view.max_concurrency,
    occupied: view.occupied,
    watcher_error: view.watcher_error,
    started_at: if view.started_at != 0L {
      view.started_at
    } else {
      self.started_at
    },
    last_event: if restarted { 0L } else { self.last_event },
  }
}

///|
fn field(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
fn initial() -> Model {
  {
    tasks: [],
    projects: [],
    repos: [],
    detail: None,
    route: Queue,
    detail_seq: 0,
    missing: None,
    detail_pending: false,
    deleted: [],
    filter: None,
    title: "",
    body: "",
    repo_text: storage_get("gilir.draft.repo"),
    message: "",
    error: "",
    busy: false,
    paused: false,
    max_concurrency: 1,
    started_at: 0L,
    watcher_error: "",
    live_error: None,
    list_error: None,
    service_error: None,
    detail_error: None,
    last_event: 0L,
    drafts: storage_get("gilir.draft.body"),
    comment: "",
    blocker_text: "",
    body_editor: empty_body_editor(),
    occupied: None,
  }
}

///|
pub fn Model::slots_used(self : Model) -> Int32 {
  match self.occupied {
    Some(value) => value
    None => 0
  }
}

///|
pub fn Model::selected(self : Model) -> TaskId? {
  match self.route {
    TaskPage(key) => TaskId::parse(key)
    _ => None
  }
}

///|
/// The canonical id of the task shown, even when it is above the port's
/// `TaskId` (Int32) range and therefore cannot be parsed. The page still needs
/// the id to say which task is missing.
pub fn Model::selected_key(self : Model) -> String? {
  match self.route {
    TaskPage(key) => Some(key)
    _ => None
  }
}

///|
/// Record a confirmed deletion. Task ids are never reused, so the tombstone
/// keeps a stale payload captured before the delete from replaying the row.
/// The detail sequence is bumped so any reply still in flight for the deleted
/// task is dropped rather than undoing the tombstone.
pub fn Model::forget_task(self : Model, key : String) -> Model {
  let deleted = if self.deleted.contains(key) {
    self.deleted
  } else {
    let next = self.deleted.copy()
    next.push(key)
    next
  }
  let tasks = self.tasks.filter(fn(task) { task.id.to_string() != key })
  let mut next = { ..self, deleted, tasks, detail_seq: self.detail_seq + 1 }
  if next.selected_key() == Some(key) {
    next = { ..next, detail: None, missing: Some(key), detail_pending: false }
  }
  next
}

///|
/// Change the URL, then report the resulting path through the same message a
/// Back/Forward produces, so one code path applies every route change. The
/// model itself does not change here.
fn history_cmd(
  emit : @cmd.Emit[Msg],
  path : String,
  replace~ : Bool = false,
) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(scheduler) {
    history_go(path, replace)
    scheduler.add(emit(UrlChanged(current_path())))
  })
}

///|
/// Apply a new route. Leaving or changing a task always invalidates in-flight
/// detail responses and starts a fresh body-editor generation, so a late reply
/// or a late save from an earlier visit cannot apply.
fn apply_route(
  model : Model,
  route : Route,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let base = {
    ..model,
    route,
    detail_seq: model.detail_seq + 1,
    detail: None,
    missing: None,
    detail_pending: false,
    // A pane failure belongs to the task it described; a different route must
    // not inherit it, and leaving the task must not keep it (nothing would
    // ever clear it, and it would drive the retry timer forever).
    detail_error: None,
    body_editor: {
      ..empty_body_editor(),
      generation: model.body_editor.generation + 1,
    },
  }
  request_detail(base, emit)
}

///|
/// Request the detail for the task the route shows, under a fresh seq. A
/// tombstoned id short-circuits to the not-found state without a request.
/// `force` is set when a user action or a live event asks for a fresh read even
/// though a reply is still outstanding; the plain periodic tick leaves an
/// outstanding request alone so a slow server can still answer.
fn request_detail(
  model : Model,
  emit : @cmd.Emit[Msg],
  force~ : Bool = false,
) -> (Model, @cmd.Cmd) {
  match model.selected_key() {
    Some(key) =>
      if model.deleted.contains(key) {
        (
          {
            ..model,
            detail: None,
            missing: Some(key),
            detail_pending: false,
            detail_error: None,
          },
          @rabbita.none,
        )
      } else if model.detail_pending && !force {
        (model, @rabbita.none)
      } else {
        let seq = model.detail_seq + 1
        (
          { ..model, detail_seq: seq, detail_pending: true, },
          cmd_detail(emit, key, seq),
        )
      }
    None => (model, @rabbita.none)
  }
}

///|
/// Where task creation lands: the created task's path, or the queue when the
/// reply carried no usable id. `main` replaces the composer entry with it.
pub fn created_path(id : String?) -> String? {
  match id {
    Some(key) =>
      match canonical_task_id(key) {
        Some(canonical) => Some(task_path(canonical))
        None => Some("/")
      }
    None => Some("/")
  }
}

///|
fn task_array(value : @json.Json) -> Array[Task] {
  let items : Array[Task] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        let task = @protocol.task_from_json(entry) catch { _ => continue }
        items.push(task)
      }
    _ => ()
  }
  items
}

///|
fn project_array(value : @json.Json) -> Array[Project] {
  let items : Array[Project] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        let project = @protocol.project_from_json(entry) catch { _ => continue }
        items.push(project)
      }
    _ => ()
  }
  items
}

///|
fn repo_array(value : @json.Json) -> Array[Repo] {
  let items : Array[Repo] = []
  match value {
    @json.Json::Array(entries) =>
      for entry in entries {
        let repo = @protocol.repo_from_json(entry) catch { _ => continue }
        items.push(repo)
      }
    _ => ()
  }
  items
}

///|
fn cmd_load(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  // Each list request owns its slot, so a poll supersedes the previous poll of
  // the same list instead of racing it.
  let tasks = rpc_cmd(
    "task.list",
    @json.Json::object({}),
    slot="task.list",
    fn(result) {
      match result {
        Ok(value) => emit(TasksLoaded(task_array(value)))
        Err(error) => emit(ListFailed("tasks", error.message))
      }
    },
  )
  let projects = rpc_cmd(
    "project.list",
    @json.Json::object({}),
    slot="project.list",
    fn(result) {
      match result {
        Ok(value) => emit(ProjectsLoaded(project_array(value)))
        Err(error) => emit(ListFailed("projects", error.message))
      }
    },
  )
  let repos = rpc_cmd(
    "repo.list",
    @json.Json::object({}),
    slot="repo.list",
    fn(result) {
      match result {
        Ok(value) => emit(ReposLoaded(repo_array(value)))
        Err(error) => emit(ListFailed("repos", error.message))
      }
    },
  )
  let status = rpc_cmd(
    "service.status",
    @json.Json::object({}),
    slot="service.status",
    fn(result) {
      match result {
        Ok(value) =>
          match decode_live_service(value) {
            Some(view) => emit(ServiceLoaded(view))
            None => @rabbita.none
          }
        // main keeps a failed queue-status read separate from the header
        // notice so it can show "Queue status unavailable." ahead of nothing.
        Err(error) => emit(ServiceFailed(error.message))
      }
    },
  )
  @rabbita.batch([tasks, projects, repos, status])
}

///|
/// Decode a `task.show` result. The wire result is the detail object; keep the
/// remaining payload as the activity feed.
fn decode_detail(value : @json.Json) -> TaskDetail? {
  try {
    let task = @protocol.task_from_json(field(value, "task").unwrap_or(@json.null))
    // The wire carries the blocker list; dropping it made every task claim
    // "no blockers" in the detail pane.
    let blockers : Array[TaskId] = []
    match field(value, "blockers") {
      Some(@json.Json::Array(items)) =>
        for item in items {
          match item {
            @json.Json::String(text) =>
              match TaskId::parse(text) {
                Some(id) => blockers.push(id)
                None => ()
              }
            _ => ()
          }
        }
      _ => ()
    }
    let sessions : Array[Session] = []
    let activity : Array[Activity] = []
    match field(value, "activity") {
      Some(@json.Json::Array(items)) =>
        for item in items {
          let entry = @protocol.activity_from_json(item) catch { _ => continue }
          activity.push(entry)
        }
      _ => ()
    }
    let comments : Array[Comment] = []
    match field(value, "comments") {
      Some(@json.Json::Array(items)) =>
        for item in items {
          let entry = @protocol.comment_from_json(item) catch { _ => continue }
          comments.push(entry)
        }
      _ => ()
    }
    let parsed : TaskDetail = {
      task,
      blockers,
      sessions,
      attempt: None,
      activity,
      comments,
    }
    Some(parsed)
  } catch {
    _ => None
  }
}

///|
/// Request one task's detail under `seq`. The reply carries the seq so a stale
/// response cannot be applied; the `task.show` slot means a newer request
/// aborts this one at the transport.
fn cmd_detail(
  emit : @cmd.Emit[Msg],
  key : String,
  seq : Int32,
) -> @cmd.Cmd {
  rpc_cmd(
    "task.show",
    @json.Json::object({ "id": @json.Json::string(key) }),
    slot="task.show",
    fn(result) {
      match result {
        Ok(value) =>
          match decode_detail(value) {
            Some(detail) => emit(DetailLoaded(seq, detail))
            None =>
              emit(
                DetailFailed(seq, {
                  code: "invalid_response",
                  message: "The task details were not returned.",
                  status: 200,
                }),
              )
          }
        Err(error) => emit(DetailFailed(seq, error))
      }
    },
  )
}

///|
fn cmd_action(
  emit : @cmd.Emit[Msg],
  command : String,
  args : @json.Json,
  done : Msg,
) -> @cmd.Cmd {
  // Writes are never superseded: no slot.
  rpc_cmd(
    command,
    args,
    fn(result) {
      match result {
        // `done` callers already ask for a refresh, so only refresh here when
        // the message is a completion marker that does not.
        Ok(_) => emit(done)
        Err(error) => emit(Failed(error.message))
      }
    },
  )
}

///|
/// A `service.update` that puts the header strip back when the request fails.
/// The optimistic pause/concurrency value is only a preview: a rejection must
/// not leave a pause or limit on screen that the server never accepted.
fn service_update_cmd(
  emit : @cmd.Emit[Msg],
  args : @json.Json,
  previous_paused : Bool,
  previous_max : Int32,
) -> @cmd.Cmd {
  rpc_cmd(
    "service.update",
    args,
    fn(result) {
      match result {
        Ok(_) => emit(Refresh)
        Err(error) => emit(ServiceUpdateFailed(
          error.message,
          previous_paused,
          previous_max,
        ))
      }
    },
  )
}

///|
/// Drop the list failure only when the list that failed has now succeeded;
/// another list recovering first must not hide a stale one.
fn clear_list_error(model : Model, name : String) -> (String, String)? {
  match model.list_error {
    Some((failed, _)) if failed == name => None
    other => other
  }
}

///|
/// Whether a *read* is broken and worth retrying. An action notice in `error`
/// ("select a task first") is not a read failure and must not keep the retry
/// timer alive; only the list, queue-status and detail reads count.
pub fn Model::read_failed(self : Model) -> Bool {
  self.list_error is Some(_) ||
  self.service_error is Some(_) ||
  self.detail_error is Some(_)
}

///|
/// Retry the reads that failed, so a transient failure recovers on the next
/// idle or reconnect without waiting for an unrelated mutation. Nothing is
/// forced: an outstanding read is left to finish.
fn reload_failed(model : Model, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  if !model.read_failed() {
    return (model, @rabbita.none)
  }
  let (base, detail) = request_detail(model, emit)
  (base, @rabbita.batch([cmd_load(emit), detail]))
}

///|
/// Load the body editor for a task. A stored draft that matches the saved body
/// carries no information and is dropped; a different one surfaces in view mode
/// with the unsaved bar, so returning to a task is not a mode switch.
fn load_body_editor(
  editor : BodyEditor,
  task : Task,
) -> BodyEditor {
  let key = body_draft_key(task.id)
  let base = task.body
  let stored = storage_get_opt(key)
  let has_draft = match stored {
    Some(value) => value != base
    None => false
  }
  match stored {
    Some(value) =>
      if value == base {
        storage_remove(key)
      }
    None => ()
  }
  {
    task: Some(task.id),
    base,
    draft: if has_draft {
      match stored {
        Some(value) => value
        None => base
      }
    } else {
      base
    },
    error: "",
    editing: false,
    busy: false,
    pinned: has_draft,
    touched: false,
    mode: Write,
    generation: editor.generation + 1,
    base_updated_at: task.updated_at,
  }
}

///|
fn body_draft_key(id : TaskId) -> String {
  "gilir.draft.v2.task-body." + id.to_string()
}

///|
/// Follow live updates into the draft without ever overwriting the user's own
/// work. A pinned draft that now matches the server body is dropped.
fn follow_body(
  editor : BodyEditor,
  task : Task,
) -> BodyEditor {
  // A poll that predates the accepted baseline says nothing new.
  if task.updated_at < editor.base_updated_at {
    return editor
  }
  let incoming = task.body
  if editor.pinned {
    if editor.draft == incoming {
      match editor.task {
        Some(id) => storage_remove(body_draft_key(id))
        None => ()
      }
      {
        ..editor,
        base: incoming,
        draft: incoming,
        pinned: false,
        touched: false,
        base_updated_at: task.updated_at,
      }
    } else {
      { ..editor, base: incoming, base_updated_at: task.updated_at }
    }
  } else if !editor.editing || !editor.touched {
    {
      ..editor,
      base: incoming,
      draft: incoming,
      base_updated_at: task.updated_at,
    }
  } else {
    { ..editor, base: incoming, base_updated_at: task.updated_at }
  }
}

///|
/// Record an edit to the draft. The draft is the user's own whenever it diverges
/// from the accepted body, and the stored draft follows it.
fn update_body_draft(editor : BodyEditor, value : String) -> BodyEditor {
  let changed = value != editor.base
  match editor.task {
    Some(id) =>
      if changed {
        storage_set(body_draft_key(id), value)
      } else {
        storage_remove(body_draft_key(id))
      }
    None => ()
  }
  {
    ..editor,
    draft: value,
    error: "",
    pinned: changed,
    touched: editor.touched || changed,
  }
}

///|
fn discard_body(editor : BodyEditor) -> BodyEditor {
  match editor.task {
    Some(id) => storage_remove(body_draft_key(id))
    None => ()
  }
  {
    ..editor,
    draft: editor.base,
    error: "",
    editing: false,
    busy: false,
    pinned: false,
    touched: false,
    mode: Write,
  }
}

///|
fn body_save_cmd(
  emit : @cmd.Emit[Msg],
  id : TaskId,
  generation : Int32,
  submitted : String,
) -> @cmd.Cmd {
  rpc_cmd(
    "task.update",
    @json.Json::object({
      "id": @json.Json::string(id.to_string()),
      "body": @json.Json::string(submitted),
    }),
    fn(result) {
      match result {
        Ok(value) => {
          let task = @protocol.task_from_json(value) catch {
            _ => return emit(BodySaveFailed(generation, id, "cannot decode the saved task"))
          }
          emit(BodySaved(generation, id, submitted, task))
        }
        Err(error) => emit(BodySaveFailed(generation, id, error.message))
      }
    },
  )
}

///|
fn update(model : Model, msg : Msg, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  match msg {
    Refresh => {
      // One refresh path: lists plus the open detail, whichever triggered it.
      let base = {
        ..model,
        busy: true,
        error: "",
        list_error: None,
        service_error: None,
        detail_error: None,
      }
      let (base, detail) = request_detail(base, emit, force=true)
      (base, @rabbita.batch([cmd_load(emit), detail]))
    }
    TasksLoaded(tasks) => {
      // Tombstoned ids never come back, whatever a pre-delete payload says.
      let tasks = if model.deleted.length() == 0 {
        tasks
      } else {
        tasks.filter(fn(task) { !model.deleted.contains(task.id.to_string()) })
      }
      (
        { ..model, tasks, busy: false, list_error: clear_list_error(model, "tasks") },
        @rabbita.none,
      )
    }
    ProjectsLoaded(projects) => (
      { ..model, projects, list_error: clear_list_error(model, "projects") },
      @rabbita.none,
    )
    ReposLoaded(repos) => (
      { ..model, repos, list_error: clear_list_error(model, "repos") },
      @rabbita.none,
    )
    ListFailed(name, message) => (
      { ..model, list_error: Some((name, error_text(message))) },
      @rabbita.none,
    )
    ServiceLoaded(view) => (
      { ..model.apply_service(view), service_error: None },
      @rabbita.none,
    )
    ServiceFailed(message) => (
      { ..model, service_error: Some(error_text(message)) },
      @rabbita.none,
    )
    ServiceUpdateFailed(message, previous_paused, previous_max) => (
      {
        ..model,
        paused: previous_paused,
        max_concurrency: previous_max,
        error: error_text(message),
      },
      @rabbita.none,
    )
    DetailLoaded(seq, detail) => {
      // A response is stale when a newer route or request has moved on, or when
      // it describes a different task than the URL. Either way it is dropped. A
      // task deleted while its reply was in flight is also definitive: the
      // tombstone wins over any pre-deletion snapshot.
      let current = model.selected_key()
      guard seq == model.detail_seq &&
        current is Some(key) &&
        detail.task.id.to_string() == key &&
        !model.deleted.contains(key) else {
        return (model, @rabbita.none)
      }
      // A poll that predates the body editor's baseline would flash the old body
      // back over a newer one; drop the whole snapshot, not just the draft, so
      // the pane and the editor never disagree.
      let stale = match model.body_editor.task {
        Some(loaded) =>
          loaded == detail.task.id &&
          detail.task.updated_at < model.body_editor.base_updated_at
        None => false
      }
      if stale {
        return (model, @rabbita.none)
      }
      let editor = match model.body_editor.task {
        Some(loaded) =>
          if loaded == detail.task.id {
            follow_body(model.body_editor, detail.task)
          } else {
            load_body_editor(model.body_editor, detail.task)
          }
        None => load_body_editor(model.body_editor, detail.task)
      }
      (
        {
          ..model,
          detail: Some(detail),
          missing: None,
          detail_pending: false,
          detail_error: None,
          busy: false,
          body_editor: editor,
        },
        @rabbita.none,
      )
    }
    DetailFailed(seq, error) => {
      let current = model.selected_key()
      guard seq == model.detail_seq && current is Some(key) else {
        return (model, @rabbita.none)
      }
      // A task that is gone is definitive: keep the URL and show the not-found
      // page rather than a generic banner.
      if error.code == "not_found" || error.code == "invalid" {
        (
          {
            ..model,
            detail: None,
            missing: Some(key),
            error: "",
            detail_error: None,
            busy: false,
            detail_pending: false,
          },
          @rabbita.none,
        )
      } else {
        // Other failures leave any detail in place and show main's pane banner
        // ("Live updates paused."/"Could not load this task.") with a Retry,
        // rather than a header notice the pane cannot retry.
        (
          {
            ..model,
            detail_error: Some(error_text(error.message)),
            busy: false,
            detail_pending: false,
          },
          @rabbita.none,
        )
      }
    }
    UrlChanged(path) => {
      let route = parse_route(path)
      // Idempotent: a hash-only popstate or a repeat event for the shown route
      // changes nothing, so `UrlChanged` can never push and loop.
      if route == model.route {
        (model, @rabbita.none)
      } else {
        apply_route(model, route, emit)
      }
    }
    Navigate(path) =>
      match nav_target(model.route, path) {
        Some(target) => (model, history_cmd(emit, target))
        None => (model, @rabbita.none)
      }
    SetFilter(filter) => ({ ..model, filter, }, @rabbita.none)
    CloseTask => update(model, Navigate("/"), emit)
    RetryRequested =>
      match model.selected() {
        Some(id) =>
          (
            { ..model, busy: true, },
            cmd_action(
              emit,
              "task.update",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "status": @json.Json::string("todo"),
              }),
              Refresh,
            ),
          )
        None => ({ ..model, error: "select a task first" }, @rabbita.none)
      }
    TitleChanged(value) => ({ ..model, title: value, }, @rabbita.none)
    BodyChanged(value) => {
      storage_set("gilir.draft.body", value)
      ({ ..model, body: value, drafts: value, }, @rabbita.none)
    }
    RepoChanged(value) => {
      storage_set("gilir.draft.repo", value)
      ({ ..model, repo_text: value, }, @rabbita.none)
    }
    MessageChanged(value) => ({ ..model, message: value, }, @rabbita.none)
    CreateRequested => {
      let repo_id = @string.parse_int(model.repo_text) catch { _ => 0 }
      if model.title.trim().length() == 0 || repo_id <= 0 {
        (
          { ..model, error: "title and repository are required", },
          @rabbita.none,
        )
      } else {
        (
          { ..model, busy: true, error: "", },
          rpc_cmd(
            "task.create",
            @json.Json::object({
              "title": @json.Json::string(model.title),
              "body": @json.Json::string(model.body),
              "repo_id": @json.Json::number(repo_id.to_double()),
            }),
            fn(result) {
              match result {
                Ok(value) => {
                  let created : Task? = try {
                    Some(@protocol.task_from_json(value))
                  } catch {
                    _ => None
                  }
                  match created {
                    Some(task) => emit(Created(Some(task.id.to_string())))
                    None => emit(Created(None))
                  }
                }
                Err(error) => emit(Failed(error.message))
              }
            },
          ),
        )
      }
    }
    Created(id) => {
      // The write may resolve after the user navigated away (cancel, Back). Only
      // take them to the result when the composer is still the current page;
      // otherwise the create must not replace the entry they chose. The composer
      // state is cleared either way, so a later visit starts fresh.
      let cleared = { ..model, title: "", body: "", comment: "", busy: false }
      if model.route != NewTask {
        (cleared, cmd_load(emit))
      } else {
        let path = match created_path(id) {
          Some(path) => path
          None => "/"
        }
        // Replace the composer entry so Back cannot reopen a submitted form.
        (cleared, @rabbita.batch([cmd_load(emit), history_cmd(emit, path, replace=true)]))
      }
    }
    BlockRequested =>
      match (model.selected(), model.message.trim().length()) {
        (Some(id), n) if n > 0 =>
          (
            { ..model, busy: true, },
            cmd_action(
              emit,
              "task.block",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "message": @json.Json::string(model.message),
              }),
              Refresh,
            ),
          )
        _ =>
          (
            { ..model, error: "select a task and enter a block message", },
            @rabbita.none,
          )
      }
    UnblockRequested =>
      match model.selected() {
        Some(id) =>
          (
            { ..model, busy: true, },
            cmd_action(
              emit,
              "task.unblock",
              @json.Json::object({ "id": @json.Json::string(id.to_string()) }),
              Refresh,
            ),
          )
        None => ({ ..model, error: "select a task first", }, @rabbita.none)
      }
    ApproveRequested =>
      match model.selected() {
        Some(id) =>
          (
            { ..model, busy: true, },
            cmd_action(
              emit,
              "task.review",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "approve": @json.Json::boolean(true),
              }),
              Refresh,
            ),
          )
        None => ({ ..model, error: "select a task first", }, @rabbita.none)
      }
    ChangesRequested =>
      match model.selected() {
        Some(id) =>
          if model.message.trim().length() == 0 {
            ({ ..model, error: "a review message is required", }, @rabbita.none)
          } else {
            (
              { ..model, busy: true, },
              cmd_action(
                emit,
                "task.review",
                @json.Json::object({
                  "id": @json.Json::string(id.to_string()),
                  "approve": @json.Json::boolean(false),
                  "message": @json.Json::string(model.message),
                }),
                Refresh,
              ),
            )
          }
        None => ({ ..model, error: "select a task first", }, @rabbita.none)
      }
    PauseRequested(paused) =>
      // Carry the previous state so a rejected change can put the strip back
      // instead of leaving it showing a pause that never happened.
      (
        { ..model, paused },
        service_update_cmd(
          emit,
          @json.Json::object({ "paused": @json.Json::boolean(paused) }),
          model.paused,
          model.max_concurrency,
        ),
      )
    ConcurrencyRequested(value) =>
      (
        { ..model, max_concurrency: value },
        service_update_cmd(
          emit,
          @json.Json::object({
            "max_concurrency": @json.Json::number(value.to_double()),
          }),
          model.paused,
          model.max_concurrency,
        ),
      )
    Failed(message) =>
      ({ ..model, busy: false, error: error_text(message), }, @rabbita.none)
    LiveOpened => {
      // A (re)connected stream starts at the live edge, so changes that landed
      // while it was down would never be delivered. Reload once on every open:
      // the server fixes the cursor before it sends headers, so this closes the
      // gap main closed by comparing `after` with the fresh revision.
      let (base, detail) = request_detail({ ..model, live_error: None }, emit, force=true)
      ({ ..base, service_error: None }, @rabbita.batch([cmd_load(emit), detail]))
    }
    LiveFailed(message) => (
      // The stream reconnects on its own 1 s -> 15 s backoff. The banner offers
      // an immediate Retry rather than waiting out the delay.
      { ..model, live_error: Some(error_text(message)) },
      @rabbita.none,
    )
    RetryLiveRequested => (
      model,
      @cmd.effect(fn() noraise { retry_events() }),
    )
    LiveIdle => {
      // A keepalive is main's 25 s poll tick: retry whatever failed while the
      // stream had nothing new to deliver, so a single failed read does not
      // stay broken until the next mutation.
      reload_failed(model, emit)
    }
    ServiceEvent(text) => {
      let parsed = @json.parse(text) catch { _ => @json.null }
      match decode_live_service(parsed) {
        Some(view) => {
          // A restart invalidates every cursor, so reload lists and the open
          // detail even when no event id advances.
          let restarted = model.started_at != 0L &&
            view.started_at != 0L &&
            view.started_at != model.started_at
          // A frame proves the queue status is readable again.
          let base = { ..model.apply_service(view), service_error: None }
          if restarted {
            // A restart on a different database has lower event ids, so drop
            // the bridge's cursor too or the stream would stay silent. The
            // effect keeps `update` pure.
            let (base, detail) = request_detail(base, emit, force=true)
            (
              base,
              @rabbita.batch([
                @cmd.effect(fn() noraise { reset_events_cursor() }),
                cmd_load(emit),
                detail,
              ]),
            )
          } else {
            (base, @rabbita.none)
          }
        }
        None => (model, @rabbita.none)
      }
    }
    CommentChanged(value) => ({ ..model, comment: value, }, @rabbita.none)
    DependencyChanged(value) =>
      ({ ..model, blocker_text: value, }, @rabbita.none)
    CommentRequested =>
      match (model.selected(), model.comment.trim().length()) {
        (Some(id), n) if n > 0 =>
          (
            { ..model, comment: "", },
            cmd_action(
              emit,
              "task.comment",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "message": @json.Json::string(model.comment),
              }),
              Refresh,
            ),
          )
        _ =>
          (
            { ..model, error: "select a task and write a comment", },
            @rabbita.none,
          )
      }
    CommentRemoveRequested(comment_id) =>
      match model.selected() {
        Some(id) =>
          (
            model,
            cmd_action(
              emit,
              "task.comment.remove",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "comment_id": @json.Json::number(comment_id.to_double()),
              }),
              Refresh,
            ),
          )
        None => ({ ..model, error: "select a task first", }, @rabbita.none)
      }
    DependRequested =>
      match (model.selected(), TaskId::parse(model.blocker_text)) {
        (Some(id), Some(blocker)) =>
          (
            { ..model, blocker_text: "", },
            cmd_action(
              emit,
              "task.depend",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "blocker_id": @json.Json::string(blocker.to_string()),
                "present": @json.Json::boolean(true),
              }),
              Refresh,
            ),
          )
        _ =>
          (
            { ..model, error: "enter a blocker task id like GILIR-2", },
            @rabbita.none,
          )
      }
    UndependRequested =>
      match (model.selected(), TaskId::parse(model.blocker_text)) {
        (Some(id), Some(blocker)) =>
          (
            { ..model, blocker_text: "", },
            cmd_action(
              emit,
              "task.depend",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                "blocker_id": @json.Json::string(blocker.to_string()),
                "present": @json.Json::boolean(false),
              }),
              Refresh,
            ),
          )
        _ =>
          (
            { ..model, error: "enter a blocker task id like GILIR-2", },
            @rabbita.none,
          )
      }
    BodyEditRequested =>
      if model.body_editor.busy {
        (model, @rabbita.none)
      } else {
        focus_body_editor()
        (
          {
            ..model,
            body_editor: {
              ..model.body_editor,
              editing: true,
              mode: Write,
              error: "",
            },
          },
          @rabbita.none,
        )
      }
    BodyDraftChanged(value) =>
      // A draft edit is always recorded, even while a save is in flight: the
      // textarea is disabled then, but a programmatic or racing input event must
      // not be dropped. `BodySaved` below keeps such a newer draft.
      (
        {
          ..model,
          body_editor: update_body_draft(model.body_editor, value),
        },
        @rabbita.none,
      )
    BodyModeChanged(mode) =>
      (
        { ..model, body_editor: { ..model.body_editor, mode, } },
        @rabbita.none,
      )
    BodyTaskToggled(index) => {
      // A checkbox click edits the draft only, never the server: saving stays an
      // explicit action, surfaced behind the unsaved bar.
      if model.body_editor.busy || model.body_editor.editing {
        (model, @rabbita.none)
      } else {
        let next = @markdown.toggle_task(model.body_editor.draft, index)
        if next == model.body_editor.draft {
          (model, @rabbita.none)
        } else {
          (
            {
              ..model,
              body_editor: update_body_draft(model.body_editor, next),
            },
            @rabbita.none,
          )
        }
      }
    }
    BodyDiscardRequested =>
      if model.body_editor.busy {
        (model, @rabbita.none)
      } else {
        (
          { ..model, body_editor: discard_body(model.body_editor), },
          @rabbita.none,
        )
      }
    BodySaveRequested =>
      match (model.detail, model.body_editor.task) {
        (Some(detail), Some(loaded)) if !model.body_editor.busy && detail.task.id == loaded => {
          // An unchanged draft sends no request, which also keeps an untouched
          // editor from rewriting a CRLF body the textarea normalises.
          if !model.body_editor.dirty() {
            (
              { ..model, body_editor: discard_body(model.body_editor), },
              @rabbita.none,
            )
          } else {
            let submitted = model.body_editor.draft
            let generation = model.body_editor.generation
            (
              {
                ..model,
                body_editor: {
                  ..model.body_editor,
                  busy: true,
                  error: "",
                },
              },
              body_save_cmd(emit, detail.task.id, generation, submitted),
            )
          }
        }
        _ => (model, @rabbita.none)
      }
    BodySaved(generation, id, submitted, task) =>
      // Only the load that started this save may apply its result; leaving and
      // returning to the same task bumps the generation.
      if generation != model.body_editor.generation ||
        model.body_editor.task != Some(id) {
        (model, @rabbita.none)
      } else {
        let key = body_draft_key(id)
        match storage_get_opt(key) {
          Some(stored) =>
            if stored == submitted {
              storage_remove(key)
            }
          None => ()
        }
        let accepted = task.body
        // If the user changed the draft while the save was in flight, keep that
        // newer draft pinned instead of discarding it. Only the baseline and the
        // generation move; the editor stays open behind the unsaved bar.
        let still_current = model.body_editor.draft == submitted
        let editor = if still_current {
          {
            ..model.body_editor,
            base: accepted,
            draft: accepted,
            busy: false,
            editing: false,
            pinned: false,
            touched: false,
            mode: Write,
            error: "",
            base_updated_at: task.updated_at,
          }
        } else {
          {
            ..model.body_editor,
            base: accepted,
            busy: false,
            pinned: true,
            touched: true,
            error: "",
            base_updated_at: task.updated_at,
          }
        }
        (
          {
            ..model,
            detail: match model.detail {
              Some(detail) =>
                if detail.task.id == id {
                  Some({ ..detail, task, })
                } else {
                  Some(detail)
                }
              None => model.detail
            },
            body_editor: editor,
          },
          @rabbita.none,
        )
      }
    BodySaveFailed(generation, id, message) =>
      if generation != model.body_editor.generation ||
        model.body_editor.task != Some(id) {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            body_editor: {
              ..model.body_editor,
              busy: false,
              error: message,
            },
          },
          @rabbita.none,
        )
      }
    ServerEvent(text) => {
      let parsed = @json.parse(text) catch { _ => @json.null }
      let id = match parsed {
        @json.Json::Object(fields) =>
          match fields.get("id") {
            Some(@json.Json::Number(n, ..)) => n.to_int64()
            _ => model.last_event
          }
        _ => model.last_event
      }
      if id > model.last_event {
        let base = { ..model, last_event: id, }
        let (base, detail) = request_detail(base, emit, force=true)
        (base, @rabbita.batch([cmd_load(emit), detail]))
      } else {
        (model, @rabbita.none)
      }
    }
  }
}

///|
fn subscriptions(model : Model, emit : @cmd.Emit[Msg]) -> @sub.Sub {
  // The live stream carries domain events and the service state, reconnects
  // with main's backoff and pauses while the tab is hidden. There is no
  // unconditional polling timer: the only timer exists while a read has
  // failed, and it retries that read on the same cadence as main's poll, so a
  // transient error recovers without waiting for the next mutation.
  let failed = model.read_failed()
  let retry : Array[@sub.Sub] = if failed {
    [@sub.every(RETRY_FAILED_MS, emit(LiveIdle))]
  } else {
    []
  }
  @sub.batch([
    start_events(emit),
    start_history(emit),
    start_body_clicks(emit),
    start_body_keys(emit),
    @sub.batch(retry),
  ])
}

///|
/// Cadence for retrying a failed read while the stream has nothing to deliver.
/// main's dashboard retried a failed pane on every `web.changes` response, at
/// least every 25 s; the keepalive is that signal here.
const RETRY_FAILED_MS : Int32 = 5000

///|
/// Back/Forward. Rabbita's own `on_url_changed` is not used because it parses
/// the URL with `@url`, which splits the authority on `":"` and so fails on the
/// IPv6 literal hosts Gilir can serve on; a pathname read has no such problem.
fn start_history(emit : @cmd.Emit[Msg]) -> @sub.Sub {
  @sub.custom_sub(
    "history",
    @sub.Global,
    (NoEventPayload : Error),
    @sub.SubLoader(fn(_payload, scheduler) {
      let _ = bind_popstate(fn() {
        scheduler.add(emit(UrlChanged(current_path())))
      })
      Some({ unload: fn(_scheduler) { () }, update_tagger: fn(_error) { () }, })
    }),
  )
}

///|
/// Cmd/Ctrl+Enter saves the body and Esc discards it. The handler lives in JS
/// so it can skip IME composition, which owns the keyboard until it commits.
fn start_body_keys(emit : @cmd.Emit[Msg]) -> @sub.Sub {
  @sub.custom_sub(
    "body-keys",
    @sub.Global,
    (NoEventPayload : Error),
    @sub.SubLoader(fn(_payload, scheduler) {
      let _ = bind_body_keys(
        fn() { scheduler.add(emit(BodySaveRequested)) },
        fn() { scheduler.add(emit(BodyDiscardRequested)) },
      )
      Some({ unload: fn(_scheduler) { () }, update_tagger: fn(_error) { () }, })
    }),
  )
}

///|
/// Delegated clicks on the rendered task body: a task checkbox toggles the
/// draft, and the Copy button is handled in JS. Delegation survives the
/// re-render a toggle causes.
fn start_body_clicks(emit : @cmd.Emit[Msg]) -> @sub.Sub {
  @sub.custom_sub(
    "body-clicks",
    @sub.Global,
    (NoEventPayload : Error),
    @sub.SubLoader(fn(_payload, scheduler) {
      let _ = bind_body_clicks(fn(index) {
        scheduler.add(emit(BodyTaskToggled(index)))
      })
      Some({ unload: fn(_scheduler) { () }, update_tagger: fn(_error) { () }, })
    }),
  )
}

///|
fn start_events(emit : @cmd.Emit[Msg]) -> @sub.Sub {
  @sub.custom_sub(
    "events",
    @sub.Global,
    (NoEventPayload : Error),
    @sub.SubLoader(fn(_payload, scheduler) {
      // `emit` only builds a Cmd; a subscription must schedule it, otherwise
      // the message is dropped and the dashboard never refreshes.
      subscribe_events(
        fn(text) { scheduler.add(emit(ServerEvent(text))) },
        fn(text) { scheduler.add(emit(ServiceEvent(text))) },
        fn() { scheduler.add(emit(LiveOpened)) },
        fn(message) { scheduler.add(emit(LiveFailed(message))) },
      )
      Some({ unload: fn(_scheduler) { unsubscribe_events() }, update_tagger: fn(_error) { () }, })
    }),
  )
}

///|
fn app() -> @rabbita.Val[Html] {
  let (model, emit) = @rabbita.create_state_with_init(
    init=fn(emit) {
      // A direct load or refresh restores the view from the URL.
      let (model, detail) = apply_route(initial(), parse_route(current_path()), emit)
      (model, @rabbita.batch([cmd_load(emit), detail]))
    },
    update~,
    subscriptions~,
  )
  model.view(fn(model) { main_view(model, emit) })
}

///|
fn main {
  @rabbita.new(app).mount("app")
}
