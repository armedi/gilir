///|
/// Gilir dashboard: pure Elm/TEA updates, typed protocol over HTTP, and a
/// Rabbitа view tree that reuses the project's CSS class names.
using @domain {
  type Task,
  type TaskId,
  type TaskStatus,
  type TaskDetail,
  type DispatchAttempt,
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
  ol,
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
/// Which composer action is in flight. main keeps one `actionBusy` signal for
/// all of them so labels and disabled states stay mutually exclusive.
#derive(Eq, @debug.Debug)
pub(all) enum Action {
  SendComment
  BlockTask
  AskChanges
  ApproveTask
  UnblockTask
  MoveTask
}

///|
/// The two modes a comment row can be in. main keeps them in a per-row signal;
/// the port keeps one editor per comment id in the model.
#derive(Eq, @debug.Debug)
pub(all) enum CommentMode {
  EditComment
  RemoveComment
}

///|
pub struct CommentEditor {
  comment_id : Int64
  mode : CommentMode
  draft : String
  busy : Bool
  error : String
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
  /// Bumped whenever the pane opens a different visit of a task (a route
  /// change). Per-task replies carry the visit they were issued in, so a late
  /// reply from an earlier visit cannot touch a fresh editor on the same task.
  visit : Int32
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
  /// The composer action in flight; `None` when the composer is idle.
  action_busy : Action?
  /// main's `commentError`: the composer's own error, shown under the form.
  composer_error : String
  /// Delete confirmation state, main's `confirmingDelete`/`deleteBusy`/
  /// `deleteError`.
  confirming_delete : Bool
  delete_busy : Bool
  delete_error : String
  /// Inline title editing, main's `editingTitle`/`titleBusy`/`titleError`.
  editing_title : Bool
  title_busy : Bool
  title_error : String
  /// Open comment row editors, keyed by comment id.
  comment_editors : Array[CommentEditor]
  blocker_text : String
  body_editor : BodyEditor
  /// The inspector's property patch in flight. main keeps one `propBusy` flag
  /// for all three selects so they disable together, plus a `propError` shown
  /// under the properties stack.
  prop_busy : Bool
  prop_error : String
  /// The inspector's blocker picker: the chosen task id, the busy blocker, and
  /// the picker's own error. main keys `blockerBusy` by blocker id (`"add"` for
  /// the form), so a remove and an add can never run at once.
  blocker_choice : String
  blocker_busy : String
  blocker_error : String
  /// The project-scoped task list for the inspector's Add-blocker picker, and
  /// its load state (main's `blockerSource`).
  blocker_tasks : Array[Task]
  blocker_loading : Bool
  blocker_loaded_for : Int64?
  /// The picker's own load failure (main's `blockerSource().error`), shown as an
  /// inline alert beside the picker.
  blocker_load_error : String
  /// Ask the next detail snapshot to reload the picker, the way main's
  /// `refreshAfterTaskChange` reloads `blockerSource` after a task write or a
  /// live change.
  blocker_reload : Bool
  /// The phone layer: `true` while the inspector is the visible pane. main's
  /// `mobileLayer()` picks `inspector` from the per-task signal; the port keeps
  /// a plain flag and clears it whenever the route changes.
  mobile_inspector : Bool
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
  CreateRequested
  /// Task creation finished; carries the created id when the reply was usable.
  Created(String?)
  /// Composer actions. Every one of them reads `model.comment` as its message.
  CommentRequested
  BlockRequested
  UnblockRequested
  ApproveRequested
  ChangesRequested
  /// `task.update {status}`: "in-review" for a timed-out idle task, "todo" to
  /// retry a failed one.
  MoveRequested(String)
  /// A composer write finished. `sent` records whether a message was included,
  /// so only a submitted message is cleared from the composer.
  ActionDone(String, Int32, Action, sent~ : Bool)
  ActionFailed(String, Int32, Action, String)
  /// Delete confirmation and the delete request itself.
  DeleteStarted
  DeleteCancelled
  DeleteConfirmed
  DeleteDone(String, Int32)
  DeleteFailed(String, Int32, String)
  /// Inline title editing. The raw editor text is read from the DOM.
  TitleEditStarted
  TitleInput
  TitleSaveRequested(String)
  TitleCancelled
  TitleSaved(String, Int32, Task)
  TitleSaveFailed(String, Int32, String)
  /// Comment row editors.
  CommentEditStarted(Int64, String)
  CommentRemoveStarted(Int64)
  CommentDraftChanged(Int64, String)
  CommentEditSaveRequested(Int64)
  CommentRemoveConfirmed(Int64)
  CommentEditorClosed(Int64)
  /// A comment mutation finished; `comment` is the edited row, or none after a
  /// removal.
  CommentMutated(String, Int32, Int64, Comment?)
  CommentMutationFailed(String, Int32, Int64, String)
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
  DependencyChanged(String)
  DependRequested
  UndependRequested
  /// Inspector: patch a property (`status`, `priority`, `repo_id`) through
  /// `task.update`. The name is what main's notice says on success.
  PropertyChanged(String, String)
  /// The inspector's property patch succeeded; carries the task it patched and
  /// the acknowledged values so the selects move before the refresh lands.
  /// (main also shows a notice; notices are GILIR-32's surface.)
  PropertySaved(TaskId, TaskStatus?, Priority?, Int64?)
  PropertyFailed(TaskId, String)
  /// The inspector's blocker picker selection.
  BlockerChoiceChanged(String)
  /// Add the selected task as a blocker (main's `addBlocker`).
  BlockerAddRequested
  /// Remove `task.depend {present:false}` for one blocker id.
  BlockerRemoveRequested(TaskId)
  /// A `task.depend` write finished; carries the task it patched. `removed` is
  /// the blocker id that left the list, or `None` after an add (main's notice is
  /// GILIR-32's surface).
  BlockerWritten(TaskId, TaskId?)
  BlockerWriteFailed(TaskId, String)
  /// The blocker picker's project-scoped task list arrived, or failed.
  BlockerTasksLoaded(Int64, Array[Task])
  BlockerTasksFailed(Int64, String)
  /// The phone layer switch: show the inspector, or go back to the task.
  OpenMobileInspector
  CloseMobileInspector
  CloseTask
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
    visit: 0,
    detail_seq: 0,
    missing: None,
    detail_pending: false,
    deleted: [],
    filter: None,
    title: "",
    body: "",
    repo_text: storage_get("gilir.draft.repo"),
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
    action_busy: None,
    composer_error: "",
    confirming_delete: false,
    delete_busy: false,
    delete_error: "",
    editing_title: false,
    title_busy: false,
    title_error: "",
    comment_editors: [],
    blocker_text: "",
    body_editor: empty_body_editor(),
    prop_busy: false,
    prop_error: "",
    blocker_choice: "",
    blocker_busy: "",
    blocker_error: "",
    blocker_tasks: [],
    blocker_loading: false,
    blocker_loaded_for: None,
    blocker_load_error: "",
    blocker_reload: false,
    mobile_inspector: false,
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
/// Only the deleted task's own pane is invalidated: bumping the sequence for
/// any other task would drop a reply it still needs (and the tombstone already
/// blocks a pre-delete snapshot of the deleted row, since `DetailLoaded` checks
/// `deleted` too).
pub fn Model::forget_task(self : Model, key : String) -> Model {
  let deleted = if self.deleted.contains(key) {
    self.deleted
  } else {
    let next = self.deleted.copy()
    next.push(key)
    next
  }
  let tasks = self.tasks.filter(fn(task) { task.id.to_string() != key })
  let next = { ..self, deleted, tasks }
  if next.selected_key() == Some(key) {
    {
      ..next,
      detail: None,
      missing: Some(key),
      detail_pending: false,
      detail_seq: next.detail_seq + 1,
    }
  } else {
    next
  }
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
    visit: model.visit + 1,
    detail_seq: model.detail_seq + 1,
    detail: None,
    missing: None,
    detail_pending: false,
    // Every per-task editor belongs to the task that was open; the URL is the
    // source of truth, so a route change drops all of it. GILIR-29 restores the
    // stored comment draft from this same spot.
    comment: "",
    action_busy: None,
    composer_error: "",
    confirming_delete: false,
    delete_busy: false,
    delete_error: "",
    editing_title: false,
    title_busy: false,
    title_error: "",
    comment_editors: [],
    // The inspector's picks belong to the task that was open, so a route change
    // clears the picker and its errors (main's taskId effect).
    prop_busy: false,
    prop_error: "",
    blocker_choice: "",
    blocker_busy: "",
    blocker_error: "",
    blocker_tasks: [],
    blocker_loading: false,
    blocker_loaded_for: None,
    blocker_load_error: "",
    blocker_reload: false,
    mobile_inspector: false,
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
    match field(value, "sessions") {
      Some(@json.Json::Array(items)) =>
        for item in items {
          let entry = @protocol.session_from_json(item) catch {
            _ => continue
          }
          sessions.push(entry)
        }
      _ => ()
    }
    let attempt : DispatchAttempt? = match field(value, "attempt") {
      Some(json) =>
        if json is @json.Json::Object(_) {
          try {
            Some(@protocol.attempt_from_json(json))
          } catch {
            _ => None
          }
        } else {
          None
        }
      None => None
    }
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
      attempt,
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
/// Patch one inspector property through `task.update`. main reports the
/// command's own error under the selects and moves them optimistically, so the
/// acknowledgment carries the accepted values.
fn property_cmd(
  emit : @cmd.Emit[Msg],
  task_id : TaskId,
  args : @json.Json,
  status : TaskStatus?,
  priority : Priority?,
  repo_id : Int64?,
) -> @cmd.Cmd {
  rpc_cmd(
    "task.update",
    args,
    fn(result) {
      match result {
        Ok(_) => emit(PropertySaved(task_id, status, priority, repo_id))
        Err(error) => emit(PropertyFailed(task_id, error.message))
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
/// Add or remove one blocker through `task.depend`. `removed` is the id that
/// leaves the list on success, so the pane can drop it before the refresh.
fn blocker_cmd(
  emit : @cmd.Emit[Msg],
  task_id : TaskId,
  blocker_id : TaskId,
  present : Bool,
) -> @cmd.Cmd {
  rpc_cmd(
    "task.depend",
    @json.Json::object({
      "id": @json.Json::string(task_id.to_string()),
      "blocker_id": @json.Json::string(blocker_id.to_string()),
      "present": @json.Json::boolean(present),
    }),
    fn(result) {
      match result {
        Ok(_) =>
          emit(
            BlockerWritten(
              task_id,
              if present { None } else { Some(blocker_id) },
            ),
          )
        Err(error) => emit(BlockerWriteFailed(task_id, error.message))
      }
    },
  )
}

///|
/// Load the task's project-scoped task list for the Add-blocker picker.
fn cmd_blocker_tasks(emit : @cmd.Emit[Msg], project_id : Int64) -> @cmd.Cmd {
  rpc_cmd(
    "task.list",
    @json.Json::object({ "project_id": @json.Json::number(project_id.to_double()) }),
    slot="task.list.blockers",
    fn(result) {
      match result {
        Ok(value) => emit(BlockerTasksLoaded(project_id, task_array(value)))
        Err(error) => emit(BlockerTasksFailed(project_id, error.message))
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
/// Build the RPC for a composer action. `Err("")` means "no task is open", which
/// main treats as a silent no-op; any other error is main's validation text.
fn composer_request(
  model : Model,
  action : Action,
) -> Result[(String, @json.Json), String] {
  let task = match model.detail {
    Some(detail) => detail.task
    None => return Err("")
  }
  let id = @json.Json::string(task.id.to_string())
  let message = model.comment.trim().to_owned()
  match action {
    SendComment =>
      if message.length() == 0 {
        Err("Enter a comment.")
      } else {
        Ok(
          (
            "task.comment",
            @json.Json::object({
              "id": id,
              "message": @json.Json::string(message),
            }),
          ),
        )
      }
    BlockTask =>
      if message.length() == 0 {
        Err("Explain why this task is blocked.")
      } else {
        Ok(
          (
            "task.block",
            @json.Json::object({
              "id": id,
              "message": @json.Json::string(message),
            }),
          ),
        )
      }
    AskChanges =>
      if message.length() == 0 {
        Err("Explain what needs to change before requesting changes.")
      } else {
        Ok(
          (
            "task.review",
            @json.Json::object({
              "id": id,
              "approve": @json.Json::boolean(false),
              "message": @json.Json::string(message),
            }),
          ),
        )
      }
    ApproveTask => {
      let fields = { "id": id, "approve": @json.Json::boolean(true) }
      if message.length() > 0 {
        fields["message"] = @json.Json::string(message)
      }
      Ok(("task.review", @json.Json::object(fields)))
    }
    UnblockTask => {
      let fields = { "id": id }
      if message.length() > 0 {
        fields["message"] = @json.Json::string(message)
      }
      Ok(("task.unblock", @json.Json::object(fields)))
    }
    // Moves carry their target status and never consume the composer text.
    MoveTask => Err("")
  }
}

///|
fn action_cmd(
  emit : @cmd.Emit[Msg],
  key : String,
  visit : Int32,
  action : Action,
  command : String,
  args : @json.Json,
  sent : Bool,
) -> @cmd.Cmd {
  rpc_cmd(
    command,
    args,
    fn(result) {
      match result {
        Ok(_) => emit(ActionDone(key, visit, action, sent~))
        Err(error) =>
          emit(ActionFailed(key, visit, action, error_text(error.message)))
      }
    },
  )
}

///|
fn delete_cmd(
  emit : @cmd.Emit[Msg],
  id : TaskId,
  key : String,
  visit : Int32,
) -> @cmd.Cmd {
  rpc_cmd(
    "task.delete",
    @json.Json::object({ "id": @json.Json::string(id.to_string()) }),
    fn(result) {
      match result {
        // Deletion is global: the tombstone applies whoever is showing now.
        Ok(_) => emit(DeleteDone(key, visit))
        Err(error) => emit(DeleteFailed(key, visit, error_text(error.message)))
      }
    },
  )
}

///|
fn title_cmd(
  emit : @cmd.Emit[Msg],
  id : TaskId,
  key : String,
  visit : Int32,
  title : String,
) -> @cmd.Cmd {
  rpc_cmd(
    "task.update",
    @json.Json::object({
      "id": @json.Json::string(id.to_string()),
      "title": @json.Json::string(title),
    }),
    fn(result) {
      match result {
        Ok(value) => {
          let task = @protocol.task_from_json(value) catch {
            _ =>
              return emit(
                TitleSaveFailed(key, visit, "cannot decode the saved task"),
              )
          }
          emit(TitleSaved(key, visit, task))
        }
        Err(error) =>
          emit(TitleSaveFailed(key, visit, error_text(error.message)))
      }
    },
  )
}

///|
fn comment_cmd(
  emit : @cmd.Emit[Msg],
  key : String,
  visit : Int32,
  comment_id : Int64,
  command : String,
  args : @json.Json,
) -> @cmd.Cmd {
  rpc_cmd(
    command,
    args,
    fn(result) {
      match result {
        Ok(value) =>
          match command {
            "task.comment.remove" =>
              emit(CommentMutated(key, visit, comment_id, None))
            _ => {
              let comment = @protocol.comment_from_json(value) catch {
                _ =>
                  return emit(
                    CommentMutationFailed(
                      key,
                      visit,
                      comment_id,
                      "cannot decode the saved comment",
                    ),
                  )
              }
              emit(CommentMutated(key, visit, comment_id, Some(comment)))
            }
          }
        Err(error) =>
          emit(
            CommentMutationFailed(
              key,
              visit,
              comment_id,
              error_text(error.message),
            ),
          )
      }
    },
  )
}

///|
/// A CSS selector for one comment row's control.
pub fn comment_selector(comment_id : Int64, kind : String) -> String {
  let id = comment_id.to_string()
  let attr = match kind {
    "edit" => "data-comment-edit"
    "edit-button" => "data-comment-edit-button"
    "remove-cancel" => "data-comment-remove-cancel"
    _ => "data-comment-remove-button"
  }
  "[" + attr + "=\"" + id + "\"]"
}

///|
/// Focus an element after Rabbita has patched the DOM, which is when the node
/// the render just created exists (main does this in the element's ref).
fn focus_cmd(selector : String) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(_scheduler) { focus_selector(selector) }, kind=@cmd.after_render)
}

///|
/// Focus the body textarea with the caret at the end after the render that
/// mounts it.
fn body_focus_cmd() -> @cmd.Cmd {
  @cmd.custom_cmd(fn(_scheduler) { focus_body_editor() }, kind=@cmd.after_render)
}

///|
/// Seed, focus and select the title editor after the render that mounts it.
fn open_title_cmd(title : String) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(_scheduler) { open_title_editor(title) }, kind=@cmd.after_render)
}

///|
/// What saving the title editor should do, after main's `saveTitle` rules.
#derive(Eq, @debug.Debug)
pub(all) enum TitlePlan {
  CancelTitle
  CloseTitle
  SendTitle(String)
}

///|
pub fn title_plan(current : String, next : String) -> TitlePlan {
  if next.length() == 0 {
    CancelTitle
  } else if next == current {
    CloseTitle
  } else {
    SendTitle(next)
  }
}

///|
/// main reads `innerText` and collapses every newline run into one space before
/// trimming; a single-line title never keeps a line break.
pub fn normalize_title(raw : String) -> String {
  // Iterating characters (not UTF-16 units) keeps a surrogate pair such as an
  // emoji intact, which is what main's `innerText` read preserves.
  let out = StringBuilder()
  let mut pending_space = false
  let mut written = false
  for ch in raw {
    if ch == '\r' || ch == '\n' {
      pending_space = true
    } else {
      if pending_space && written {
        out.write_char(' ')
      }
      pending_space = false
      out.write_char(ch)
      written = true
    }
  }
  out.to_string().trim().to_owned()
}

///|
/// What saving a comment edit should do, after main's `save` rules.
#derive(Eq, @debug.Debug)
pub(all) enum CommentPlan {
  CommentInvalid(String)
  CommentClose
  CommentSend(String)
}

///|
pub fn comment_edit_plan(original : String?, draft : String) -> CommentPlan {
  let message = draft.trim().to_owned()
  if message.length() == 0 {
    CommentInvalid("Enter a comment.")
  } else {
    match original {
      Some(text) =>
        if text.trim() == message {
          CommentClose
        } else {
          CommentSend(message)
        }
      None => CommentSend(message)
    }
  }
}

///|
/// Apply a comment mutation to the detail's live comment list, so the feed shows
/// the accepted text before the next fetch lands.
fn apply_comment_change(
  detail : TaskDetail,
  comment_id : Int64,
  comment : Comment?,
) -> TaskDetail {
  match comment {
    Some(updated) =>
      {
        ..detail,
        comments: detail.comments.map(fn(existing) {
          if existing.id == comment_id {
            updated
          } else {
            existing
          }
        }),
      }
    None =>
      {
        ..detail,
        comments: detail.comments.filter(fn(existing) {
          existing.id != comment_id
        }),
      }
  }
}

///|
pub fn Model::comment_editor(self : Model, comment_id : Int64) -> CommentEditor? {
  for editor in self.comment_editors {
    if editor.comment_id == comment_id {
      return Some(editor)
    }
  }
  None
}

///|
pub fn Model::with_comment_editor(self : Model, editor : CommentEditor) -> Model {
  let next : Array[CommentEditor] = []
  for existing in self.comment_editors {
    if existing.comment_id != editor.comment_id {
      next.push(existing)
    }
  }
  next.push(editor)
  { ..self, comment_editors: next }
}

///|
pub fn Model::close_comment_editor(self : Model, comment_id : Int64) -> Model {
  {
    ..self,
    comment_editors: self.comment_editors.filter(fn(editor) {
      editor.comment_id != comment_id
    }),
  }
}

///|
/// The comment's accepted text, if the detail still carries it.
pub fn Model::original_comment(self : Model, comment_id : Int64) -> String? {
  match self.detail {
    Some(detail) =>
      for comment in detail.comments {
        if comment.id == comment_id {
          return Some(comment.message)
        }
      }
    None => ()
  }
  None
}

///|
fn request_action(
  model : Model,
  emit : @cmd.Emit[Msg],
  action : Action,
) -> (Model, @cmd.Cmd) {
  if model.action_busy is Some(_) {
    return (model, @rabbita.none)
  }
  match (composer_request(model, action), model.selected_key()) {
    (Ok((command, args)), Some(key)) => {
      let sent = model.comment.trim().length() > 0
      (
        { ..model, action_busy: Some(action), composer_error: "", },
        action_cmd(emit, key, model.visit, action, command, args, sent),
      )
    }
    (Err(message), _) =>
      if message.length() == 0 {
        (model, @rabbita.none)
      } else {
        (
          { ..model, composer_error: message, },
          focus_cmd("[data-comment-input]"),
        )
      }
    (Ok(_), None) => (model, @rabbita.none)
  }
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
      // An editor whose comment left the feed (removed elsewhere) is stale.
      let editors = model.comment_editors.filter(fn(open_editor) {
        for comment in detail.comments {
          if comment.id == open_editor.comment_id {
            return true
          }
        }
        false
      })
      // main clears a blocker choice that its picker no longer offers (the
      // chosen task was added elsewhere, or the task changed). Keep the select
      // honest rather than sending a stale id.
      let choice_offered = model.blocker_tasks.any(fn(candidate) {
        candidate.id.to_string() == model.blocker_choice &&
        !detail.blockers.contains(candidate.id)
      })
      let blocker_choice = if model.blocker_choice.length() == 0 || choice_offered {
        model.blocker_choice
      } else {
        ""
      }
      // The inspector's Add-blocker picker lists the task's project. Load it
      // once per project, when the open task moves to another one, and whenever
      // a write or live change asks for a reload (main's
      // `refreshAfterTaskChange`).
      let load_blockers = !model.blocker_loading &&
        (model.blocker_reload ||
          model.blocker_loaded_for != Some(detail.task.project_id))
      let blocker_cmd = if load_blockers {
        cmd_blocker_tasks(emit, detail.task.project_id)
      } else {
        @rabbita.none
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
          comment_editors: editors,
          blocker_loading: if load_blockers { true } else { model.blocker_loading },
          blocker_load_error: if load_blockers { "" } else { model.blocker_load_error },
          blocker_reload: false,
          blocker_choice,
        },
        blocker_cmd,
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
    TitleChanged(value) => ({ ..model, title: value, }, @rabbita.none)
    BodyChanged(value) => {
      storage_set("gilir.draft.body", value)
      ({ ..model, body: value, drafts: value, }, @rabbita.none)
    }
    RepoChanged(value) => {
      storage_set("gilir.draft.repo", value)
      ({ ..model, repo_text: value, }, @rabbita.none)
    }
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
    CommentRequested => request_action(model, emit, SendComment)
    BlockRequested => request_action(model, emit, BlockTask)
    UnblockRequested => request_action(model, emit, UnblockTask)
    ApproveRequested => request_action(model, emit, ApproveTask)
    ChangesRequested => request_action(model, emit, AskChanges)
    MoveRequested(next) =>
      if model.action_busy is Some(_) {
        (model, @rabbita.none)
      } else {
        match (model.detail, model.selected_key()) {
          (Some(detail), Some(key)) =>
            (
              { ..model, action_busy: Some(MoveTask), composer_error: "", },
              action_cmd(
                emit,
                key,
                model.visit,
                MoveTask,
                "task.update",
                @json.Json::object({
                  "id": @json.Json::string(detail.task.id.to_string()),
                  "status": @json.Json::string(next),
                }),
                false,
              ),
            )
          _ => (model, @rabbita.none)
        }
      }
    ActionDone(key, visit, _action, sent~) =>
      // A reply for a task (or an earlier visit of it) the pane no longer shows
      // says nothing about the current one.
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        let base = {
          ..model,
          action_busy: None,
          composer_error: "",
          comment: if sent { "" } else { model.comment },
        }
        update(base, Refresh, emit)
      }
    ActionFailed(key, visit, _action, message) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            action_busy: None,
            composer_error: error_text(message),
          },
          focus_cmd("[data-comment-input]"),
        )
      }
    DeleteStarted =>
      match model.detail {
        Some(_) =>
          if model.delete_busy || model.confirming_delete {
            (model, @rabbita.none)
          } else {
            (
              {
                ..model,
                confirming_delete: true,
                delete_error: "",
                delete_busy: false,
              },
              focus_cmd("[data-confirm-delete]"),
            )
          }
        None => (model, @rabbita.none)
      }
    DeleteCancelled =>
      if model.delete_busy {
        (model, @rabbita.none)
      } else {
        (
          { ..model, confirming_delete: false, delete_error: "", },
          focus_cmd("[data-delete-button]"),
        )
      }
    DeleteConfirmed =>
      match (model.detail, model.selected_key()) {
        (Some(detail), Some(key)) =>
          // Confirm only targets the task whose confirmation is showing, and a
          // second click while the request runs sends nothing.
          if model.delete_busy ||
            !model.confirming_delete ||
            detail.task.id.to_string() != key {
            (model, @rabbita.none)
          } else {
            (
              { ..model, delete_busy: true, delete_error: "", },
              delete_cmd(emit, detail.task.id, key, model.visit),
            )
          }
        _ => (model, @rabbita.none)
      }
    DeleteDone(key, visit) => {
      // Evict first so the row disappears at once; the tombstone keeps an
      // in-flight list reply from putting it back. Only the deleted task's own
      // pane is reset; another task keeps its pending request and controls.
      let showing = model.selected_key() == Some(key)
      let base = model.forget_task(key)
      if showing && visit == model.visit {
        let base = {
          ..base,
          confirming_delete: false,
          delete_busy: false,
          delete_error: "",
        }
        let (base, detail) = apply_route(base, Queue, emit)
        (
          base,
          @rabbita.batch([
            cmd_load(emit),
            detail,
            history_cmd(emit, "/", replace=true),
          ]),
        )
      } else {
        // Another task's pane is unaffected, so its in-flight reply is left
        // alone; only the deleted row leaves this snapshot.
        (base, cmd_load(emit))
      }
    }
    DeleteFailed(key, visit, message) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        (
          { ..model, delete_busy: false, delete_error: error_text(message), },
          focus_cmd("[data-confirm-delete]"),
        )
      }
    TitleEditStarted =>
      match model.detail {
        Some(detail) =>
          if model.title_busy {
            (model, @rabbita.none)
          } else {
            (
              {
                ..model,
                editing_title: true,
                title_busy: false,
                title_error: "",
              },
              open_title_cmd(detail.task.title),
            )
          }
        None => (model, @rabbita.none)
      }
    TitleInput => ({ ..model, title_error: "", }, @rabbita.none)
    TitleSaveRequested(raw) =>
      match (model.detail, model.selected_key()) {
        (Some(detail), Some(key)) =>
          if !model.editing_title || model.title_busy {
            // Also absorbs the blur fired when the editor is removed or made
            // read-only by a successful save.
            (model, @rabbita.none)
          } else {
            match title_plan(detail.task.title, normalize_title(raw)) {
              CancelTitle | CloseTitle =>
                (
                  {
                    ..model,
                    editing_title: false,
                    title_busy: false,
                    title_error: "",
                  },
                  @rabbita.none,
                )
              SendTitle(next) =>
                (
                  { ..model, title_busy: true, title_error: "", },
                  title_cmd(emit, detail.task.id, key, model.visit, next),
                )
            }
          }
        _ => (model, @rabbita.none)
      }
    TitleCancelled =>
      if model.title_busy {
        (model, @rabbita.none)
      } else {
        (
          { ..model, editing_title: false, title_error: "", },
          @rabbita.none,
        )
      }
    TitleSaved(key, visit, task) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        let base = {
          ..model,
          editing_title: false,
          title_busy: false,
          title_error: "",
          // Apply only the accepted title; the rest of the detail may be older
          // than a poll that already landed.
          detail: match model.detail {
            Some(detail) =>
              if detail.task.id == task.id {
                Some({
                  ..detail,
                  task: { ..detail.task, title: task.title, },
                })
              } else {
                Some(detail)
              }
            None => None
          },
          // The rename is newer than the editor's baseline, so a pre-save poll
          // must not be treated as stale against it.
          body_editor: {
            ..model.body_editor,
            base_updated_at: task.updated_at,
          },
        }
        // Supersede any detail request issued before the rename landed; a
        // pre-save poll would otherwise flash the old title back. The queue
        // sidebar shows titles, so it is refreshed with the same reply.
        let (base, detail) = request_detail(base, emit, force=true)
        (base, @rabbita.batch([cmd_load(emit), detail]))
      }
    TitleSaveFailed(key, visit, message) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            title_busy: false,
            title_error: error_text(message),
          },
          focus_cmd("[data-title-editor]"),
        )
      }
    CommentEditStarted(comment_id, message) =>
      match model.comment_editor(comment_id) {
        Some(_) => (model, @rabbita.none)
        None =>
          (
            model.with_comment_editor({
              comment_id,
              mode: EditComment,
              draft: message,
              busy: false,
              error: "",
            }),
            focus_cmd(comment_selector(comment_id, "edit")),
          )
      }
    CommentRemoveStarted(comment_id) =>
      (
        model.with_comment_editor({
          comment_id,
          mode: RemoveComment,
          draft: "",
          busy: false,
          error: "",
        }),
        focus_cmd(comment_selector(comment_id, "remove-cancel")),
      )
    CommentDraftChanged(comment_id, value) =>
      match model.comment_editor(comment_id) {
        Some(editor) =>
          (
            model.with_comment_editor({ ..editor, draft: value, error: "", }),
            @rabbita.none,
          )
        None => (model, @rabbita.none)
      }
    CommentEditSaveRequested(comment_id) =>
      match (model.comment_editor(comment_id), model.detail, model.selected_key()) {
        (Some(editor), Some(detail), Some(key)) =>
          if editor.busy || editor.mode != EditComment {
            (model, @rabbita.none)
          } else {
            match comment_edit_plan(model.original_comment(comment_id), editor.draft) {
              CommentInvalid(message) =>
                (
                  model.with_comment_editor({ ..editor, error: message, }),
                  focus_cmd(comment_selector(comment_id, "edit")),
                )
              CommentClose =>
                (
                  model.close_comment_editor(comment_id),
                  focus_cmd(comment_selector(comment_id, "edit-button")),
                )
              CommentSend(message) =>
                (
                  model.with_comment_editor({ ..editor, busy: true, error: "", }),
                  comment_cmd(
                    emit,
                    key,
                    model.visit,
                    comment_id,
                    "task.comment.edit",
                    @json.Json::object({
                      "id": @json.Json::string(detail.task.id.to_string()),
                      "comment_id": @json.Json::number(comment_id.to_double()),
                      "message": @json.Json::string(message),
                    }),
                  ),
                )
            }
          }
        _ => (model, @rabbita.none)
      }
    CommentRemoveConfirmed(comment_id) =>
      match (model.comment_editor(comment_id), model.detail, model.selected_key()) {
        (Some(editor), Some(detail), Some(key)) =>
          if editor.busy || editor.mode != RemoveComment {
            (model, @rabbita.none)
          } else {
            (
              model.with_comment_editor({ ..editor, busy: true, error: "", }),
              comment_cmd(
                emit,
                key,
                model.visit,
                comment_id,
                "task.comment.remove",
                @json.Json::object({
                  "id": @json.Json::string(detail.task.id.to_string()),
                  "comment_id": @json.Json::number(comment_id.to_double()),
                }),
              ),
            )
          }
        _ => (model, @rabbita.none)
      }
    CommentEditorClosed(comment_id) =>
      match model.comment_editor(comment_id) {
        Some(editor) =>
          if editor.busy {
            (model, @rabbita.none)
          } else {
            (
              model.close_comment_editor(comment_id),
              focus_cmd(
                comment_selector(
                  comment_id,
                  if editor.mode == EditComment {
                    "edit-button"
                  } else {
                    "remove-button"
                  },
                ),
              ),
            )
          }
        None => (model, @rabbita.none)
      }
    CommentMutated(key, visit, comment_id, comment) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        let base = model.close_comment_editor(comment_id)
        let detail = match base.detail {
          Some(detail) => Some(apply_comment_change(detail, comment_id, comment))
          None => None
        }
        let (next, refresh) = update({ ..base, detail, }, Refresh, emit)
        let focus = focus_cmd(
          match comment {
            // An edited row returns to its own trigger, like main's
            // `close('edit')`, as does a remove whose row is already gone.
            Some(_) => comment_selector(comment_id, "edit-button")
            None => comment_selector(comment_id, "remove-button")
          },
        )
        (next, @rabbita.batch([refresh, focus]))
      }
    CommentMutationFailed(key, visit, comment_id, message) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        match model.comment_editor(comment_id) {
          Some(editor) =>
            (
              model.with_comment_editor({
                ..editor,
                busy: false,
                error: error_text(message),
              }),
              focus_cmd(
                if editor.mode == EditComment {
                  comment_selector(comment_id, "edit")
                } else {
                  comment_selector(comment_id, "remove-cancel")
                },
              ),
            )
          None => (model, @rabbita.none)
        }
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
    CommentChanged(value) =>
      ({ ..model, comment: value, composer_error: "", }, @rabbita.none)
    DependencyChanged(value) =>
      ({ ..model, blocker_text: value, }, @rabbita.none)
    PropertyChanged(name, value) => {
      // main's `patchProperty`: one patch at a time, and the request carries the
      // one field that changed. The notice names the field.
      if model.prop_busy {
        (model, @rabbita.none)
      } else {
        match model.detail {
          Some(detail) => {
            let task_id = detail.task.id
            let (notice, args, status, priority, repo_id) = match name {
              "status" =>
                match @domain.TaskStatus::parse(value) {
                  Some(status) => {
                    (
                      "Status updated",
                      @json.Json::object({
                        "id": @json.Json::string(task_id.to_string()),
                        "status": @json.Json::string(value),
                      }),
                      Some(status),
                      None,
                      None,
                    )
                  }
                  None => ("", @json.null, None, None, None)
                }
              "priority" =>
                match @domain.Priority::parse(value) {
                  Some(priority) =>
                    (
                      "Priority updated",
                      @json.Json::object({
                        "id": @json.Json::string(task_id.to_string()),
                        "priority": @json.Json::string(value),
                      }),
                      None,
                      Some(priority),
                      None,
                    )
                  None => ("", @json.null, None, None, None)
                }
              "repo_id" => {
                let repo_id = @string.parse_int(value) catch { _ => 0 }
                if repo_id > 0 {
                  (
                    "Repository updated",
                    @json.Json::object({
                      "id": @json.Json::string(task_id.to_string()),
                      "repo_id": @json.Json::number(repo_id.to_double()),
                    }),
                    None,
                    None,
                    Some(repo_id.to_int64()),
                  )
                } else {
                  ("", @json.null, None, None, None)
                }
              }
              _ => ("", @json.null, None, None, None)
            }
            if notice.length() == 0 {
              (model, @rabbita.none)
            } else {
              (
                { ..model, prop_busy: true, prop_error: "", },
                property_cmd(emit, task_id, args, status, priority, repo_id),
              )
            }
          }
          None => (model, @rabbita.none)
        }
      }
    }
    PropertySaved(task_id, status, priority, repo_id) => {
      // A reply for a task the pane has since left would move another task's
      // selects and clamp its busy flag, so it is dropped.
      match model.detail {
        Some(detail) =>
          if detail.task.id != task_id {
            return (model, @rabbita.none)
          }
        None => return (model, @rabbita.none)
      }
      let detail = match model.detail {
        Some(detail) =>
          Some({
            ..detail,
            task: {
              ..detail.task,
              status: match status {
                Some(value) => value
                None => detail.task.status
              },
              priority: match priority {
                Some(value) => value
                None => detail.task.priority
              },
              repo_id: match repo_id {
                Some(value) => value
                None => detail.task.repo_id
              },
            },
          })
        None => None
      }
      let base = { ..model, prop_busy: false, prop_error: "", detail, }
      // The panel already moved, so the refresh only confirms it and picks up
      // the server's `updated_at`.
      let (next, refresh) = request_detail(base, emit, force=true)
      (next, refresh)
    }
    PropertyFailed(task_id, message) =>
      match model.detail {
        Some(detail) =>
          if detail.task.id != task_id {
            (model, @rabbita.none)
          } else {
            (
              { ..model, prop_busy: false, prop_error: error_text(message), },
              @rabbita.none,
            )
          }
        None => (model, @rabbita.none)
      }
    BlockerChoiceChanged(value) =>
      ({ ..model, blocker_choice: value, blocker_error: "", }, @rabbita.none)
    BlockerAddRequested => {
      // main's `addBlocker`: the choice must name a task the picker offers, and
      // the form is busy until the write answers.
      if model.blocker_busy.length() > 0 {
        (model, @rabbita.none)
      } else {
        match (model.detail, model.blocker_choice) {
          (Some(detail), choice) => {
            let offered = model.blocker_tasks.any(fn(candidate) {
              candidate.id.to_string() == choice &&
              candidate.id != detail.task.id &&
              !detail.blockers.contains(candidate.id)
            })
            if choice.length() > 0 && offered {
              match TaskId::parse(choice) {
                Some(blocker) =>
                  (
                    { ..model, blocker_busy: "add", blocker_error: "", },
                    blocker_cmd(emit, detail.task.id, blocker, true),
                  )
                None => (
                  { ..model, blocker_error: "Choose a task to add as a blocker." },
                  @rabbita.none,
                )
              }
            } else {
              (
                { ..model, blocker_error: "Choose a task to add as a blocker." },
                @rabbita.none,
              )
            }
          }
          (None, _) => (model, @rabbita.none)
        }
      }
    }
    BlockerRemoveRequested(blocker) =>
      if model.blocker_busy.length() > 0 {
        (model, @rabbita.none)
      } else {
        match model.detail {
          Some(detail) =>
            (
              {
                ..model,
                blocker_busy: blocker.to_string(),
                blocker_error: "",
              },
              blocker_cmd(emit, detail.task.id, blocker, false),
            )
          None => (model, @rabbita.none)
        }
      }
    BlockerWritten(task_id, removed) => {
      // A reply for another task must not edit this task's blockers or free its
      // busy flag mid-write.
      match model.detail {
        Some(detail) =>
          if detail.task.id != task_id {
            return (model, @rabbita.none)
          }
        None => return (model, @rabbita.none)
      }
      let detail = match (model.detail, removed) {
        (Some(detail), Some(blocker)) =>
          Some({
            ..detail,
            blockers: detail.blockers.filter(fn(id) { id != blocker }),
          })
        (detail, _) => detail
      }
      let base = {
        ..model,
        blocker_busy: "",
        blocker_error: "",
        blocker_choice: "",
        detail,
      }
      // Removing a blocker is the only write that changes the list locally;
      // an add simply refreshes and lets the server name the edge. Either way
      // the picker reloads so an added blocker disappears from it.
      let (next, detail_cmd) = request_detail(
        { ..base, blocker_reload: true },
        emit,
        force=true,
      )
      (next, @rabbita.batch([cmd_load(emit), detail_cmd]))
    }
    BlockerWriteFailed(task_id, message) =>
      match model.detail {
        Some(detail) =>
          if detail.task.id != task_id {
            (model, @rabbita.none)
          } else {
            (
              { ..model, blocker_busy: "", blocker_error: error_text(message), },
              @rabbita.none,
            )
          }
        None => (model, @rabbita.none)
      }
    BlockerTasksLoaded(project_id, tasks) => {
      // A reply for a project the open task has since left is stale: applying it
      // would fill the picker with another project's tasks.
      let current_project = match model.detail {
        Some(detail) => Some(detail.task.project_id)
        None => None
      }
      if current_project != Some(project_id) {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            blocker_tasks: tasks,
            blocker_loading: false,
            blocker_loaded_for: Some(project_id),
            blocker_load_error: "",
          },
          @rabbita.none,
        )
      }
    }
    OpenMobileInspector => ({ ..model, mobile_inspector: true }, @rabbita.none)
    CloseMobileInspector => ({ ..model, mobile_inspector: false }, @rabbita.none)
    BlockerTasksFailed(project_id, message) => {
      // Only the project still open owns the load state.
      let current_project = match model.detail {
        Some(detail) => Some(detail.task.project_id)
        None => None
      }
      if current_project != Some(project_id) {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            blocker_loading: false,
            blocker_loaded_for: Some(project_id),
            blocker_tasks: [],
            blocker_load_error: error_text(message),
          },
          @rabbita.none,
        )
      }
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
          body_focus_cmd(),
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
      let parsed = @json.parse(text, preserve_number_repr=true) catch {
        _ => @json.null
      }
      let id = match parsed {
        @json.Json::Object(fields) =>
          match fields.get("id") {
            Some(value) => @domain.exact_int64(value).unwrap_or(model.last_event)
            None => model.last_event
          }
        _ => model.last_event
      }
      if id > model.last_event {
        // A live change can create, rename or delete a task the picker lists.
        let base = { ..model, last_event: id, blocker_reload: true, }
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
