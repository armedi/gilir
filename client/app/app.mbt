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
  optgroup,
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

///|
/// Which half of the body composer is visible.
#derive(Eq, @debug.Debug)
pub(all) enum BodyMode {
  Write
  Preview
}

///|

///|
/// The dashboard's three page kinds, as the views name them. The URL stays the
/// source of truth — `SetView` maps this onto a `Route` — but the enum keeps the
/// view code independent of the route details (and of `AddRepo`, which no view
/// opens directly).
#derive(Eq, @debug.Debug)
pub(all) enum View {
  Queue
  Projects
  NewTask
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
  /// The queue rows for the current filter query, decoded leniently so an
  /// unknown status or priority still renders. The detail pane keeps the typed
  /// `@domain.Task`.
  tasks : Array[QueueTask]
  /// The query the rows above belong to, so a reply for an older query can be
  /// dropped even when no request is outstanding.
  tasks_query : QueueFilters
  tasks_loading : Bool
  /// Whether a `task.list` request is still outstanding. The automatic tick
  /// must not supersede it: the transport aborts the previous request on the
  /// same slot, so a server slower than the tick would never answer and the
  /// panel would stay loading forever.
  tasks_pending : Bool
  /// A task-list failure, shown in the queue's own banner and kept apart from
  /// `error`, which feeds the header and the composer.
  tasks_error : String?
  projects : Array[Project]
  repos : Array[Repo]
  projects_loaded : Bool
  repos_loaded : Bool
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
  /// The queue filters. Empty strings mean "no filter", matching main. The
  /// project half is also the composer's preferred project (GILIR-29's
  /// `new_task_scope`) and the scope the Projects card's metrics button sets
  /// (GILIR-30), so both features read one source.
  filters : QueueFilters
  /// Whether the "More filters" panel was opened by the user. The panel also
  /// shows while a repository or priority filter is set, matching main's
  /// `showExtra = moreOpen || extraCount > 0`.
  more_filters : Bool
  /// Group collapse overrides, keyed by parent status.
  collapsed : Map[String, Bool]
  /// The new-task composer, including its own form-local error. The URL decides
  /// whether it is shown; the form itself is restored when the composer route
  /// opens (GILIR-29).
  composer : Composer
  /// Draft storage. The browser wraps `localStorage`; tests capture a map.
  store : DraftStore
  /// The unfiltered task rows the Projects card counts from. main's projects
  /// screen fetches its own unfiltered `task.list` because the queue's list is
  /// filtered server-side; the port does the same so a metric never changes
  /// because of a queue filter.
  project_tasks : Array[QueueTask]
  error : String
  busy : Bool
  /// The last `service.status` snapshot. `None` means no successful read yet,
  /// which the header renders as the `unknown` state, like main.
  service : ServiceView?
  /// `service.status` failed. Shown in the queue-status banner, never as the
  /// header notice.
  service_error : String?
  /// The live-update stream is down. Shown ahead of a watcher warning.
  live_error : String?
  /// The first full load has been issued. Mount defers it to the live stream's
  /// first frame (or its first failure), so a page load reads its lists once.
  booted : Bool
  /// Per-list refresh failures. Each list owns its own banner so a failing
  /// project fetch cannot masquerade as a task or service error. The task list's
  /// banner is `tasks_error` above (GILIR-31's query-tagged arm writes it).
  projects_error : String?
  repos_error : String?
  /// The service process's start time, established by a live `service` frame.
  /// A changed value means the server restarted, so every cursor is stale
  /// (GILIR-7's reset rule). A `service.status` poll carries no start time and
  /// keeps the baseline a frame already set.
  started_at : Int64
  /// The open task's read failed. main shows "Live updates paused."/"Could not
  /// load this task." inside the pane with a Retry, rather than a header notice.
  detail_error : String?
  /// An action's pause or concurrency request is in flight; the strip's
  /// controls are disabled while it is set.
  pause_busy : Bool
  concurrency_busy : Bool
  /// The 4-second action notice and the sequence that expires it.
  notice : String
  notice_seq : Int32
  /// Panel chrome: open state, width in px, and the side currently being
  /// dragged. Widths start from `localStorage` and are persisted on release.
  left_open : Bool
  right_open : Bool
  left_width : Int32
  right_width : Int32
  dragging : PanelSide?
  /// The task whose inspector is open as the mobile overlay, if any. Keyed by
  /// canonical id so returning to a task does not reopen an earlier overlay.
  mobile_inspector_for : String?
  last_event : Int64
  comment : String
  /// A comment request is in flight: the composer is disabled so a double
  /// click cannot post twice and a second note cannot be typed and then
  /// cleared by the answer to the first (GILIR-29).
  comment_busy : Bool
  /// The composer action in flight; `None` when the composer is idle.
  action_busy : Action?
  /// main's `commentError`: the composer's own error, shown under the form.
  /// `comment_busy` covers the plain-comment path this branch's `SendComment`
  /// action also takes, so both are kept: `action_busy` guards the review/block
  /// writes and `comment_busy` the note the original posts on its own.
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
  /// Whether each management list has arrived yet, so the first run can tell
  /// "no repositories" from "not loaded".
  repos_load : ListLoad
  projects_load : ListLoad
  /// The add-repository form, and whether its card composer is open
  /// (`route == AddRepo`).
  add_repo : AddRepoForm
  new_project : NewProjectForm
  /// Per-row transient state, keyed by id. A missing key is the idle state.
  repo_rows : Map[Int64, RepoRowState]
  project_rows : Map[Int64, ProjectRowState]
}

///|
/// One `service.status` snapshot, decoded so an unknown field is distinguishable
/// from a zero value. `max_concurrency` and `occupied` are `None` when the server
/// did not send a number; the header then shows `-`, as main does.
#derive(Eq, @debug.Debug)
pub(all) struct ServiceView {
  paused : Bool
  max_concurrency : Int32?
  occupied : Int32?
  watcher_error : String
  /// Present only on a live `service` frame; a `service.status` result has no
  /// start time, which must not erase the restart baseline.
  started_at : Int64?
}

///|
/// Which panel a resizer drag belongs to.
#derive(Eq, @debug.Debug)
pub(all) enum PanelSide {
  QueueSide
  InspectorSide
}

///|
/// Which header control an in-flight `service.update` belongs to, and the state
/// it is moving to. Carrying the target makes the success notice impossible to
/// invert: `PauseTo(true)` can only mean "Queue paused".
#derive(Eq, @debug.Debug)
pub(all) enum ServiceControl {
  PauseTo(Bool)
  ConcurrencyTo(Int32)
}

///|
/// The notice text for a successful service change, derived from the control
/// itself rather than a parallel argument that could drift from it.
pub fn ServiceControl::notice(self : ServiceControl) -> String {
  match self {
    PauseTo(paused) => if paused { "Queue paused" } else { "Queue resumed" }
    ConcurrencyTo(next) => "Max concurrency set to " + next.to_string()
  }
}

///|
/// The service state the header strip shows: `unknown` until a status arrives,
/// `warning` when the watcher reports an OpenCode error, else paused/running.
pub fn ServiceView::state(self : ServiceView) -> String {
  if self.watcher_error.length() > 0 {
    "warning"
  } else if self.paused {
    "paused"
  } else {
    "running"
  }
}

///|
/// Decode a `service.status` result. Anything that is not an object means the
/// header has no status to show (`unknown`), which is different from a healthy
/// service with zero slots in use.
pub fn decode_service(value : @json.Json) -> ServiceView? {
  match value {
    @json.Json::Object(fields) => {
      let paused = match fields.get("paused") {
        Some(@json.Json::True) => true
        _ => false
      }
      let max_concurrency = match fields.get("max_concurrency") {
        Some(@json.Json::Number(n, ..)) => Some(n.to_int())
        _ => None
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
        Some(@json.Json::Number(n, ..)) => Some(n.to_int64())
        _ => None
      }
      Some({ paused, max_concurrency, occupied, watcher_error, started_at, })
    }
    _ => None
  }
}

///|
/// Apply a `service.status` or live `service` snapshot. A changed `started_at`
/// means the server restarted: the event cursor resets and the caller reloads
/// (main's `reset` branch). A poll has no start time, so it keeps the baseline a
/// frame established rather than erasing it.
pub fn Model::apply_service(self : Model, view : ServiceView) -> Model {
  let started_at = match view.started_at {
    Some(value) if value != 0L => value
    _ => self.started_at
  }
  let restarted = self.started_at != 0L && started_at != self.started_at
  {
    ..self,
    service: Some(view),
    started_at,
    last_event: if restarted { 0L } else { self.last_event },
  }
}

