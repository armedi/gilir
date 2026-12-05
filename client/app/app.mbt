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
  nav,
  aside,
  strong,
  small,
  pre,
  code,
  text,
  table,
  tr,
  td,
  th,
  thead,
  tbody,
  select,
  option,
  label,
  br,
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
}

///|
pub(all) enum Msg {
  Refresh
  TasksLoaded(Array[Task])
  ProjectsLoaded(Array[Project])
  ReposLoaded(Array[Repo])
  ServiceLoaded(QueueSettings)
  DetailLoaded(TaskDetail)
  Select(TaskId)
  SetFilter(TaskStatus?)
  SetView(View)
  TitleChanged(String)
  BodyChanged(String)
  RepoChanged(String)
  MessageChanged(String)
  CreateRequested
  Created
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
fn initial() -> Model {
  {
    tasks: [],
    projects: [],
    repos: [],
    detail: None,
    selected: None,
    filter: None,
    view: Queue,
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
  let headers : Map[@http.CaseInsensitiveString, String] = Map::new()
  headers[@http.CaseInsensitiveString("content-type")] = "application/json"
  let (response, body) = @http.post(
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
              let settings : QueueSettings = {
                paused,
                max_concurrency: max,
                updated_at: 0L,
              }
              emit(ServiceLoaded(settings))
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
    ProjectsLoaded(projects) => ({ ..model, projects, }, @rabbita.none)
    ReposLoaded(repos) => ({ ..model, repos, }, @rabbita.none)
    ServiceLoaded(settings) =>
      (
        {
          ..model,
          paused: settings.paused,
          max_concurrency: settings.max_concurrency,
        },
        @rabbita.none,
      )
    DetailLoaded(detail) =>
      // A late response for a task the user already navigated away from must
      // not steal the selection back.
      match model.selected {
        Some(selected) =>
          if selected == detail.task.id {
            // A poll that predates the body editor's baseline would flash the
            // old body back over a newer one; drop the whole snapshot, not just
            // the draft, so the pane and the editor never disagree.
            let stale = match model.body_editor.task {
              Some(loaded) =>
                loaded == detail.task.id &&
                detail.task.updated_at < model.body_editor.base_updated_at
              None => false
            }
            if stale {
              (model, @rabbita.none)
            } else {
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
                  busy: false,
                  body_editor: editor,
                },
                @rabbita.none,
              )
            }
          } else {
            (model, @rabbita.none)
          }
        None => {
          let editor = load_body_editor(model.body_editor, detail.task)
          (
            {
              ..model,
              detail: Some(detail),
              selected: Some(detail.task.id),
              busy: false,
              body_editor: editor,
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
    SetView(view) => ({ ..model, view, }, @rabbita.none)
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
          cmd_action(
            emit,
            "task.create",
            @json.Json::object({
              "title": @json.Json::string(model.title),
              "body": @json.Json::string(model.body),
              "repo_id": @json.Json::number(repo_id.to_double()),
            }),
            Created,
          ),
        )
      }
    }
    Created =>
      (
        { ..model, title: "", body: "", view: Queue, comment: "", },
        cmd_load(emit),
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
      ({ ..model, busy: false, error: message, }, @rabbita.none)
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
    CommentChanged(value) => ({ ..model, comment: value, }, @rabbita.none)
    DependencyChanged(value) =>
      ({ ..model, blocker_text: value, }, @rabbita.none)
    CommentRequested =>
      match (model.selected, model.comment.trim().length()) {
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
            body_editor: {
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
            },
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
fn badge(status : TaskStatus) -> Html {
  let tone = match status {
    @domain.Backlog => "muted"
    @domain.Todo(_) => "todo"
    @domain.InProgress(_) => "progress"
    @domain.Waiting(_) => "waiting"
    @domain.Blocked(_) => "blocked"
    @domain.Failed => "failed"
    @domain.InReview => "review"
    @domain.Done => "done"
  }
  span(class="badge badge-" + tone, status.to_string())
}

///|
fn priority_badge(priority : Priority) -> Html {
  span(class="priority priority-" + priority.to_string(), priority.to_string())
}

///|
fn task_row(task : Task, selected : TaskId?, emit : @cmd.Emit[Msg]) -> Html {
  let active = match selected {
    Some(id) => id == task.id
    None => false
  }
  let blocked = match task.status {
    @domain.Blocked(_) => true
    _ => false
  }
  let mut classes = "task-row"
  if active {
    classes = classes + " selected"
  }
  if blocked {
    classes = classes + " is-blocked"
  }
  button(class=classes, on_click=emit(Select(task.id)), [
    div(class="task-row-open", [
      div(class="task-row-top", [
        span(class="task-id", task.id.to_string()),
        badge(task.status),
        priority_badge(task.priority),
      ]),
      div(class="task-title", task.title),
      match task.status_detail {
        "" => text("")
        detail => small(class="task-detail", detail)
      },
    ]),
  ])
}

///|
fn filter_button(
  label : String,
  value : TaskStatus?,
  current : TaskStatus?,
  emit : @cmd.Emit[Msg],
) -> Html {
  let active = match (value, current) {
    (None, None) => true
    (Some(left), Some(right)) => left == right
    _ => false
  }
  button(
    class=if active { "filter active" } else { "filter" },
    on_click=emit(SetFilter(value)),
    label,
  )
}

///|
fn markdown_html(source : String, interactive : Bool) -> Html {
  // The renderer escapes text, drops images and shows raw HTML as text, so the
  // fragment is safe by construction. Rabbita writes an `inner_html` attribute
  // as raw HTML, which is why the sanitizing happens before this point.
  let attrs = @html.Attrs::build().inner_html(
    @markdown.render(source, interactive~),
  )
  div(class="markdown", attrs~, "")
}

///|
fn comment_text(message : String) -> Html {
  markdown_html(message, false)
}

///|
fn body_block(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let editor = model.body_editor
  let view_mode = !editor.editing
  let unsaved = editor.dirty()
  if view_mode {
    div(class="task-body-block", [
      div(class="task-body-head", [
        if !unsaved {
          button(
            class="btn btn-ghost btn-sm",
            on_click=emit(BodyEditRequested),
            "Edit",
          )
        } else {
          text("")
        },
      ]),
      if unsaved {
        div(class="task-body-unsaved", [
          span(class="task-body-unsaved-label", "Unsaved changes"),
          div(class="action-group", [
            button(
              class="btn btn-primary btn-sm",
              on_click=emit(BodySaveRequested),
              if editor.busy { "Saving…" } else { "Save" },
            ),
            button(
              class="btn btn-secondary btn-sm",
              on_click=emit(BodyEditRequested),
              "Edit",
            ),
            button(
              class="btn btn-ghost btn-sm",
              on_click=emit(BodyDiscardRequested),
              "Discard",
            ),
          ]),
        ])
      } else {
        text("")
      },
      if editor.draft.trim().length() == 0 {
        button(
          class="task-body-placeholder",
          on_click=emit(BodyEditRequested),
          "Add a body…",
        )
      } else {
        div(
          class="task-body-view",
          attrs=@html.Attrs::build().data_set("body-host", ""),
          [markdown_html(editor.draft, true)],
        )
      },
      if editor.error.length() > 0 {
        div(class="inline-alert task-body-error", editor.error)
      } else {
        text("")
      },
    ])
  } else {
    div(class="task-body-block", [
      div(class="composer-box", [
        div(class="segmented", [
          button(
            class=if editor.mode == Write {
              "segmented-item active"
            } else {
              "segmented-item"
            },
            on_click=emit(BodyModeChanged(Write)),
            "Write",
          ),
          button(
            class=if editor.mode == Preview {
              "segmented-item active"
            } else {
              "segmented-item"
            },
            on_click=emit(BodyModeChanged(Preview)),
            "Preview",
          ),
        ]),
        if editor.mode == Write {
          textarea(
            class="composer-textarea task-body-textarea",
            placeholder="Add a body…",
            value=editor.draft,
            attrs=@html.Attrs::build().data_set("body-editor", ""),
            on_input=@cmd.Emit(fn(value) { emit(BodyDraftChanged(value)) }),
            "",
          )
        } else {
          div(class="markdown-preview-well task-body-preview", [
            markdown_html(editor.draft, false),
          ])
        },
        div(class="composer-actions", [
          button(
            class="btn btn-primary btn-sm",
            on_click=emit(BodySaveRequested),
            if editor.busy { "Saving…" } else { "Save" },
          ),
          button(
            class="btn btn-secondary btn-sm",
            on_click=emit(BodyModeChanged(if editor.mode == Write {
              Preview
            } else {
              Write
            })),
            if editor.mode == Write { "Preview" } else { "Write" },
          ),
          button(
            class="btn btn-ghost btn-sm",
            on_click=emit(BodyDiscardRequested),
            "Cancel",
          ),
        ]),
        if editor.error.length() > 0 {
          div(class="inline-alert task-body-error", editor.error)
        } else {
          text("")
        },
      ]),
    ])
  }
}

///|
fn activity_item(activity : Activity) -> Html {
  let message = match activity.data {
    @json.Json::Object(fields) =>
      match fields.get("comment") {
        Some(@json.Json::Object(comment)) =>
          match comment.get("message") {
            Some(@json.Json::String(value)) => value
            _ => ""
          }
        _ => ""
      }
    _ => ""
  }
  div(class="activity-item", [
    span(class="activity-kind", activity.kind),
    small(class="activity-actor", activity.actor),
    if message.length() > 0 {
      p(class="comment", message)
    } else {
      text("")
    },
  ])
}

///|
fn detail_pane(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  match model.detail {
    None => div(class="empty", "Select a task to inspect it.")
    Some(detail) => {
      let task = detail.task
      section(class="detail-pane", [
        div(class="detail-head", [
          h2(task.id.to_string() + " · " + task.title),
          badge(task.status),
        ]),
        body_block(model, emit),
        div(class="actions", [
          button(on_click=emit(UnblockRequested), "Unblock"),
          button(on_click=emit(ApproveRequested), "Approve"),
          button(on_click=emit(ChangesRequested), "Request changes"),
          button(class="danger", on_click=emit(BlockRequested), "Block"),
        ]),
        textarea(
          placeholder="Review or block message",
          value=model.message,
          on_input=@cmd.Emit(fn(value) { emit(MessageChanged(value)) }),
          "",
        ),
        div(class="meta", [
          strong("Blockers: "),
          span(
            if detail.blockers.length() == 0 {
              "none"
            } else {
              detail.blockers.map(fn(id) { id.to_string() }).join(", ")
            },
          ),
        ]),
        div(class="deps", [
          input(
            placeholder="Blocker id, e.g. GILIR-2",
            value=model.blocker_text,
            on_input=@cmd.Emit(fn(value) { emit(DependencyChanged(value)) }),
          ),
          button(on_click=emit(DependRequested), "Add blocker"),
          button(on_click=emit(UndependRequested), "Remove blocker"),
        ]),
        h3("Comments"),
        ul(
          class="comments",
          detail.comments.map(fn(comment) {
            li(class="comment", [
              div(class="comment-head", [
                small(class="comment-actor", comment.actor),
                small(class="comment-time", format_time(comment.created_at)),
                button(
                  class="link",
                  on_click=emit(CommentRemoveRequested(comment.id)),
                  "remove",
                ),
              ]),
              p(comment_text(comment.message)),
            ])
          }),
        ),
        div(class="comment-box", [
          textarea(
            placeholder="Write a comment",
            value=model.comment,
            on_input=@cmd.Emit(fn(value) { emit(CommentChanged(value)) }),
            "",
          ),
          button(on_click=emit(CommentRequested), "Comment"),
        ]),
        h3("Activity"),
        ul(
          class="activity",
          detail.activity.map(fn(item) { activity_item(item) }),
        ),
      ])
    }
  }
}

///|
fn new_task_pane(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  section(class="new-task", [
    h2("New task"),
    label("Title"),
    input(
      value=model.title,
      on_input=@cmd.Emit(fn(value) { emit(TitleChanged(value)) }),
      placeholder="What needs doing?",
    ),
    label("Body"),
    textarea(
      value=model.body,
      on_input=@cmd.Emit(fn(value) { emit(BodyChanged(value)) }),
      placeholder="Markdown details",
      "",
    ),
    label("Repository ID"),
    input(
      value=model.repo_text,
      on_input=@cmd.Emit(fn(value) { emit(RepoChanged(value)) }),
      placeholder="1",
    ),
    div(class="actions", [
      button(class="primary", on_click=emit(CreateRequested), "Create task"),
    ]),
  ])
}

///|
fn projects_view(model : Model) -> Html {
  section(class="projects", [
    h2("Projects"),
    ul(
      class="project-list",
      model.projects.map(fn(project) {
        li([strong(project.name), small(" #" + project.id.to_string())])
      }),
    ),
    h2("Repositories"),
    ul(
      class="repo-list",
      model.repos.map(fn(repo) {
        li([
          code(repo.path),
          small(
            " projects " +
            repo.project_ids.map(fn(id) { id.to_string() }).join(","),
          ),
        ])
      }),
    ),
  ])
}

///|
fn view(model : Model, emit : @cmd.Emit[Msg]) -> Html {
  let status_class = if model.paused { "paused" } else { "running" }
  let status_label = if model.paused { "paused" } else { "running" }
  let visible = match model.filter {
    None => model.tasks
    Some(filter) =>
      model.tasks.filter(fn(task) {
        task.status == filter || task.status.is_within(filter)
      })
  }
  let task_rows = visible.map(fn(task) { task_row(task, model.selected, emit) })
  let todo : TaskStatus = @domain.Todo(@domain.Queued)
  let working : TaskStatus = @domain.InProgress(@domain.Starting)
  let review : TaskStatus = @domain.InReview
  let done : TaskStatus = @domain.Done
  div(class="app", [
    header(class="topbar", [
      div(class="brand", [
        h1("Gilir"),
        span(class="status-dot " + status_class, ""),
        small(status_label),
      ]),
      nav(class="views", [
        button(
          class=if model.view == Queue { "tab active" } else { "tab" },
          on_click=emit(SetView(Queue)),
          "Queue",
        ),
        button(
          class=if model.view == NewTask { "tab active" } else { "tab" },
          on_click=emit(SetView(NewTask)),
          "New task",
        ),
        button(
          class=if model.view == Projects { "tab active" } else { "tab" },
          on_click=emit(SetView(Projects)),
          "Projects",
        ),
      ]),
      div(class="controls", [
        button(
          on_click=emit(PauseRequested(!model.paused)),
          if model.paused {
            "Resume"
          } else {
            "Pause"
          },
        ),
        button(
          on_click=emit(
            ConcurrencyRequested(if model.max_concurrency > 1 { 1 } else { 2 }),
          ),
          "Concurrency " + model.max_concurrency.to_string(),
        ),
        button(on_click=emit(Refresh), "Refresh"),
      ]),
    ]),
    if model.error.length() > 0 {
      div(class="banner error", model.error)
    } else {
      text("")
    },
    div(class="layout", [
      aside(class="sidebar", [
        div(class="filters", [
          filter_button("All", None, model.filter, emit),
          filter_button("Todo", Some(todo), model.filter, emit),
          filter_button("In progress", Some(working), model.filter, emit),
          filter_button("Review", Some(review), model.filter, emit),
          filter_button("Done", Some(done), model.filter, emit),
        ]),
        ul(class="task-list", task_rows),
      ]),
      section(class="content", [
        match model.view {
          Queue => detail_pane(model, emit)
          NewTask => new_task_pane(model, emit)
          Projects => projects_view(model)
        },
      ]),
    ]),
  ])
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
  model.view(fn(model) { view(model, emit) })
}

///|
fn main {
  @rabbita.new(app).mount("app")
}
