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
#derive(Eq, @debug.Debug)
pub(all) enum View {
  Queue
  Projects
  NewTask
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
  selected : TaskId?
  filter : TaskStatus?
  view : View
  /// The new-task composer, including its own form-local error.
  composer : Composer
  /// Draft storage. The browser wraps `localStorage`; tests capture a map.
  store : DraftStore
  message : String
  error : String
  busy : Bool
  paused : Bool
  max_concurrency : Int32
  last_event : Int64
  comment : String
  /// A comment request is in flight: the composer is disabled so a double
  /// click cannot post twice and a second note cannot be typed and then
  /// cleared by the answer to the first.
  comment_busy : Bool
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
  ServiceLoaded(QueueSettings, occupied~ : Int32?)
  DetailLoaded(TaskDetail)
  Select(TaskId)
  SetFilter(TaskStatus?)
  SetView(View)
  FormChanged(FormField)
  ComposerModeChanged(BodyMode)
  MessageChanged(String)
  CreateRequested
  Created(TaskId?)
  CreateFailed(String)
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
  CommentConsumed(TaskId)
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
    projects: [],
    repos: [],
    detail: None,
    selected: None,
    filter: None,
    view: Queue,
    // The new-task draft is read when the composer opens, not here: the
    // original restores it on mount so a filter change can shape the defaults
    // first.
    composer: empty_composer(),
    store,
    message: "",
    error: "",
    busy: false,
    paused: false,
    max_concurrency: 1,
    last_event: 0L,
    comment: "",
    comment_busy: false,
    blocker_text: "",
    body_editor: empty_body_editor(),
    occupied: None,
  }
}

///|
fn initial() -> Model {
  initial_with(DraftStore::browser())
}

///|
pub fn Model::slots_used(self : Model) -> Int32 {
  match self.occupied {
    Some(value) => value
    None => 0
  }
}

///|
/// The new-task scope. The original derives it from the queue filters; the port
/// has only the status filter so far, and the filter task fills in the project,
/// repository and priority fields.
pub fn Model::new_task_scope(self : Model) -> NewTaskScope {
  { project: None, repo: None, status: self.filter, priority: None }
}

///|
/// True when the mobile layout should show the center pane instead of the
/// sidebar. The composer and an open task are center panes; the queue and the
/// projects view are not.
pub fn Model::mobile_center_open(self : Model) -> Bool {
  match self.view {
    NewTask => true
    Queue =>
      match self.selected {
        Some(_) => true
        None => false
      }
    Projects => false
  }
}

///|
async fn rpc(
  command : String,
  args : @json.Json,
) -> @json.Json raise @protocol.AppError {
  let request = @json.Json::object({
    "id": @json.Json::string("web"),
    "command": @json.Json::string(command),
    "actor": @json.Json::string("web"),
    "args": args,
  })
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  let (_, body) = @http.post(
    origin() + "/api/v1/rpc",
    request.stringify(),
    headers~,
  ) catch {
    _ => raise @protocol.Internal("cannot reach the Gilir service")
  }
  let text = body.text() catch { _ => "{}" }
  let value = @json.parse(text) catch {
    _ => raise @protocol.Internal("Gilir returned invalid JSON")
  }
  let fields = match value {
    @json.Json::Object(fields) => fields
    _ => raise @protocol.Internal("Gilir returned an unexpected response")
  }
  match fields.get("ok") {
    Some(@json.Json::True) =>
      fields
      .get("result")
      .unwrap_or(@json.Json::object({ "ok": @json.Json::boolean(true) }))
    _ => {
      let message = match fields.get("error") {
        Some(@json.Json::Object(error)) =>
          match error.get("message") {
            Some(@json.Json::String(value)) => value
            _ => "command failed"
          }
        _ => "command failed"
      }
      raise @protocol.Internal(message)
    }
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
  let tasks = @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        Ok(value) => emit(TasksLoaded(task_array(value)))
        Err(error) => emit(Failed(error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc("task.list", @json.Json::object({}))
    },
  )
  let projects = @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        Ok(value) => emit(ProjectsLoaded(project_array(value)))
        Err(error) => emit(Failed(error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc("project.list", @json.Json::object({}))
    },
  )
  let repos = @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        Ok(value) => emit(ReposLoaded(repo_array(value)))
        Err(error) => emit(Failed(error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc("repo.list", @json.Json::object({}))
    },
  )
  let status = @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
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
              emit(ServiceLoaded({ paused, max_concurrency: max, updated_at: 0L }, occupied=occupied))
            }
            _ => @rabbita.none
          }
        Err(error) => emit(Failed(error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc("service.status", @json.Json::object({}))
    },
  )
  @rabbita.batch([tasks, projects, repos, status])
}