///|
/// The dispatch slots in use, driving the header's dot indicators and the
/// `n/m` count. An unknown occupancy is not zero (`-` in the header).
pub fn Model::slots_used(self : Model) -> Int32 {
  match self.service {
    Some(view) => view.occupied.unwrap_or(0)
    None => 0
  }
}

///|
/// main's warning precedence: a live-update failure first, then the watcher's
/// own error, then a failed queue-status read. `None` means no banner.
pub fn Model::warning(self : Model) -> (String, String)? {
  match self.live_error {
    Some(error) => Some(("Live updates unavailable.", error))
    None =>
      match self.service {
        Some(view) if view.watcher_error.length() > 0 =>
          Some(("OpenCode warning.", view.watcher_error))
        _ =>
          match self.service_error {
            Some(error) => Some(("Queue status unavailable.", error))
            None => None
          }
      }
  }
}

///|
/// Whether a *read* is broken and worth retrying. An action notice in `error`
/// ("select a task first") is not a read failure and must not keep the retry
/// timer alive.
pub fn Model::read_failed(self : Model) -> Bool {
  self.tasks_error is Some(_) ||
  self.projects_error is Some(_) ||
  self.repos_error is Some(_) ||
  self.service_error is Some(_) ||
  self.detail_error is Some(_)
}

///|
/// Retry the reads that failed, so a transient failure recovers on the next
/// idle signal without waiting for an unrelated mutation. Nothing is forced: an
/// outstanding read is left to finish.
fn reload_failed(model : Model, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  if !model.read_failed() {
    return (model, @rabbita.none)
  }
  let (base, detail) = request_detail(model, emit)
  (base, @rabbita.batch([cmd_load(base, emit), detail]))
}

///|
/// The `paused`/`max_concurrency` a `service.update` acknowledged. Both are
/// optional so a reply that omits one does not fabricate a value.
fn decode_acknowledged(value : @json.Json) -> (Bool?, Int32?) {
  match value {
    @json.Json::Object(fields) => {
      let paused = match fields.get("paused") {
        Some(@json.Json::True) => Some(true)
        Some(@json.Json::False) => Some(false)
        _ => None
      }
      let max = match fields.get("max_concurrency") {
        Some(@json.Json::Number(n, ..)) => Some(n.to_int())
        _ => None
      }
      (paused, max)
    }
    _ => (None, None)
  }
}

///|
/// A panel width read from storage: a finite number inside `[min, max]`, else
/// the fallback. Mirrors main's `readStoredNumber`, which rejects out-of-range
/// and non-numeric values rather than clamping them.
pub fn parse_width(
  raw : String,
  fallback : Int32,
  min : Int32,
  max : Int32,
) -> Int32 {
  let value = @string.parse_double(raw.trim().to_owned()) catch {
    _ => return fallback
  }
  // `Number.isFinite`: "NaN"/"Infinity" parse as doubles but must not become a
  // pixel width (`to_int` would turn NaN into 0).
  if value.is_nan() || value.is_inf() {
    return fallback
  }
  if value < min.to_double() || value > max.to_double() {
    return fallback
  }
  value.round().to_int()
}

///|
pub(all) enum Msg {
  Refresh
  /// A filtered `task.list` reply, tagged with the query it answered.
  TasksLoaded(QueueFilters, Array[QueueTask])
  /// A `task.list` failure, tagged with the query it answered.
  TasksFailed(QueueFilters, String)
  ProjectsLoaded(Array[Project])
  ReposLoaded(Array[Repo])
  ServiceLoaded(ServiceView?)
  DetailLoaded(Int32, TaskDetail)
  DetailFailed(Int32, RpcError)
  /// The URL changed (a push/replace we made, or Back/Forward): apply the route.
  UrlChanged(String)
  /// Request a navigation to a path; the effect pushes it and reports back
  /// through `UrlChanged`.
  Navigate(String)
  /// Set one of the four queue filters.
  SetFilter(FilterField, String)
  /// Clear every queue filter.
  ClearFilters
  /// Open or close the "More filters" panel.
  ToggleMoreFilters
  /// Collapse or expand one queue group.
  ToggleGroup(String)
  /// Retry the task list without reloading the other lists.
  TasksRetry
  /// Switch the center pane. The URL stays the source of truth: this applies
  /// the route the view names and pushes its path, so the back button works.
  SetView(View)
  FormChanged(FormField)
  ComposerModeChanged(BodyMode)
  CreateRequested
  /// Task creation finished; carries the created id when the reply was usable.
  Created(String?)
  CreateFailed(String)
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
  /// Ask the service strip to flip the queue's paused state.
  PauseToggled
  /// Ask the service strip to step `max_concurrency` by a delta.
  ConcurrencyStepped(Int32)
  /// A `service.update` succeeded; carries the control (which names the change
  /// and therefore the notice) and the acknowledged `paused`/`max_concurrency`
  /// so the strip reflects the server before the status refresh lands.
  ServiceUpdated(ServiceControl, Bool?, Int32?)
  /// A `service.update` failed; carries the control and the error message.
  ServiceUpdateFailed(ServiceControl, String)
  /// A project-list read failed. The queue's `task.list` has its own
  /// query-tagged arm (`TasksFailed(QueueFilters, String)`) because its reply
  /// is filtered; this one is the unfiltered per-list banner GILIR-32 adds.
  ProjectsFailed(RpcError)
  /// A repository-list read failed; the code is kept so a later task can
  /// distinguish "not found" from a transport failure.
  ReposFailed(RpcError)
  /// A `service.status` read failed.
  ServiceFailed(String)
  /// A person asked to retry one failed read.
  RetryService
  RetryProjects
  RetryRepos
  /// The live stream's connection opened.
  LiveOpened
  /// The live stream failed and will retry on its own backoff.
  LiveFailed(String)
  /// The user asked to reconnect now.
  RetryLiveRequested
  /// A `service` frame: watcher state and queue settings, sent on the same
  /// stream so the header never waits for a poll.
  ServiceEvent(String)
  /// The stream's idle keepalive: a chance for a failed read to retry while no
  /// domain event is arriving.
  LiveIdle
  /// Show a 4-second action notice.
  Notify(String)
  /// A scheduled notice expired; applies only when it is still current.
  NoticeExpired(Int32)
  /// An action succeeded; carries its notice and asks for a refresh.
  ActionSucceeded(String)
  ToggleLeftPanel
  ToggleRightPanel
  ResizeStarted(PanelSide, Double)
  ResizeEnded(PanelSide, Int32)
  Failed(String)
  ServerEvent(String)
  CommentChanged(String)
  /// Composer actions. Every one of them reads `model.comment` as its message.
  CommentRequested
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
  AddRepo(AddRepoMsg)
  NewProject(NewProjectMsg)
  RepoRow(Int64, RepoRowMsg)
  ProjectRow(Int64, ProjectRowMsg)
  /// The Projects card's metrics button: scope the queue to one project.
  ViewProjectTasks(Int64)
  ProjectFilterChanged(Int64?)
  /// The unfiltered task list the Projects card counts from, or its failure.
  ProjectTasksLoaded(Array[QueueTask])
  ProjectTasksFailed(String)
}

///|
/// One of the four queue filters, so a single message can set any of them.
#derive(Eq, @debug.Debug)
pub(all) enum FilterField {
  Project
  Repo
  Status
  Priority
}

///|
fn field(value : @json.Json, name : String) -> @json.Json? {
  match value {
    @json.Json::Object(fields) => fields.get(name)
    _ => None
  }
}

///|
fn initial_with(store : DraftStore) -> Model {
  {
    tasks: [],
    tasks_query: empty_filters(),
    tasks_loading: true,
    tasks_pending: false,
    tasks_error: None,
    projects: [],
    repos: [],
    projects_loaded: false,
    repos_loaded: false,
    detail: None,
    route: Queue,
    visit: 0,
    detail_seq: 0,
    missing: None,
    detail_pending: false,
    deleted: [],
    filters: empty_filters(),
    more_filters: false,
    collapsed: Map([]),
    // The new-task draft is read when the composer route opens, not here: the
    // original restores it on mount so a filter change can shape the defaults
    // first.
    composer: empty_composer(),
    store,
    project_tasks: [],
    error: "",
    busy: false,
    service: None,
    service_error: None,
    live_error: None,
    booted: false,
    projects_error: None,
    repos_error: None,
    started_at: 0L,
    detail_error: None,
    pause_busy: false,
    concurrency_busy: false,
    notice: "",
    notice_seq: 0,
    // Main's defaults: a 312 px queue and 300 px inspector, each restored from
    // the width the person last dragged it to.
    left_open: true,
    right_open: true,
    // Panel widths are stored through the same `DraftStore` the drafts use, so
    // there is one storage boundary and a blocked `localStorage` behaves the
    // same for both.
    left_width: parse_width(
      store.load_text(PANEL_LEFT_KEY).unwrap_or(""),
      312,
      LEFT_MIN,
      LEFT_MAX,
    ),
    right_width: parse_width(
      store.load_text(PANEL_RIGHT_KEY).unwrap_or(""),
      300,
      RIGHT_MIN,
      RIGHT_MAX,
    ),
    dragging: None,
    mobile_inspector_for: None,
    last_event: 0L,
    comment: "",
    comment_busy: false,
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
    repos_load: Pending,
    projects_load: Pending,
    add_repo: restore_add_repo_form(store),
    new_project: {
      ..empty_new_project_form(),
      name: restore_new_project_name(store),
    },
    repo_rows: Map([]),
    project_rows: Map([]),
  }
}

