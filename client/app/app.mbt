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
  type QueueSettings,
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
  /// The queue filters. Empty strings mean "no filter", matching main.
  filters : QueueFilters
  /// Whether the "More filters" panel was opened by the user. The panel also
  /// shows while a repository or priority filter is set, matching main's
  /// `showExtra = moreOpen || extraCount > 0`.
  more_filters : Bool
  /// Group collapse overrides, keyed by parent status.
  collapsed : Map[String, Bool]
  title : String
  body : String
  repo_text : String
  message : String
  error : String
  busy : Bool
  paused : Bool
  max_concurrency : Int32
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
  /// A filtered `task.list` reply, tagged with the query it answered.
  TasksLoaded(QueueFilters, Array[QueueTask])
  /// A `task.list` failure, tagged with the query it answered.
  TasksFailed(QueueFilters, String)
  ProjectsLoaded(Array[Project])
  ReposLoaded(Array[Repo])
  ServiceLoaded(QueueSettings, occupied~ : Int32?)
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
  EventTick
  EventsSeen(Int64)
  ServerEvent(String)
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
fn initial() -> Model {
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
    detail_seq: 0,
    missing: None,
    detail_pending: false,
    deleted: [],
    filters: empty_filters(),
    more_filters: false,
    collapsed: Map([]),
    title: "",
    body: "",
    repo_text: storage_get("gilir.draft.repo"),
    message: "",
    error: "",
    busy: false,
    paused: false,
    max_concurrency: 1,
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
  let tasks = self.tasks.filter(fn(task) { task.id != key })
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
/// Load the projects, repositories and queue status. The task list loads
/// through `cmd_tasks` so every caller has to pass the filters.
fn cmd_lists(emit : @cmd.Emit[Msg]) -> @cmd.Cmd {
  // Each list request owns its slot, so a poll supersedes the previous poll of
  // the same list instead of racing it.
  let projects = rpc_cmd(
    "project.list",
    @json.Json::object({}),
    slot="project.list",
    fn(result) {
      match result {
        Ok(value) => emit(ProjectsLoaded(project_array(value)))
        Err(error) => emit(Failed(error.message))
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
        Err(error) => emit(Failed(error.message))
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
          match value {
            @json.Json::Object(fields) => {
              let paused = match fields.get("paused") {
                Some(@json.Json::True) => true
                _ => false
              }
              let max = match fields.get("max_concurrency") {
                Some(@json.Json::Number(n, ..)) => n.to_int()
                _ => 1
              }
              let occupied = match fields.get("occupied") {
                Some(@json.Json::Number(n, ..)) => Some(n.to_int())
                _ => None
              }
              emit(
                ServiceLoaded({ paused, max_concurrency: max, updated_at: 0L }, occupied=occupied),
              )
            }
            _ => @rabbita.none
          }
        Err(error) => emit(Failed(error.message))
      }
    },
  )
  @rabbita.batch([projects, repos, status])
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
      let base = { ..model, busy: true, error: "", tasks_pending: true, }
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
      // Sanitize against the list that just arrived, not the previous one.
      let filters = sanitize_filters(
        model.filters,
        projects,
        model.repos,
        true,
        model.repos_loaded,
      )
      let (model, cmd) = with_filters({ ..model, projects, projects_loaded: true }, filters, emit)
      (model, cmd)
    }
    ReposLoaded(repos) => {
      let filters = sanitize_filters(
        model.filters,
        model.projects,
        repos,
        model.projects_loaded,
        true,
      )
      let (model, cmd) = with_filters({ ..model, repos, repos_loaded: true }, filters, emit)
      (model, cmd)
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
    ServiceLoaded(settings, occupied~) =>
      (
        {
          ..model,
          paused: settings.paused,
          max_concurrency: settings.max_concurrency,
          occupied,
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
            busy: false,
            detail_pending: false,
          },
          @rabbita.none,
        )
      } else {
        // Other failures leave any detail in place and surface a notice; main's
        // "Could not load this task." banner with Retry is a separate finding.
        (
          { ..model, error: error_text(error.message), busy: false, detail_pending: false },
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
        (cleared, cmd_load(cleared, emit))
      } else {
        let path = match created_path(id) {
          Some(path) => path
          None => "/"
        }
        // Replace the composer entry so Back cannot reopen a submitted form.
        (cleared, @rabbita.batch([cmd_load(cleared, emit), history_cmd(emit, path, replace=true)]))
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
      (
        { ..model, paused, },
        cmd_action(
          emit,
          "service.update",
          @json.Json::object({ "paused": @json.Json::boolean(paused) }),
          Refresh,
        ),
      )
    ConcurrencyRequested(value) =>
      (
        { ..model, max_concurrency: value, },
        cmd_action(
          emit,
          "service.update",
          @json.Json::object({
            "max_concurrency": @json.Json::number(value.to_double()),
          }),
          Refresh,
        ),
      )
    Failed(message) =>
      ({ ..model, busy: false, error: error_text(message), }, @rabbita.none)
    // The SSE stream is the primary signal. If it is unavailable (a proxy that
    // buffers it), this fallback must still refresh real data; the previous
    // version scanned task-list rows for a numeric id they never carry.
    EventTick => {
      // Polling must refresh the open detail too, or blockers and comments go
      // stale whenever SSE is unavailable. Neither list forces: a request still
      // in flight is left to finish, so a server slower than the tick can
      // answer instead of being aborted every five seconds.
      let (model, detail) = request_detail(model, emit)
      if model.tasks_pending {
        (
          model,
          @rabbita.batch([cmd_lists(emit), detail]),
        )
      } else {
        (
          { ..model, tasks_pending: true, tasks_error: None },
          @rabbita.batch([cmd_load(model, emit), detail]),
        )
      }
    }
    EventsSeen(id) => ({ ..model, last_event: id, }, cmd_load(model, emit))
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
        (base, @rabbita.batch([cmd_load(base, emit), detail]))
      } else {
        (model, @rabbita.none)
      }
    }
  }
}

///|
fn subscriptions(model : Model, emit : @cmd.Emit[Msg]) -> @sub.Sub {
  let _ = model
  // The SSE stream is the primary signal; the timer is a safety net for
  // environments where EventSource is blocked.
  @sub.batch([
    @sub.every(5000, emit(EventTick)),
    start_events(emit),
    start_history(emit),
    start_body_clicks(emit),
    start_body_keys(emit),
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
      subscribe_events(fn(text) { scheduler.add(emit(ServerEvent(text))) })
      Some({ unload: fn(_scheduler) { () }, update_tagger: fn(_error) { () }, })
    }),
  )
}

///|
fn app() -> @rabbita.Val[Html] {
  let (model, emit) = @rabbita.create_state_with_init(
    init=fn(emit) {
      // A direct load or refresh restores the view from the URL.
      let (model, detail) = apply_route(initial(), parse_route(current_path()), emit)
      (model, @rabbita.batch([cmd_load(model, emit), detail]))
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