///|
fn cmd_detail(emit : @cmd.Emit[Msg], id : TaskId) -> @cmd.Cmd {
  @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        Ok(value) => {
          let detail : TaskDetail? = try {
            // The wire result is the detail object; decode the task and
            // keep the remaining payload as the activity feed.
            let task = @protocol.task_from_json(
              field(value, "task").unwrap_or(@json.null),
            )
            // The wire carries the blocker list; dropping it made every task
            // claim "no blockers" in the detail pane.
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
                  let entry = @protocol.activity_from_json(item) catch {
                    _ => continue
                  }
                  activity.push(entry)
                }
              _ => ()
            }
            let comments : Array[Comment] = []
            match field(value, "comments") {
              Some(@json.Json::Array(items)) =>
                for item in items {
                  let entry = @protocol.comment_from_json(item) catch {
                    _ => continue
                  }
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
          match detail {
            Some(value) => emit(DetailLoaded(value))
            None => emit(Failed("cannot decode task detail"))
          }
        }
        Err(error) => emit(Failed(error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc(
        "task.show",
        @json.Json::object({ "id": @json.Json::string(id.to_string()) }),
      )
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
  @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        // `done` callers already ask for a refresh, so only refresh here when
        // the message is a completion marker that does not.
        Ok(_) => emit(done)
        Err(error) => emit(Failed(error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError { rpc(command, args) },
  )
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
    Some(value) =>
      if value == base {
        store.clear_draft(key)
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
  @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        Ok(value) => {
          let task = @protocol.task_from_json(value) catch {
            _ => return emit(BodySaveFailed(generation, id, "cannot decode the saved task"))
          }
          emit(BodySaved(generation, id, submitted, task))
        }
        Err(error) => emit(BodySaveFailed(generation, id, error.message()))
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc(
        "task.update",
        @json.Json::object({
          "id": @json.Json::string(id.to_string()),
          "body": @json.Json::string(submitted),
        }),
      )
    },
  )
}

///|
/// The `task.create` request. The created task's ID is decoded from the
/// response so the dashboard can navigate straight to it, like the original.
fn cmd_create(emit : @cmd.Emit[Msg], args : @json.Json) -> @cmd.Cmd {
  @rabbita.attempt(
    fn(result : Result[@json.Json, @protocol.AppError]) {
      match result {
        Ok(value) => {
          let created = @protocol.task_from_json(value) catch {
            _ => return emit(Created(None))
          }
          emit(Created(Some(created.id)))
        }
        Err(error) => {
          let message = error.message()
          emit(CreateFailed(
            if message.trim().length() > 0 {
              message
            } else {
              "Something went wrong."
            },
          ))
        }
      }
    },
    async fn() -> @json.Json raise @protocol.AppError {
      rpc("task.create", args)
    },
  )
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
/// Persist the form after an edit, exactly like the original's `update()`.
fn save_new_task_draft(store : DraftStore, form : NewTaskForm) -> Unit {
  store.save_draft(new_task_draft_key(), encode_new_task_draft(form).to_json())
}

///|
fn update(model : Model, msg : Msg, emit : @cmd.Emit[Msg]) -> (Model, @cmd.Cmd) {
  match msg {
    Refresh => {
      // One refresh path: lists plus the open detail, whichever triggered it.
      let base = { ..model, busy: true, error: "", }
      match model.selected {
        Some(selected) =>
          (base, @rabbita.batch([cmd_load(emit), cmd_detail(emit, selected)]))
        None => (base, cmd_load(emit))
      }
    }
    TasksLoaded(tasks) => ({ ..model, tasks, busy: false, }, @rabbita.none)
    ProjectsLoaded(projects) => {
      // Main's composer tracks the project list, so a project arriving later
      // can complete the auto-selection it deferred.
      let composer = if model.view == NewTask {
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
      ({ ..model, projects, composer }, @rabbita.none)
    }
    ReposLoaded(repos) => {
      // The original mounts the composer only once repositories exist, so the
      // first arrival re-runs the restore. Later arrivals are polls: re-running
      // them would undo the user's choice. The restore also re-runs the project
      // effects, so a new repository link can complete an auto-selection even
      // when the project list polled first.
      let composer = if model.view == NewTask && model.composer.awaiting_repos && repos.length() > 0 {
        { ..open_composer({ ..model, repos }), }
      } else if model.view == NewTask {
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
      ({ ..model, repos, composer }, @rabbita.none)
    }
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
    DetailLoaded(detail) =>
      // A late response for a task the user already navigated away from must
      // not steal the selection back.
      match model.selected {
        Some(selected) =>
          if selected == detail.task.id {
            // The snapshot is always accepted: activity, blockers and status
            // must never freeze behind a body save. Only the body is guarded,
            // and only when the snapshot predates the accepted baseline.
            let fresh = model.body_editor.task != Some(detail.task.id)
            let editor = if fresh {
              load_body_editor(model.store, model.body_editor, detail.task)
            } else {
              follow_body(model.store, model.body_editor, detail.task)
            }
            let task = if detail.task.updated_at <
              model.body_editor.base_updated_at {
              // Keep the newer accepted body so the pane and the editor agree.
              { ..detail.task, body: editor.base }
            } else {
              detail.task
            }
            let comment = if fresh {
              model.store.load_text(comment_draft_key(detail.task.id)).unwrap_or("")
            } else {
              model.comment
            }
            (
              {
                ..model,
                detail: Some({ ..detail, task }),
                busy: false,
                body_editor: editor,
                comment,
              },
              @rabbita.none,
            )
          } else {
            (model, @rabbita.none)
          }
        None => {
          let editor = load_body_editor(model.store, model.body_editor, detail.task)
          (
            {
              ..model,
              detail: Some(detail),
              selected: Some(detail.task.id),
              busy: false,
              body_editor: editor,
              comment: model.store.load_text(
                comment_draft_key(detail.task.id),
              ).unwrap_or(""),
            },
            @rabbita.none,
          )
        }
      }
    Select(id) =>
      // Drop the previous detail so actions cannot act on the task that was
      // visible before the click.
      (
        { ..model, selected: Some(id), detail: None, busy: true, },
        cmd_detail(emit, id),
      )
    SetFilter(filter) => ({ ..model, filter, }, @rabbita.none)
    SetView(view) =>
      // Opening the composer restores the draft and the defaults once; asking
      // for it again while it is already open must not reset what was typed.
      if view == NewTask && model.view == NewTask {
        (model, @rabbita.none)
      } else if view == NewTask {
        focus_new_task_title()
        ({ ..model, view, composer: open_composer(model), }, @rabbita.none)
      } else if view == Queue {
        // Leaving the composer is main's `goToQueue`, which also drops the
        // selected task so Cancel never restores a previously open pane.
        (
          {
            ..model,
            view,
            selected: None,
            detail: None,
            comment: "",
            body_editor: {
              ..empty_body_editor(),
              generation: model.body_editor.generation + 1,
            },
          },
          @rabbita.none,
        )
      } else {
        ({ ..model, view, }, @rabbita.none)
      }
    CloseTask =>
      // The original unmounts the detail pane, so reopening the same task
      // reloads its body and comment drafts. Bumping the generation also
      // discards a save that resolves after the close.
      (
        {
          ..model,
          selected: None,
          detail: None,
          comment: "",
          body_editor: {
            ..empty_body_editor(),
            generation: model.body_editor.generation + 1,
          },
        },
        @rabbita.none,
      )
    RetryRequested =>
      match model.selected {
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
    FormChanged(field) => {
      // An edit before the repositories arrive must not overwrite the stored
      // draft's repository with the empty select value: the original cannot
      // type into a composer it has not mounted yet.
      if model.composer.awaiting_repos {
        (
          { ..model, composer: { ..model.composer, error: "" } },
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
          { ..model, composer: { ..model.composer, form, error: "" } },
          @rabbita.none,
        )
      }
    }
    ComposerModeChanged(mode) =>
      ({ ..model, composer: { ..model.composer, mode } }, @rabbita.none)
    MessageChanged(value) => ({ ..model, message: value, }, @rabbita.none)
    CreateRequested => {
      // A double submit must not create two tasks.
      if model.composer.busy {
        (model, @rabbita.none)
      } else {
        match model.composer.form.submission(model.repos, model.projects) {
          Err(message) => {
            if model.composer.form.title.trim().length() == 0 {
              focus_new_task_title()
            }
            (
              { ..model, composer: { ..model.composer, error: message } },
              @rabbita.none,
            )
          }
          Ok(args) =>
            (
              {
                ..model,
                composer: { ..model.composer, busy: true, error: "" },
              },
              cmd_create(emit, args),
            )
        }
      }
    }
    Created(created) => {
      model.store.clear_draft(new_task_draft_key())
      let base = {
        ..model,
        view: Queue,
        composer: { ..empty_composer() },
      }
      match created {
        Some(id) =>
          (
            {
              ..base,
              selected: Some(id),
              detail: None,
              busy: true,
            },
            @rabbita.batch([cmd_load(emit), cmd_detail(emit, id)]),
          )
        None => (base, cmd_load(emit))
      }
    }
    CreateFailed(message) =>
      (
        {
          ..model,
          composer: { ..model.composer, busy: false, error: message },
        },
        @rabbita.none,
      )
    BlockRequested =>
      match (model.selected, model.message.trim().length()) {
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
      match model.selected {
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
      match model.selected {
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
      match model.selected {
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
      (
        { ..model, busy: false, comment_busy: false, error: message },
        @rabbita.none,
      )
    // The SSE stream is the primary signal. If it is unavailable (a proxy that
    // buffers it), this fallback must still refresh real data; the previous
    // version scanned task-list rows for a numeric id they never carry.
    EventTick =>
      // Polling must refresh the open detail too, or blockers and comments go
      // stale whenever SSE is unavailable.
      match model.selected {
        Some(selected) =>
          (model, @rabbita.batch([cmd_load(emit), cmd_detail(emit, selected)]))
        None => (model, cmd_load(emit))
      }
    EventsSeen(id) => ({ ..model, last_event: id, }, cmd_load(emit))
    CommentChanged(value) => {
      // The draft follows the composer for the task that is loaded. Polls for
      // the same task never touch it, so typing is never clobbered.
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
      ({ ..model, comment: value }, @rabbita.none)
    }
    DependencyChanged(value) =>
      ({ ..model, blocker_text: value, }, @rabbita.none)
    CommentRequested =>
      if model.comment_busy {
        (model, @rabbita.none)
      } else {
        match (model.selected, model.comment.trim().length()) {
        (Some(id), n) if n > 0 =>
          // The text stays until the request succeeds, so a failure keeps it.
          (
            { ..model, comment_busy: true },
            cmd_action(
              emit,
              "task.comment",
              @json.Json::object({
                "id": @json.Json::string(id.to_string()),
                // The original submits the trimmed text.
                "message": @json.Json::string(model.comment.trim().to_owned()),
              }),
              CommentConsumed(id),
            ),
          )
        _ =>
          (
            { ..model, error: "select a task and write a comment", },
            @rabbita.none,
          )
        }
      }
    CommentConsumed(id) => {
      model.store.clear_draft(comment_draft_key(id))
      // A success that arrives after the user moved to another task clears the
      // stored draft without wiping the new task's text.
      let comment = if model.body_editor.task == Some(id) {
        ""
      } else {
        model.comment
      }
      ({ ..model, comment, comment_busy: false }, emit(Refresh))
    }
    CommentRemoveRequested(comment_id) =>
      match model.selected {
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
      match (model.selected, TaskId::parse(model.blocker_text)) {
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
      match (model.selected, TaskId::parse(model.blocker_text)) {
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
          body_editor: update_body_draft(model.store, model.body_editor, value),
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
              body_editor: update_body_draft(model.store, model.body_editor, next),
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
          { ..model, body_editor: discard_body(model.store, model.body_editor), },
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
              { ..model, body_editor: discard_body(model.store, model.body_editor), },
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
        match model.selected {
          Some(selected) =>
            (
              { ..model, last_event: id, },
              @rabbita.batch([cmd_load(emit), cmd_detail(emit, selected)]),
            )
          None => ({ ..model, last_event: id, }, cmd_load(emit))
        }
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
    start_body_clicks(emit),
    start_body_keys(emit),
  ])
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
    init=fn(emit) { (initial(), cmd_load(emit)) },
    update~,
    subscriptions~,
  )
  model.view(fn(model) { main_view(model, emit) })
}

///|
fn main {
  @rabbita.new(app).mount("app")
}