///|
fn initial() -> Model {
  initial_with(DraftStore::browser())
}

///|
/// The panel width clamp main uses for each side.
pub const LEFT_MIN : Int32 = 250

///|
pub const LEFT_MAX : Int32 = 460

///|
pub const RIGHT_MIN : Int32 = 250

///|
pub const RIGHT_MAX : Int32 = 420

///|
/// The storage keys main uses for the dragged panel widths.
pub const PANEL_LEFT_KEY : String = "gilir:panel:left"

///|
pub const PANEL_RIGHT_KEY : String = "gilir:panel:right"

///|
/// How long an action notice stays on screen (main's `notify` timer).
pub const NOTICE_MS : Int32 = 4000

///|
/// Set a notice and schedule its expiry. The expiry carries the sequence so a
/// later notice is not cleared early — the stand-in for main's `clearTimeout`.
fn notify(
  model : Model,
  message : String,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  if message.length() == 0 {
    return (model, @rabbita.none)
  }
  let seq = model.notice_seq + 1
  (
    { ..model, notice: message, notice_seq: seq, },
    @cmd.delay(emit(NoticeExpired(seq)), NOTICE_MS),
  )
}

///|
pub fn Model::selected(self : Model) -> TaskId? {
  match self.route {
    TaskPage(key) => TaskId::parse(key)
    _ => None
  }
}

///|
/// The new-task scope: main's `NewTaskPage` derives its defaults from the queue
/// filters, so the composer opens on the project, repository, status and
/// priority the queue is scoped to (GILIR-29 with GILIR-31's filters).
pub fn Model::new_task_scope(self : Model) -> NewTaskScope {
  {
    project: filter_id(self.filters.project),
    repo: filter_id(self.filters.repo),
    status: filter_status(self.filters.status),
    priority: filter_priority(self.filters.priority),
  }
}

///|
/// A filter's id text as a number, or `None` when unset or malformed.
fn filter_id(value : String) -> Int64? {
  if value.length() == 0 {
    return None
  }
  let id = @string.parse_int64(value) catch { _ => 0L }
  if id > 0L {
    Some(id)
  } else {
    None
  }
}

///|
/// A status filter as the typed status it names, if any. The composer only uses
/// it when it is one of its four creatable leaves, which `new_task_defaults`
/// checks.
fn filter_status(value : String) -> TaskStatus? {
  if value.length() == 0 {
    return None
  }
  match @domain.StatusFilter::parse(value) {
    Some(filter) => Some(filter.leaf())
    None => None
  }
}

///|
fn filter_priority(value : String) -> Priority? {
  if value.length() == 0 {
    return None
  }
  Priority::parse(value)
}

///|
/// True when the phone layout shows the center pane rather than the queue
/// sidebar. Mirrors main's `mobileLayer`: every screen except the queue is a
/// center pane, and the inspector overlay replaces it while it is showing.
pub fn Model::mobile_center_open(self : Model) -> Bool {
  self.route != Queue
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
  // Only the deleted task's own pane is invalidated (GILIR-26/27's rule): the
  // queue row leaves every list it appears in, and `project_tasks` keeps the
  // projects metrics honest.
  let tasks = self.tasks.filter(fn(task) { task.id != key })
  let project_tasks = self.project_tasks.filter(fn(task) { task.id != key })
  let next = { ..self, deleted, tasks, project_tasks }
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
/// Clamp a dragged panel width into its allowed range.
fn clamp_width(value : Int32, min : Int32, max : Int32) -> Int32 {
  if value < min {
    min
  } else if value > max {
    max
  } else {
    value
  }
}

///|
/// Persist a released width. A storage failure is swallowed in the FFI, the same
/// way main's `writeStoredValue` ignores a blocked `localStorage`.
fn store_width_cmd(store : DraftStore, key : String, width : Int32) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(_scheduler) { store.save_text(key, width.to_string()) })
}

///|
/// Watch a pointer drag on `selector`; the final width arrives as `ResizeEnded`.
/// JS moves the panel live, so dragging never re-renders the dashboard.
fn start_panel_drag_cmd(
  emit : @cmd.Emit[Msg],
  side : PanelSide,
  selector : String,
  direction : Double,
  start_x : Double,
  start_width : Int32,
  min : Int32,
  max : Int32,
) -> @cmd.Cmd {
  @cmd.custom_cmd(fn(scheduler) {
    start_panel_drag(
      selector,
      direction,
      start_x,
      start_width.to_double(),
      min.to_double(),
      max.to_double(),
      fn(width) { scheduler.add(emit(ResizeEnded(side, width))) },
    )
  })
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
  // Opening the composer restores the draft and the defaults from the queue
  // scope (GILIR-29). A direct load of `/tasks/new` and a link into it must
  // behave like a fresh mount, while reopening the composer it is already on
  // changes nothing because `UrlChanged`/`Navigate` short-circuit an equal
  // route.
  let composer = if route == NewTask {
    open_composer(model)
  } else {
    model.composer
  }
  // Entering the add-repository route remounts main's form, which re-reads the
  // draft and clears its error. Leaving it closes nothing on the server, but the
  // draft must follow what the fields last held, so re-read it on either edge.
  let add_repo = if route == AddRepo || model.route == AddRepo {
    restore_add_repo_form_keeping(model.store, busy=model.add_repo.busy)
  } else {
    model.add_repo
  }
  let base = {
    ..model,
    route,
    composer,
    add_repo,
    visit: model.visit + 1,
    detail_seq: model.detail_seq + 1,
    detail: None,
    missing: None,
    detail_pending: false,
    // Every per-task editor belongs to the task that was open; the URL is the
    // source of truth, so a route change drops all of it. GILIR-29 restores the
    // stored comment draft from the detail reply itself (`DetailLoaded`), which
    // is the only place the task id is needed.
    comment: "",
    comment_busy: false,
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
    // A pane failure belongs to the task it described; a different route must
    // not inherit it, and leaving the task must not keep it (nothing would
    // ever clear it, and it would drive the retry timer forever).
    detail_error: None,
    body_editor: {
      ..empty_body_editor(),
      generation: model.body_editor.generation + 1,
    },
    // Returning to a task (A -> B -> A, or Back from the queue) must not reopen
    // an inspector overlay left open on an earlier visit.
    mobile_inspector_for: None,
  }
  let (base, detail) = request_detail(base, emit)
  // Each routed form focuses its own first field once Rabbita has mounted it:
  // main autofocuses the add-repository path input and the composer's title.
  if route == NewTask {
    let _ = focus_new_task_title()
    (base, detail)
  } else if route == AddRepo {
    (base, @rabbita.batch([detail, focus_add_repo_path_cmd()]))
  } else {
    (base, detail)
  }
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
          { ..model, detail: None, missing: Some(key), detail_pending: false, },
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
/// Request the filtered task list. The reply is tagged with `filters`, so a
/// reply for a query the user has already left is dropped even when no request
/// is outstanding. A failure lands in the queue's own banner, not the global
/// error that the header and composer share.
fn cmd_tasks(filters : QueueFilters, emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  rpc_cmd(
    "task.list",
    filters.args(),
    slot="task.list",
    fn(result) {
      match result {
        Ok(value) => emit(TasksLoaded(filters, queue_tasks(value, [])))
        Err(error) => emit(TasksFailed(filters, error_text(error.message)))
      }
    },
  )
}

///|
/// Decode a `task.list` envelope as the typed `@domain.Task` rows the inspector's
/// blocker picker needs. A row that does not decode is skipped: the picker is a
/// convenience and main's `blockerSource` degrades the same way.
fn task_array(value : @json.Json) -> Array[Task] {
  let items : Array[Task] = []
  let entries = match value {
    @json.Json::Object(fields) =>
      match fields.get("tasks") {
        Some(@json.Json::Array(entries)) => entries
        _ => []
      }
    _ => []
  }
  for entry in entries {
    let task = @protocol.task_from_json(entry) catch { _ => continue }
    items.push(task)
  }
  items
}

///|
/// Load the unfiltered task list for the Projects card's metrics. main fetches
/// its own `task.list {}` while the projects screen is open, because the queue's
/// list is filtered server-side; a metric must not change with a filter.
fn cmd_project_tasks(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  rpc_cmd(
    "task.list",
    @json.Json::object({
      "include_all": @json.Json::boolean(true),
      "limit": @json.Json::number(0.0),
    }),
    slot="task.list.projects",
    fn(result) {
      match result {
        Ok(value) => emit(ProjectTasksLoaded(queue_tasks(value, [])))
        Err(error) => emit(ProjectTasksFailed(error_text(error.message)))
      }
    },
  )
}

///|
/// Load the repository list. Split from `cmd_load` so a management action can
/// reload just the list it changed, the way main's `loadRepos`/`loadProjects`
/// are separate.
fn cmd_list_repos(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  rpc_cmd(
    "repo.list",
    @json.Json::object({}),
    slot="repo.list",
    fn(result) {
      match result {
        Ok(value) => emit(ReposLoaded(repo_array(value)))
        Err(error) => emit(ReposFailed(error))
      }
    },
  )
}

///|
fn cmd_list_projects(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  rpc_cmd(
    "project.list",
    @json.Json::object({}),
    slot="project.list",
    fn(result) {
      match result {
        Ok(value) => emit(ProjectsLoaded(project_array(value)))
        Err(error) => emit(ProjectsFailed(error))
      }
    },
  )
}

///|
/// Reload the lists a management action changed. The row that asked for it
/// stays busy until the payload arrives: `ReposLoaded`/`ProjectsLoaded` settle
/// any row that is awaiting one, and `ReposFailed`/`ProjectsFailed` settle it
/// too so a transient error cannot wedge the row.
///
/// The reload takes the same slot as the poll, so it supersedes an in-flight
/// poll and the newest request is the one that lands. That is what stops a poll
/// started before the change from delivering the old list afterwards and
/// bringing a removed repository back.
fn reload_lists(
  emit : @cmd.Emit[Msg],
  repos~ : Bool = false,
  projects~ : Bool = false,
) -> @cmd.Cmd {
  let reloads : Array[@cmd.Cmd] = []
  if repos {
    reloads.push(cmd_list_repos(emit))
  }
  if projects {
    reloads.push(cmd_list_projects(emit))
  }
  @rabbita.batch(reloads)
}

///|
/// Load the projects, repositories and queue status. The task list loads
/// through `cmd_tasks` so every caller has to pass the filters, and the
/// projects metrics through `cmd_project_tasks`.
fn cmd_lists(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  // Each list request owns its slot, so a poll supersedes the previous poll of
  // the same list instead of racing it.
  let projects = cmd_list_projects(emit)
  let repos = cmd_list_repos(emit)
  let project_tasks = cmd_project_tasks(emit)
  let status = load_service_cmd(emit)
  @rabbita.batch([projects, repos, project_tasks, status])
}

///|
/// The `service.status` read, owning its own slot and banner. GILIR-32's
/// `decode_service` keeps an unknown count unknown (`-`) and surfaces
/// `watcher_error`, which the old inline decode dropped.
fn load_service_cmd(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  rpc_cmd(
    "service.status",
    @json.Json::object({}),
    slot="service.status",
    fn(result) {
      match result {
        Ok(value) => emit(ServiceLoaded(decode_service(value)))
        Err(error) => emit(ServiceFailed(error.message))
      }
    },
  )
}

///|
/// The full refresh: every list plus the filtered task list.
fn cmd_load(model : Model, emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  @rabbita.batch([cmd_lists(emit), cmd_tasks(model.filters, emit)])
}

///|
/// Decode a `task.show` result. The wire result is the detail object; keep the
/// remaining payload as the activity feed.
fn decode_detail(value : @json.Json) -> TaskDetail? {
  try {
    let task = @protocol.task_from_json(
      field(value, "task").unwrap_or(@json.null),
    )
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
          let entry = @protocol.session_from_json(item) catch { _ => continue }
          sessions.push(entry)
        }
      _ => ()
    }
    let attempt : DispatchAttempt? = match field(value, "attempt") {
      Some(json) =>
        if json is @json.Json::Object(_) {
          Some(@protocol.attempt_from_json(json)) catch {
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
fn cmd_detail(emit : @cmd.Emit[Msg], key : String, seq : Int32) -> @cmd.Cmd {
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
/// One task write. A success reports `notice` (via `ActionSucceeded`, which
/// also refreshes) and a failure stays on `model.error` for the owning form,
/// matching main's inline per-form errors.
fn cmd_action(
  emit : @cmd.Emit[Msg],
  command : String,
  args : @json.Json,
  notice~ : String,
) -> @cmd.Cmd {
  // Writes are never superseded: no slot.
  rpc_cmd(command, args, fn(result) {
    match result {
      Ok(_) => emit(ActionSucceeded(notice))
      Err(error) => emit(Failed(error.message))
    }
  })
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
  rpc_cmd("task.update", args, fn(result) {
    match result {
      Ok(_) => emit(PropertySaved(task_id, status, priority, repo_id))
      Err(error) => emit(PropertyFailed(task_id, error.message))
    }
  })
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
              if present {
                None
              } else {
                Some(blocker_id)
              },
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
    @json.Json::object({
      "project_id": @json.Json::number(project_id.to_double()),
      "include_all": @json.Json::boolean(true),
      "limit": @json.Json::number(0.0),
    }),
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
/// One `service.update` write, reporting the control it belongs to so the
/// matching busy flag clears and the notice names the change.
fn service_update_cmd(
  emit : @cmd.Emit[Msg],
  control : ServiceControl,
  args : @json.Json,
) -> @cmd.Cmd {
  rpc_cmd("service.update", args, fn(result) {
    match result {
      Ok(value) => {
        let (acknowledged_paused, acknowledged_max) = decode_acknowledged(value)
        emit(ServiceUpdated(control, acknowledged_paused, acknowledged_max))
      }
      Err(error) => emit(ServiceUpdateFailed(control, error.message))
    }
  })
}

///|
/// Load the body editor for a task. A stored draft that matches the saved body
/// carries no information and is dropped; a different one surfaces in view mode
/// with the unsaved bar, so returning to a task is not a mode switch.
fn load_body_editor(
  store : DraftStore,
  editor : BodyEditor,
  task : Task,
) -> BodyEditor {
  let key = task_body_draft_key(task.id)
  let base = task.body
  let stored = store.load_text(key)
  let has_draft = match stored {
    Some(value) => value != base
    None => false
  }
  match stored {
    Some(value) => if value == base { store.clear_draft(key) }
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
/// Follow live updates into the draft without ever overwriting the user's own
/// work. A pinned draft that now matches the server body is dropped.
fn follow_body(
  store : DraftStore,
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
        Some(id) => store.clear_draft(task_body_draft_key(id))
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
      { ..editor, base: incoming, base_updated_at: task.updated_at, }
    }
  } else if !editor.editing || !editor.touched {
    {
      ..editor,
      base: incoming,
      draft: incoming,
      base_updated_at: task.updated_at,
    }
  } else {
    { ..editor, base: incoming, base_updated_at: task.updated_at, }
  }
}

///|
/// Record an edit to the draft. The draft is the user's own whenever it diverges
/// from the accepted body, and the stored draft follows it.
fn update_body_draft(
  store : DraftStore,
  editor : BodyEditor,
  value : String,
) -> BodyEditor {
  let changed = value != editor.base
  match editor.task {
    Some(id) =>
      if changed {
        store.save_text(task_body_draft_key(id), value)
      } else {
        store.clear_draft(task_body_draft_key(id))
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
fn discard_body(store : DraftStore, editor : BodyEditor) -> BodyEditor {
  match editor.task {
    Some(id) => store.clear_draft(task_body_draft_key(id))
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
            _ =>
              return emit(
                BodySaveFailed(generation, id, "cannot decode the saved task"),
              )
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
  rpc_cmd(command, args, fn(result) {
    match result {
      Ok(_) => emit(ActionDone(key, visit, action, sent~))
      Err(error) =>
        emit(ActionFailed(key, visit, action, error_text(error.message)))
    }
  })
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
/// The `task.create` request. The created task's ID is decoded from the
/// response so the dashboard can navigate straight to it, like the original.
fn cmd_create(emit : @cmd.Emit[Msg], args : @json.Json) -> @cmd.Cmd {
  rpc_cmd("task.create", args, fn(result) {
    match result {
      Ok(value) => {
        let created = @protocol.task_from_json(value) catch {
          _ => return emit(Created(None))
        }
        emit(Created(Some(created.id.to_string())))
      }
      Err(error) => emit(CreateFailed(error_text(error.message)))
    }
  })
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
  rpc_cmd(command, args, fn(result) {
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
                    key, visit, comment_id, "cannot decode the saved comment",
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
  })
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
  @cmd.custom_cmd(
    fn(_scheduler) { focus_selector(selector) },
    kind=@cmd.after_render,
  )
}

///|
/// Focus the body textarea with the caret at the end after the render that
/// mounts it.
fn body_focus_cmd() -> @cmd.Cmd {
  @cmd.custom_cmd(
    fn(_scheduler) { focus_body_editor() },
    kind=@cmd.after_render,
  )
}

///|
/// Seed, focus and select the title editor after the render that mounts it.
fn open_title_cmd(title : String) -> @cmd.Cmd {
  @cmd.custom_cmd(
    fn(_scheduler) { open_title_editor(title) },
    kind=@cmd.after_render,
  )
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
pub fn Model::comment_editor(
  self : Model,
  comment_id : Int64,
) -> CommentEditor? {
  for editor in self.comment_editors {
    if editor.comment_id == comment_id {
      return Some(editor)
    }
  }
  None
}

///|
pub fn Model::with_comment_editor(
  self : Model,
  editor : CommentEditor,
) -> Model {
  let next : Array[CommentEditor] = []
  for existing in self.comment_editors {
    if existing.comment_id != editor.comment_id {
      next.push(existing)
    }
  }
  next.push(editor)
  { ..self, comment_editors: next, }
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
/// The stored new-task draft, if any. A draft that is not an object is corrupt
/// and reads as absent.
fn load_new_task_draft(store : DraftStore) -> NewTaskDraft? {
  match store.load_draft(new_task_draft_key()) {
    Some(value) => NewTaskDraft::from_json(value)
    None => None
  }
}

///|
/// Restore the composer for a fresh open: the defaults from the queue scope,
/// the stored draft on top, then the repository fallback and the two project
/// effects. Storage is read but never written here, so the draft only ever
/// holds what the user typed.
fn open_composer(model : Model) -> Composer {
  let scope = Model::new_task_scope(model)
  let defaults = new_task_defaults(scope, model.repos)
  let form = restore_new_task_form(
    load_new_task_draft(model.store),
    defaults,
    model.repos,
    model.projects,
    scope.project,
  )
  {
    form,
    mode: Write,
    busy: false,
    error: "",
    awaiting_repos: model.repos.length() == 0,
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
        {
          ..model,
          action_busy: Some(action),
          composer_error: "",
          comment_busy: sent && action == SendComment,
        },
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
/// Persist the form after an edit, exactly like the original's `update()`.
fn save_new_task_draft(store : DraftStore, form : NewTaskForm) -> Unit {
  store.save_draft(new_task_draft_key(), encode_new_task_draft(form).to_json())
}

///|
/// Apply main's filter hygiene and, when the query changed, reset the rows and
/// reload. main's `TaskList` owns the collapse overrides and unmounts when a
/// new query empties the list, so a query change drops them; a same-query
/// refresh keeps them.
fn with_filters(model : Model, next : QueueFilters, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  let filters = sanitize_filters(
    next,
    model.projects,
    model.repos,
    model.projects_loaded,
    model.repos_loaded,
  )
  if filters == model.filters {
    return ({ ..model, filters }, @rabbita.none)
  }
  // A new query clears the rows so the panel never shows another filter's
  // results while the request is in flight. It also drops every collapse
  // override, so Done starts collapsed again and other groups reopen.
  let base = {
    ..model,
    filters,
    collapsed: Map([]),
    tasks: [],
    tasks_query: filters,
    tasks_loading: true,
    tasks_pending: true,
    tasks_error: None,
  }
  (base, cmd_tasks(filters, emit))
}

///|
fn with_filter_field(
  model : Model,
  field : FilterField,
  value : String,
  emit : @cmd.Emit[Msg],
) -> (Model, @cmd.Cmd) {
  let next = match field {
    Project => { ..model.filters, project: value, repo: "" }
    Repo => { ..model.filters, repo: value }
    Status => { ..model.filters, status: value }
    Priority => { ..model.filters, priority: value }
  }
  with_filters(model, next, emit)
}

///|
fn update(model : Model, msg : Msg, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  match msg {
    Refresh => {
      // One refresh path: lists plus the open detail, whichever triggered it.
      // A refresh asks for a fresh list, so it is pending like a query change.
      let base = {
        ..model,
        busy: true,
        error: "",
        tasks_pending: true,
        service_error: None,
        detail_error: None,
      }
      let (base, detail) = request_detail(base, emit, force=true)
      (base, @rabbita.batch([cmd_load(base, emit), detail]))
    }
    TasksLoaded(query, rows) => {
      // A reply for a query the user already left must not replace the rows.
      if query != model.filters {
        return (model, @rabbita.none)
      }
      // Tombstoned ids never come back, whatever a pre-delete payload says.
      let tasks = if model.deleted.length() == 0 {
        rows
      } else {
        rows.filter(fn(task) { !model.deleted.contains(task.id) })
      }
      // main's `sortTasks` runs on every reply; sorting here keeps the
      // invariant even when rows arrive from a test or a replayed payload.
      let tasks = sort_queue_tasks(tasks)
      (
        {
          ..model,
          tasks,
          tasks_query: query,
          tasks_loading: false,
          tasks_pending: false,
          tasks_error: None,
          busy: false,
        },
        @rabbita.none,
      )
    }
    TasksFailed(query, message) => {
      if query != model.filters {
        return (model, @rabbita.none)
      }
      // Rows already on screen stay; the banner says they are stale.
      (
        {
          ..model,
          tasks_loading: false,
          tasks_pending: false,
          tasks_error: Some(message),
          busy: false,
        },
        @rabbita.none,
      )
    }
    ProjectsLoaded(projects) => {
      // Apply GILIR-31's filter hygiene against the list that just arrived. A
      // project that disappeared clears itself from the filters (and from the
      // composer's scope), so the queue never stays scoped to nothing.
      let filters = sanitize_filters(
        model.filters,
        projects,
        model.repos,
        true,
        model.repos_loaded,
      )
      let (model, cmd) = with_filters(
        { ..model, projects, projects_loaded: true },
        filters,
        emit,
      )
      // main's composer tracks the project list (GILIR-29), so a project
      // arriving later can complete the auto-selection it deferred.
      let composer = if model.route == NewTask {
        {
          ..model.composer,
          form: auto_select_project(
            model.composer.form,
            model.repos,
            projects,
            model.new_task_scope().project,
          ),
        }
      } else {
        model.composer
      }
      let next = {
        ..model,
        composer,
        projects,
        projects_error: None,
        projects_loaded: true,
        // The reload that a project command triggered lands here: every project
        // row and the create form drop their busy state now, with the new list
        // on screen.
        projects_load: Ready,
        project_rows: model.project_rows.map(fn(_id, state) {
          settled_project_row(state)
        }),
        new_project: { ..model.new_project, busy: false },
      }
      let pruned = next.prune_manage_rows()
      // A finished rename hands focus back to its Rename button, the way main's
      // `createEffect` does once the editor closes.
      let renamed = model.project_rows
        .iter()
        .filter(fn(entry) { was_renaming(entry.1) })
        .map(fn(entry) { entry.0 })
        .collect()
      let focus = if renamed.length() == 1 {
        manage_focus_cmd(selector_for("data-project-rename", renamed[0]))
      } else {
        @rabbita.none
      }
      (
        {
          ..next,
          project_rows: pruned.project_rows,
          repo_rows: pruned.repo_rows,
        },
        @rabbita.batch([cmd, focus]),
      )
    }
    ReposLoaded(repos) => {
      // GILIR-31's hygiene: a selected repository that disappeared clears, and a
      // repository no longer linked to the selected project clears with it.
      let filters = sanitize_filters(
        model.filters,
        model.projects,
        repos,
        model.projects_loaded,
        true,
      )
      let (model, cmd) = with_filters(
        { ..model, repos, repos_loaded: true },
        filters,
        emit,
      )
      // The original mounts the composer only once repositories exist, so the
      // first arrival re-runs the restore (GILIR-29). Later arrivals are polls:
      // re-running them would undo the user's choice. The restore also re-runs
      // the project effects, so a new repository link can complete an
      // auto-selection even when the project list polled first.
      let composer = if model.route == NewTask &&
        model.composer.awaiting_repos &&
        repos.length() > 0 {
        { ..open_composer({ ..model, repos, }), }
      } else if model.route == NewTask {
        {
          ..model.composer,
          form: auto_select_project(
            model.composer.form,
            repos,
            model.projects,
            model.new_task_scope().project,
          ),
        }
      } else {
        model.composer
      }
      let next = {
        ..model,
        composer,
        repos,
        repos_error: None,
        repos_loaded: true,
        // The reload that a repository command (or a successful add) triggered
        // lands here, so rows and the add form settle against the new list.
        repos_load: Ready,
        repo_rows: model.repo_rows.map(fn(_id, state) { settled_repo_row(state) }),
        add_repo: { ..model.add_repo, busy: false },
      }
      let pruned = next.prune_manage_rows()
      // First run: the form only mounts once the empty list has arrived, so
      // focus the path input now (main passes `autofocus` to the queue form).
      let focus = if model.route == Queue &&
        model.repos_load != Ready &&
        repos.length() == 0 {
        focus_add_repo_path_cmd()
      } else {
        @rabbita.none
      }
      (
        {
          ..next,
          repo_rows: pruned.repo_rows,
          project_rows: pruned.project_rows,
        },
        @rabbita.batch([cmd, focus]),
      )
    }
    SetFilter(field, value) => with_filter_field(model, field, value, emit)
    ClearFilters => with_filters(model, empty_filters(), emit)
    ToggleMoreFilters => ({ ..model, more_filters: !model.more_filters }, @rabbita.none)
    ToggleGroup(status) => {
      let collapsed = model.collapsed.copy()
      let next = !group_collapsed(model.collapsed, status, model.filters.status)
      collapsed.set(status, next)
      ({ ..model, collapsed }, @rabbita.none)
    }
    TasksRetry =>
      // main's `refreshTasks` only refetches: a retry with the same query keeps
      // the rows and the loader state, and just clears the banner.
      (
        { ..model, tasks_error: None, tasks_pending: true },
        cmd_tasks(model.filters, emit),
      )
    ReposFailed(error) =>
      (
        {
          ..model,
          repos_load: Failed,
          // GILIR-30's management rows and GILIR-32's shell banner share one
          // failure arm: the row settles and the banner shows the same text.
          repos_error: Some(error_text(error.message)),
          error: error_text(error.message),
          // A failed reload must not wedge a row: main's `finally` clears busy.
          repo_rows: model.repo_rows.map(fn(_id, state) { settled_repo_row(state) }),
          add_repo: { ..model.add_repo, busy: false },
        },
        @rabbita.none,
      )
    ProjectsFailed(error) =>
      (
        {
          ..model,
          projects_load: Failed,
          projects_error: Some(error_text(error.message)),
          error: error_text(error.message),
          project_rows: model.project_rows.map(fn(_id, state) {
            settled_project_row(state)
          }),
          new_project: { ..model.new_project, busy: false },
        },
        @rabbita.none,
      )
    AddRepo(msg) => update_add_repo(model, msg, emit)
    NewProject(msg) => update_new_project(model, msg, emit)
    RepoRow(id, msg) => update_repo_row(model, id, msg, emit)
    ProjectRow(id, msg) => update_project_row(model, id, msg, emit)
    ViewProjectTasks(id) => {
      // main's metrics button scopes the queue to that project and goes there:
      // the queue's project filter is the scope, so one filter serves both the
      // sidebar and the composer's defaults.
      let (scoped, filters_cmd) = with_filter_field(
        model,
        Project,
        id.to_string(),
        emit,
      )
      let (base, detail) = apply_route(scoped, Queue, emit)
      (
        base,
        @rabbita.batch([filters_cmd, detail, history_cmd(emit, "/")]),
      )
    }
    ProjectFilterChanged(project) => {
      let value = match project {
        Some(id) => id.to_string()
        None => ""
      }
      with_filter_field(model, Project, value, emit)
    }
    ProjectTasksLoaded(tasks) => {
      // Tombstoned ids never come back, whatever a pre-delete payload says.
      let tasks = if model.deleted.length() == 0 {
        tasks
      } else {
        tasks.filter(fn(task) { !model.deleted.contains(task.id) })
      }
      ({ ..model, project_tasks: tasks }, @rabbita.none)
    }
    ProjectTasksFailed(_message) =>
      // A failed metric fetch must not wedge anything: main resets the counts to
      // empty and the rows still render with zero.
      ({ ..model, project_tasks: [] }, @rabbita.none)
    ServiceLoaded(service) =>
      match service {
        Some(view) =>
          ({ ..model.apply_service(view), service_error: None }, @rabbita.none)
        // A payload that did not decode keeps the last snapshot rather than
        // flashing the unknown state.
        None => (model, @rabbita.none)
      }
    ServiceFailed(message) =>
      // main keeps the last snapshot on a failed refresh and shows the error in
      // the banner; it does not blank the strip.
      ({ ..model, service_error: Some(error_text(message)), }, @rabbita.none)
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
      // The snapshot is always accepted: activity, blockers and status must
      // never freeze behind a body save. Only the body is guarded, and only
      // when the snapshot predates the accepted baseline (main's late poll).
      let fresh = model.body_editor.task != Some(detail.task.id)
      let editor = if fresh {
        load_body_editor(model.store, model.body_editor, detail.task)
      } else {
        follow_body(model.store, model.body_editor, detail.task)
      }
      let task = if detail.task.updated_at < model.body_editor.base_updated_at {
        // Keep the newer accepted body so the pane and the editor agree.
        { ..detail.task, body: editor.base, }
      } else {
        detail.task
      }
      let comment = if fresh {
        // A fresh visit restores that task's stored comment draft (GILIR-29).
        model.store.load_text(comment_draft_key(detail.task.id)).unwrap_or("")
      } else {
        model.comment
      }
      let detail = { ..detail, task, }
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
      let blocker_choice = if model.blocker_choice.length() == 0 ||
        choice_offered {
        model.blocker_choice
      } else {
        ""
      }
      // The inspector's Add-blocker picker lists the task's project. Load it
      // once per project, when the open task moves to another one, and whenever
      // a write or live change asks for a reload (main's
      // `refreshAfterTaskChange`).
      let load_blockers = !model.blocker_loading &&
        (
          model.blocker_reload ||
          model.blocker_loaded_for != Some(detail.task.project_id)
        )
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
          busy: false,
          detail_error: None,
          body_editor: editor,
          comment,
          comment_editors: editors,
          blocker_loading: if load_blockers {
            true
          } else {
            model.blocker_loading
          },
          blocker_load_error: if load_blockers {
            ""
          } else {
            model.blocker_load_error
          },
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
    SetView(view) => {
      // The URL is the source of truth: the route is applied now (so the view,
      // the composer's restored draft and the selection switch together) and the
      // path is pushed as one more history entry. The `UrlChanged` the effect
      // reports then short-circuits, because the route already matches.
      let path = match view {
        Queue => "/"
        Projects => "/projects"
        NewTask => "/tasks/new"
      }
      match nav_target(model.route, path) {
        Some(target) => {
          let (base, detail) = apply_route(model, parse_route(target), emit)
          (base, @rabbita.batch([detail, history_cmd(emit, target)]))
        }
        None => (model, @rabbita.none)
      }
    }
    CloseTask => {
      // main's `goToQueue`: the pane closes at once (dropping its drafts and
      // bumping the body-editor generation, so a late save cannot apply) and the
      // queue's path is pushed.
      let (base, detail) = apply_route(model, Queue, emit)
      (base, @rabbita.batch([detail, history_cmd(emit, "/")]))
    }
    FormChanged(field) =>
      // An edit before the repositories arrive must not overwrite the stored
      // draft's repository with the empty select value: the original cannot
      // type into a composer it has not mounted yet.
      if model.composer.awaiting_repos {
        (
          { ..model, composer: { ..model.composer, error: "", }, },
          @rabbita.none,
        )
      } else {
        let form = apply_form_field(
          model.composer.form,
          field,
          model.repos,
          model.projects,
          model.new_task_scope().project,
        )
        save_new_task_draft(model.store, form)
        (
          { ..model, composer: { ..model.composer, form, error: "", }, },
          @rabbita.none,
        )
      }
    ComposerModeChanged(mode) =>
      ({ ..model, composer: { ..model.composer, mode, }, }, @rabbita.none)
    CreateRequested =>
      // A double submit must not create two tasks.
      if model.composer.busy {
        (model, @rabbita.none)
      } else {
        match model.composer.form.submission(model.repos, model.projects) {
          Err(message) => {
            if js_trim(model.composer.form.title).length() == 0 {
              let _ = focus_new_task_title()
            }
            (
              { ..model, composer: { ..model.composer, error: message, }, },
              @rabbita.none,
            )
          }
          Ok(args) =>
            (
              {
                ..model,
                composer: { ..model.composer, busy: true, error: "", },
              },
              cmd_create(emit, args),
            )
        }
      }
    Created(id) => {
      // The write may resolve after the user navigated away (cancel, Back). Only
      // take them to the result when the composer is still the current page;
      // otherwise the create must not replace the entry they chose. The composer
      // state is cleared either way, so a later visit starts fresh.
      model.store.clear_draft(new_task_draft_key())
      let cleared = {
        ..model,
        composer: { ..empty_composer(), },
        comment: "",
        busy: false,
      }
      let (notified, notice) = notify(cleared, "Task created", emit)
      if model.route != NewTask {
        (notified, @rabbita.batch([notice, cmd_load(notified, emit)]))
      } else {
        let path = match created_path(id) {
          Some(path) => path
          None => "/"
        }
        // Replace the composer entry so Back cannot reopen a submitted form.
        (
          notified,
          @rabbita.batch([
            notice,
            cmd_load(notified, emit),
            history_cmd(emit, path, replace=true),
          ]),
        )
      }
    }
    CreateFailed(message) =>
      (
        {
          ..model,
          composer: { ..model.composer, busy: false, error: message, },
        },
        @rabbita.none,
      )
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
    // A submitted note clears its stored draft even when the reply lands after
    // the user moved on (GILIR-29's `CommentConsumed`): the server accepted it,
    // so it must not resurrect as a draft on the next visit. Only the visible
    // text and the composer state are gated on the pane still showing that
    // task and visit.
    ActionDone(key, visit, action, sent~) => {
      if sent && action == SendComment {
        match TaskId::parse(key) {
          Some(id) => model.store.clear_draft(comment_draft_key(id))
          None => ()
        }
      }
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        let base = {
          ..model,
          action_busy: None,
          composer_error: "",
          comment_busy: false,
          comment: if sent {
            ""
          } else {
            model.comment
          },
        }
        update(base, Refresh, emit)
      }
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
            comment_busy: false,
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
            cmd_load(base, emit),
            detail,
            history_cmd(emit, "/", replace=true),
          ]),
        )
      } else {
        // Another task's pane is unaffected, so its in-flight reply is left
        // alone; only the deleted row leaves this snapshot.
        (base, cmd_load(base, emit))
      }
    }
    DeleteFailed(key, visit, message) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        // Live events skipped the pane while the delete ran, so re-read it.
        let (base, detail) = request_detail(
          { ..model, delete_busy: false, delete_error: error_text(message), },
          emit,
          force=true,
        )
        (base, @rabbita.batch([detail, focus_cmd("[data-confirm-delete]")]))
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
        ({ ..model, editing_title: false, title_error: "", }, @rabbita.none)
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
                Some({ ..detail, task: { ..detail.task, title: task.title, }, })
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
        (base, @rabbita.batch([cmd_load(base, emit), detail]))
      }
    TitleSaveFailed(key, visit, message) =>
      if visit != model.visit || model.selected_key() != Some(key) {
        (model, @rabbita.none)
      } else {
        (
          { ..model, title_busy: false, title_error: error_text(message), },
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
      match
        (model.comment_editor(comment_id), model.detail, model.selected_key()) {
        (Some(editor), Some(detail), Some(key)) =>
          if editor.busy || editor.mode != EditComment {
            (model, @rabbita.none)
          } else {
            match
              comment_edit_plan(
                model.original_comment(comment_id),
                editor.draft,
              ) {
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
      match
        (model.comment_editor(comment_id), model.detail, model.selected_key()) {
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
          Some(detail) =>
            Some(apply_comment_change(detail, comment_id, comment))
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
    PauseToggled =>
      // main does not flip optimistically: the strip keeps its state until the
      // write answers, and the controls are disabled meanwhile.
      match (model.service, model.pause_busy) {
        (Some(service), false) => {
          let next = !service.paused
          (
            { ..model, pause_busy: true, },
            service_update_cmd(
              emit,
              PauseTo(next),
              @json.Json::object({ "paused": @json.Json::boolean(next) }),
            ),
          )
        }
        _ => (model, @rabbita.none)
      }
    ConcurrencyStepped(delta) =>
      match (model.service, model.concurrency_busy) {
        (Some(service), false) =>
          match service.max_concurrency {
            Some(current) => {
              let next = current + delta
              if next < 1 {
                (model, @rabbita.none)
              } else {
                (
                  { ..model, concurrency_busy: true, },
                  service_update_cmd(
                    emit,
                    ConcurrencyTo(next),
                    @json.Json::object({
                      "max_concurrency": @json.Json::number(next.to_double()),
                    }),
                  ),
                )
              }
            }
            None => (model, @rabbita.none)
          }
        _ => (model, @rabbita.none)
      }
    ServiceUpdated(control, acknowledged_paused, acknowledged_max) => {
      // Apply the acknowledged fields so a slow status refresh cannot leave the
      // strip on the old settings and let a second click re-send a stale value.
      let service = match model.service {
        Some(view) => {
          let paused = match acknowledged_paused {
            Some(value) => value
            None => view.paused
          }
          let max = match acknowledged_max {
            Some(value) => Some(value)
            None => view.max_concurrency
          }
          Some({ ..view, paused, max_concurrency: max, })
        }
        None => model.service
      }
      let cleared = match control {
        PauseTo(_) => { ..model, pause_busy: false, service, }
        ConcurrencyTo(_) => { ..model, concurrency_busy: false, service, }
      }
      let (notified, notice) = notify(cleared, control.notice(), emit)
      (notified, @rabbita.batch([notice, load_service_cmd(emit)]))
    }
    ServiceUpdateFailed(control, message) => {
      let cleared = match control {
        PauseTo(_) => { ..model, pause_busy: false, }
        ConcurrencyTo(_) => { ..model, concurrency_busy: false, }
      }
      let (notified, notice) = notify(cleared, error_text(message), emit)
      (notified, notice)
    }
    RetryService => (model, load_service_cmd(emit))
    RetryProjects => (model, cmd_list_projects(emit))
    RetryRepos => (model, cmd_list_repos(emit))
    RetryLiveRequested => (
      model,
      @cmd.effect(fn() noraise { retry_events() }),
    )
    LiveOpened => {
      // A (re)connected stream starts at the live edge, so changes that landed
      // while it was down would never be delivered. Reload once on every open:
      // the server fixes the cursor before it sends headers, so this closes the
      // gap main closed by comparing `after` with the fresh revision.
      // This is also the page's first load: mount issues none of its own, so
      // the lists are read once instead of once on mount and again here.
      let (base, detail) = request_detail({ ..model, live_error: None, booted: true }, emit, force=true)
      ({ ..base, service_error: None }, @rabbita.batch([cmd_load(base, emit), detail]))
    }
    LiveFailed(message) => {
      // The stream reconnects on its own 1 s -> 15 s backoff. The banner offers
      // an immediate Retry rather than waiting out the delay.
      let failed = { ..model, live_error: Some(error_text(message)) }
      if model.booted {
        (failed, @rabbita.none)
      } else {
        // The stream never delivered a frame, so the deferred first load must
        // not wait for it: read the lists and the open task now.
        let (base, detail) = request_detail({ ..failed, booted: true }, emit, force=true)
        (base, @rabbita.batch([cmd_load(base, emit), detail]))
      }
    }
    LiveIdle => reload_failed(model, emit)
    ServiceEvent(text) => {
      let parsed = @json.parse(text) catch { _ => @json.null }
      match decode_service(parsed) {
        Some(view) => {
          let next_start = match view.started_at {
            Some(value) => value
            None => 0L
          }
          // A restart invalidates every cursor, so reload lists and the open
          // detail even when no event id advances.
          let restarted = model.started_at != 0L &&
            next_start != 0L &&
            next_start != model.started_at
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
                cmd_load(base, emit),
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
    Notify(message) => notify(model, message, emit)
    NoticeExpired(seq) =>
      if seq == model.notice_seq {
        ({ ..model, notice: "", }, @rabbita.none)
      } else {
        (model, @rabbita.none)
      }
    ActionSucceeded(message) => {
      let (notified, notice) = notify(model, message, emit)
      let (refreshed, refresh) = update(notified, Refresh, emit)
      (refreshed, @rabbita.batch([notice, refresh]))
    }
    ToggleLeftPanel =>
      ({ ..model, left_open: !model.left_open, }, @rabbita.none)
    ToggleRightPanel =>
      // Closing the inspector also dismisses any mobile overlay keyed to it, so
      // a narrow viewport does not jump straight back into the closed panel.
      if model.right_open {
        (
          { ..model, right_open: false, mobile_inspector_for: None, },
          @rabbita.none,
        )
      } else {
        ({ ..model, right_open: true, }, @rabbita.none)
      }
    ResizeStarted(side, client_x) => {
      let (width, min, max, selector, direction) = match side {
        QueueSide => (model.left_width, LEFT_MIN, LEFT_MAX, ".queue-panel", 1.0)
        InspectorSide =>
          (model.right_width, RIGHT_MIN, RIGHT_MAX, ".inspector-panel", -1.0)
      }
      (
        { ..model, dragging: Some(side), },
        start_panel_drag_cmd(
          emit, side, selector, direction, client_x, width, min, max,
        ),
      )
    }
    ResizeEnded(side, width) => {
      let (clamped, key) = match side {
        QueueSide => (clamp_width(width, LEFT_MIN, LEFT_MAX), PANEL_LEFT_KEY)
        InspectorSide =>
          (clamp_width(width, RIGHT_MIN, RIGHT_MAX), PANEL_RIGHT_KEY)
      }
      let next = match side {
        QueueSide => { ..model, left_width: clamped, dragging: None, }
        InspectorSide => { ..model, right_width: clamped, dragging: None, }
      }
      (next, store_width_cmd(model.store, key, clamped))
    }
    OpenMobileInspector =>
      // Opening the overlay also opens the panel itself: a person may have
      // collapsed the inspector on desktop before narrowing to a phone, and the
      // Inspector button must still reveal it.
      (
        {
          ..model,
          right_open: true,
          mobile_inspector_for: model.selected_key(),
        },
        @rabbita.none,
      )
    CloseMobileInspector =>
      ({ ..model, mobile_inspector_for: None, }, @rabbita.none)
    Failed(message) =>
      (
        {
          ..model,
          busy: false,
          // A global failure releases the per-write busy guards too, so a
          // transient error cannot wedge the composer (main's `catch` clears the
          // pane's busy signal the same way).
          action_busy: None,
          comment_busy: false,
          error: error_text(message),
        },
        @rabbita.none,
      )
    CommentChanged(value) => {
      // The draft follows the composer for the task that is loaded. Polls for
      // the same task never touch it, so typing is never clobbered (GILIR-29),
      // and the composer's own error clears as soon as the user types
      // (GILIR-26/27).
      match model.body_editor.task {
        Some(id) => {
          let key = comment_draft_key(id)
          if value.length() > 0 {
            model.store.save_text(key, value)
          } else {
            model.store.clear_draft(key)
          }
        }
        None => ()
      }
      ({ ..model, comment: value, composer_error: "", }, @rabbita.none)
    }
    DependencyChanged(value) =>
      ({ ..model, blocker_text: value, }, @rabbita.none)
    PropertyChanged(name, value) =>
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
                  Some(status) =>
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
                // main's `Number(value)`: a select value that is not a whole
                // positive id is not a repo, so the patch is dropped.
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
    BlockerAddRequested =>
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
                None =>
                  (
                    {
                      ..model,
                      blocker_error: "Choose a task to add as a blocker.",
                    },
                    @rabbita.none,
                  )
              }
            } else {
              (
                {
                  ..model,
                  blocker_error: "Choose a task to add as a blocker.",
                },
                @rabbita.none,
              )
            }
          }
          (None, _) => (model, @rabbita.none)
        }
      }
    BlockerRemoveRequested(blocker) =>
      if model.blocker_busy.length() > 0 {
        (model, @rabbita.none)
      } else {
        match model.detail {
          Some(detail) =>
            (
              { ..model, blocker_busy: blocker.to_string(), blocker_error: "", },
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
        { ..base, blocker_reload: true, },
        emit,
        force=true,
      )
      (next, @rabbita.batch([cmd_load(next, emit), detail_cmd]))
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
              notice="Blocker added",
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
              notice="Blocker removed",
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
          body_editor: update_body_draft(model.store, model.body_editor, value),
        },
        @rabbita.none,
      )
    BodyModeChanged(mode) =>
      ({ ..model, body_editor: { ..model.body_editor, mode, }, }, @rabbita.none)
    BodyTaskToggled(index) =>
      // A checkbox click edits the draft only, never the server: saving stays an
      // explicit action, surfaced behind the unsaved bar.
      if model.body_editor.busy || model.body_editor.editing {
        (model, @rabbita.none)
      } else {
        let next = @markdown.toggle_task(model.body_editor.draft, index)
        // Re-rendering swaps the DOM, so focus has to go back to the same
        // checkbox or keyboard Space would only work once.
        let refocus = @cmd.custom_cmd(fn(_) {
          focus_task_checkbox(index)
        }, kind=@cmd.after_render)
        if next == model.body_editor.draft {
          (model, refocus)
        } else {
          (
            {
              ..model,
              body_editor: update_body_draft(
                model.store,
                model.body_editor,
                next,
              ),
            },
            refocus,
          )
        }
      }
    BodyDiscardRequested =>
      if model.body_editor.busy {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            body_editor: discard_body(model.store, model.body_editor),
          },
          @rabbita.none,
        )
      }
    BodySaveRequested =>
      match (model.detail, model.body_editor.task) {
        (Some(detail), Some(loaded)) if !model.body_editor.busy &&
          detail.task.id == loaded =>
          // An unchanged draft sends no request, which also keeps an untouched
          // editor from rewriting a CRLF body the textarea normalises.
          if !model.body_editor.dirty() {
            (
              {
                ..model,
                body_editor: discard_body(model.store, model.body_editor),
              },
              @rabbita.none,
            )
          } else {
            let submitted = model.body_editor.draft
            let generation = model.body_editor.generation
            (
              {
                ..model,
                body_editor: { ..model.body_editor, busy: true, error: "", },
              },
              body_save_cmd(emit, detail.task.id, generation, submitted),
            )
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
        // Clear the stored draft only if it is still the text that was saved:
        // a keystroke during the request already stored a newer draft.
        let key = task_body_draft_key(id)
        match model.store.load_text(key) {
          Some(stored) =>
            if stored == submitted {
              model.store.clear_draft(key)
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
        let saved = {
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
        }
        let (notified, notice) = notify(saved, "Body updated", emit)
        (notified, notice)
      }
    BodySaveFailed(generation, id, message) =>
      if generation != model.body_editor.generation ||
        model.body_editor.task != Some(id) {
        (model, @rabbita.none)
      } else {
        (
          {
            ..model,
            body_editor: { ..model.body_editor, busy: false, error: message, },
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
        if model.delete_busy {
          // The open task is being deleted, and the server publishes the
          // deletion before it answers: re-reading the pane now would only
          // 404. `DeleteDone` closes it; `DeleteFailed` re-reads it.
          (base, cmd_load(base, emit))
        } else {
          let (base, detail) = request_detail(base, emit, force=true)
          (base, @rabbita.batch([cmd_load(base, emit), detail]))
        }
      } else {
        (model, @rabbita.none)
      }
    }
  }
}

///|
/// Cadence for retrying a failed read while the stream has nothing to deliver.
/// main retried a failed pane on every `web.changes` response, at least every
/// 25 s; the idle keepalive is that signal here.
const RETRY_FAILED_MS : Int32 = 5000

///|
fn subscriptions(model : Model, emit : @cmd.Emit[Msg]) -> @sub.Sub {
  // The live stream carries domain events and the service state, reconnects
  // with main's backoff and pauses while the tab is hidden. There is no
  // unconditional polling timer: the only timer exists while a read has
  // failed, and it retries that read so a transient error recovers without
  // waiting for the next mutation.
  let retry : Array[@sub.Sub] = if model.read_failed() {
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
      let _ = bind_body_keys(fn() { scheduler.add(emit(BodySaveRequested)) }, fn() {
        scheduler.add(emit(BodyDiscardRequested))
      })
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
      // A direct load or refresh restores the view from the URL. The reads
      // wait for the live stream: its first frame (`LiveOpened`) or first
      // failure (`LiveFailed`) issues them, so they are not sent twice.
      let (model, _) = apply_route(
        initial(),
        parse_route(current_path()),
        emit,
      )
      (model, @rabbita.none)
    },
    update~,
    subscriptions~,
  )
  model.view(fn(model) { main_view(model, emit) })
}

///|
fn main {
  @rabbita.new(app).mount("root")
}
